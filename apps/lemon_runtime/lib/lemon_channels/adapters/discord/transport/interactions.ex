defmodule LemonChannels.Adapters.Discord.Transport.Interactions do
  @moduledoc """
  Discord interaction entry and component interaction dispatch for
  `LemonChannels.Adapters.Discord.Transport`.

  Resolves thread location, routes application commands to `Commands`, and
  handles button/select component callbacks (user prompts, run cancel/keepalive,
  model picker, and execution approvals).
  """

  require Logger

  alias LemonChannels.Adapters.Discord.{Approval, ThreadResolver, UserPrompt}

  alias LemonChannels.Adapters.Discord.Transport.{
    Api,
    Commands,
    Formatting,
    Helpers,
    Session,
    SessionControls
  }

  alias LemonChannels.{CommandAuthority, Runtime, SubmissionOutcome}

  @cancel_callback_prefix "lemon:cancel"
  @model_callback_prefix "lemon:model"
  @idle_keepalive_continue_prefix "lemon:idle:c:"
  @idle_keepalive_stop_prefix "lemon:idle:k:"

  def maybe_handle_interaction(interaction, state) do
    case ThreadResolver.put_location(interaction) do
      {:ok, interaction} ->
        dispatch_interaction(interaction, state)

      {:error, :channel_unresolved} ->
        Logger.warning("discord interaction channel could not be resolved; not handled")

        Api.respond_ephemeral(
          interaction,
          "I couldn't look up this channel on Discord, so nothing was done. Try again."
        )

        state
    end
  rescue
    error ->
      Logger.warning("discord interaction handling failed: #{inspect(error)}")
      state
  end

  defp dispatch_interaction(interaction, state) do
    case Helpers.map_get(interaction, :type) do
      # Application Command (slash command)
      2 -> Commands.handle_slash_command(interaction, state)
      # Message Component (button, select menu)
      3 -> handle_component_interaction(interaction, state)
      _ -> state
    end
  end

  defp handle_component_interaction(interaction, state) do
    custom_id = interaction |> Helpers.map_get(:data) |> Helpers.map_get(:custom_id)
    custom_id = if is_binary(custom_id), do: custom_id, else: ""
    values = interaction |> Helpers.map_get(:data) |> Helpers.map_get(:values) || []

    cond do
      String.starts_with?(custom_id, "ask:") ->
        inbound = Session.interaction_to_inbound(interaction, "", state)

        result =
          if Session.allowed_inbound?(inbound, state) and Session.binding_allowed?(inbound, state),
            do: UserPrompt.handle(state, interaction),
            else: {:error, :wrong_user}

        notice =
          case result do
            :ok -> "Recorded"
            {:error, :wrong_user} -> "Only the user who started this run may answer here."
            {:error, :empty} -> "Choose at least one option first."
            _ -> "expired"
          end

        Api.respond_ephemeral(interaction, notice)
        state

      component_command(custom_id) != nil and
          not component_allowed?(interaction, custom_id, state) ->
        Api.respond_ephemeral(
          interaction,
          "This control is not available in this Discord location; nothing changed."
        )

        state

      String.starts_with?(custom_id, @cancel_callback_prefix <> ":") ->
        run_id = String.trim_leading(custom_id, @cancel_callback_prefix <> ":")

        with_owned_run(interaction, run_id, state, fn ->
          handle_cancel_component(interaction, run_id)
        end)

      String.starts_with?(custom_id, @idle_keepalive_continue_prefix) ->
        run_id = String.trim_leading(custom_id, @idle_keepalive_continue_prefix)

        with_owned_run(interaction, run_id, state, fn ->
          handle_keepalive_component(interaction, run_id, :continue)
        end)

      String.starts_with?(custom_id, @idle_keepalive_stop_prefix) ->
        run_id = String.trim_leading(custom_id, @idle_keepalive_stop_prefix)

        with_owned_run(interaction, run_id, state, fn ->
          handle_keepalive_component(interaction, run_id, :cancel)
        end)

      String.starts_with?(custom_id, @model_callback_prefix) ->
        SessionControls.handle_model_component(interaction, state, custom_id, values)

      true ->
        case Approval.handle(state, interaction) do
          :ok ->
            Api.acknowledge_interaction(interaction)

          {:error, :run_ended} ->
            Api.respond_ephemeral(
              interaction,
              "This approval expired because its run ended; nothing was approved."
            )

          {:error, reason} when reason in [:not_pending, :expired, :already_resolved] ->
            Api.respond_ephemeral(
              interaction,
              "This approval is no longer pending; nothing changed. Submit a new request if approval is still needed."
            )

          {:error, reason}
          when reason in [
                 :rejected,
                 :invalid_callback,
                 :wrong_target,
                 :invalid_target,
                 :invalid_pending
               ] ->
            Api.respond_ephemeral(
              interaction,
              "This approval cannot be used here; nothing changed. Open the approval in its original conversation."
            )

          {:error, :outcome_unknown} ->
            Api.respond_ephemeral(
              interaction,
              "Approval outcome unknown: the store did not confirm it. The action did not run; check the approval status before answering again."
            )

          error ->
            Logger.warning("Discord approval unavailable: #{inspect(error)}")
            Api.respond_ephemeral(interaction, "Approval is unavailable right now. Try again.")
        end

        state
    end
  end

  # Components map to the catalog command they act for, so they pass the same
  # location gate (and any adminOnly rule) as that slash command.
  defp component_command(custom_id) do
    cond do
      String.starts_with?(custom_id, @cancel_callback_prefix <> ":") -> "stop"
      String.starts_with?(custom_id, @idle_keepalive_continue_prefix) -> "stop"
      String.starts_with?(custom_id, @idle_keepalive_stop_prefix) -> "stop"
      String.starts_with?(custom_id, @model_callback_prefix) -> "model"
      true -> nil
    end
  end

  defp component_allowed?(interaction, custom_id, state) do
    inbound = Session.interaction_to_inbound(interaction, "", state)

    Session.allowed_inbound?(inbound, state) and Session.binding_allowed?(inbound, state) and
      CommandAuthority.authorize(
        component_command(custom_id),
        CommandAuthority.discord_admin?(interaction)
      ) == :ok
  end

  # Run controls act only on the clicker's own session's active run.
  defp with_owned_run(interaction, run_id, state, fun) do
    session_key = Session.interaction_to_inbound(interaction, "", state).meta[:session_key]

    case LemonRouter.active_run(session_key) do
      {:ok, ^run_id} ->
        fun.()

      {:error, _} ->
        Api.respond_ephemeral(
          interaction,
          "Run controls are unavailable right now; nothing changed."
        )

      _ ->
        Api.respond_ephemeral(
          interaction,
          "Only the user who started this run can control it; nothing changed."
        )
    end

    state
  end

  defp handle_cancel_component(interaction, run_id) do
    case Runtime.cancel_by_run_id(run_id, :user_requested) do
      :ok ->
        Api.update_interaction(interaction, "Cancelling...", [])

      {:error, _} = error ->
        Logger.warning(
          "discord cancel component failed: reason=#{SubmissionOutcome.log_label(error)}"
        )

        # An ephemeral response acknowledges the click without replacing the
        # source message, so its cancel/retry controls remain available.
        Api.respond_ephemeral(interaction, Formatting.cancellation_failure_message(error))
    end
  end

  defp handle_keepalive_component(interaction, run_id, decision) do
    case Runtime.keep_run_alive(run_id, decision) do
      :ok when decision == :continue ->
        Api.update_interaction(interaction, "Continuing run.", [])

      :ok ->
        Api.update_interaction(interaction, "Stopping run.", [])

      {:error, _} = error ->
        Logger.warning(
          "discord keep-alive component failed: reason=#{SubmissionOutcome.log_label(error)}"
        )

        # Do not update the source message on failure. Its controls are the
        # user's safe retry path.
        Api.respond_ephemeral(interaction, Formatting.keepalive_failure_message(error, decision))
    end
  end
end
