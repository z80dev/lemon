defmodule LemonChannels.Telegram.TriggerMode do
  @moduledoc false

  alias LemonCore.ChatScope
  alias LemonRuntime.DB

  @channel "telegram"
  # Groups only wake the agent when addressed (mention, reply, or command),
  # matching Discord; `/trigger all` opts a chat or topic into every message.
  @default_mode :mentions

  @spec resolve(String.t(), integer(), integer() | nil) :: %{
          mode: :all | :mentions,
          chat_mode: :all | :mentions | :unavailable | nil,
          topic_mode: :all | :mentions | :unavailable | nil,
          source: :default | :chat | :topic | :unavailable
        }
  def resolve(account_id, chat_id, topic_id \\ nil)

  # Layers are read strictly. A layer that cannot be read never falls through
  # to a broader one: the result is `:mentions` with `source: :unavailable`.
  # Every configurable mode admits addressed messages, so `:mentions` is the
  # narrowest admission any configuration could produce.
  def resolve(account_id, chat_id, topic_id)
      when is_binary(account_id) and is_integer(chat_id) do
    topic =
      if is_integer(topic_id),
        do: fetch_mode("topic", topic_scope_key(account_id, chat_id, topic_id)),
        else: {:ok, nil}

    chat = fetch_mode("chat", chat_scope_key(account_id, chat_id))

    {mode, source} =
      case {topic, chat} do
        {{:ok, topic_mode}, _chat} when not is_nil(topic_mode) -> {topic_mode, :topic}
        {{:ok, nil}, {:ok, chat_mode}} when not is_nil(chat_mode) -> {chat_mode, :chat}
        {{:ok, nil}, {:ok, nil}} -> {@default_mode, :default}
        _unavailable -> {@default_mode, :unavailable}
      end

    %{
      mode: mode,
      chat_mode: layer(chat),
      topic_mode: layer(topic),
      source: source
    }
  rescue
    _ -> %{mode: @default_mode, chat_mode: nil, topic_mode: nil, source: :default}
  end

  def resolve(_account_id, _chat_id, _topic_id),
    do: %{mode: @default_mode, chat_mode: nil, topic_mode: nil, source: :default}

  @spec set(ChatScope.t(), String.t(), :all | :mentions) :: :ok | {:error, term()}
  def set(%ChatScope{} = scope, account_id, mode)
      when mode in [:all, :mentions] and is_binary(account_id) do
    if is_integer(scope.topic_id) do
      set_mode("topic", topic_scope_key(account_id, scope.chat_id, scope.topic_id), mode)
    else
      set_mode("chat", chat_scope_key(account_id, scope.chat_id), mode)
    end
  end

  @spec clear_topic(String.t(), integer(), integer()) :: :ok | {:error, term()}
  def clear_topic(account_id, chat_id, topic_id)
      when is_binary(account_id) and is_integer(chat_id) and is_integer(topic_id) do
    safe_db(fn ->
      DB.exec(
        "DELETE FROM channel_trigger_modes WHERE channel = ?1 AND scope_kind = 'topic' AND scope_key = ?2",
        [@channel, topic_scope_key(account_id, chat_id, topic_id)]
      )
    end)
  end

  defp fetch_mode(scope_kind, scope_key) do
    case safe_db(fn ->
           DB.query_one(
             "SELECT mode_json FROM channel_trigger_modes WHERE channel = ?1 AND scope_kind = ?2 AND scope_key = ?3",
             [@channel, scope_kind, scope_key]
           )
         end) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, [json]} ->
        {:ok, decode_mode(json)}

      {:error, _reason} ->
        {:error, :store_unavailable}
    end
  end

  defp decode_mode(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, %{"mode" => "all"}} -> :all
      {:ok, %{"mode" => "mentions"}} -> :mentions
      {:ok, "all"} -> :all
      {:ok, "mentions"} -> :mentions
      _ -> nil
    end
  end

  defp layer({:ok, mode}), do: mode
  defp layer({:error, _reason}), do: :unavailable

  defp set_mode(scope_kind, scope_key, mode) do
    now = System.system_time(:millisecond)
    json = DB.encode_json!(%{"mode" => Atom.to_string(mode), "updated_at" => now})

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO channel_trigger_modes (channel, scope_kind, scope_key, mode_json, updated_at_ms)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(channel, scope_kind, scope_key) DO UPDATE SET
          mode_json = excluded.mode_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [@channel, scope_kind, scope_key, json, now]
      )
    end)
  end

  defp chat_scope_key(account_id, chat_id), do: "#{account_id}:#{chat_id}"
  defp topic_scope_key(account_id, chat_id, topic_id), do: "#{account_id}:#{chat_id}:#{topic_id}"

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
