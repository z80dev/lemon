defmodule LemonChannels.Adapters.Discord.Transport.Api do
  @moduledoc """
  Discord REST and interaction response helpers for `LemonChannels.Adapters.Discord.Transport`.

  Handles immediate and deferred interaction responses, webhook follow-ups,
  direct channel messages, thread/forum creation, and global slash command registration.
  """

  require Logger

  alias LemonChannels.Adapters.Discord.{SlashCommands, ThreadResolver}
  alias LemonChannels.Adapters.Discord.Transport.Helpers
  alias Nostrum.Api.{ApplicationCommand, Interaction, Message, Thread, Webhook}

  def respond_ephemeral(interaction, content) do
    payload = %{
      type: 4,
      data: %{content: content, flags: 64, allowed_mentions: safe_allowed_mentions()}
    }

    safe_interaction_response(interaction, payload)
  end

  def respond_with_components(interaction, content, components, opts) do
    flags = if Keyword.get(opts, :ephemeral, false), do: 64, else: 0

    payload = %{
      type: 4,
      data: %{
        content: content,
        components: components,
        flags: flags,
        allowed_mentions: safe_allowed_mentions()
      }
    }

    safe_interaction_response(interaction, payload)
  end

  def update_interaction(interaction, content, components) do
    payload = %{
      type: 7,
      data: %{content: content, components: components, allowed_mentions: safe_allowed_mentions()}
    }

    safe_interaction_response(interaction, payload)
  end

  def acknowledge_interaction(interaction) do
    safe_interaction_response(interaction, %{type: 6})
  end

  def safe_interaction_response(interaction, payload) do
    case Map.get(interaction, :lemon_deferred) do
      %{} = deferred -> deliver_deferred(interaction, deferred, payload)
      nil -> interaction_call(interaction, payload)
    end
  rescue
    error ->
      Logger.warning("discord interaction response failed: #{inspect(error.__struct__)}")
      {:error, {:discord_interaction_crashed, error.__struct__}}
  end

  def send_followup(interaction, content) do
    token = Helpers.map_get(interaction, :token)
    app_id = Helpers.map_get(interaction, :application_id)

    if is_binary(token) and app_id do
      Webhook.execute(app_id, token, %{
        content: content,
        flags: 64,
        allowed_mentions: safe_allowed_mentions()
      })
    end
  rescue
    error -> {:error, {:discord_followup_crashed, error}}
  end

  def send_channel_message(channel_id, text) when is_integer(channel_id) and is_binary(text) do
    Message.create(channel_id, %{
      content: text,
      allowed_mentions: safe_allowed_mentions()
    })
  rescue
    error -> {:error, {:discord_send_crashed, error}}
  end

  def safe_allowed_mentions, do: %{parse: [], replied_user: false}

  def create_thread_or_forum_post(channel_id, name, initial_message)
      when is_integer(channel_id) do
    # First try as a forum channel (create_in_forum)
    case Thread.create_in_forum(channel_id, %{
           name: name,
           message: %{content: initial_message},
           auto_archive_duration: 10_080
         }) do
      {:ok, channel} ->
        {:ok, channel}

      {:error, _} ->
        # Fall back to regular thread creation
        Thread.create(channel_id, %{
          name: name,
          type: 11,
          auto_archive_duration: 10_080
        })
    end
  rescue
    _ -> {:error, :thread_creation_failed}
  end

  def register_slash_commands do
    for cmd <- SlashCommands.slash_commands() do
      _ =
        try do
          ApplicationCommand.create_global_command(cmd)
        rescue
          _ -> :ok
        end
    end

    :ok
  end

  # The interaction was acknowledged on arrival (type 5 for commands, type 6
  # for components), so replies become edits of the original response or
  # follow-up messages. The first ephemeral command reply fills the deferred
  # "thinking" message; a public one is posted as a follow-up and the
  # placeholder removed.
  defp deliver_deferred(_interaction, _deferred, %{type: 6}), do: {:ok}

  defp deliver_deferred(interaction, _deferred, %{type: 7, data: data}),
    do: interaction_call(interaction, %{type: :edit_original, data: data})

  defp deliver_deferred(interaction, %{kind: :component}, %{type: 4, data: data}),
    do: interaction_call(interaction, %{type: :followup, data: data})

  defp deliver_deferred(interaction, %{kind: :command, claim: claim}, %{type: 4, data: data}) do
    first? = :atomics.compare_exchange(claim, 1, 0, 1) == :ok
    ephemeral? = Bitwise.band(Map.get(data, :flags, 0) || 0, 64) != 0

    cond do
      first? and ephemeral? ->
        interaction_call(interaction, %{type: :edit_original, data: Map.delete(data, :flags)})

      first? ->
        result = interaction_call(interaction, %{type: :followup, data: data})
        _ = interaction_call(interaction, %{type: :delete_original})
        result

      true ->
        interaction_call(interaction, %{type: :followup, data: data})
    end
  end

  defp deliver_deferred(interaction, _deferred, payload),
    do: interaction_call(interaction, payload)

  defp interaction_call(interaction, payload) do
    interaction =
      interaction |> ThreadResolver.without_location() |> Map.delete(:lemon_deferred)

    app_id = Helpers.map_get(interaction, :application_id)
    token = Helpers.map_get(interaction, :token)

    case {Application.get_env(:lemon_channels, :discord_interaction_responder), payload} do
      {responder, _} when is_function(responder, 2) ->
        responder.(interaction, payload)

      {{mod, fun}, _} when is_atom(mod) and is_atom(fun) ->
        apply(mod, fun, [interaction, payload])

      {_, %{type: :edit_original, data: data}} ->
        Interaction.edit_response(app_id, token, data)

      {_, %{type: :followup, data: data}} ->
        Interaction.create_followup_message(app_id, token, data)

      {_, %{type: :delete_original}} ->
        Interaction.delete_response(app_id, token)

      _ ->
        Interaction.create_response(interaction, payload)
    end
  end
end
