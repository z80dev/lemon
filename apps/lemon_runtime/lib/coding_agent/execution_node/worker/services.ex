defmodule CodingAgent.ExecutionNode.Worker.Services do
  @moduledoc """
  Supervised node service tasks (MCP discovery, profile sync/paths, provider
  management, routed tool calls), memory/transfer RPCs, process execution, PTY
  shells, and capability inspection probes for `CodingAgent.ExecutionNode.Worker`.
  """

  alias CodingAgent.ExecutionNode.{MemoryTransfer, ProcessService, PTY, ToolService}
  alias CodingAgent.ExecutionNode.Worker.{Invocations, Protocol}
  alias LemonAgent.AbortSignal

  @max_capability_waiters 64
  @tool_abort_grace_ms 2_000

  @allowed_service_errors [
    :target_mismatch,
    :invalid_request,
    :forbidden,
    :provider_binding_rejected,
    :invalid_provider,
    :unsupported_method,
    :invalid_api_key,
    :invalid_model,
    :invalid_target,
    :invalid_config,
    :invalid_cwd,
    :runtime_unavailable,
    :mcp_disabled,
    :secret_resolution_failed,
    :connection_failed,
    :discovery_failed,
    :owner_unavailable,
    :invalid_profile_snapshot,
    :revision_mismatch,
    :mutation_conflict,
    :unsafe_profile_boundary,
    :profile_sync_failed,
    :profile_sync_corrupt,
    :invalid_url,
    :invalid_origin_policy,
    :origin_not_allowed,
    :dns_resolution_failed,
    :invalid_dns_answer,
    :too_many_dns_addresses,
    :destination_not_public,
    :destination_not_allowed,
    :unsupported_tool,
    :invalid_tool_request,
    :invalid_execution_context,
    :tool_session_unavailable
  ]

  # ── Memory & transfer ───────────────────────────────────────────────────

  def invoke_memory_transfer(state, invoke_id, method, args) do
    result = MemoryTransfer.execute(method, args, state.node_id)

    if method in ["memory.transfer.prepare", "memory.transfer.snapshot"],
      do: send_memory_result(state, invoke_id, result, :snapshot_too_large),
      else: send_memory_result(state, invoke_id, result)
  end

  def invoke_memory(state, invoke_id, "memory." <> operation, args) do
    result = LemonSkills.ProfileMemory.execute(operation, args["profileId"], args)
    send_memory_result(state, invoke_id, result)
  rescue
    _ -> Protocol.send_invoke_error(state, invoke_id, :memory_unavailable)
  catch
    _, _ -> Protocol.send_invoke_error(state, invoke_id, :memory_unavailable)
  end

  defp send_memory_result(state, invoke_id, result, overflow \\ :result_payload_limit_exceeded) do
    result =
      case result do
        {:ok, payload} -> %{"ok" => true, "payload" => payload}
        {:error, reason} -> %{"ok" => false, "error" => Atom.to_string(reason)}
      end

    params = %{"invokeId" => invoke_id, "result" => result}

    case LemonCore.JSONPayload.validate(params, max_bytes: Protocol.result_content_limit(state)) do
      {:ok, _stats} ->
        Protocol.request(state, "node.invoke.result", params, {:invoke_result, invoke_id})
        state

      {:error, _reason} when overflow == :snapshot_too_large ->
        send_memory_result(state, invoke_id, {:error, :snapshot_too_large})

      {:error, _reason} ->
        Protocol.send_invoke_error(state, invoke_id, :result_payload_limit_exceeded)
    end
  end

  # ── Process tasks ───────────────────────────────────────────────────────

  def start_process_task(state, invoke_id, method, args, generation) do
    cond do
      not is_integer(generation) or generation < 0 ->
        Protocol.send_invoke_error(state, invoke_id, :invalid_node_generation)

      Map.has_key?(args, "nodeId") and args["nodeId"] != state.node_id ->
        Protocol.send_invoke_error(state, invoke_id, :node_mismatch)

      map_size(state.process_tasks) >= 64 ->
        Protocol.send_invoke_error(state, invoke_id, :process_busy)

      true ->
        owner = self()

        opts =
          Protocol.host_io_opts(state) ++
            [session_generation: generation, invoke_id: invoke_id, owner: owner]

        args = Map.put(args, "nodeId", state.node_id)

        {pid, ref} =
          spawn_monitor(fn ->
            result = ProcessService.handle(method, args, opts)
            send(owner, {:process_service_result, invoke_id, self(), result})
          end)

        task = %{
          pid: pid,
          monitor_ref: ref,
          generation: generation,
          method: method,
          process_id: args["processId"],
          node_id: state.node_id
        }

        %{state | process_tasks: Map.put(state.process_tasks, invoke_id, task)}
    end
  end

  def handle_process_result(state, invoke_id, pid, result) do
    case state.process_tasks[invoke_id] do
      %{pid: ^pid, monitor_ref: ref} ->
        Process.demonitor(ref, [:flush])
        state = %{state | process_tasks: Map.delete(state.process_tasks, invoke_id)}
        Protocol.send_host_io_result(state, invoke_id, result)

      _ ->
        state
    end
  end

  def handle_process_down(state, monitor_ref) do
    case Enum.find(state.process_tasks, fn {_, task} -> task.monitor_ref == monitor_ref end) do
      {invoke_id, _} ->
        _ = ProcessService.cancel_invocation(self(), invoke_id)
        state = %{state | process_tasks: Map.delete(state.process_tasks, invoke_id)}
        {:matched, Protocol.send_invoke_error(state, invoke_id, :process_outcome_unknown)}

      nil ->
        :nomatch
    end
  end

  def cancel_process_task(state, invoke_id, generation) do
    case state.process_tasks[invoke_id] do
      nil ->
        state

      %{generation: ^generation} = task when is_integer(generation) and generation >= 0 ->
        _ = cancel_process_receipt(task, invoke_id)
        _ = ProcessService.cancel_invocation(self(), invoke_id)
        Process.exit(task.pid, :kill)
        Process.demonitor(task.monitor_ref, [:flush])
        %{state | process_tasks: Map.delete(state.process_tasks, invoke_id)}

      _ ->
        state
    end
  end

  def cancel_all_process_tasks(state) do
    Enum.each(state.process_tasks, fn {invoke_id, task} ->
      _ = cancel_process_receipt(task, invoke_id)
      Process.exit(task.pid, :kill)
      Process.demonitor(task.monitor_ref, [:flush])
    end)

    %{state | process_tasks: %{}}
  end

  defp cancel_process_receipt(%{method: "node.process.run"} = task, invoke_id) do
    ProcessService.handle(
      "node.process.cancel",
      %{"nodeId" => task.node_id, "processId" => task.process_id},
      node_id: task.node_id,
      session_generation: task.generation,
      invoke_id: invoke_id,
      owner: self()
    )
  end

  defp cancel_process_receipt(_, _), do: :ok

  # ── PTY shells ──────────────────────────────────────────────────────────

  def dispatch_shell(state, invoke_id, "node.shell.open", args) do
    if map_size(state.shells) < 64 and is_binary(args["shellId"]) do
      case PTY.start_link(
             self(),
             invoke_id,
             args,
             Protocol.host_io_opts(state)
           ) do
        {:ok, pid} ->
          %{state | shells: Map.put(state.shells, invoke_id, %{pid: pid, id: args["shellId"]})}

        {:error, _} ->
          Protocol.send_invoke_error(state, invoke_id, :pty_unavailable)
      end
    else
      Protocol.send_invoke_error(state, invoke_id, :shell_limit)
    end
  end

  def dispatch_shell(state, invoke_id, method, args) do
    shell_id = args["shellId"]

    result =
      case state.shells[args["openInvokeId"]] do
        %{pid: pid, id: ^shell_id} ->
          try do
            operation = String.replace_prefix(method, "node.shell.", "")

            case PTY.command(pid, operation, args) do
              :ok -> {:ok, %{"shellId" => shell_id, "accepted" => true}}
              error -> error
            end
          catch
            :exit, _ -> {:error, :shell_closed}
          end

        _ ->
          {:error, :shell_not_found}
      end

    Protocol.send_host_io_result(state, invoke_id, result)
  end

  def handle_shell_pty_event(state, invoke_id, type, payload) do
    case state.shells[invoke_id] do
      nil ->
        state

      shell ->
        frame = Map.put(payload, "type", type)

        Protocol.request(
          state,
          "node.shell.event",
          %{"invokeId" => invoke_id, "payload" => frame},
          {:shell_event, invoke_id, type}
        )

        if type == "exit" do
          Protocol.request(
            state,
            "node.invoke.result",
            %{"invokeId" => invoke_id, "result" => %{"code" => payload["code"]}},
            {:invoke_result, invoke_id}
          )

          %{state | shells: Map.delete(state.shells, invoke_id)}
        else
          _ = shell
          state
        end
    end
  end

  def handle_shell_ack(state, invoke_id, result) do
    if shell = state.shells[invoke_id] do
      case result do
        {:ok, _} -> PTY.ack(shell.pid)
        _ -> GenServer.stop(shell.pid, :normal)
      end
    end

    state
  end

  def handle_shell_exit(state, pid) do
    case Enum.find(state.shells, fn {_, shell} -> shell.pid == pid end) do
      {invoke_id, _} ->
        state = Protocol.send_invoke_error(state, invoke_id, :pty_closed)
        %{state | shells: Map.delete(state.shells, invoke_id)}

      nil ->
        state
    end
  end

  def stop_all_shells(state) do
    Enum.each(state.shells, fn {_, shell} ->
      if Process.alive?(shell.pid), do: GenServer.stop(shell.pid, :normal)
    end)

    %{state | shells: %{}}
  end

  # ── Service tasks & routed tools ────────────────────────────────────────

  def start_discovery(state, invoke_id, %{"server" => server}) when is_map(server) do
    discovery_module = state.services.mcp_discovery_module
    cwd = state.default_cwd

    start_service_task(state, invoke_id, :discovery_failed, fn ->
      discovery_module.discover(server, cwd)
    end)
  end

  def start_discovery(state, invoke_id, _args),
    do: Protocol.send_invoke_error(state, invoke_id, :invalid_config)

  def start_service_task(state, invoke_id, failure_reason, run) do
    case LemonCore.TaskSupervisor.async(state.services.task_supervisor, fn ->
           try do
             run.()
           rescue
             _ -> {:error, failure_reason}
           catch
             _, _ -> {:error, failure_reason}
           end
         end) do
      {:ok, task} ->
        invocation = %{
          service_task: task,
          monitor_ref: task.ref,
          failure_reason: failure_reason,
          run_ref: nil
        }

        %{state | invocations: Map.put(state.invocations, invoke_id, invocation)}

      {:error, _reason} ->
        Protocol.send_invoke_error(state, invoke_id, :runtime_unavailable)
    end
  rescue
    _ -> Protocol.send_invoke_error(state, invoke_id, :runtime_unavailable)
  catch
    _, _ -> Protocol.send_invoke_error(state, invoke_id, :runtime_unavailable)
  end

  # A routed tool call runs as a service task that also owns an abort signal:
  # cancellation asks the tool to stop (killing its process tree) before the
  # task is killed, so a cancelled shell command does not outlive its call.
  def start_tool_call(state, invoke_id, args) do
    signal = AbortSignal.new()

    opts = [
      default_cwd: state.default_cwd,
      execution_capabilities: state.services.execution_capabilities,
      node_name: state.name,
      signal: signal
    ]

    state =
      start_service_task(state, invoke_id, :tool_failed, fn ->
        ToolService.run(args, opts)
      end)

    case Map.fetch(state.invocations, invoke_id) do
      {:ok, invocation} ->
        Protocol.put_invocation(state, invoke_id, Map.put(invocation, :signal, signal))

      :error ->
        state
    end
  end

  def stop_service_task(%{service_task: task} = invocation) do
    case Map.get(invocation, :signal) do
      nil ->
        if Process.alive?(task.pid), do: Process.exit(task.pid, :kill)

      signal ->
        if Process.alive?(task.pid) do
          AbortSignal.abort(signal)

          spawn(fn ->
            ref = Process.monitor(task.pid)

            receive do
              {:DOWN, ^ref, :process, _, _} -> :ok
            after
              @tool_abort_grace_ms -> Process.exit(task.pid, :kill)
            end
          end)
        end
    end

    :ok
  end

  def complete_service_task(state, invoke_id, {:ok, result}) when is_map(result) do
    params = %{"invokeId" => invoke_id, "result" => result}

    state =
      case LemonCore.JSONPayload.validate(
             params,
             LemonCore.ToolPolicy.execution_json_opts(
               max_bytes: Protocol.result_content_limit(state)
             )
           ) do
        {:ok, _stats} ->
          Protocol.request(state, "node.invoke.result", params, {:invoke_result, invoke_id})
          state

        {:error, _} ->
          Protocol.send_invoke_error(state, invoke_id, :result_payload_limit_exceeded)
      end

    Invocations.remove_invocation(state, invoke_id)
  end

  def complete_service_task(state, invoke_id, {:error, reason})
      when reason in @allowed_service_errors do
    state
    |> Protocol.send_invoke_error(invoke_id, reason)
    |> Invocations.remove_invocation(invoke_id)
  end

  def complete_service_task(state, invoke_id, _result) do
    failure_reason = Map.fetch!(state.invocations, invoke_id).failure_reason

    state
    |> Protocol.send_invoke_error(invoke_id, failure_reason)
    |> Invocations.remove_invocation(invoke_id)
  end

  # ── Capability inspection probes ────────────────────────────────────────

  # Capability inspection runs bounded host probes for seconds, so it never runs
  # in this mailbox. One probe runs at a time. Reads arriving while it runs wait
  # for the next probe rather than joining it: every answer is measured after its
  # request arrived, and nothing (including OS grants) is kept between probes.
  def request_capabilities(%{capability_probe: nil} = state, invoke_id),
    do: start_capability_probe(state, [invoke_id])

  def request_capabilities(%{capability_probe: probe} = state, invoke_id) do
    if length(probe.waiters) + length(probe.queued) >= @max_capability_waiters do
      Protocol.send_invoke_error(state, invoke_id, :capability_inspection_unavailable)
    else
      %{state | capability_probe: %{probe | queued: [invoke_id | probe.queued]}}
    end
  end

  def finish_capability_probe(state, result) do
    %{task: task, waiters: waiters, queued: queued} = state.capability_probe
    Process.demonitor(task.ref, [:flush])

    %{state | capability_probe: nil}
    |> reply_capability_waiters(waiters, result)
    |> next_capability_probe(queued)
  end

  def cancel_capability_waiter(%{capability_probe: nil} = state, _invoke_id), do: state

  def cancel_capability_waiter(%{capability_probe: probe} = state, invoke_id) do
    queued = List.delete(probe.queued, invoke_id)

    case List.delete(probe.waiters, invoke_id) do
      [] ->
        state |> stop_capability_probe() |> next_capability_probe(queued)

      waiters ->
        %{state | capability_probe: %{probe | waiters: waiters, queued: queued}}
    end
  end

  def stop_capability_probe(%{capability_probe: nil} = state), do: state

  def stop_capability_probe(%{capability_probe: %{task: task}} = state) do
    Process.demonitor(task.ref, [:flush])
    Process.exit(task.pid, :kill)
    %{state | capability_probe: nil}
  end

  defp start_capability_probe(state, waiters) do
    capabilities = state.services.capabilities_module
    opts = Protocol.host_io_opts(state)

    case LemonCore.TaskSupervisor.async(state.services.task_supervisor, fn ->
           try do
             capabilities.get(opts)
           rescue
             _ -> {:error, :capability_inspection_unavailable}
           catch
             _, _ -> {:error, :capability_inspection_unavailable}
           end
         end) do
      {:ok, task} ->
        %{state | capability_probe: %{task: task, waiters: waiters, queued: []}}

      {:error, _reason} ->
        reply_capability_waiters(state, waiters, :unavailable)
    end
  rescue
    _ -> reply_capability_waiters(state, waiters, :unavailable)
  catch
    _, _ -> reply_capability_waiters(state, waiters, :unavailable)
  end

  # Only a measured snapshot is a capability answer. Probe failure, crash or an
  # unexpected result stays an error for every waiter, never an empty snapshot.
  defp reply_capability_waiters(state, waiters, result) do
    reply =
      case result do
        {:ok, snapshot} when is_map(snapshot) -> {:ok, snapshot}
        _ -> {:error, :capability_inspection_unavailable}
      end

    Enum.reduce(waiters, state, &Protocol.send_host_io_result(&2, &1, reply))
  end

  defp next_capability_probe(state, []), do: state

  defp next_capability_probe(state, queued),
    do: start_capability_probe(state, Enum.reverse(queued))
end
