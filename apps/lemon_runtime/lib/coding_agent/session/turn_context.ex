defmodule CodingAgent.Session.TurnContext do
  @moduledoc false

  require Logger

  alias CodingAgent.Messages.CustomMessage
  alias CodingAgent.Session.{LearningReview, Planning, PromptComposer, RootLifecycle}
  alias CodingAgent.SystemPrompt.Environment
  alias LemonAgent.ContextRegistry

  # Collects this turn's contributed sections once and puts each half where it
  # belongs: the stable half into the system prompt the composer is about to
  # rebuild, the volatile half back to the caller to attach to the outgoing
  # message. Collecting once is the point — `CodingAgent.SystemPrompt.build/2`
  # would otherwise collect again while composing, paying every contributor
  # twice and, for a contributor whose text changes per turn, producing two
  # different answers for one turn.
  @spec refresh(map(), String.t(), boolean()) :: {map(), [ContextRegistry.section()]}
  def refresh(state, skill_context, user_turn \\ true)

  def refresh(%{context_frozen: true} = state, _skill_context, _user_turn),
    do: {state, []}

  def refresh(state, skill_context, user_turn) do
    state = RootLifecycle.clear_idle(state)
    relevant_skill_keys = relevant_skill_keys(state, skill_context)

    {system_sections, user_sections} =
      state
      |> collect_contributed_sections(skill_context, user_turn)
      |> ContextRegistry.split()

    state = %{state | relevant_skill_keys: relevant_skill_keys}
    {refresh_system_prompt(state, skill_context, system_sections), user_sections}
  end

  @spec message_skill_context(term()) :: String.t()
  def message_skill_context(%LemonAi.Types.UserMessage{content: content}),
    do: content_skill_context(content)

  def message_skill_context(%CustomMessage{content: content, display: display}) do
    [content_skill_context(content), content_skill_context(display)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  def message_skill_context(_message), do: ""

  defp content_skill_context(content) when is_binary(content), do: content

  defp content_skill_context(content) when is_list(content) do
    content
    |> Enum.map(fn
      %LemonAi.Types.TextContent{text: text} when is_binary(text) -> text
      %{text: text} when is_binary(text) -> text
      text when is_binary(text) -> text
      _ -> ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp content_skill_context(_content), do: ""

  defp relevant_skill_keys(_state, context) when context in [nil, ""], do: []

  defp relevant_skill_keys(state, context) when is_binary(context) do
    skill_cwd = CodingAgent.Workspace.skill_cwd(state.cwd, state)

    views =
      context
      |> LemonSkills.find_relevant(cwd: skill_cwd, max_results: 3, refresh: false)
      |> Enum.map(&LemonSkills.SkillView.from_entry(&1, cwd: skill_cwd))
      |> Enum.filter(&LemonSkills.SkillView.prompt_visible?/1)

    _rendered_for_telemetry =
      LemonSkills.PromptView.render_relevant_skills(views,
        cwd: skill_cwd,
        run_id: state.run_id,
        session_key: state.session_key,
        session_id: state.session_manager && state.session_manager.header.id,
        agent_id: state.agent_id
      )

    Enum.map(views, & &1.key)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  # The registry already isolates each contributor, so a broken satellite costs
  # its own section and nothing more. This rescue covers the call itself, which
  # sits between the user pressing enter and the first token going out: no
  # failure here may become a turn that does not start.
  @spec collect_contributed_sections(map(), String.t(), boolean()) :: [ContextRegistry.section()]
  defp collect_contributed_sections(state, skill_context, user_turn) do
    %{
      cwd: state.cwd,
      skill_cwd: CodingAgent.Workspace.skill_cwd(state.cwd, state),
      workspace_dir: state.workspace_dir,
      session_pid: self(),
      user_turn: user_turn,
      session_scope: state.session_scope,
      session_key: state.session_key,
      session_id: state.session_manager && state.session_manager.header.id,
      agent_id: state.agent_id,
      run_id: state.run_id,
      learning_review_options: LearningReview.options(state),
      tool_policy: state.tool_policy,
      channel_identity:
        if(state.session_scope == :main, do: (state.approval_context || %{})[:channel_identity]),
      query: if(is_binary(skill_context), do: skill_context, else: "")
    }
    |> Map.merge(trusted_memory_context(state))
    |> ContextRegistry.collect()
    |> then(fn sections ->
      if user_turn,
        do: [Environment.turn_section(state.cwd) | sections],
        else: sections
    end)
  rescue
    _error ->
      Logger.debug("Contributed context unavailable")
      []
  catch
    kind, _reason ->
      Logger.debug("Contributed context unavailable kind=#{kind}")
      []
  end

  defp trusted_memory_context(state),
    do: LemonMemory.ContextScope.admitted(state.approval_context)

  @spec refresh_system_prompt(map(), String.t(), [ContextRegistry.section()]) :: map()
  defp refresh_system_prompt(
         %{journaled_prompt: prompt} = state,
         _skill_context,
         _system_sections
       )
       when not is_nil(prompt),
       do: Planning.refresh(state)

  defp refresh_system_prompt(state, skill_context, system_sections) do
    case PromptComposer.maybe_refresh_system_prompt(
           state.config_cwd || state.cwd,
           state.explicit_system_prompt,
           state.prompt_template,
           state.workspace_dir,
           state.session_scope,
           state.base_system_prompt,
           skill_context,
           %{
             run_id: state.run_id,
             session_key: state.session_key,
             session_id: state.session_manager && state.session_manager.header.id,
             agent_id: state.agent_id,
             contributed_sections: system_sections,
             tool_names: Enum.map(state.tools || [], & &1.name),
             profile_instructions: state.profile_instructions,
             session_mode: Keyword.get(state.tool_opts, :session_mode, :chat),
             persona: Keyword.get(state.tool_opts, :persona, true),
             environment: state.prompt_environment
           }
           |> Map.merge(trusted_memory_context(state))
         ) do
      :unchanged ->
        Planning.refresh(state)

      {:changed, next_prompt, sections} ->
        %{state | base_system_prompt: next_prompt, prompt_sections: sections}
        |> Planning.refresh()
    end
  end
end
