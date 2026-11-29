defmodule CodingAgent.ExecutionNode.Worker.Invocations do
  @moduledoc """
  Native run execution, sequenced event streaming and coalescing, remote
  approvals, steer/redirect control, and quiescence-bound cancellation for
  `CodingAgent.ExecutionNode.Worker`.
  """

  alias CodingAgent.ExecutionNode.{Codec, ProcessService}
  alias CodingAgent.ExecutionNode.Worker.{Protocol, Request, Services}
  alias CodingAgent.Executor.RemoteEventCodec
  alias LemonCore.{Bus, ExecApprovals}

  # Unacknowledged non-delta events per invocation. Deltas coalesce into one
  # queue entry per run of adjacent deltas and are bounded by bytes instead.
  @max_pending_events 64
  @max_pending_delta_bytes 4 * 1_024 * 1_024
  @max_control_text_bytes 16 * 1_024
  @cancel_quiescence_ms 10_000

  # ── Starting native runs ────────────────────────────────────────────────

  def start_invocation(state, invoke_id, args) do
    with {:ok, request, run_opts} <- Request.execution_request(args, state, invoke_id),
         true <- is_nil(Protocol.invocation_for_run(state, request.run_id)),
         {:ok, run_ref, context} <- start_local_run(state, request, run_opts) do
      runner_pid = Map.get(context, :runner_pid)
      monitor_ref = if is_pid(runner_pid), do: Process.monitor(runner_pid)

      invocation = %{
        run_ref: run_ref,
        context: context,
        monitor_ref: monitor_ref,
        run_id: request.run_id,
        session_key: request.session_key,
        event_seq: 0,
        event_queue: :queue.new(),
        pending_events: 0,
        pending_delta_bytes: 0,
        inflight: nil,
        completed: nil,
        approvals: MapSet.new(),
        memory_snapshot: Request.memory_snapshot(request)
      }

      %{
        state
        | invocations: Map.put(state.invocations, invoke_id, invocation),
          run_refs: Map.put(state.run_refs, run_ref, invoke_id)
      }
    else
      {:error, reason} -> Protocol.send_invoke_error(state, invoke_id, reason)
      false -> Protocol.send_invoke_error(state, invoke_id, :run_already_active)
    end
  end

  defp start_local_run(state, request, run_opts) do
    socket = state.socket
    socket_module = state.services.socket_module

    run_opts =
      run_opts
      |> Map.put(:native_followup_submit, fn source, request ->
        params = %{
          "sourceRunId" => source.run_id,
          "lineageHandle" => source.lineage_handle,
          "request" => %{
            "runId" => request.run_id,
            "agentId" => request.agent_id,
            "sessionKey" => request.session_key,
            "prompt" => request.prompt,
            "images" => request.images || [],
            "model" => request.model,
            "modelExplicit" => request.model_explicit,
            "cwd" => request.cwd,
            "toolPolicy" => request.tool_policy,
            "meta" => LemonCore.RunStore.execution_projection(request.meta || %{})
          }
        }

        case native_controller_request(socket_module, socket, "node.native.followup", params) do
          {:ok, %{"runId" => id}} when is_binary(id) and id != "" -> {:ok, id}
          {:error, :outcome_unknown} -> {:error, :outcome_unknown}
          _ -> {:error, :native_followup_unavailable}
        end
      end)
      |> Map.put(:native_source_floor_fun, fn source, policy ->
        params = %{"sourceRunId" => source.run_id, "toolPolicy" => policy}

        params =
          if Map.has_key?(source, :lineage_handle),
            do: Map.put(params, "lineageHandle", source.lineage_handle),
            else: params

        case native_controller_request(socket_module, socket, "node.native.lineage.floor", params) do
          {:ok, _} -> :ok
          _ -> {:error, :native_source_floor_unavailable}
        end
      end)

    topic = Bus.run_topic(request.run_id)
    :ok = Bus.subscribe(topic)

    case state.services.executor_module.start_run(
           request,
           Map.put(run_opts, :approval_timeout_ms, 600_000),
           self()
         ) do
      {:ok, _run_ref, _context} = result ->
        result

      {:error, _reason} = error ->
        Bus.unsubscribe(topic)
        error
    end
  end

  defp native_controller_request(socket_module, socket, method, params) do
    case LemonCore.JSONPayload.round_trip(params, LemonCore.ToolPolicy.execution_json_opts()) do
      {:ok, params} ->
        ref = make_ref()
        socket_module.request(socket, method, params, {:native_reply, self(), ref}, 30_000)

        receive do
          {:native_controller_reply, ^ref, {:ok, payload}} ->
            {:ok, payload}

          {:native_controller_reply, ^ref, {:error, reason}}
          when reason in [:timeout, :disconnected] ->
            {:error, :outcome_unknown}

          {:native_controller_reply, ^ref, {:error, _}} ->
            {:error, :native_admission_unavailable}
        after
          31_000 -> {:error, :outcome_unknown}
        end

      _ ->
        {:error, :invalid_native_request}
    end
  catch
    _, _ -> {:error, :native_admission_unavailable}
  end

  # ── Engine & bus events ─────────────────────────────────────────────────

  def handle_engine_delta(state, run_ref, text) do
    case Map.get(state.run_refs, run_ref) do
      nil -> state
      invoke_id -> forward_delta(state, invoke_id, text)
    end
  end

  def handle_engine_completed(state, run_ref, completed) do
    case Map.get(state.run_refs, run_ref) do
      nil ->
        state

      invoke_id ->
        invocation = Map.fetch!(state.invocations, invoke_id)
        if invocation.monitor_ref, do: Process.demonitor(invocation.monitor_ref, [:flush])
        invocation = %{invocation | completed: completed, monitor_ref: nil}
        state = Protocol.put_invocation(state, invoke_id, invocation)
        drain_events(state, invoke_id)
    end
  end

  def handle_engine_event(state, run_ref, event) do
    case Map.get(state.run_refs, run_ref) do
      nil ->
        state

      invoke_id ->
        forward_event(
          state,
          invoke_id,
          RemoteEventCodec.encode_engine(event, event_budget(state, invoke_id))
        )
    end
  end

  def handle_approval_requested(state, pending) do
    case Protocol.invocation_for_run(state, pending.run_id) do
      nil ->
        state

      {invoke_id, %{session_key: session_key} = invocation}
      when session_key == pending.session_key ->
        invocation = %{invocation | approvals: MapSet.put(invocation.approvals, pending.id)}
        state = Protocol.put_invocation(state, invoke_id, invocation)

        forward_event(
          state,
          invoke_id,
          RemoteEventCodec.encode_approval(pending, event_budget(state, invoke_id))
        )

      _ ->
        state
    end
  end

  def handle_checkpoint_event(state, type, payload, meta) do
    case Protocol.invocation_for_run(state, meta[:run_id]) do
      nil ->
        state

      {invoke_id, _invocation} ->
        forward_event(
          state,
          invoke_id,
          RemoteEventCodec.encode_checkpoint(type, payload, event_budget(state, invoke_id))
        )
    end
  end

  def handle_approval_resolution(state, payload) do
    invoke_id = payload["invokeId"]
    approval_id = payload["approvalId"]
    decision = Map.get(Protocol.approval_decisions(), payload["decision"])

    case Map.get(state.invocations, invoke_id) do
      %{run_id: run_id, session_key: session_key, approvals: approvals} = invocation ->
        if Protocol.targeted?(payload, state) and payload["runId"] == run_id and
             MapSet.member?(approvals, approval_id) and not is_nil(decision) do
          case resolve_remote_approval(approval_id, decision, run_id, session_key) do
            {:ok, %{run_id: ^run_id, session_key: ^session_key, decision: resolved}}
            when resolved == decision or
                   (resolved == :approve_once and decision != :deny) ->
              invocation = %{invocation | approvals: MapSet.delete(approvals, approval_id)}
              Protocol.put_invocation(state, invoke_id, invocation)

            # Settled as unknown: the waiter woke without running the call.
            :settled ->
              invocation = %{invocation | approvals: MapSet.delete(approvals, approval_id)}
              Protocol.put_invocation(state, invoke_id, invocation)

            _ ->
              # Keep it owned so invocation teardown still cancels its waiter.
              state
          end
        else
          state
        end

      _ ->
        state
    end
  end

  def handle_invoke_event_ack(state, invoke_id, seq, result) do
    case Map.get(state.invocations, invoke_id) do
      %{inflight: ^seq} = invocation ->
        case result do
          {:ok, %{"received" => true, "seq" => ^seq}} ->
            state = Protocol.put_invocation(state, invoke_id, %{invocation | inflight: nil})
            drain_events(state, invoke_id)

          _ ->
            fail_stream(state, invoke_id, :event_delivery_failed)
        end

      _ ->
        state
    end
  end

  # ── Control (steer / redirect) ──────────────────────────────────────────

  def apply_invocation_control(state, payload) do
    control_id = payload["controlId"]
    invoke_id = payload["invokeId"]
    run_id = payload["runId"]
    operation = control_operation(payload["operation"])
    text = payload["text"]

    if valid_control_identity?(control_id, invoke_id, run_id) do
      result =
        case Map.get(state.invocations, invoke_id) do
          nil ->
            {:error, "terminal"}

          %{service_task: _task} ->
            {:error, "unsupported"}

          %{run_id: invocation_run_id} when invocation_run_id != run_id ->
            {:error, "run_mismatch"}

          invocation ->
            execute_invocation_control(state, invocation, operation, text)
        end

      send_control_result(state, control_id, invoke_id, run_id, result)
    else
      state
    end
  end

  # ── Teardown, cancellation & active-invocation reporting ────────────────

  def handle_stopping_down(state, monitor_ref) do
    {%{invoke_id: invoke_id, timer: timer, reason: reason}, stopping} =
      Map.pop(state.stopping, monitor_ref)

    if timer, do: Process.cancel_timer(timer)
    ack_stopped(%{state | stopping: stopping}, invoke_id, reason)
  end

  # The cancelled execution did not stop in time. Termination is still
  # unproven: keep monitoring it and reporting it active, send no terminal
  # result now, and acknowledge it only on its eventual DOWN.
  def handle_cancel_quiescence_timeout(state, monitor_ref) do
    case Map.fetch(state.stopping, monitor_ref) do
      :error ->
        state

      {:ok, entry} ->
        entry = %{entry | timer: nil, stuck: true}
        %{state | stopping: Map.put(state.stopping, monitor_ref, entry)}
    end
  end

  def handle_invocation_down(state, monitor_ref, reason) do
    case Enum.find(state.invocations, fn {_id, invocation} ->
           invocation.monitor_ref == monitor_ref
         end) do
      {invoke_id, invocation} ->
        reason =
          if Map.get(invocation, :service_task),
            do: invocation.failure_reason,
            else: {:runner_down, reason}

        state
        |> Protocol.send_invoke_error(invoke_id, reason)
        |> remove_invocation(invoke_id)

      nil ->
        state
    end
  end

  def remove_invocation(state, invoke_id) do
    case Map.pop(state.invocations, invoke_id) do
      {nil, _invocations} ->
        state

      {invocation, invocations} ->
        if Map.has_key?(invocation, :service_task) do
          Services.stop_service_task(invocation)
        else
          Bus.unsubscribe(Bus.run_topic(invocation.run_id))
          Enum.each(invocation.approvals, &ExecApprovals.cancel(&1, "remote invocation ended"))
        end

        if invocation.monitor_ref, do: Process.demonitor(invocation.monitor_ref, [:flush])

        %{
          state
          | invocations: invocations,
            run_refs: Map.delete(state.run_refs, invocation.run_ref)
        }
    end
  end

  def cancel_all_invocations(state) do
    _ = ProcessService.cancel_owner(self())
    state = Services.stop_capability_probe(state)
    state = Services.cancel_all_process_tasks(state)

    # The connection is gone: acknowledgements wait for the next connection's
    # active-invocation report instead.
    Enum.reduce(state.invocations, %{state | node_id: nil}, fn {invoke_id, invocation}, current ->
      stop_invocation(current, invoke_id, invocation)
    end)
    |> Map.put(:node_id, state.node_id)
    |> Services.stop_all_shells()
  end

  # Abort an invocation and send its terminal result (`reason`) only once its
  # execution process has exited; until then it stays reported as active, also
  # past @cancel_quiescence_ms. The server keeps the run's session busy until
  # that result, or until this worker's active-invocation report omits it.
  def stop_invocation(state, invoke_id, invocation, reason \\ :cancelled) do
    _ = cancel_invocation_execution(state, invocation)
    pid = execution_pid(invocation)
    state = remove_invocation(state, invoke_id)

    if is_pid(pid) and Process.alive?(pid) do
      ref = Process.monitor(pid)
      timer = Process.send_after(self(), {:cancel_quiescence_timeout, ref}, @cancel_quiescence_ms)
      stopping = %{invoke_id: invoke_id, timer: timer, reason: reason, stuck: false}
      %{state | stopping: Map.put(state.stopping, ref, stopping)}
    else
      ack_stopped(state, invoke_id, reason)
    end
  end

  # Sent on every connection after the disconnect cancellation barrier: every
  # invocation still running or still stopping (including past the bound).
  def report_active(state) do
    stopping = Enum.map(state.stopping, fn {_ref, %{invoke_id: id}} -> id end)
    ids = Enum.uniq(Map.keys(state.invocations) ++ stopping)
    Protocol.request(state, "node.invoke.active", %{"invokeIds" => ids}, :invoke_active)
    state
  end

  # ── Private helpers ─────────────────────────────────────────────────────

  defp resolve_remote_approval(approval_id, :outcome_unknown, run_id, session_key) do
    case ExecApprovals.settle_unknown(approval_id,
           expected_run_id: run_id,
           expected_session_key: session_key
         ) do
      result when result in [:ok, {:error, :outcome_unknown}] -> :settled
      error -> error
    end
  end

  defp resolve_remote_approval(approval_id, decision, run_id, session_key) do
    ExecApprovals.resolve(approval_id, decision,
      expected_run_id: run_id,
      expected_session_key: session_key
    )
  end

  defp complete_invocation(state, invoke_id, completed) do
    invocation = Map.fetch!(state.invocations, invoke_id)
    answer = if is_binary(completed.answer), do: completed.answer, else: ""

    Request.record_memory_completion(state, invocation, answer, completed)

    result = %{
      "completed" => %{
        "ok" => completed.ok == true,
        "answer" => answer,
        "error" => Codec.json_safe(completed.error),
        "usage" => Codec.json_safe(completed.usage),
        "meta" => Request.normalize_completed_meta(completed.meta),
        "resume" => Codec.json_safe(completed.resume)
      }
    }

    params = %{"invokeId" => invoke_id, "result" => result}

    case LemonCore.JSONPayload.validate(
           params,
           LemonCore.ToolPolicy.execution_json_opts(
             max_bytes: Protocol.result_content_limit(state)
           )
         ) do
      {:ok, _stats} ->
        Protocol.request(state, "node.invoke.result", params, {:invoke_result, invoke_id})

      {:error, _reason} ->
        Protocol.send_invoke_error(state, invoke_id, :result_payload_limit_exceeded)
    end

    remove_invocation(state, invoke_id)
  end

  defp execute_invocation_control(_state, _invocation, :invalid, _text),
    do: {:error, "unsupported_operation"}

  defp execute_invocation_control(_state, _invocation, _operation, text)
       when not is_binary(text),
       do: {:error, "invalid_text"}

  defp execute_invocation_control(_state, _invocation, _operation, ""),
    do: {:error, "invalid_text"}

  defp execute_invocation_control(_state, _invocation, _operation, text)
       when byte_size(text) > @max_control_text_bytes,
       do: {:error, "text_too_large"}

  defp execute_invocation_control(state, invocation, operation, text) do
    if String.valid?(text) do
      try do
        case apply(state.services.executor_module, operation, [invocation.context, text]) do
          :ok -> :ok
          {:error, :unsupported} -> {:error, "unsupported"}
          {:error, _reason} -> {:error, "rejected"}
          _other -> {:error, "rejected"}
        end
      rescue
        _error -> {:error, "executor_error"}
      catch
        :exit, _reason -> {:error, "executor_unavailable"}
        _kind, _reason -> {:error, "executor_error"}
      end
    else
      {:error, "invalid_text"}
    end
  end

  defp send_control_result(state, control_id, invoke_id, run_id, result) do
    params = %{
      "controlId" => control_id,
      "invokeId" => invoke_id,
      "runId" => run_id,
      "accepted" => result == :ok
    }

    params =
      case result do
        {:error, reason} -> Map.put(params, "reason", reason)
        :ok -> params
      end

    Protocol.request(
      state,
      "node.invoke.control.result",
      params,
      {:invoke_control_result, control_id}
    )

    state
  end

  defp valid_control_identity?(control_id, invoke_id, run_id) do
    Enum.all?([control_id, invoke_id, run_id], &(is_binary(&1) and &1 != ""))
  end

  defp control_operation("steer"), do: :steer
  defp control_operation("redirect"), do: :redirect
  defp control_operation(_operation), do: :invalid

  defp execution_pid(%{completed: completed}) when not is_nil(completed), do: nil
  defp execution_pid(%{service_task: %{pid: pid}}), do: pid
  defp execution_pid(%{context: context}) when is_map(context), do: Map.get(context, :runner_pid)
  defp execution_pid(_invocation), do: nil

  # Offline, the next connection's active-invocation report omits it instead.
  defp ack_stopped(%{node_id: node_id} = state, invoke_id, reason) when is_binary(node_id),
    do: Protocol.send_invoke_error(state, invoke_id, reason)

  defp ack_stopped(state, _invoke_id, _reason), do: state

  defp forward_event(state, _invoke_id, :ignore), do: state

  defp forward_event(state, invoke_id, {:error, _reason}),
    do: fail_stream(state, invoke_id, :event_payload_limit_exceeded)

  defp forward_event(state, invoke_id, {:ok, event}) do
    invocation = Map.fetch!(state.invocations, invoke_id)

    if invocation.pending_events >= @max_pending_events do
      fail_stream(state, invoke_id, :event_backpressure_limit_exceeded)
    else
      invocation = %{
        invocation
        | event_queue: :queue.in({:event, event}, invocation.event_queue),
          pending_events: invocation.pending_events + 1
      }

      state |> Protocol.put_invocation(invoke_id, invocation) |> drain_events(invoke_id)
    end
  end

  # Adjacent queued deltas coalesce into one entry, so a slow acknowledgement
  # path batches text instead of growing the queue per chunk. Splitting to the
  # event budget happens when the entry is sent.
  defp forward_delta(state, invoke_id, text) do
    invocation = Map.fetch!(state.invocations, invoke_id)
    pending_bytes = invocation.pending_delta_bytes + byte_size(text)

    if pending_bytes > @max_pending_delta_bytes do
      fail_stream(state, invoke_id, :event_backpressure_limit_exceeded)
    else
      queue =
        case :queue.peek_r(invocation.event_queue) do
          {:value, {:delta, pending}} ->
            :queue.in({:delta, [pending, text]}, :queue.drop_r(invocation.event_queue))

          _ ->
            :queue.in({:delta, text}, invocation.event_queue)
        end

      invocation = %{invocation | event_queue: queue, pending_delta_bytes: pending_bytes}
      state |> Protocol.put_invocation(invoke_id, invocation) |> drain_events(invoke_id)
    end
  end

  defp drain_events(state, invoke_id) do
    invocation = Map.fetch!(state.invocations, invoke_id)

    if is_nil(invocation.inflight) do
      case :queue.out(invocation.event_queue) do
        {{:value, entry}, queue} ->
          case next_event(entry, queue, invocation, event_budget(state, invoke_id)) do
            {:ok, event, invocation} -> send_event(state, invoke_id, invocation, event)
            {:error, _reason} -> fail_stream(state, invoke_id, :event_payload_limit_exceeded)
          end

        {:empty, _queue} ->
          if invocation.completed,
            do: complete_invocation(state, invoke_id, invocation.completed),
            else: state
      end
    else
      state
    end
  end

  defp next_event({:event, event}, queue, invocation, _budget) do
    {:ok, event,
     %{invocation | event_queue: queue, pending_events: invocation.pending_events - 1}}
  end

  defp next_event({:delta, pending}, queue, invocation, budget) do
    text = IO.iodata_to_binary(pending)

    with {:ok, event, rest} <- RemoteEventCodec.take_delta(text, budget) do
      queue = if rest == "", do: queue, else: :queue.in_r({:delta, rest}, queue)
      sent = byte_size(text) - byte_size(rest)

      {:ok, event,
       %{
         invocation
         | event_queue: queue,
           pending_delta_bytes: invocation.pending_delta_bytes - sent
       }}
    end
  end

  defp send_event(state, invoke_id, invocation, event) do
    seq = invocation.event_seq + 1
    params = %{"invokeId" => invoke_id, "seq" => seq, "event" => event}
    Protocol.request(state, "node.invoke.event", params, {:invoke_event, invoke_id, seq})
    Protocol.put_invocation(state, invoke_id, %{invocation | event_seq: seq, inflight: seq})
  end

  # Byte budget for one `event` inside its `node.invoke.event` envelope.
  defp event_budget(state, invoke_id) do
    max(
      min(Protocol.result_content_limit(state), RemoteEventCodec.max_bytes()) -
        byte_size(invoke_id) - 64,
      1
    )
  end

  defp fail_stream(state, invoke_id, reason) do
    stop_invocation(state, invoke_id, Map.fetch!(state.invocations, invoke_id), reason)
  end

  defp cancel_invocation_execution(_state, %{service_task: _task} = invocation),
    do: Services.stop_service_task(invocation)

  # Completed native runners have already stopped. Their remaining invocation
  # state owns only transport draining and approval cleanup, not live execution.
  defp cancel_invocation_execution(_state, %{completed: completed})
       when not is_nil(completed), do: :ok

  defp cancel_invocation_execution(state, invocation) do
    state.services.executor_module.cancel(invocation.context)
  catch
    # The runner may finish concurrently with cancellation even before its
    # completion/monitor message reaches this worker. Cleanup must still proceed.
    :exit, _reason -> :ok
  end
end
