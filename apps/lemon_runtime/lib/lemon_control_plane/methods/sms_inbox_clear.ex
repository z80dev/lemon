defmodule LemonControlPlane.Methods.SmsInboxClear do
  @moduledoc """
  Handler for `sms.inbox.clear`: operator force-clear of the shared SMS inbox
  reservation, preview first and confirmation-bound to the exact holder.

  Without `confirmToken` (or with `dryRun: true`) it previews the current holder
  and returns a single-use token kept server-side by the inbox. With `holder`
  and `confirmToken` it clears the reservation only if that holder and lease are
  unchanged since the preview. After a clear the number is free at once; a late
  text for the previous holder arriving after another session reserves goes to
  that session.
  """

  @behaviour LemonControlPlane.Method

  require Logger

  alias LemonGateway.Sms.Inbox

  @impl true
  def name, do: "sms.inbox.clear"

  @impl true
  def scopes, do: [:admin]

  @impl true
  def handle(params, _ctx) do
    params = params || %{}

    with :ok <- validate(params) do
      if Map.get(params, "dryRun", false) or is_nil(params["confirmToken"]) do
        preview()
      else
        confirm(params["holder"], params["confirmToken"])
      end
    end
  end

  defp validate(params) when is_map(params) do
    cond do
      not is_boolean(Map.get(params, "dryRun", false)) ->
        {:error, {:invalid_params, "dryRun must be a boolean", nil}}

      not is_nil(params["confirmToken"]) and not is_binary(params["confirmToken"]) ->
        {:error, {:invalid_params, "confirmToken must be a string", nil}}

      is_binary(params["confirmToken"]) and not is_binary(params["holder"]) ->
        {:error, {:invalid_params, "holder is required with confirmToken", nil}}

      true ->
        :ok
    end
  end

  defp validate(_params), do: {:error, {:invalid_params, "Expected clear parameters", nil}}

  defp preview do
    case call_sms_inbox(:preview_clear, [], {:error, :unavailable}) do
      {:ok, %{holder: holder, released: released, confirm_token: token}} ->
        {:ok,
         %{"dryRun" => true, "holder" => holder, "released" => released, "confirmToken" => token}}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  defp confirm(holder, token) do
    case call_sms_inbox(:confirm_clear, [holder, token], {:error, :outcome_unknown}) do
      :ok ->
        {:ok, %{"dryRun" => false, "holder" => holder, "cleared" => true}}

      {:error, :confirmation_required} ->
        {:error,
         {:conflict, "Run a preview and provide its exact holder and confirmToken",
          %{"reason" => "confirmation_required"}}}

      {:error, :confirmation_mismatch} ->
        {:error,
         {:conflict, "The reservation changed since the preview; run a new preview",
          %{"reason" => "confirmation_mismatch"}}}

      {:error, :outcome_unknown} ->
        {:error,
         {:unavailable, "The clear may have been applied; run a preview to check",
          %{"reason" => "outcome_unknown", "retrySafe" => false}}}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  defp call_sms_inbox(function, args, on_failure) do
    inbox = Application.get_env(:lemon_control_plane, :sms_inbox, Inbox)

    if is_atom(inbox) and not is_nil(inbox) and Code.ensure_loaded?(inbox) and
         is_pid(Process.whereis(inbox)) and function_exported?(inbox, function, length(args)) do
      apply(inbox, function, args)
    else
      {:error, :unavailable}
    end
  rescue
    _ ->
      log_inbox_failure(function, args, :error, :exception)
      on_failure
  catch
    :exit, reason ->
      log_inbox_failure(function, args, :warning, exit_class(reason))
      on_failure

    :throw, _ ->
      log_inbox_failure(function, args, :error, :throw)
      on_failure
  end

  defp log_inbox_failure(function, args, level, failure_class) do
    inbox = Application.get_env(:lemon_control_plane, :sms_inbox, Inbox) || Inbox

    Logger.log(
      level,
      "SmsInboxClear callback failed callback=#{Exception.format_mfa(inbox, function, length(args))} " <>
        "failure_class=#{failure_class}"
    )
  end

  defp exit_class(:noproc), do: :no_process
  defp exit_class({:noproc, _}), do: :no_process
  defp exit_class(:timeout), do: :timeout
  defp exit_class({:timeout, _}), do: :timeout
  defp exit_class(_), do: :exit

  defp unavailable(_reason),
    do:
      {:error,
       {:unavailable, "The SMS inbox is not running or its store is unavailable",
        %{"reason" => "sms_inbox_unavailable"}}}
end
