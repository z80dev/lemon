defmodule LemonChannels.Adapters.Discord.Transport.Formatting do
  @moduledoc """
  Text rendering and response formatting helpers for `LemonChannels.Adapters.Discord.Transport`.
  """

  alias LemonChannels.Adapters.Discord.ModelPolicyAdapter
  alias LemonChannels.Adapters.Discord.Transport.Helpers
  alias LemonChannels.{BindingResolver, SubmissionOutcome}
  alias LemonCore.{ChatScope, Cwd}

  @thinking_levels ~w(off minimal low medium high xhigh auto)

  def render_model_picker_text(session_model, future_model) do
    session_line = if is_binary(session_model), do: session_model, else: "(not set)"
    future_line = if is_binary(future_model), do: future_model, else: "(not set)"

    [
      "**Model Picker**",
      "",
      "Session model: #{session_line}",
      "Future default: #{future_line}",
      "",
      "Choose a provider:"
    ]
    |> Enum.join("\n")
  end

  def render_thinking_status(state, %ChatScope{} = scope) do
    account_id = state.account_id || "default"

    topic_level =
      if is_integer(scope.topic_id),
        do:
          ModelPolicyAdapter.default_thinking_preference(
            account_id,
            scope.chat_id,
            scope.topic_id
          ),
        else: nil

    chat_level = ModelPolicyAdapter.default_thinking_preference(account_id, scope.chat_id, nil)

    {effective_level, source} =
      cond do
        is_binary(topic_level) and topic_level != "" -> {topic_level, :topic}
        is_binary(chat_level) and chat_level != "" -> {chat_level, :chat}
        true -> {nil, nil}
      end

    scope_label = thinking_scope_label(scope)

    [
      "Thinking level for #{scope_label}: #{ModelPolicyAdapter.format_thinking_line(effective_level, source)}",
      "Channel default: #{chat_level || "none"}",
      "Thread override: #{topic_level || "none"}",
      thinking_usage()
    ]
    |> Enum.join("\n")
  end

  def render_thinking_set(%ChatScope{topic_id: topic_id}, level) when is_integer(topic_id) do
    "Thinking level set to **#{level}** for this thread.\n#{thinking_usage()}"
  end

  def render_thinking_set(%ChatScope{}, level) do
    "Thinking level set to **#{level}** for this channel.\n#{thinking_usage()}"
  end

  def render_thinking_cleared(%ChatScope{topic_id: topic_id}, had?) when is_integer(topic_id) do
    if had?,
      do: "Cleared thinking level override for this thread.",
      else: "No override was set for this thread."
  end

  def render_thinking_cleared(%ChatScope{}, had?) do
    if had?,
      do: "Cleared thinking level override for this channel.",
      else: "No override was set for this channel."
  end

  def thinking_usage,
    do: "Usage: `/thinking [off|minimal|low|medium|high|xhigh|auto|clear|status]`"

  def normalize_thinking_arg(arg) when is_binary(arg) do
    case String.downcase(String.trim(arg)) do
      "" -> :status
      "status" -> :status
      "clear" -> :clear
      level when level in @thinking_levels -> {:set, level}
      _ -> :invalid
    end
  end

  def normalize_thinking_arg(_), do: :invalid

  def render_trigger_status(%{mode: mode, chat_mode: chat_mode, topic_mode: topic_mode}) do
    base =
      if mode == :mentions, do: "Trigger mode: **mentions-only**", else: "Trigger mode: **all**"

    chat_line = "Channel default: #{chat_mode || "not set"}"
    topic_line = "Thread override: #{topic_mode || "none"}"
    [base, chat_line, topic_line, "Use `/trigger [mentions|all|clear]`"] |> Enum.join("\n")
  end

  def render_trigger_set(mode, %ChatScope{topic_id: nil}),
    do: "Trigger mode set to **#{mode}** for this channel."

  def render_trigger_set(mode, _), do: "Trigger mode set to **#{mode}** for this thread."

  def render_cwd_status(%ChatScope{} = scope) do
    cwd = BindingResolver.resolve_cwd(scope)
    scope_label = cwd_scope_label(scope)

    if is_binary(cwd) and cwd != "" do
      "Working directory for #{scope_label}: `#{Path.expand(cwd)}`\nUsage: `/cwd [project_id|path|clear]`"
    else
      "No working directory configured for #{scope_label}.\nUsage: `/cwd [project_id|path|clear]`"
    end
  end

  def render_cwd_set(scope, root) do
    "Working directory set for #{cwd_scope_label(scope)}: `#{Path.expand(root)}`"
  end

  def render_cwd_cleared(scope, had?) do
    if had?,
      do: "Cleared working directory override for #{cwd_scope_label(scope)}.",
      else: "No /cwd override was set for #{cwd_scope_label(scope)}."
  end

  def resolve_cwd_display(scope) do
    case BindingResolver.resolve_cwd(scope) do
      cwd when is_binary(cwd) and cwd != "" ->
        Path.expand(cwd)

      _ ->
        case Cwd.channel_default_cwd() do
          cwd when is_binary(cwd) and cwd != "" -> Path.expand(cwd)
          _ -> "(not configured)"
        end
    end
  end

  def format_model_line(model_value, model_scope)
      when is_binary(model_value) and model_value != "" do
    case model_scope do
      :session -> "#{model_value} (session override)"
      :future -> "#{model_value} (channel default)"
      _ -> model_value
    end
  end

  def format_model_line(_, _) do
    cfg = LemonCore.Config.cached()
    agent = Helpers.map_get(cfg, :agent) || %{}
    default = Helpers.map_get(agent, :default_model) || "claude-sonnet-4-20250514"
    "#{default} (default)"
  end

  def started_new_session_message(state, %ChatScope{} = scope, session_key, project, base_msg) do
    {model_hint, model_scope} =
      resolve_model_hint(state, session_key, scope.chat_id, scope.topic_id)

    model_line = format_model_line(model_hint, model_scope)
    {thinking_hint, thinking_scope} = resolve_thinking_hint(state, scope.chat_id, scope.topic_id)
    thinking_line = ModelPolicyAdapter.format_thinking_line(thinking_hint, thinking_scope)
    cwd_line = resolve_cwd_display(scope)

    lines = [
      base_msg,
      "Model: #{model_line}",
      "Thinking: #{thinking_line}",
      "CWD: #{cwd_line}",
      "Account: #{state.account_id || "default"}",
      "Session: `#{session_key || "(unavailable)"}`"
    ]

    lines =
      case project do
        %{id: id, root: root} -> lines ++ ["Project: #{id} (#{root})"]
        _ -> lines
      end

    Enum.join(lines, "\n")
  end

  def resolve_model_hint(state, session_key, channel_id, thread_id) do
    ModelPolicyAdapter.resolve_model_hint(
      state.account_id || "default",
      session_key,
      channel_id,
      thread_id
    )
  end

  def resolve_thinking_hint(state, channel_id, thread_id) do
    ModelPolicyAdapter.resolve_thinking_hint(state.account_id || "default", channel_id, thread_id)
  end

  def submission_failure_message(error) do
    if SubmissionOutcome.uncertain?(error) do
      "I couldn't confirm whether that request was accepted. Check the run status before retrying."
    else
      "I couldn't queue that request. Please try again."
    end
  end

  def unsupported_resume_message(engine) do
    "Resume engine #{inspect(engine)} is not supported here. Use a Lemon resume token instead."
  end

  def cancellation_failure_message(error) do
    if SubmissionOutcome.uncertain?(error) do
      "I couldn't confirm whether cancellation was accepted. Check the run status before trying again."
    else
      "I couldn't cancel the run. Please try again."
    end
  end

  def keepalive_failure_message(error, decision) do
    action = if decision == :cancel, do: "stopping the run", else: "continuing the run"

    if SubmissionOutcome.uncertain?(error) do
      "I couldn't confirm whether #{action} was accepted. Check the run status before trying again."
    else
      "I couldn't apply that decision. The controls remain available; please try again."
    end
  end

  defp thinking_scope_label(%ChatScope{topic_id: topic_id}) when is_integer(topic_id),
    do: "this thread"

  defp thinking_scope_label(_), do: "this channel"

  defp cwd_scope_label(%ChatScope{topic_id: topic_id}) when is_integer(topic_id),
    do: "this thread"

  defp cwd_scope_label(_), do: "this channel"
end
