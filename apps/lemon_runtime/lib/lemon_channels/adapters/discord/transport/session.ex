defmodule LemonChannels.Adapters.Discord.Transport.Session do
  @moduledoc """
  Session key derivation, inbound message/interaction normalization, access
  authorization, trigger-mode filtering, and CWD/project binding helpers for
  `LemonChannels.Adapters.Discord.Transport`.
  """

  require Logger

  alias LemonChannels.Adapters.Discord.{Inbound, TriggerMode}
  alias LemonChannels.Adapters.Discord.Transport.{Api, Helpers}
  alias LemonChannels.{BindingResolver, Pairing, ProjectSelection}
  alias LemonCore.{ChatScope, GatewayConfig, InboundMessage, ProjectBindingStore, SessionKey}
  alias Nostrum.Api.Message

  def interaction_to_inbound(interaction, prompt, state) do
    channel_id = Helpers.interaction_channel_id(interaction)
    guild_id = interaction |> Helpers.map_get(:guild_id) |> Helpers.parse_id()
    interaction_id = interaction |> Helpers.map_get(:id) |> Helpers.parse_id()
    user_id = Helpers.interaction_user_id(interaction)
    thread_id = Helpers.interaction_thread_id(interaction)

    peer_kind = if is_integer(guild_id), do: :group, else: :dm

    scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}
    agent_id = BindingResolver.resolve_agent_id(scope)
    account_id = Map.get(state, :account_id, "default")

    session_key =
      session_key_for(
        agent_id,
        account_id,
        peer_kind,
        channel_id,
        user_id,
        thread_id,
        guild_id
      )

    %InboundMessage{
      channel_id: "discord",
      account_id: account_id,
      peer: %{
        kind: peer_kind,
        id: Integer.to_string(channel_id),
        thread_id: Helpers.maybe_to_string(thread_id)
      },
      sender: %{
        id: Helpers.maybe_to_string(user_id),
        username: nil,
        display_name: nil
      },
      message: %{
        id: Helpers.maybe_to_string(interaction_id),
        text: prompt,
        timestamp: System.system_time(:second),
        reply_to_id: nil
      },
      raw: interaction,
      meta: %{
        session_key: session_key,
        agent_id: agent_id,
        user_msg_id: nil,
        channel_id: channel_id,
        guild_id: guild_id,
        thread_id: thread_id,
        user_id: user_id,
        source: :slash
      }
    }
  end

  def normalize_message_inbound(message, state) do
    with {:ok, inbound} <- Inbound.normalize(%{message: message, account_id: state.account_id}) do
      channel_id = inbound.meta[:channel_id]
      guild_id = inbound.meta[:guild_id]
      thread_id = inbound.meta[:thread_id]
      user_id = inbound.meta[:user_id] |> Helpers.parse_id()
      peer_kind = inbound.peer.kind

      scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}
      agent_id = BindingResolver.resolve_agent_id(scope)

      session_key =
        session_key_for(
          agent_id,
          state.account_id,
          peer_kind,
          channel_id,
          user_id,
          thread_id,
          guild_id
        )

      meta =
        inbound.meta
        |> Map.put(:session_key, session_key)
        |> Map.put(:agent_id, agent_id)

      {:ok, %{inbound | meta: meta}}
    end
  end

  def build_session_key(state, inbound, scope) do
    channel_id = inbound.meta[:channel_id]
    guild_id = inbound.meta[:guild_id]
    thread_id = inbound.meta[:thread_id]
    user_id = inbound.meta[:user_id] |> Helpers.parse_id()
    peer_kind = inbound.peer.kind
    agent_id = if scope, do: BindingResolver.resolve_agent_id(scope), else: "default"

    session_key_for(
      agent_id,
      state.account_id,
      peer_kind,
      channel_id,
      user_id,
      thread_id,
      guild_id
    )
  end

  def session_key_for(agent_id, account_id, peer_kind, channel_id, user_id, thread_id, guild_id) do
    opts = %{
      agent_id: agent_id || "default",
      channel_id: "discord",
      account_id: account_id || "default",
      peer_kind: peer_kind,
      peer_id: Integer.to_string(channel_id),
      thread_id: Helpers.maybe_to_string(thread_id)
    }

    opts =
      if is_integer(guild_id) and is_integer(user_id),
        do: Map.put(opts, :sub_id, Integer.to_string(user_id)),
        else: opts

    SessionKey.channel_peer(opts)
  end

  def interaction_session_key(interaction, state) do
    channel_id = Helpers.interaction_channel_id(interaction)
    guild_id = interaction |> Helpers.map_get(:guild_id) |> Helpers.parse_id()
    user_id = Helpers.interaction_user_id(interaction)
    thread_id = Helpers.interaction_thread_id(interaction)

    peer_kind = if is_integer(guild_id), do: :group, else: :dm
    scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}
    agent_id = BindingResolver.resolve_agent_id(scope)

    session_key_for(
      agent_id,
      state.account_id,
      peer_kind,
      channel_id,
      user_id,
      thread_id,
      guild_id
    )
  end

  def not_self_message?(message, state) do
    author = Helpers.map_get(message, :author)
    author_id = Helpers.map_get(author, :id) |> Helpers.parse_id()
    webhook? = not is_nil(Helpers.map_get(message, :webhook_id))

    author_id != state.bot_user_id and not webhook?
  end

  def authorize_message(inbound, state) do
    if allowed_inbound?(inbound, state), do: :ok, else: {:unauthorized, inbound}
  end

  def maybe_reply_pairing(inbound, %{unauthorized_dm_behavior: "pair"}) do
    with {:ok, text} <- Pairing.reply("discord", inbound) do
      api = Helpers.cfg_get(GatewayConfig.get(:discord, %{}), :api_mod, Message)

      api.create(
        inbound.meta[:channel_id],
        %{content: text, allowed_mentions: Api.safe_allowed_mentions()}
      )
    end
  rescue
    _ -> Logger.warning("discord pairing reply failed")
  catch
    _kind, _reason -> Logger.warning("discord pairing reply failed")
  end

  def maybe_reply_pairing(_inbound, _state), do: :ok

  def allowed_inbound?(%InboundMessage{} = inbound, state) do
    guild_id = inbound.meta[:guild_id] |> Helpers.parse_id()
    channel_id = inbound.meta[:channel_id] |> Helpers.parse_id()

    guild_allowed? =
      case Map.get(state, :allowed_guild_ids) do
        nil -> true
        set -> is_integer(guild_id) and MapSet.member?(set, guild_id)
      end

    channel_allowed? =
      case Map.get(state, :allowed_channel_ids) do
        nil -> true
        set -> is_integer(channel_id) and MapSet.member?(set, channel_id)
      end

    if inbound.peer.kind == :dm and Map.get(state, :unauthorized_dm_behavior, "ignore") == "pair" do
      is_struct(Map.get(state, :allowed_channel_ids), MapSet) and
        MapSet.member?(state.allowed_channel_ids, channel_id)
    else
      guild_allowed? and channel_allowed?
    end
  end

  def binding_allowed?(%InboundMessage{} = inbound, state) do
    if Map.get(state, :deny_unbound_channels, false) == true and inbound.peer.kind != :dm do
      scope = %ChatScope{
        transport: :discord,
        chat_id: inbound.meta[:channel_id],
        topic_id: inbound.meta[:thread_id]
      }

      not is_nil(BindingResolver.resolve_binding(scope))
    else
      true
    end
  rescue
    _ -> false
  end

  def should_ignore_for_trigger?(state, inbound, _text) do
    case inbound.peer.kind do
      :group ->
        channel_id = inbound.meta[:channel_id]
        thread_id = inbound.meta[:thread_id]
        account_id = state.account_id || "default"

        if is_integer(channel_id) do
          trigger = TriggerMode.resolve(account_id, channel_id, thread_id)
          trigger.mode == :mentions and not explicit_mention?(state, inbound)
        else
          false
        end

      _ ->
        false
    end
  end

  def maybe_select_project_for_scope(%ChatScope{} = scope, selector) when is_binary(selector),
    do: ProjectSelection.select(scope, selector)

  def scope_has_cwd_override?(%ChatScope{} = scope) do
    case BindingResolver.get_project_override(scope) do
      override when is_binary(override) and override != "" -> true
      _ -> false
    end
  end

  def clear_cwd_override(%ChatScope{} = scope) do
    _ = ProjectBindingStore.delete_override(scope)
    :ok
  end

  def extract_project_info({:ok, %{id: id, root: root}}), do: %{id: id, root: root}
  def extract_project_info(_), do: nil

  defp explicit_mention?(state, inbound) do
    text = inbound.message.text || ""
    bot_id = state.bot_user_id

    # Check for @mention of bot in message content
    mention_pattern = if is_integer(bot_id), do: "<@#{bot_id}>", else: nil

    cond do
      is_binary(mention_pattern) and String.contains?(text, mention_pattern) -> true
      # Check if replying to bot
      reply_to_bot?(inbound, state) -> true
      true -> false
    end
  end

  defp reply_to_bot?(%{meta: %{reply_to_author_id: author_id}}, %{bot_user_id: bot_id})
       when is_integer(author_id) and is_integer(bot_id),
       do: author_id == bot_id

  defp reply_to_bot?(_inbound, _state), do: false
end
