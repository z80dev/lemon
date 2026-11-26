defmodule LemonAutomation.ChatCommands do
  @moduledoc """
  Chat automation command entrypoint for `/goal`, `/kanban`, `/remind`,
  `/reminders`, and `/unremind`.

  Channel transports route commands here with their trusted context; each
  command module owns its parsing, authority checks, durable writes and reply
  text. `handle/3` always returns reply text and converts raises, exits, throws
  or non-binary returns into an outcome-unknown message without retrying.
  """

  require Logger

  alias LemonAutomation.ChatCommands.{Goal, Kanban, Reminders}

  @type command :: :goal | :kanban | :remind | :reminders | :unremind

  @commands [:goal, :kanban, :remind, :reminders, :unremind]

  @doc "Runs one chat command and returns its reply text."
  @spec handle(command(), binary() | nil, keyword()) :: String.t()
  def handle(command, args, opts) when command in @commands and is_list(opts) do
    unknown = unknown_text(command)

    result =
      case Application.get_env(:lemon_automation, :chat_commands_impl, __MODULE__) do
        __MODULE__ ->
          safe_dispatch(__MODULE__, :do_handle, [command, args, opts], unknown)

        nil ->
          unavailable_text(command)

        module when is_atom(module) ->
          if Code.ensure_loaded?(module) and function_exported?(module, :handle, 3) do
            safe_dispatch(module, :handle, [command, args, opts], unknown)
          else
            unavailable_text(command)
          end

        _ ->
          unavailable_text(command)
      end

    if is_binary(result), do: result, else: unknown
  end

  @doc false
  def do_handle(:goal, args, opts),
    do: Goal.handle(Keyword.fetch!(opts, :session_key), args, opts)

  def do_handle(:kanban, args, opts), do: Kanban.handle(args, opts)
  def do_handle(:remind, args, opts), do: Reminders.create(args, opts)
  def do_handle(:reminders, _args, opts), do: Reminders.list(opts)
  def do_handle(:unremind, args, opts), do: Reminders.cancel(args, opts)

  defp safe_dispatch(module, fun, args, unknown) do
    apply(module, fun, args)
  rescue
    _ ->
      log_failure(module, fun, length(args), :error, :exception)
      unknown
  catch
    :exit, reason ->
      log_failure(module, fun, length(args), :warning, exit_class(reason))
      unknown

    :throw, _ ->
      log_failure(module, fun, length(args), :error, :throw)
      unknown
  end

  defp log_failure(module, fun, arity, level, failure_class) do
    Logger.log(
      level,
      "automation command callback failed callback=#{Exception.format_mfa(module, fun, arity)} " <>
        "failure_class=#{failure_class}"
    )
  end

  defp exit_class(:noproc), do: :no_process
  defp exit_class({:noproc, _}), do: :no_process
  defp exit_class(:timeout), do: :timeout
  defp exit_class({:timeout, _}), do: :timeout
  defp exit_class(_), do: :exit

  defp unavailable_text(command) when command in [:remind, :reminders, :unremind],
    do: "The reminder scheduler is unavailable right now."

  defp unavailable_text(:goal), do: "Goal automation is unavailable right now."
  defp unavailable_text(:kanban), do: "Kanban automation is unavailable right now."

  defp unknown_text(command) when command in [:remind, :reminders, :unremind],
    do:
      "Reminder outcome unknown: the reminder scheduler did not answer. " <>
        "It may have taken effect and was not retried. Check /reminders."

  defp unknown_text(:goal),
    do:
      "Goal command outcome unknown: the goal service did not answer. " <>
        "It may have taken effect and was not retried. Check /goal."

  defp unknown_text(:kanban),
    do:
      "Kanban command outcome unknown: the kanban service did not answer. " <>
        "It may have taken effect and was not retried. Check /kanban boards."
end
