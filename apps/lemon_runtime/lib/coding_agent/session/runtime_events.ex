defmodule CodingAgent.Session.RuntimeEvents do
  @moduledoc false

  require Logger

  alias CodingAgent.Session.{
    BackgroundTasks,
    Boot,
    BudgetLedger,
    CompactionLifecycle,
    CompactionManager,
    EventHandler,
    ManualOperation,
    Notifier,
    OverflowRecovery,
    Persistence,
    Queries,
    RecalledContext,
    RootLifecycle,
    State,
    SteeringJournal,
    ToolIntentGate,
    Turns
  }

  def start_manual_compaction(%{is_streaming: true} = state, _from, _opts),
    do: {:reply, {:error, :busy}, state}

  def start_manual_compaction(state, from, opts) do
    state = CompactionManager.cancel_compaction_tasks(state, :manual_compaction)
    Notifier.broadcast_event(state, {:compaction_start, %{reason: :manual}})
    {:ok, new_state} = ManualOperation.start_compaction(state, from, opts)
    {:noreply, new_state}
  end

  # Runtime-wide fail-stop after an extension module collision.
  def handle_info(:extensions_compromised, state) do
    Logger.error("Aborting session: #{CodingAgent.Extensions.compromised_message()}")
    {:stop, {:shutdown, :extensions_compromised}, state}
  end

  def handle_info({:wait_for_idle, ref, :ok}, %{lifecycle_activity: %{waiter: ref}} = state) do
    Turns.handle_lifecycle_idle(state)
  end

  def handle_info({:wait_for_idle, ref, :ok}, %{root_idle_waiter: ref} = state) do
    RootLifecycle.handle_wait_for_idle(state)
  end

  def handle_info({:park_root, token}, state) do
    RootLifecycle.handle_park_root(state, token)
  end

  def handle_info({:task_progress, tool_call_id, result}, state) do
    Notifier.broadcast_event(state, {:tool_execution_update, tool_call_id, "task", %{}, result})
    {:noreply, state}
  end

  def handle_info({Notifier, :flush}, state) do
    Notifier.flush_pending()
    {:noreply, state}
  end

  def handle_info({:agent_event, {:input_bound, ids} = event}, state) do
    state = SteeringJournal.bind(state, ids)
    Notifier.broadcast_event(state, event)
    {:noreply, state}
  end

  # Until the accepted prompt's run starts, every agent event is an earlier
  # run's: its messages are still journaled and its budget counted, but none of
  # it may end, stream to or clear the accepted prompt.
  def handle_info({:agent_event, event}, %{awaiting_agent_start: true} = state)
      when event != {:agent_start} do
    {:noreply, handle_stale_agent_event(event, state)}
  end

  def handle_info({:agent_event, {:turn_start} = event}, state) do
    state = SteeringJournal.turn_started(state)
    Notifier.broadcast_event(state, event)
    {:noreply, handle_agent_event(event, state)}
  end

  def handle_info({:agent_event, {:error, _reason, _partial_state} = raw_event}, state) do
    # Stripped here, before the recovery branch, for the same reason the clause
    # below strips: everything this event reaches is a record of the
    # conversation. That includes the copy overflow recovery parks in
    # `overflow_recovery.partial_state` and re-broadcasts if the retry also
    # fails, which is why the strip has to happen above the branch and not
    # inside the `:no_recovery` arm.
    {:error, reason, partial_state} = event = RecalledContext.strip_from_event(raw_event)

    case OverflowRecovery.maybe_start(state, reason, partial_state, self()) do
      {:ok, new_state} ->
        {:noreply, new_state}

      :no_recovery ->
        # Broadcast to listeners FIRST (before state changes that might clear streams)
        Notifier.broadcast_event(state, event)

        # Process the event and update state
        new_state = handle_agent_event(event, state)

        {:noreply, CompactionManager.clear_overflow_recovery_state_on_terminal(event, new_state)}
    end
  end

  def handle_info({:agent_system_prompt, agent, prompt}, %{agent: agent} = state) do
    {:noreply, %{state | response_system_prompt: prompt}}
  end

  def handle_info({:agent_event, {:message_end, _message} = raw_event}, state) do
    event = RecalledContext.strip_from_event(raw_event)
    state = handle_agent_event(event, state)
    state = ToolIntentGate.flush(state)
    {:noreply, state}
  end

  def handle_info({:subagent_budget_usage, usage}, state) do
    session = BudgetLedger.append_children(state.session_manager, usage)
    {:noreply, %{state | session_manager: session}}
  end

  def handle_info({:agent_event, {:usage_budget_updated, _usage} = event}, state) do
    state = handle_agent_event(event, state)
    Notifier.broadcast_event(state, event)
    {:noreply, state}
  end

  def handle_info({:agent_event, event}, state) do
    # Everything downstream of here is the record of the conversation rather
    # than the request that was sent: subscribers, extension hooks, and the
    # persisted transcript. This turn's recalled context was attached on the way
    # out and is taken off again here, so none of them ever attribute a machine-
    # generated block to the person who typed the message.
    event = RecalledContext.strip_from_event(event)

    # Keep terminal streams available while broadcasting. GenServer calls from
    # subscribers cannot run until handle_agent_event commits the transition
    # below, even when the terminal notification reaches them before it finishes.
    Notifier.broadcast_event(state, event)

    # Process the event and update state
    new_state = handle_agent_event(event, state)

    new_state = CompactionManager.clear_overflow_recovery_state_on_terminal(event, new_state)
    {:noreply, Turns.settle_lifecycle_activity(new_state)}
  end

  def handle_info({:lemon_abort, signal, _kind}, state) do
    {:noreply, ToolIntentGate.cancel_signal(state, signal)}
  end

  def handle_info({:tool_intent_wait_expired, ref}, state) do
    {:noreply, ToolIntentGate.cancel(state, ref, :assistant_not_recorded)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.pending_tool_intents, ref) do
    {:noreply, ToolIntentGate.cancel(state, ref, :caller_down)}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    handle_session_down(ref, pid, reason, state)
  end

  def handle_info({:EXIT, pid, reason}, state) when pid == state.agent do
    Logger.warning("Agent process exited: #{LemonCore.StatusRedaction.inspect_reason(reason)}")

    # Let it crash: a dead agent cannot serve this session any more. Tell
    # subscribers the run failed, then stop; the next run resumes from the journal.
    event = {:error, {:agent_exit, reason}, %{messages: []}}

    state =
      state
      |> Map.put(:is_streaming, false)
      |> State.cancel_pending_prompt()
      |> CompactionManager.clear_overflow_recovery_state()
      |> Map.put(:steering_queue, :queue.new())
      |> Map.put(:follow_up_queue, :queue.new())
      |> Map.put(:terminal_event, event)

    Notifier.broadcast_event(state, event)
    Notifier.complete_event_streams(state, event)

    {:stop, agent_exit_stop_reason(reason), %{state | event_streams: %{}}}
  end

  def handle_info({:manual_operation_result, ref, result}, state) do
    {:noreply, ManualOperation.handle_result(state, ref, result, session_callbacks())}
  end

  def handle_info({:manual_operation_timeout, monitor_ref}, state) do
    case ManualOperation.handle_timeout(state, monitor_ref) do
      {:handled, new_state} -> {:noreply, new_state}
      :stale -> {:noreply, state}
    end
  end

  def handle_info({:store_branch_summary, signature, from_id, summary}, state) do
    {:noreply,
     BackgroundTasks.complete_branch_summary(
       state,
       signature,
       from_id,
       summary,
       branch_summary_callbacks()
     )}
  end

  def handle_info({:publish_extension_status_report, report}, state) do
    # Publish the extension status report event for UI/CLI consumption
    Notifier.broadcast_event(state, {:extension_status_report, report})
    {:noreply, state}
  end

  def handle_info(:run_session_start_hooks, state) do
    Boot.run_session_start_hooks(state)
  end

  def handle_info({:auto_compaction_result, signature, result}, state) do
    {:noreply, CompactionLifecycle.handle_result(state, signature, result, session_callbacks())}
  end

  def handle_info({:overflow_recovery_result, signature, result}, state) do
    {:noreply, OverflowRecovery.handle_result(state, signature, result, session_callbacks())}
  end

  def handle_info({:auto_compaction_task_timeout, monitor_ref}, state) do
    case CompactionLifecycle.handle_timeout(state, monitor_ref) do
      {:handled, new_state} -> {:noreply, new_state}
      :stale -> {:noreply, state}
    end
  end

  def handle_info({:overflow_recovery_task_timeout, monitor_ref}, state) do
    case OverflowRecovery.handle_timeout(state, monitor_ref, session_callbacks()) do
      {:handled, new_state} -> {:noreply, new_state}
      :stale -> {:noreply, state}
    end
  end

  def handle_info(%LemonCore.Event{type: :approval_requested, payload: payload}, state) do
    case approval_event_payload(payload, state) do
      {:ok, approval_id, pending} ->
        Notifier.broadcast_event(state, {:approval_request, approval_id, pending})

      :skip ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info(%LemonCore.Event{type: :approval_resolved, payload: payload}, state) do
    case approval_event_payload(payload, state) do
      {:ok, approval_id, pending} ->
        decision = map_value(payload, :decision)
        Notifier.broadcast_event(state, {:approval_resolved, approval_id, decision, pending})

      :skip ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info({:do_prompt, ref, message, system_prompt}, state) do
    Turns.do_prompt(state, ref, message, system_prompt, session_callbacks())
  end

  def handle_info({:dispatch_prompt, ref, message, system_prompt}, state) do
    Turns.dispatch_prompt(state, ref, message, system_prompt)
  end

  def handle_info(message, state) do
    Queries.handle_recovery_response(message, state)
  end

  # The one terminal path for a run the agent will not end itself: an aborted
  # prompt that never reached the agent or a run parked in overflow recovery, a
  # failed or stale overflow recovery, and a recovery-band block. A run that is
  # no longer live (not streaming, no pending prompt) already had its terminal
  # event, so this is a no-op and the event is broadcast and streams complete
  # exactly once.
  @spec terminalize(map(), {:error, term(), term()} | {:canceled, term()}) :: map()
  def terminalize(state, event) do
    if state.is_streaming or not is_nil(state.pending_prompt_timer_ref) do
      state = State.cancel_pending_prompt(state)
      Notifier.broadcast_event(state, event)

      event
      |> handle_agent_event(state)
      |> then(&CompactionManager.clear_overflow_recovery_state_on_terminal(event, &1))
      |> Turns.settle_lifecycle_activity()
    else
      state
    end
  end

  defp agent_exit_stop_reason(reason) when reason in [:normal, :shutdown],
    do: {:shutdown, {:agent_exit, reason}}

  defp agent_exit_stop_reason({:shutdown, _} = reason), do: {:shutdown, {:agent_exit, reason}}
  defp agent_exit_stop_reason(reason), do: {:agent_exit, reason}

  defp handle_session_down(ref, pid, reason, state) do
    case ManualOperation.handle_task_down(state, ref, reason) do
      {:handled, new_state} -> {:noreply, new_state}
      :unhandled -> handle_session_down_unmatched(ref, pid, state)
    end
  end

  defp handle_session_down_unmatched(ref, pid, state) do
    cond do
      state.auto_compaction.task_monitor_ref == ref ->
        {:noreply, CompactionManager.handle_auto_compaction_task_down(state)}

      state.overflow_recovery.task_monitor_ref == ref ->
        {:noreply, OverflowRecovery.handle_task_down(state, session_callbacks())}

      true ->
        {:noreply, Notifier.prune_subscribers(state, pid, ref)}
    end
  end

  defp handle_agent_event(event, state) do
    state = if event == {:agent_start}, do: %{state | awaiting_agent_start: false}, else: state
    state = record_terminal_event(state, event)
    state = EventHandler.handle(event, state, event_handler_callbacks())
    if event == {:agent_start}, do: RootLifecycle.maybe_watch_idle(state), else: state
  end

  defp handle_stale_agent_event({:message_end, _message} = raw_event, state) do
    {:message_end, message} = RecalledContext.strip_from_event(raw_event)

    state
    |> Persistence.persist_message(message)
    |> ToolIntentGate.flush()
  end

  defp handle_stale_agent_event({:usage_budget_updated, usage}, state),
    do: BudgetLedger.update(state, usage)

  defp handle_stale_agent_event(_event, state), do: state

  defp record_terminal_event(state, event) do
    terminal =
      case event do
        {start} when start in [:agent_start, :turn_start] -> nil
        {:error, _, _} -> event
        {:canceled, _} -> event
        {:message_end, %{stop_reason: :aborted}} -> {:canceled, :assistant_aborted}
        {:turn_end, %{stop_reason: :aborted}, _} -> event
        {:agent_end, _} -> state.terminal_event || event
        _ -> state.terminal_event
      end

    %{state | terminal_event: terminal}
  end

  defp event_handler_callbacks do
    %{
      complete_event_streams: &Notifier.complete_event_streams/2,
      broadcast_event: &Notifier.broadcast_event/2,
      maybe_trigger_compaction: &maybe_trigger_compaction/1,
      persist_message: &Persistence.persist_message/2
    }
  end

  defp session_callbacks do
    %{
      restore_messages_from_session: &Persistence.restore_messages_from_session/1,
      broadcast_event: &Notifier.broadcast_event/2,
      terminalize: &terminalize/2
    }
  end

  defp branch_summary_callbacks do
    %{
      broadcast_event: &Notifier.broadcast_event/2,
      restore_messages_from_session: &Persistence.restore_messages_from_session/1
    }
  end

  defp maybe_trigger_compaction(
         %{auto_compaction: %CompactionLifecycle.State{in_progress: true}} = state
       ),
       do: state

  defp maybe_trigger_compaction(state),
    do: CompactionLifecycle.maybe_trigger(state, self())

  defp approval_event_payload(payload, state) when is_map(payload) do
    pending = map_value(payload, :pending)
    approval_id = map_value(payload, :approval_id) || map_value(pending, :id)

    if is_binary(approval_id) and matching_approval_pending?(pending, state) do
      {:ok, approval_id, pending}
    else
      :skip
    end
  end

  defp approval_event_payload(_payload, _state), do: :skip

  defp matching_approval_pending?(pending, state) when is_map(pending) do
    pending_session_id = map_value(pending, :session_id)
    pending_session_key = map_value(pending, :session_key)
    session_id = state.session_manager.header.id
    session_key = state.session_key

    (is_binary(pending_session_id) and pending_session_id == session_id) or
      (is_binary(pending_session_key) and pending_session_key == session_key)
  end

  defp matching_approval_pending?(_pending, _state), do: false

  defp map_value(map, key) when is_map(map) and is_atom(key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp map_value(_map, _key), do: nil
end
