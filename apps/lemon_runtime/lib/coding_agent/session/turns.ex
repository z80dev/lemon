defmodule CodingAgent.Session.Turns do
  @moduledoc false

  alias CodingAgent.Session.{
    AddressingContext,
    CompactionLifecycle,
    CompactionManager,
    ManualOperation,
    Notifier,
    PromptJournal,
    Queries,
    RecalledContext,
    State,
    SteeringJournal,
    TurnContext
  }

  alias CodingAgent.TaskRuntime.Control

  # Control sends ordered requests without waiting on a busy recipient. The
  # caller owns the reply alias and waits outside Control's critical path.
  def request_steering(session, text, reply_to) when is_pid(session) do
    token = make_ref()
    GenServer.cast(session, {:steer, text, false, reply_to, token})
    {:pending, session, token, System.monotonic_time(:millisecond) + 5_000}
  end

  def await_steering({:pending, session, token, deadline}) do
    monitor = Process.monitor(session)
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    try do
      receive do
        {:session_steering_reply, ^token, :ok} -> :injected
        {:DOWN, ^monitor, :process, ^session, _reason} -> :outcome_unknown
      after
        timeout -> :outcome_unknown
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  def prompt(state, text, opts) do
    case accept_prompt(state, text, opts) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def subscribe_prompt(state, pid, text, opts, subscription_opts) do
    if state.is_streaming or ManualOperation.in_flight?(state) do
      {:reply, {:error, :busy}, state}
    else
      {subscription, state} = Queries.subscribe_client(state, pid, subscription_opts)
      {:ok, state} = accept_prompt(state, text, opts)
      {:reply, {:ok, subscription}, state}
    end
  end

  # This site builds its message before it refreshes, because the message is
  # what the turn's text has to be read out of — `message_or_attrs` may be a
  # struct, a map, or a bare string. That inversion is why `message` and
  # `outgoing` are kept as two names from here down: `message` is what the user
  # (or the extension acting for them) actually said and is what gets persisted
  # and queued, while `outgoing` is the same message with this turn's recalled
  # context attached and is only ever handed to the agent.
  def handle_async_followup(state, message_or_attrs) do
    case admit_idle_followup(state) do
      {:ok, state} ->
        message = State.build_async_followup_message(message_or_attrs)
        {:reply, reply, state} = accept_input(state, :steer, message, [preempt: false], true)
        {:reply, reply, settle_lifecycle_activity(state)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def steer(state, text, opts) when is_list(opts) do
    case authorize_steering(state, opts) do
      :ok ->
        text =
          if opts[:origin] == :control_plane,
            do:
              CodingAgent.Commands.prepare_prompt(state.config_cwd || state.cwd, text, %{
                origin: :control_plane
              }),
            else: text

        accept_input(state, :steer, State.build_prompt_message(text), opts)

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def follow_up(state, text, opts) do
    accept_input(state, :follow_up, State.build_prompt_message(text), opts, true)
  end

  def deliver_parent_question(state, text) do
    accept_input(state, :steer, State.build_prompt_message(text), [preempt: false], true)
  end

  def withdraw_steer(state, id) do
    if SteeringJournal.queued_steer?(state, id) do
      case LemonAgent.Agent.withdraw_steer(state.agent, id) do
        :ok ->
          state = SteeringJournal.withdraw(state, id)
          Notifier.broadcast_event(state, {:input_withdrawn, id})
          {:reply, :ok, state}

        {:error, :not_found} = error ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  def pending_steers(state) do
    {:reply, {:ok, SteeringJournal.pending_steers(state)}, state}
  end

  def replay_pending_inputs(state) do
    if state.is_streaming or ManualOperation.in_flight?(state) do
      {:reply, {:error, :busy}, state}
    else
      {:reply, :ok, SteeringJournal.restore(state)}
    end
  end

  def steer_cast(state, text, reply_to, token) do
    {:reply, result, state} =
      accept_input(state, :steer, State.build_prompt_message(text), preempt: false)

    send(reply_to, {:session_steering_reply, token, result})
    {:noreply, state}
  end

  def redirect(state, text) do
    {state, recalled} = TurnContext.refresh(state, text, false)

    message = %LemonAi.Types.UserMessage{
      role: :user,
      content: text,
      timestamp: System.system_time(:millisecond)
    }

    outgoing = RecalledContext.attach(message, recalled)

    :ok =
      LemonAgent.Agent.redirect(state.agent, outgoing, system_prompt: PromptJournal.blocks(state))

    notify_steering_changed()
    queue = :queue.in(message, state.steering_queue)

    {:noreply, %{state | steering_queue: queue}}
  end

  def abort(state, terminalize_fn) do
    # No agent run reports the end of a prompt that was never dispatched, nor of
    # a run parked in overflow recovery (the agent is idle while it summarizes),
    # so the session ends those itself.
    ends_locally =
      not is_nil(state.pending_prompt_timer_ref) or state.overflow_recovery.in_progress

    state =
      state
      |> ManualOperation.cancel(:aborted)
      |> CompactionManager.cancel_overflow_recovery(:aborted)

    Control.cancel_parent(self())

    LemonAgent.Agent.abort(state.agent)

    # Signal the run before disposing resources so blocked tool calls can unwind
    # instead of holding abort until the resource's supervisor shutdown timeout.
    CodingAgent.ToolResources.stop(state.session_manager.header.id)

    state =
      if ends_locally, do: terminalize_fn.(state, {:canceled, :assistant_aborted}), else: state

    {:noreply,
     state
     |> State.cancel_pending_prompt()
     |> CompactionLifecycle.cancel_for_new_prompt()
     |> settle_lifecycle_activity()}
  end

  def do_prompt(state, ref, message, system_prompt, callbacks) do
    if state.pending_prompt_timer_ref == ref do
      {:noreply, CompactionLifecycle.before_prompt(state, message, system_prompt, callbacks)}
    else
      {:noreply, state}
    end
  end

  def dispatch_prompt(state, ref, message, system_prompt) do
    if state.pending_prompt_timer_ref == ref do
      :ok =
        LemonAgent.Agent.set_system_prompt(
          state.agent,
          PromptJournal.blocks(state, system_prompt)
        )

      state = %{state | pending_prompt_timer_ref: nil, system_prompt: system_prompt}

      state =
        case LemonAgent.Agent.prompt(state.agent, message) do
          :ok ->
            state

          # The running loop carries the prompt; its events are this prompt's.
          {:error, :already_streaming} ->
            queue_reserved_prompt(%{state | awaiting_agent_start: false}, message)
        end

      {:noreply, settle_lifecycle_activity(state)}
    else
      {:noreply, state}
    end
  end

  def handle_lifecycle_idle(state) do
    {:noreply, settle_lifecycle_activity(put_in(state.lifecycle_activity.waiter, nil))}
  end

  # The registration lasts until the Agent itself is idle with no prompt
  # pending here: the Session's streaming flag can lag the Agent, and queued
  # input that the turn started keeps the session present.
  def settle_lifecycle_activity(
        %{lifecycle_activity: %{waiter: nil} = activity, pending_prompt_timer_ref: nil} = state
      ) do
    ref = make_ref()

    case GenServer.call(state.agent, {:wait_for_idle, self(), ref}) do
      :ok ->
        LemonCore.SessionActivity.release(activity.registration)
        %{state | lifecycle_activity: nil}

      :registered ->
        %{state | lifecycle_activity: %{activity | waiter: ref}}
    end
  end

  def settle_lifecycle_activity(state), do: state

  defp authorize_steering(state, opts) do
    cond do
      not Keyword.has_key?(opts, :run_id) ->
        :ok

      opts[:run_id] != state.run_id or not state.is_streaming ->
        {:error, :not_found}

      true ->
        AddressingContext.authorize_live_steering(state)
    end
  end

  defp accept_prompt(state, text, opts) do
    if state.is_streaming or not is_nil(state.pending_prompt_timer_ref) or
         ManualOperation.in_flight?(state) do
      {:error, :busy}
    else
      state = CompactionLifecycle.cancel_for_new_prompt(state)
      {state, recalled} = TurnContext.refresh(%{state | terminal_event: nil}, text)
      message = text |> State.build_prompt_message(opts) |> RecalledContext.attach(recalled)
      {:ok, schedule_prompt(state, message)}
    end
  end

  defp schedule_prompt(state, message) do
    ref = make_ref()
    send(self(), {:do_prompt, ref, message, state.system_prompt})
    state |> State.begin_prompt(ref) |> Map.put(:awaiting_agent_start, true)
  end

  defp accept_input(state, kind, message, opts, start_idle \\ false) do
    message = SteeringJournal.identify(message, opts)

    case SteeringJournal.accept(state, kind, message, opts) do
      {:error, reason, state} ->
        {:reply, {:error, reason}, state}

      {:ok, receipt, state, disposition} ->
        state =
          if disposition == :new do
            Notifier.broadcast_event(state, {:input_accepted, receipt})

            {state, recalled} =
              TurnContext.refresh(state, TurnContext.message_skill_context(message), false)

            outgoing = RecalledContext.attach(message, recalled)

            agent_opts = [
              system_prompt: PromptJournal.blocks(state),
              preempt: Keyword.get(opts, :preempt, true),
              # Overflow recovery resumes the agent itself once compaction lands.
              defer_start:
                not is_nil(state.pending_prompt_timer_ref) or
                  state.overflow_recovery.in_progress
            ]

            state =
              if start_idle and not state.is_streaming do
                state = CompactionLifecycle.cancel_for_new_prompt(state)
                state = SteeringJournal.bind(state, [receipt.id])
                Notifier.broadcast_event(state, {:input_bound, [receipt.id]})
                schedule_prompt(state, outgoing)
              else
                case kind do
                  :steer ->
                    :ok = LemonAgent.Agent.steer(state.agent, outgoing, agent_opts)

                  :follow_up ->
                    :ok = LemonAgent.Agent.follow_up(state.agent, outgoing, agent_opts)
                end

                key =
                  if kind == :steer and agent_opts[:preempt],
                    do: :steering_queue,
                    else: :follow_up_queue

                state = Map.update!(state, key, &:queue.in(message, &1))

                # Idle input starts the Agent's next run inside the call above
                # (#559). Publish it now so branch mutations (navigate, rewind,
                # compact) refuse as busy before the run's bound/turn events land.
                if state.is_streaming or agent_opts[:defer_start],
                  do: state,
                  else: %{
                    state
                    | is_streaming: LemonAgent.Agent.get_state(state.agent).is_streaming
                  }
              end

            notify_steering_changed()
            state
          else
            state
          end

        reply = if Keyword.get(opts, :return_receipt, false), do: {:ok, receipt}, else: :ok
        {:reply, reply, state}
    end
  end

  # A closing loop can start accepted input before this reserved prompt reaches
  # the Agent. Rejection means this message has not been dispatched: queue it,
  # without retrying an effect or discarding the already accepted prompt.
  defp queue_reserved_prompt(state, outgoing) do
    outgoing = SteeringJournal.identify(outgoing)
    message = RecalledContext.strip(outgoing)

    state =
      if Map.has_key?(state.input_journal, outgoing.id) do
        state
      else
        {:ok, receipt, state, :new} = SteeringJournal.accept(state, :follow_up, message)
        Notifier.broadcast_event(state, {:input_accepted, receipt})
        %{state | follow_up_queue: :queue.in(message, state.follow_up_queue)}
      end

    :ok =
      LemonAgent.Agent.follow_up(state.agent, outgoing,
        system_prompt: PromptJournal.blocks(state)
      )

    state
  end

  defp notify_steering_changed do
    LemonCore.Bus.broadcast(
      "session_coord:#{:erlang.pid_to_list(self())}",
      {:session_coord, :steering_changed}
    )
  end

  # An idle session's async follow-up starts a turn outside router admission.
  # It registers this session as active work for the session key, or is
  # refused while a reset or delete holds the session's lifecycle fence. A
  # streaming session joins its current turn, which is already admitted.
  defp admit_idle_followup(%{session_key: session_key} = state)
       when is_binary(session_key) and is_nil(state.lifecycle_activity) do
    if state.is_streaming do
      {:ok, state}
    else
      case LemonCore.SessionActivity.admit(session_key, %{kind: :native_followup}) do
        {:ok, registration} ->
          {:ok, %{state | lifecycle_activity: %{registration: registration, waiter: nil}}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp admit_idle_followup(state), do: {:ok, state}
end
