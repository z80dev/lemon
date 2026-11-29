defmodule LemonChannels.Adapters.Xmtp.CursorStore do
  @moduledoc false
  # Durable per-conversation inbound high-water marks (`sent_at_ns`) for XMTP.
  # The transport resumes polling after these instead of replaying the whole
  # inbox from the persistent XMTP database after a restart.

  alias LemonRuntime.DB

  @table "xmtp_inbound_cursors"

  @doc "Load every conversation cursor for `account_id`; a failed read is an error, never empty."
  @spec load(binary()) :: {:ok, %{binary() => non_neg_integer()}} | {:error, :store_unavailable}
  def load(account_id) when is_binary(account_id) do
    case safe_db(fn -> DB.query_all("SELECT cursor_json FROM #{@table}") end) do
      {:ok, rows} ->
        cursors =
          Enum.reduce(rows, %{}, fn [json], acc ->
            case DB.decode_json(json) do
              {:ok,
               %{
                 "account_id" => ^account_id,
                 "conversation_id" => conversation_id,
                 "sent_at_ns" => sent_at_ns
               }}
              when is_binary(conversation_id) and is_integer(sent_at_ns) ->
                Map.put(acc, conversation_id, sent_at_ns)

              _ ->
                acc
            end
          end)

        {:ok, cursors}

      {:error, _reason} ->
        {:error, :store_unavailable}
    end
  end

  @spec put(binary(), binary(), non_neg_integer()) :: :ok | {:error, term()}
  def put(account_id, conversation_id, sent_at_ns)
      when is_binary(account_id) and is_binary(conversation_id) and is_integer(sent_at_ns) do
    now = System.system_time(:millisecond)
    key = DB.encode_json!([account_id, conversation_id])

    json =
      DB.encode_json!(%{
        "account_id" => account_id,
        "conversation_id" => conversation_id,
        "sent_at_ns" => sent_at_ns
      })

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO #{@table} (cursor_key, cursor_json, updated_at_ms)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(cursor_key) DO UPDATE SET
          cursor_json = excluded.cursor_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [key, json, now]
      )
    end)
  end

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
