defmodule LemonChannels.Telegram.OffsetStore do
  @moduledoc false

  alias LemonRuntime.DB

  @spec get(term(), term()) :: integer() | nil
  def get(account_id, token) do
    if db_available?() do
      case DB.query_one(
             "SELECT offset_val FROM telegram_offsets WHERE account_id = ?1",
             [key(account_id, token)]
           ) do
        {:ok, [offset]} when is_integer(offset) -> offset
        _ -> nil
      end
    else
      nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec put(term(), term(), integer()) :: :ok
  def put(account_id, token, offset) when is_integer(offset) do
    if db_available?() do
      now = System.system_time(:millisecond)

      _ =
        DB.exec(
          """
          INSERT INTO telegram_offsets (account_id, offset_val, updated_at_ms)
          VALUES (?1, ?2, ?3)
          ON CONFLICT(account_id) DO UPDATE SET
            offset_val = excluded.offset_val,
            updated_at_ms = excluded.updated_at_ms
          """,
          [key(account_id, token), offset, now]
        )
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp db_available? do
    Code.ensure_loaded?(DB) and is_pid(Process.whereis(DB))
  end

  defp key(account_id, token) do
    "#{normalize_account_id(account_id)}:#{token_fingerprint(token)}"
  end

  defp normalize_account_id(nil), do: "default"
  defp normalize_account_id(account_id), do: to_string(account_id)

  defp token_fingerprint(token) when is_binary(token) do
    :crypto.hash(:sha256, token)
    |> Base.encode16(case: :lower)
  end

  defp token_fingerprint(_), do: "no_token"
end
