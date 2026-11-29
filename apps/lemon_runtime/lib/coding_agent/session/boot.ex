defmodule CodingAgent.Session.Boot do
  @moduledoc false

  require Logger

  alias CodingAgent.Extensions.{AdditionalContext, SessionHooks}
  alias CodingAgent.Messages.CustomMessage

  alias CodingAgent.Session.{
    BranchState,
    CompactionManager,
    Invocation,
    Lifecycle,
    ManualOperation,
    Ownership,
    Persistence,
    SteeringJournal
  }

  alias CodingAgent.SessionManager
  alias CodingAgent.SessionManager.Session
  alias LemonCore.Introspection

  @spec start_owner(keyword(), {pid(), reference()}) :: GenServer.on_start()
  def start_owner(opts, {caller, ref} = reply_to) when is_pid(caller) and is_reference(ref) do
    {name, opts} = Keyword.pop(opts, :name)
    # Keep short inter-message gaps warm; reclaim heaps between user turns.
    server_opts = [hibernate_after: Keyword.get(opts, :hibernate_after, 5_000)]
    server_opts = if name, do: Keyword.put(server_opts, :name, name), else: server_opts
    GenServer.start_link(CodingAgent.Session, {opts, reply_to}, server_opts)
  end

  @spec await_initialized(pid(), reference()) :: {:ok, pid()} | {:error, term()}
  def await_initialized(pid, ref) do
    monitor = Process.monitor(pid)

    receive do
      {^ref, :ok} ->
        Process.demonitor(monitor, [:flush])
        {:ok, pid}

      {^ref, {:error, reason}} ->
        # The owner releases the journal before replying; report only once it
        # is gone, as a failed synchronous init would.
        receive do
          {:DOWN, ^monitor, :process, ^pid, _} -> {:error, reason}
        end

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, reason}
    end
  end

  # The advisor reviewer was retired (#705); refuse it so a caller never
  # believes a review is running.
  def validate_execution_options(opts) when is_list(opts) do
    if Keyword.has_key?(opts, :advisor),
      do: {:error, {:unsupported_option, :advisor}},
      else: validate_supported_execution_options(opts)
  end

  def validate_execution_options(_opts), do: {:error, :invalid_session_options}

  def validate_live_execution_options(opts, %Session{file_path: path} = manager)
      when is_list(opts) and is_binary(path) do
    # The active journal owner already has every append in memory. Its startup
    # source_revision intentionally predates those appends; do not mistake that
    # for an untrusted/stale resume snapshot and parse the journal every turn.
    if Ownership.owner(path) == self() do
      opts
      |> Keyword.put(:session_file, path)
      |> Keyword.put(:loaded_session, manager)
      |> validate_execution_authority()
    else
      {:error, :not_session_owner}
    end
  end

  def validate_live_execution_options(_opts, _manager),
    do: {:error, :invalid_session_options}

  @spec init({keyword(), {pid(), reference()}}) ::
          {:ok, {:starting, keyword(), {pid(), reference()}, String.t()},
           {:continue, :initialize}}
          | {:error, term()}
  def init({opts, reply_to}) do
    Process.flag(:trap_exit, true)
    CodingAgent.SessionRegistry.track_live()

    # Only ownership admission runs here, inside the starter (often the
    # SessionSupervisor). Everything slow runs in handle_continue/2 below.
    case Ownership.admit(opts) do
      {:ok, opts, path} -> {:ok, {:starting, opts, reply_to, path}, {:continue, :initialize}}
      {:error, _reason} = error -> error
    end
  end

  def handle_continue_initialize({:starting, opts, {caller, ref}, path} = starting) do
    case initialize_owner(opts, path) do
      {:ok, state} ->
        send(caller, {ref, :ok})
        {:noreply, state}

      {:error, reason} ->
        # Release the journal before replying so a retry is not refused by
        # this dying owner. A linked starter already has its answer; unlink so
        # the failure is not also delivered as an exit signal.
        Ownership.release(path)
        Process.unlink(caller)
        send(caller, {ref, {:error, reason}})
        {:stop, {:shutdown, reason}, starting}
    end
  end

  def run_session_start_hooks(state) do
    context =
      SessionHooks.session_start(state.hooks, %{
        session_id: state.session_manager.header.id,
        cwd: state.cwd,
        session_scope: state.session_scope
      })

    case context do
      {:additional_context, text} ->
        message = %CustomMessage{
          custom_type: "hook_context",
          content: AdditionalContext.block(text),
          display: false,
          timestamp: System.system_time(:millisecond)
        }

        :ok = LemonAgent.Agent.append_message(state.agent, message)
        {:noreply, Persistence.persist_message(state, message)}

      :ok ->
        {:noreply, state}
    end
  end

  def reload_extensions(state) do
    if state.is_streaming or ManualOperation.in_flight?(state) do
      {:reply, {:error, :already_streaming}, state}
    else
      try do
        {:ok, extension_status_report, new_state} = Lifecycle.reload_extensions(state)
        {:reply, {:ok, extension_status_report}, new_state}
      rescue
        # Old providers are already unregistered and some modules may have been
        # recompiled, so the session stops rather than run a partial set.
        error in [
          CodingAgent.ExtensionLifecycle.LoadError,
          CodingAgent.ExtensionLifecycle.CompromisedError
        ] ->
          message = Exception.message(error)
          Logger.error("Extension reload failed; stopping session: #{message}")

          {:stop, {:shutdown, {:extension_load_failed, message}},
           {:error, {:extension_load_failed, message}}, state}
      end
    end
  end

  def reset(state, reset_abort_wait_ms) do
    state = ManualOperation.cancel(state, :aborted)

    case Lifecycle.reset(state, reset_abort_wait_ms) do
      {:ok, new_state} ->
        CodingAgent.ToolResources.stop(state.session_manager.header.id)
        {:reply, :ok, new_state}

      {:error, reason, new_state} ->
        {:reply, {:error, reason}, new_state}
    end
  end

  # Initialization failed before a session state existed; handle_continue/2
  # already released the journal and answered the starter.
  def terminate(_reason, {:starting, _opts, _reply_to, _path}), do: :ok

  def terminate(reason, state) do
    _ = CompactionManager.cancel_compaction_tasks(state, :session_terminated)
    _ = ManualOperation.cancel(state, :session_terminated)
    close_browser_session(state.tool_opts || [])
    if state.session_manager, do: SessionManager.close(state.session_manager)

    # Approvals this session still has pending can never be used once it is
    # gone: expire them (denied) now instead of leaving them answerable.
    if state.session_manager,
      do: LemonCore.ExecApprovalExpiry.session_ended(state.session_manager.header.id)

    SessionHooks.session_shutdown(state.hooks, %{
      session_id: state.session_manager && state.session_manager.header.id,
      cwd: state.cwd,
      reason: reason
    })

    if state.session_manager,
      do: CodingAgent.ToolResources.stop(state.session_manager.header.id)

    if Keyword.get(state.tool_opts || [], :executor_root, false) and state.mcp_session_id,
      do: LemonSkills.McpSession.close(state.mcp_session_id)

    # Emit introspection event for session end
    Introspection.record(
      :session_ended,
      %{
        session_id: state.session_manager && state.session_manager.header.id,
        turn_count: state.turn_index
      },
      run_id: state.run_id,
      session_key: state.session_key,
      agent_id: state.agent_id,
      engine: "lemon",
      provenance: :direct
    )

    # Stop the underlying agent when the session terminates
    if state.agent && Process.alive?(state.agent) do
      GenServer.stop(state.agent, :normal)
    end

    if state.session_manager do
      Persistence.maybe_unregister_session(
        state.session_manager.header.id,
        state.register_session,
        state.session_registry
      )
    end

    :ok
  end

  defp validate_supported_execution_options(opts) do
    opts =
      if is_nil(opts[:session_file]) or
           SessionManager.current_snapshot?(
             opts[:loaded_session],
             opts[:session_file]
           ) do
        opts
      else
        case SessionManager.load_from_file(opts[:session_file]) do
          {:ok, session} -> Keyword.put(opts, :loaded_session, session)
          {:error, _} -> Keyword.delete(opts, :loaded_session)
        end
      end

    validate_execution_authority(opts)
  end

  defp validate_execution_authority(opts) do
    alias LemonCore.{ExecutionContext, ToolPolicy}

    with {:ok, context} <- resolve_session_execution_context(opts),
         {:ok, context} <- restrict_durable_execution_context(context, opts),
         cwd <- Keyword.get(opts, :cwd) || context.workspace_scope.root || File.cwd!(),
         {:ok, context} <- ExecutionContext.bind_workspace(context, cwd),
         {:ok, policy} <-
           ToolPolicy.resolve(Keyword.get(opts, :tool_policy), context.tool_policy),
         {:ok, policy} <- ToolPolicy.restrict(context.tool_policy, policy) do
      {:ok,
       opts
       |> Keyword.put(:cwd, cwd)
       |> Keyword.put(:execution_context, %{context | tool_policy: policy})
       |> Keyword.put(:tool_policy, policy)}
    end
  end

  defp resolve_session_execution_context(opts) do
    case Keyword.get(opts, :execution_context) do
      nil ->
        LemonCore.ExecutionContext.new(
          run_id: Keyword.get(opts, :run_id),
          agent_id: Keyword.get(opts, :agent_id),
          origin: Keyword.get(opts, :execution_origin, :direct),
          cwd: Keyword.get(opts, :cwd),
          tool_policy: Keyword.get(opts, :tool_policy)
        )

      context ->
        LemonCore.ExecutionContext.validate(context)
    end
  end

  defp restrict_durable_execution_context(context, opts) do
    case Keyword.get(opts, :session_file) do
      nil ->
        {:ok, context}

      path ->
        loaded =
          case Keyword.fetch(opts, :loaded_session) do
            {:ok, session} -> {:ok, session}
            :error -> SessionManager.load_from_file(path)
          end

        case loaded do
          {:ok, session} ->
            with {:ok, stored} <- SessionManager.execution_context(session) do
              if is_nil(stored) do
                {:ok, context}
              else
                LemonCore.ExecutionContext.child(stored,
                  run_id: context.run_id,
                  attempt_id: context.attempt_id,
                  tool_policy: context.tool_policy,
                  capabilities: context.capabilities,
                  limits: context.limits,
                  cwd: Keyword.get(opts, :cwd) || session.header.cwd,
                  provenance: context.provenance
                )
              end
            end

          {:error, _reason} ->
            # Lifecycle owns the established resume-file error contract. It
            # rejects this journal before any session can be admitted.
            {:ok, context}
        end
    end
  end

  defp initialize_owner(opts, path) do
    connection =
      if Keyword.get(opts, :executor_root, false),
        do: Invocation.open_mcp(opts),
        else: {:ok, Keyword.get(opts, :mcp_session_id)}

    with {:ok, id} <- connection,
         {:ok, state} <- initialize_owned_session(Keyword.put(opts, :mcp_session_id, id)) do
      # Admission published the requested journal; follow the file the
      # lifecycle actually opened if a preloaded journal selected another.
      if Path.expand(state.session_file) != Path.expand(path),
        do: Ownership.transfer(path, state.session_file, fn -> :ok end)

      {:ok, state}
    end
  catch
    :error, reason ->
      {:error, {Exception.normalize(:error, reason, __STACKTRACE__), __STACKTRACE__}}

    :exit, reason ->
      {:error, reason}

    :throw, value ->
      {:error, {{:nocatch, value}, __STACKTRACE__}}
  end

  defp initialize_owned_session(opts) do
    {:ok, state, extension_status_report} = Lifecycle.initialize(opts, self())
    # A resumed or forked file starts on its selected branch like any other.
    state = BranchState.restore(state)
    state = SteeringJournal.restore(state)
    LemonAi.preconnect(state.model)

    Persistence.maybe_register_session(
      state.session_manager,
      state.cwd,
      state.register_session,
      state.session_registry,
      state.session_key
    )

    # Emit introspection event for session start
    Introspection.record(
      :session_started,
      %{
        session_id: state.session_manager.header.id,
        cwd: state.cwd,
        model: state.model.id,
        session_scope: state.session_scope
      },
      run_id: state.run_id,
      session_key: state.session_key,
      agent_id: state.agent_id,
      engine: "lemon",
      provenance: :direct
    )

    # Schedule the extension status report event to be published after init completes.
    # This allows subscribers to receive the event after they subscribe.
    send(self(), {:publish_extension_status_report, extension_status_report})
    send(self(), :run_session_start_hooks)

    maybe_subscribe_exec_approvals(state)

    # Without a recorded owner, approvals of this session could outlive it.
    case LemonCore.ExecApprovalExpiry.watch_session(state.session_manager.header.id, self()) do
      :ok ->
        {:ok, state}

      {:error, reason} ->
        {:stop, {:exec_approval_watch_failed, reason}}
    end
  end

  defp maybe_subscribe_exec_approvals(%{approval_context: approval_context})
       when is_map(approval_context) do
    LemonCore.Bus.subscribe("exec_approvals")
  end

  defp maybe_subscribe_exec_approvals(_state), do: :ok

  # Browser identity belongs to the live invocation, never to resumed resources.
  defp close_browser_session(opts) do
    if is_integer(Keyword.get(opts, :tern_pane)) do
      LemonBrowser.TernSession.close(opts)
    end
  end
end
