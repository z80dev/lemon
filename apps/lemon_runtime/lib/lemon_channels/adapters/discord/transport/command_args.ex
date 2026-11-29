defmodule LemonChannels.Adapters.Discord.Transport.CommandArgs do
  @moduledoc """
  Pure argument-string builders that translate Discord slash-command interaction
  payloads into CLI-style command strings for shared command handlers
  (`checkpoint`, `rollback`, `kanban`, `media`, `goal`).
  """

  alias LemonChannels.Adapters.Discord.Transport.Helpers

  def slash_command_args_for_interaction(interaction) do
    name = interaction |> Helpers.map_get(:data) |> Helpers.map_get(:name)

    case name do
      "checkpoint" ->
        {:ok, %{command: "checkpoint", args: checkpoint_interaction_args(interaction)}}

      "rollback" ->
        {:ok, %{command: "rollback", args: checkpoint_interaction_args(interaction)}}

      "kanban" ->
        {:ok, %{command: "kanban", args: kanban_interaction_args(interaction)}}

      "media" ->
        {:ok, %{command: "media", args: media_interaction_args(interaction)}}

      _ ->
        {:error, :unsupported_command}
    end
  end

  def checkpoint_interaction_args(interaction) do
    subcommand = Helpers.subcommand(interaction) || "status"

    case subcommand do
      "events" ->
        "events" <> value_arg(Helpers.nested_option_value(interaction, "events", "limit"))

      "diff" ->
        "diff" <> value_arg(Helpers.nested_option_value(interaction, "diff", "checkpoint_id"))

      "restore" ->
        checkpoint_id = Helpers.nested_option_value(interaction, "restore", "checkpoint_id")
        token = Helpers.nested_option_value(interaction, "restore", "token")
        "restore" <> value_arg(checkpoint_id) <> value_arg(token)

      _ ->
        "status"
    end
  end

  def kanban_interaction_args(interaction) do
    subcommand = Helpers.subcommand(interaction) || "boards"

    case subcommand do
      "boards" ->
        "boards" <> kanban_interaction_options(interaction, "boards", [:status, :limit])

      "create" ->
        "create" <> value_arg(Helpers.nested_option_value(interaction, "create", "name"))

      "show" ->
        board_id = Helpers.nested_option_value(interaction, "show", "board_id")

        "show" <>
          value_arg(board_id) <> kanban_interaction_options(interaction, "show", [:limit])

      "archive" ->
        "archive" <> value_arg(Helpers.nested_option_value(interaction, "archive", "board_id"))

      "task_create" ->
        board_id = Helpers.nested_option_value(interaction, "task_create", "board_id")
        title = Helpers.nested_option_value(interaction, "task_create", "title")

        "task create" <>
          value_arg(board_id) <>
          kanban_interaction_options(interaction, "task_create", [:priority]) <>
          value_arg(title)

      "task_update" ->
        task_id = Helpers.nested_option_value(interaction, "task_update", "task_id")

        "task update" <>
          value_arg(task_id) <>
          kanban_interaction_options(interaction, "task_update", [:status, :priority])

      "comment" ->
        task_id = Helpers.nested_option_value(interaction, "comment", "task_id")
        body = Helpers.nested_option_value(interaction, "comment", "body")
        "comment" <> value_arg(task_id) <> value_arg(body)

      "dispatch_start" ->
        board_id = Helpers.nested_option_value(interaction, "dispatch_start", "board_id")

        "dispatch start" <>
          value_arg(board_id) <>
          kanban_interaction_options(interaction, "dispatch_start", [:max_concurrency])

      "dispatch_status" ->
        "dispatch status" <>
          value_arg(Helpers.nested_option_value(interaction, "dispatch_status", "board_id"))

      "dispatch_stop" ->
        "dispatch stop" <>
          value_arg(Helpers.nested_option_value(interaction, "dispatch_stop", "board_id"))

      _ ->
        ""
    end
  end

  def media_interaction_args(interaction) do
    subcommand = Helpers.subcommand(interaction) || "status"
    if subcommand == "status", do: "status", else: ""
  end

  def goal_interaction_args(interaction) do
    subcommand = Helpers.subcommand(interaction) || "status"

    case subcommand do
      "set" ->
        objective = Helpers.nested_option_value(interaction, "set", "objective")
        max_continuations = Helpers.nested_option_value(interaction, "set", "max_continuations")

        budget_arg =
          if is_integer(max_continuations),
            do: " --max-continuations #{max_continuations}",
            else: ""

        if is_binary(objective), do: "set#{budget_arg} " <> objective, else: "set"

      "clear" ->
        "clear"

      "pause" ->
        "pause"

      "resume" ->
        "resume"

      "continue" ->
        "continue" <> goal_interaction_options(interaction, "continue")

      "loop_once" ->
        "loop once" <> goal_interaction_options(interaction, "loop_once")

      "loop_start" ->
        "loop start" <> goal_interaction_options(interaction, "loop_start")

      "loop_status" ->
        "loop status"

      "loop_stop" ->
        "loop stop"

      _ ->
        "status"
    end
  end

  defp kanban_interaction_options(interaction, subcommand, names) do
    names
    |> Enum.map(fn name ->
      option_arg(
        "--#{String.replace(to_string(name), "_", "-")}",
        Helpers.nested_option_value(interaction, subcommand, to_string(name))
      )
    end)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ""
      args -> " " <> Enum.join(args, " ")
    end
  end

  defp goal_interaction_options(interaction, subcommand) do
    [
      option_arg(
        "--max-continuations",
        Helpers.nested_option_value(interaction, subcommand, "max_continuations")
      ),
      option_arg(
        "--max-ticks",
        Helpers.nested_option_value(interaction, subcommand, "max_ticks")
      ),
      auto_arg(Helpers.nested_option_value(interaction, subcommand, "auto")),
      option_arg(
        "--judge-model",
        Helpers.nested_option_value(interaction, subcommand, "judge_model")
      ),
      option_arg(
        "--judge-failure-policy",
        Helpers.nested_option_value(interaction, subcommand, "judge_failure_policy")
      ),
      option_arg("--model", Helpers.nested_option_value(interaction, subcommand, "model"))
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ""
      args -> " " <> Enum.join(args, " ")
    end
  end

  defp value_arg(nil), do: ""
  defp value_arg(""), do: ""
  defp value_arg(value), do: " #{value}"

  defp option_arg(_flag, nil), do: nil
  defp option_arg(_flag, ""), do: nil
  defp option_arg(flag, value), do: "#{flag} #{value}"

  defp auto_arg(true), do: "--auto"
  defp auto_arg(_), do: nil
end
