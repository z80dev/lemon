defmodule CodingAgent.ExecutionNode.Worker do
  @moduledoc """
  Native worker for a named Lemon execution node.

  The worker authenticates to a controller, accepts targeted native runs and
  destination MCP discovery/profile synchronization, and keeps slow services in
  supervised tasks bound to their invocation and this worker. Native runs execute
  through `CodingAgent.Executor` without forwarding the node selector into the
  local session, preventing recursive remote routing.
  Incoming execution capabilities are intersected with the destination-local
  `:execution_capabilities` ceiling before a session starts.

  Passive capability inspection runs as at most one supervised probe per
  connection. Reads arriving while it runs share the next probe, so concurrent
  controller reads never serialize in this mailbox and no answer is measured
  before its request arrived.

  Immutable service adapters and the destination-local execution ceiling live in
  `services`, separate from per-connection and per-invocation state, so state
  transitions share their configuration and keep the worker struct within the
  BEAM's small-map representation.

  ## Link transitions

  | State | Event | Next state / action |
  | --- | --- | --- |
  | `:connecting` | Authenticated hello with the expected node ID | `:online` |
  | `:connecting` / `:reconnecting` | Pairing response | Advance the existing pairing exchange; never replay an uncertain invite |
  | `:online` | Targeted invocation / control / cancellation | Stay online; preserve invocation binding |
  | Any connected state | Disconnect or transient connect failure | `:reconnecting`; cancel all destination work |
  | Any connected state | Credential rejection or identity mismatch | `{:parked, kind, reason}`; cancel work and stop the socket |
  | Parked | Credential-watch state timeout, changed saved token | `:connecting` with the replacement credential |
  | Parked | Reprobe timeout | `:connecting` with the current credential, or rearm while parked |
  | Parked | Unchanged or unavailable saved credential | Stay parked and rearm the credential watch |
  | Any state | Current socket exits / worker stops | Stop and cancel all destination work |

  Only `:online` admits node events. Reconnecting never resumes disconnected
  invocations, and messages from replaced sockets are ignored.

  A cancelled invocation is acknowledged with a terminal `"cancelled"` result
  only after its execution process has exited. One that does not stop within
  the quiescence bound stays monitored and reported active, and is
  acknowledged when it eventually exits; the deadline alone never clears it.
  After every connect the worker reports (`node.invoke.active`) each
  invocation still running or stopping, so the server clears unresolved
  presence only for stopped work. The credential watch uses `state_timeout`,
  so unrelated traffic cannot postpone it and leaving
  the parked state cancels it. The independent reprobe uses a named generic
  timeout, explicitly cancelled when credentials resume the connection. Neither
  deadline is stored as a timer reference in the worker data.
  """

  @behaviour :gen_statem

  alias CodingAgent.ExecutionNode.{HostIO, MemoryTransfer, ProfilePaths, Socket, TokenStore}
  alias CodingAgent.ExecutionNode.Worker.{Connection, Invocations, Protocol, Request, Services}
  alias LemonCore.Bus
  alias LemonMemory.Ingest

  @doc "Declared protocol capabilities, shared by pairing and installed-runtime inspection."
  defdelegate capabilities(), to: Protocol

  @doc "Live runtime compatibility, without asserting provider login or OS grants."
  defdelegate runtime_features(), to: Protocol

  @doc false
  defdelegate execution_request(args, state, invoke_id), to: Request

  defstruct [
    :name,
    :controller,
    :default_cwd,
    :socket,
    :allowed_roots,
    :invite_code,
    :socket_mode,
    :notify_pid,
    :node_id,
    :expected_node_id,
    :requested_node_id,
    :recovery_node_id,
    :recovery_token,
    :repair,
    :pairing_stage,
    :pairing_id,
    :max_payload_bytes,
    :current_token,
    :token_opt,
    :watch_interval_ms,
    :probe_interval_ms,
    :rejected_fingerprint,
    services: %{execution_capabilities: :all},
    shells: %{},
    process_tasks: %{},
    capability_probe: nil,
    invocations: %{},
    run_refs: %{},
    # Cancelled executions not yet proven stopped, monitored until they exit:
    # monitor ref => %{invoke_id, timer, reason, stuck}. `stuck` marks one past
    # the quiescence bound; it stays here (and reported active) until its DOWN.
    stopping: %{}
  ]

  @spec start_link(keyword()) :: :gen_statem.start_ret()
  def start_link(opts) do
    :gen_statem.start_link(__MODULE__, opts, [])
  end

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @impl true
  def callback_mode, do: :handle_event_function

  @doc "Returns the current link state of the worker (:connecting | :online | :reconnecting | {:parked, kind, reason})."
  def link_state(worker) when is_pid(worker) or is_atom(worker) do
    :gen_statem.call(worker, :get_link_state)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, name} <- Connection.nonempty(Keyword.get(opts, :node_name), :invalid_node_name),
         {:ok, controller} <-
           Connection.controller_url(
             Keyword.get(opts, :controller),
             Keyword.get(opts, :allow_insecure_controller, false)
           ),
         {:ok, default_cwd} <-
           Connection.existing_directory(Keyword.get(opts, :cwd, File.cwd!())),
         {:ok, state} <- build_state(opts, name, controller, default_cwd) do
      :ok = Bus.subscribe("exec_approvals")

      case Connection.connect_initial(state, opts) do
        {:ok, state} -> {:ok, :connecting, state}
        {:next_state, link_state, state, actions} -> {:ok, link_state, state, actions}
        {:error, reason} -> {:stop, reason}
      end
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp build_state(opts, name, controller, default_cwd) do
    {:ok,
     %__MODULE__{
       name: name,
       controller: controller,
       default_cwd: default_cwd,
       allowed_roots: Keyword.get(opts, :allowed_roots, [System.user_home!()]),
       invite_code: Keyword.get(opts, :invite_code),
       services: %{
         socket_module: Keyword.get(opts, :socket_module, Socket),
         socket_opts:
           opts
           |> Keyword.get(:socket_opts, [])
           |> Keyword.put(
             :allow_insecure_ws,
             Keyword.get(opts, :allow_insecure_controller, false) == true
           ),
         executor_module: Keyword.get(opts, :executor_module, CodingAgent.Executor),
         mcp_discovery_module: Keyword.get(opts, :mcp_discovery_module, LemonSkills.McpDiscovery),
         profile_sync_module:
           Keyword.get(opts, :profile_sync_module, CodingAgent.ExecutionNode.ProfileSync),
         task_supervisor: Keyword.get(opts, :task_supervisor, CodingAgent.TaskSupervisor),
         memory_ingest_server: Keyword.get(opts, :memory_ingest_server, Ingest),
         token_store_module: Keyword.get(opts, :token_store_module, TokenStore),
         token_store_opts: Keyword.get(opts, :token_store_opts, []),
         status_writer: Keyword.get(opts, :status_writer),
         capabilities_module:
           Keyword.get(opts, :capabilities_module, CodingAgent.ExecutionNode.Capabilities),
         execution_capabilities: Keyword.get(opts, :execution_capabilities, :all)
       },
       notify_pid: Keyword.get(opts, :notify_pid),
       requested_node_id: Keyword.get(opts, :node_id),
       repair: Keyword.get(opts, :repair, false),
       max_payload_bytes: LemonCore.JSONPayload.default_max_bytes(),
       token_opt: Keyword.get(opts, :token),
       watch_interval_ms: Keyword.get(opts, :watch_interval_ms),
       probe_interval_ms: Keyword.get(opts, :probe_interval_ms)
     }}
  end

  # ── Socket & link events ────────────────────────────────────────────────

  @impl true
  def handle_event(
        :info,
        {:execution_node_socket, socket, {:connected, _hello}},
        _link_state,
        %{socket: socket, socket_mode: :pairing, invite_code: code, pairing_stage: stage} = state
      )
      when is_binary(code) and not is_nil(stage) do
    {:stop, {:pairing_failed, :outcome_unknown}, state}
  end

  def handle_event(
        :info,
        {:execution_node_socket, socket, {:connected, hello}},
        _link_state,
        %{socket: socket} = state
      ) do
    Connection.handle_connected(hello, state)
  end

  def handle_event(
        :info,
        {:execution_node_socket, socket, {:response, tag, result}},
        _link_state,
        %{socket: socket} = state
      ) do
    handle_socket_response(tag, result, state)
  end

  def handle_event(
        :info,
        {:execution_node_socket, socket, {:event, event, payload}},
        :online,
        %{socket: socket, socket_mode: :node} = state
      ) do
    handle_node_event(event, payload, state)
  end

  def handle_event(
        :info,
        {:execution_node_socket, socket, {:disconnected, _reason}},
        _link_state,
        %{socket: socket, socket_mode: :pairing, invite_code: code} = state
      )
      when is_binary(code) do
    {:stop, {:pairing_failed, :outcome_unknown}, state}
  end

  def handle_event(
        :info,
        {:execution_node_socket, socket, {:connect_retry, _code}},
        _link_state,
        %{socket: socket} = state
      ) do
    Connection.handle_connect_retry(state)
  end

  def handle_event(
        :info,
        {:execution_node_socket, socket, {:disconnected, reason}},
        _link_state,
        %{socket: socket} = state
      ) do
    Connection.handle_disconnected(reason, state)
  end

  def handle_event(
        :info,
        {:execution_node_socket, socket, {:authentication_error, error}},
        _link_state,
        %{socket: socket} = state
      ) do
    Connection.handle_authentication_error(error, state)
  end

  def handle_event(:info, {:stop_after_authentication_error, reason}, _link_state, state) do
    {:stop, reason, state}
  end

  def handle_event(:state_timeout, :credential_watch, {:parked, _kind, _reason}, state) do
    Connection.handle_credential_watch(state)
  end

  def handle_event({:timeout, :reprobe}, :reprobe, {:parked, kind, reason}, state) do
    Connection.handle_reprobe(kind, reason, state)
  end

  # ── Service, engine & bus events ────────────────────────────────────────

  def handle_event(:info, {:node_pty, invoke_id, type, payload}, _link_state, state) do
    {:keep_state, Services.handle_shell_pty_event(state, invoke_id, type, payload)}
  end

  def handle_event(:info, {:process_service_result, invoke_id, pid, result}, _link_state, state) do
    {:keep_state, Services.handle_process_result(state, invoke_id, pid, result)}
  end

  def handle_event(:info, {:engine_delta, run_ref, text}, _link_state, state)
      when is_binary(text) do
    {:keep_state, Invocations.handle_engine_delta(state, run_ref, text)}
  end

  def handle_event(
        :info,
        {:engine_event, run_ref, %{__event__: :completed} = completed},
        _link_state,
        state
      ) do
    {:keep_state, Invocations.handle_engine_completed(state, run_ref, completed)}
  end

  def handle_event(:info, {:engine_event, run_ref, event}, _link_state, state) do
    {:keep_state, Invocations.handle_engine_event(state, run_ref, event)}
  end

  def handle_event(
        :info,
        %LemonCore.Event{
          type: :approval_requested,
          payload: %{pending: %{session_id: session_id} = pending}
        },
        _link_state,
        state
      )
      when is_binary(session_id) do
    {:keep_state, Invocations.handle_approval_requested(state, pending)}
  end

  def handle_event(
        :info,
        %LemonCore.Event{type: type, payload: payload, meta: meta},
        _link_state,
        state
      )
      when type in [:checkpoint_created, :checkpoint_restored, :checkpoint_deleted] and
             is_map(meta) and not is_map_key(meta, :remote_node) do
    {:keep_state, Invocations.handle_checkpoint_event(state, type, payload, meta)}
  end

  def handle_event(
        :info,
        {monitor_ref, result},
        _link_state,
        %{capability_probe: %{task: %{ref: monitor_ref}}} = state
      ),
      do: {:keep_state, Services.finish_capability_probe(state, result)}

  def handle_event(:info, {monitor_ref, result}, _link_state, state)
      when is_reference(monitor_ref) do
    case Enum.find(state.invocations, fn {_id, invocation} ->
           Map.get(invocation, :service_task) != nil and invocation.monitor_ref == monitor_ref
         end) do
      {invoke_id, _invocation} ->
        {:keep_state, Services.complete_service_task(state, invoke_id, result)}

      nil ->
        {:keep_state, state}
    end
  end

  def handle_event(
        :info,
        {:DOWN, monitor_ref, :process, _pid, _reason},
        _link_state,
        %{capability_probe: %{task: %{ref: monitor_ref}}} = state
      ),
      do: {:keep_state, Services.finish_capability_probe(state, :down)}

  def handle_event(:info, {:DOWN, monitor_ref, :process, _pid, _reason}, _link_state, state)
      when is_map_key(state.stopping, monitor_ref) do
    {:keep_state, Invocations.handle_stopping_down(state, monitor_ref)}
  end

  def handle_event(:info, {:cancel_quiescence_timeout, monitor_ref}, _link_state, state) do
    {:keep_state, Invocations.handle_cancel_quiescence_timeout(state, monitor_ref)}
  end

  def handle_event(:info, {:DOWN, monitor_ref, :process, _pid, reason}, _link_state, state) do
    case Services.handle_process_down(state, monitor_ref) do
      {:matched, state} -> {:keep_state, state}
      :nomatch -> {:keep_state, Invocations.handle_invocation_down(state, monitor_ref, reason)}
    end
  end

  def handle_event(:info, {:EXIT, socket, reason}, _link_state, %{socket: socket} = state) do
    {:stop, {:socket_exited, reason}, state}
  end

  def handle_event(:info, {:EXIT, pid, _reason}, _link_state, state) do
    {:keep_state, Services.handle_shell_exit(state, pid)}
  end

  def handle_event({:call, from}, :get_link_state, link_state, _state) do
    {:keep_state_and_data, [{:reply, from, link_state}]}
  end

  def handle_event(:info, _message, _link_state, _state), do: :keep_state_and_data

  @impl true
  def terminate(_reason, _link_state, state) do
    _ = Invocations.cancel_all_invocations(state)
    :ok
  end

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :private_execution_node)
    |> Map.put(:data, :private_execution_node)
    |> Map.put(:queue, [])
    |> Map.put(:postponed, [])
    |> Map.put(:message, :redacted)
    |> Map.put(:log, [])
  end

  # ── Socket response dispatch ────────────────────────────────────────────

  defp handle_socket_response(
         :pair_request,
         {:ok, %{"challengeToken" => _} = payload},
         %{invite_code: code} = state
       )
       when is_binary(code) do
    handle_socket_response(:pair_approve, {:ok, payload}, state)
  end

  defp handle_socket_response({:shell_event, invoke_id, _type}, result, state) do
    {:keep_state, Services.handle_shell_ack(state, invoke_id, result)}
  end

  defp handle_socket_response(:pair_request, {:ok, payload}, state) when is_map(payload),
    do: Connection.handle_pair_request_ok(payload, state)

  defp handle_socket_response(:pair_approve, {:ok, payload}, state) when is_map(payload),
    do: Connection.handle_pair_approve_ok(payload, state)

  defp handle_socket_response({:pair_challenge, approved_node_id}, {:ok, payload}, state)
       when is_map(payload),
       do: Connection.handle_pair_challenge_ok(approved_node_id, payload, state)

  defp handle_socket_response({:invoke_result, _invoke_id}, _result, state),
    do: {:keep_state, state}

  defp handle_socket_response({:invoke_control_result, _control_id}, _result, state),
    do: {:keep_state, state}

  defp handle_socket_response(
         :pair_request,
         {:error, %{"code" => "UNAUTHORIZED"}},
         %{invite_code: code} = state
       )
       when is_binary(code),
       do: {:stop, {:pairing_failed, :invite_rejected}, state}

  defp handle_socket_response(tag, {:error, reason}, state)
       when tag in [:pair_request, :pair_approve] do
    Connection.handle_pairing_error(reason, state)
  end

  defp handle_socket_response({:pair_challenge, _node_id}, {:error, reason}, state) do
    Connection.handle_pairing_error(reason, state)
  end

  defp handle_socket_response({:invoke_event, invoke_id, seq}, result, state) do
    {:keep_state, Invocations.handle_invoke_event_ack(state, invoke_id, seq, result)}
  end

  defp handle_socket_response(_tag, _result, state), do: {:keep_state, state}

  # ── Node event dispatch ─────────────────────────────────────────────────

  defp handle_node_event("node.invoke.request", payload, state) do
    if Protocol.targeted?(payload, state) do
      invoke_id = payload["invokeId"]
      method = payload["method"]
      args = payload["args"]
      process_methods = Protocol.process_methods()
      provider_methods = Protocol.provider_methods()

      cond do
        not is_binary(invoke_id) or invoke_id == "" ->
          {:keep_state, state}

        Protocol.known_invocation?(state, invoke_id) ->
          {:keep_state, state}

        not is_map(args) ->
          {:keep_state, Protocol.send_invoke_error(state, invoke_id, :invalid_arguments)}

        payload_error = Protocol.validate_invocation_payload(method, args, state) ->
          {:keep_state, Protocol.send_invoke_error(state, invoke_id, payload_error)}

        method in MemoryTransfer.methods() ->
          {:keep_state, Services.invoke_memory_transfer(state, invoke_id, method, args)}

        method in ["memory.list", "memory.search", "memory.get", "memory.add", "memory.delete"] ->
          {:keep_state, Services.invoke_memory(state, invoke_id, method, args)}

        method == "node.mcp.discover" ->
          {:keep_state, Services.start_discovery(state, invoke_id, args)}

        method == "node.profile.sync" ->
          sync_module = state.services.profile_sync_module
          cwd = state.default_cwd

          {:keep_state,
           Services.start_service_task(state, invoke_id, :profile_sync_failed, fn ->
             sync_module.apply(args, cwd)
           end)}

        method == "node.profile.sync.status" ->
          sync_module = state.services.profile_sync_module
          cwd = state.default_cwd

          {:keep_state,
           Services.start_service_task(state, invoke_id, :profile_sync_failed, fn ->
             sync_module.status(args, cwd)
           end)}

        method == "node.profile.paths" ->
          {:keep_state,
           Services.start_service_task(state, invoke_id, :profile_paths_failed, fn ->
             ProfilePaths.get(args)
           end)}

        method == "coding_agent.run" ->
          {:keep_state, Invocations.start_invocation(state, invoke_id, args)}

        method == CodingAgent.NodeTools.method() ->
          {:keep_state, Services.start_tool_call(state, invoke_id, args)}

        method in process_methods and
            (not is_binary(state.node_id) or payload["nodeId"] != state.node_id) ->
          {:keep_state, Protocol.send_invoke_error(state, invoke_id, :node_mismatch)}

        method in process_methods ->
          {:keep_state,
           Services.start_process_task(state, invoke_id, method, args, payload["nodeGeneration"])}

        method in provider_methods and
            (not is_binary(state.node_id) or payload["nodeId"] != state.node_id) ->
          {:keep_state, Protocol.send_invoke_error(state, invoke_id, :node_mismatch)}

        method in provider_methods and
            (not is_integer(payload["nodeGeneration"]) or payload["nodeGeneration"] < 0) ->
          {:keep_state, Protocol.send_invoke_error(state, invoke_id, :invalid_node_generation)}

        method in provider_methods ->
          node_id = state.node_id
          cwd = state.default_cwd
          operation = String.replace_prefix(method, "node.providers.management.", "")
          authority = {self(), payload["nodeGeneration"]}

          {:keep_state,
           Services.start_service_task(state, invoke_id, :provider_management_failed, fn ->
             LemonCore.ProviderManagement.execute(operation, args,
               node_id: node_id,
               cwd: cwd,
               authority: authority
             )
           end)}

        method == "node.runtime.features" ->
          {:keep_state,
           Protocol.send_host_io_result(state, invoke_id, {:ok, Protocol.runtime_features()})}

        method == "node.capabilities.get" ->
          {:keep_state, Services.request_capabilities(state, invoke_id)}

        method in Protocol.host_io_methods() ->
          result = HostIO.handle(method, args, Protocol.host_io_opts(state))

          {:keep_state, Protocol.send_host_io_result(state, invoke_id, result)}

        method in Protocol.shell_methods() ->
          {:keep_state, Services.dispatch_shell(state, invoke_id, method, args)}

        true ->
          {:keep_state, Protocol.send_invoke_error(state, invoke_id, :unsupported_method)}
      end
    else
      {:keep_state, state}
    end
  end

  defp handle_node_event("node.invoke.cancel", payload, state) do
    invoke_id = payload["invokeId"]

    if Protocol.targeted?(payload, state) do
      state =
        if is_binary(state.node_id) and payload["nodeId"] == state.node_id,
          do: Services.cancel_process_task(state, invoke_id, payload["nodeGeneration"]),
          else: state

      state = Services.cancel_capability_waiter(state, invoke_id)

      case state.shells[invoke_id] do
        %{pid: pid} ->
          GenServer.stop(pid, :normal)
          {:keep_state, %{state | shells: Map.delete(state.shells, invoke_id)}}

        nil ->
          case Map.get(state.invocations, invoke_id) do
            nil ->
              {:keep_state, state}

            invocation ->
              {:keep_state, Invocations.stop_invocation(state, invoke_id, invocation)}
          end
      end
    else
      {:keep_state, state}
    end
  end

  defp handle_node_event("node.invoke.control", payload, state) do
    if Protocol.targeted?(payload, state) do
      {:keep_state, Invocations.apply_invocation_control(state, payload)}
    else
      {:keep_state, state}
    end
  end

  defp handle_node_event("node.invoke.approval", payload, state) do
    {:keep_state, Invocations.handle_approval_resolution(state, payload)}
  end

  defp handle_node_event(_event, _payload, state), do: {:keep_state, state}
end
