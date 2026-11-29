defmodule CodingAgent.Session.Navigation do
  @moduledoc false

  alias CodingAgent.Session.{
    BackgroundTasks,
    BranchState,
    CompactionManager,
    ContextCheckpoint,
    Notifier,
    Persistence,
    Planning,
    PromptJournal,
    ResponsesTransport,
    Rewind
  }

  alias CodingAgent.SessionManager
  alias CodingAgent.SessionManager.SessionEntry
  alias CodingAgent.WorkspaceReads
  alias LemonAgent.ModelRuntime.{ModelResolver, SessionPins}

  def switch_model(state, model) do
    state = ResponsesTransport.switch_model(state, model)
    :ok = LemonAgent.Agent.set_model(state.agent, model)

    # An explicit model choice outranks stickiness from a previous fallback
    # commit: clear the session's provider pin so the fallback wrapper cannot
    # lead the next turn with a provider pinned for the old model.
    SessionPins.clear(state.session_manager.header.id)

    # Record model change in session: an explicit user choice is the operator's.
    entry =
      SessionEntry.model_change(
        model.provider,
        model.id,
        explicit: true,
        origin: :operator
      )

    session_manager = SessionManager.append_entry(state.session_manager, entry)

    next_state =
      Planning.refresh(%{
        state
        | model: model,
          model_origin: :operator,
          session_manager: session_manager
      })

    {:reply, :ok, next_state}
  end

  def set_thinking_level(state, level) do
    level = LemonAgent.AutoThinking.normalize_level(level)
    :ok = LemonAgent.Agent.set_thinking_level(state.agent, level)

    # Record thinking level change in session
    entry = SessionEntry.thinking_level_change(level)
    session_manager = SessionManager.append_entry(state.session_manager, entry)

    {:reply, :ok, %{state | thinking_level: level, session_manager: session_manager}}
  end

  def tree(state, opts) do
    {:reply, {:ok, Rewind.tree(state.session_manager, opts)}, state}
  end

  def context_checkpoint(state, operation, id, value) do
    case ContextCheckpoint.request(state.session_manager, operation, id, value) do
      {:ok, details, manager} ->
        {:reply, {:ok, details}, %{state | session_manager: manager}}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def context_checkpoint_projection(state, rewind_id) do
    projection = ContextCheckpoint.retained_context(state.session_manager, rewind_id)
    {:reply, projection, state}
  end

  def rewind(%{is_streaming: true} = state, _entry_id, _opts),
    do: {:reply, {:error, :busy}, state}

  def rewind(state, entry_id, opts) do
    state = CompactionManager.cancel_compaction_tasks(state, :rewind)

    case Rewind.run(state.session_manager, entry_id, opts) do
      {:ok, result, session_manager} ->
        if Keyword.get(opts, :dry_run, true) do
          {:reply, {:ok, result}, state}
        else
          state = restore_branch_state(state, session_manager)
          Notifier.broadcast_event(state, {:session_rewound, result})
          {:reply, {:ok, result}, state}
        end

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def navigate_tree(%{is_streaming: true} = state, _entry_id, _opts),
    do: {:reply, {:error, :busy}, state}

  def navigate_tree(state, :root, _opts) do
    session_manager = SessionManager.set_leaf_id(state.session_manager, nil)
    {:reply, :ok, restore_branch_state(state, session_manager)}
  end

  def navigate_tree(state, entry_id, opts) do
    case SessionManager.get_entry(state.session_manager, entry_id) do
      nil ->
        {:reply, {:error, :entry_not_found}, state}

      _entry ->
        {state, _summarizing} =
          navigate_branch(state, entry_id, Keyword.get(opts, :summarize_abandoned, true))

        {:reply, :ok, state}
    end
  end

  def navigate_entry(%{is_streaming: true} = state, _entry_id, _opts),
    do: {:reply, {:error, :busy}, state}

  def navigate_entry(state, entry_id, opts) do
    case Rewind.navigation_target(state.session_manager, entry_id) do
      {:ok, target} ->
        {state, summarizing} =
          navigate_branch(state, target.leaf, Keyword.get(opts, :summarize, false))

        receipt =
          Rewind.navigation_receipt(
            state.session_manager,
            entry_id,
            target,
            summarizing
          )

        {:reply, {:ok, receipt}, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def label_entry(state, entry_id, label) do
    case SessionManager.get_entry(state.session_manager, entry_id) do
      nil ->
        {:reply, {:error, :entry_not_found}, state}

      _entry ->
        session_manager = SessionManager.append_label(state.session_manager, entry_id, label)

        {:reply, {:ok, SessionManager.get_leaf_id(session_manager)},
         %{state | session_manager: session_manager}}
    end
  end

  def label_entry_receipt(state, entry_id, label) do
    case SessionManager.get_entry(state.session_manager, entry_id) do
      nil ->
        {:reply, {:error, :entry_not_found}, state}

      _entry ->
        manager = SessionManager.append_label(state.session_manager, entry_id, label)
        receipt = Rewind.label_receipt(manager, entry_id)
        {:reply, {:ok, receipt}, %{state | session_manager: manager}}
    end
  end

  # Called from a tool task before an exempt workspace read is allowed to run;
  # this process is the only journal writer, so the durable fence entry is
  # appended here. The reply is `:ok` only once the fence is durable.
  def record_workspace_read_fence(state) do
    # Fence ancestors before exposing any unreviewed bytes, including streamed
    # task output and async completions. An unavailable ancestor denies exemption.
    parent = state.session_manager.header.parent_session

    case if(is_nil(parent), do: :ok, else: WorkspaceReads.fence!(parent)) do
      :ok -> persist_workspace_read_fence(state)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def restore_branch_state(state, session_manager) do
    context = SessionManager.build_session_context(session_manager)

    model_spec =
      if context.model && context.model.model_id == state.model.id &&
           to_string(context.model.provider) == to_string(state.model.provider),
         do: state.model,
         else: context.model || state.model

    model = ModelResolver.resolve_session_model(model_spec, state.settings_manager)

    model_origin =
      cond do
        is_nil(context.model) -> state.model_origin
        context.model_origin -> context.model_origin
        model_spec == state.model -> state.model_origin
        true -> CodingAgent.ModelProvenance.restored(context, state.settings_manager)
      end

    model_routing =
      unless context.model_explicit,
        do: CodingAgent.ModelProvenance.prepare_routing(state.settings_manager)

    :ok = LemonAgent.Agent.set_model(state.agent, model, model_routing: model_routing)
    :ok = LemonAgent.Agent.set_thinking_level(state.agent, context.thinking_level)

    :ok =
      LemonAgent.Agent.replace_messages(
        state.agent,
        Persistence.restore_messages_from_session(session_manager)
      )

    %{
      state
      | session_manager: session_manager,
        model: model,
        model_origin: model_origin,
        thinking_level: context.thinking_level
    }
    |> PromptJournal.restore_state()
    |> BranchState.restore()
  end

  defp navigate_branch(state, destination_id, summarize) do
    source = state.session_manager
    branch = SessionManager.get_branch(source)

    should_summarize =
      summarize and BackgroundTasks.summarizes_switch?(source, destination_id)

    manager = SessionManager.set_leaf_id(source, destination_id)
    state = restore_branch_state(state, manager)

    summarizing =
      should_summarize and
        BackgroundTasks.maybe_summarize_abandoned_branch(
          state,
          branch,
          source.leaf_id,
          destination_id,
          self()
        )

    {state, summarizing}
  end

  defp persist_workspace_read_fence(state) do
    entry_type = WorkspaceReads.fence_entry_type()

    cond do
      SessionManager.latest_custom_entry(state.session_manager, entry_type) ->
        {:reply, WorkspaceReads.set_fenced(state.session_manager.header.id), state}

      not is_binary(state.session_file) ->
        {:reply, {:error, :journal_write_failed}, state}

      true ->
        entry =
          SessionEntry.custom(entry_type, %{
            "fenced" => true,
            "timestamp" => System.system_time(:millisecond)
          })

        session_manager = SessionManager.append_entry(state.session_manager, entry)

        try do
          SessionManager.persist(session_manager, state.session_file)
        rescue
          File.Error ->
            {:reply, {:error, :journal_write_failed}, state}
        else
          persisted ->
            reply = WorkspaceReads.set_fenced(persisted.header.id)
            {:reply, reply, %{state | session_manager: persisted}}
        end
    end
  end
end
