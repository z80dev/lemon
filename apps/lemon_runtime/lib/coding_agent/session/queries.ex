defmodule CodingAgent.Session.Queries do
  @moduledoc false

  alias CodingAgent.Session.{
    ContextBudget,
    ContextUsage,
    EventLog,
    Notifier,
    Planning,
    RecalledContext,
    Recovery,
    Todos
  }

  alias CodingAgent.SessionManager
  alias LemonAgent.Types.AgentTool

  def get_stats(state) do
    agent_state = LemonAgent.Agent.get_state(state.agent)
    messages = agent_state.messages

    %{
      message_count: length(messages),
      turn_count: state.turn_index,
      is_streaming: state.is_streaming,
      session_id: state.session_manager.header.id,
      cwd: state.cwd,
      model: %{
        provider: state.model.provider,
        id: state.model.id
      },
      thinking_level: state.thinking_level
    }
  end

  # The agent's list is the wire history and still carries each turn's attached
  # recalled context; this call is the conversation as a person reads it, and
  # `CodingAgent.Session.Presentation` renders from it. See
  # `RecalledContext.attach/2` for why those are two different things.
  def get_messages(state) do
    agent_state = LemonAgent.Agent.get_state(state.agent)
    Enum.map(agent_state.messages, &RecalledContext.strip/1)
  end

  def context_snapshot(state) do
    agent_state = LemonAgent.Agent.get_state(state.agent)

    %{
      messages: Enum.map(agent_state.messages, &RecalledContext.strip/1),
      system_prompt: state.system_prompt,
      cwd: state.cwd,
      model: state.model,
      model_explicit: SessionManager.build_session_context(state.session_manager).model_explicit,
      thinking_level: state.thinking_level,
      settings_manager: state.settings_manager,
      workspace_dir: state.workspace_dir,
      source_session_id: state.session_manager.header.id,
      source_session_key: state.session_key,
      source_agent_id: state.agent_id,
      approval_context:
        Map.take(
          state.approval_context || %{},
          [:invocation_context_key, :memory_context_key, :memory_context_verified]
        )
    }
  end

  def model_context(state) do
    %{model: state.model, settings_manager: state.settings_manager}
  end

  def context_budget(state) do
    {:ok, ContextBudget.measure(state, LemonAgent.Agent.get_state(state.agent))}
  end

  def context_usage(state) do
    usage =
      ContextUsage.measure(
        state,
        LemonAgent.Agent.get_state(state.agent),
        strip_recall: &RecalledContext.strip/1
      )

    {:ok, usage}
  end

  @spec lookup_bridge_tool(map(), String.t(), pid()) ::
          {:ok, AgentTool.t()} | {:error, String.t()}
  def lookup_bridge_tool(state, name, session_pid) do
    with false <-
           name in ["eval", "eval_wait"] or name in CodingAgent.ToolDisclosure.bridge_names(),
         %{tool: %AgentTool{} = tool} <- Map.get(state.tool_catalog || %{}, name) do
      {:ok,
       Planning.host_tool(
         tool,
         state.session_manager,
         Planning.runtime_context(state, session_pid)
       )}
    else
      _ -> {:error, "unknown or unavailable tool: #{name}"}
    end
  end

  def subscribe_stream(state, pid, opts) do
    {:ok, stream, new_state} = Notifier.subscribe_stream(state, pid, opts)
    if event = initial_todos(new_state), do: Notifier.broadcast_event(new_state, event)
    {:reply, {:ok, stream}, new_state}
  end

  def subscribe_direct(state, pid, opts \\ []) do
    {unsubscribe, new_state} = Notifier.subscribe_direct(state, pid, self(), opts)
    send_initial_todos(new_state, pid)
    {:reply, unsubscribe, new_state}
  end

  def subscribe_client(state, pid, opts) do
    case Keyword.get(opts, :mode, :direct) do
      :stream ->
        {:ok, stream, state} = Notifier.subscribe_stream(state, pid, opts)
        if event = initial_todos(state), do: Notifier.broadcast_event(state, event)
        {{:ok, stream}, state}

      :direct ->
        {subscription, state} = Notifier.subscribe_direct(state, pid, self(), opts)
        send_initial_todos(state, pid)
        {subscription, state}
    end
  end

  def request_recovery_snapshot(state, from) do
    # A selective receive here would overtake queued broadcasts and pair future
    # text with an old cursor. Process the agent response in mailbox order.
    request = :gen_server.send_request(state.agent, :get_state)
    requests = Map.put(state.recovery_requests, request, {from, state.branch_generation})
    {:noreply, %{state | recovery_requests: requests}}
  end

  def handle_recovery_response(message, state) do
    case recovery_response(message, state.recovery_requests) do
      nil ->
        {:noreply, state}

      {request, from, branch, {:reply, agent_state}} ->
        result =
          if branch == state.branch_generation,
            do: {:ok, recovery_projection(state, agent_state)},
            else: {:error, :unavailable}

        GenServer.reply(from, result)
        {:noreply, %{state | recovery_requests: Map.delete(state.recovery_requests, request)}}

      {request, from, _branch, {:error, _reason}} ->
        GenServer.reply(from, {:error, :unavailable})
        {:noreply, %{state | recovery_requests: Map.delete(state.recovery_requests, request)}}
    end
  end

  # Subscription bootstrap is a broadcast too: record it once and give every
  # observer the same cursor instead of emitting an unsequenced private delta.
  defp send_initial_todos(state, _pid) do
    if event = initial_todos(state), do: Notifier.broadcast_event(state, event)
  end

  defp initial_todos(state) do
    case Todos.materialize(state.session_manager) do
      {{:ok, []}, nil} ->
        nil

      {{:ok, todos}, _head} ->
        {:todos_changed, todos}

      {{:error, {:unsupported_todo_entry, _version}}, _head} ->
        {:todos_unavailable, :unsupported_todo_entry}
    end
  end

  defp recovery_response(message, requests) do
    Enum.find_value(requests, fn {request, {from, branch}} ->
      case :gen_server.check_response(message, request) do
        :no_reply -> nil
        response -> {request, from, branch, response}
      end
    end)
  end

  defp recovery_projection(state, agent_state) do
    Recovery.snapshot(state.session_manager,
      run_id: state.run_id,
      streaming: state.is_streaming or agent_state.is_streaming,
      messages: Enum.map(agent_state.messages, &RecalledContext.strip/1),
      partial: agent_state.stream_message,
      pending: MapSet.to_list(agent_state.pending_tool_calls),
      failed: not is_nil(agent_state.error),
      turn: state.turn_index
    )
    |> Map.put(:event_cursor, EventLog.cursor(state.event_log))
  end
end
