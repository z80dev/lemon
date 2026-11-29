defmodule LemonCore.SessionResetPreview do
  @moduledoc false

  alias LemonCore.Sqlite
  alias LemonRuntime.CoreDB

  @ttl_ms 600_000
  @max_previews 64

  @spec retain(String.t(), String.t()) :: {:ok, String.t()} | {:error, :session_store_unavailable}
  def retain(session_key, digest) when is_binary(session_key) and is_binary(digest) do
    locked(fn ->
      owner = CoreDB.owner_token()
      now = System.system_time(:millisecond)

      if is_binary(owner) do
        token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

        entry = %{
          session_key: session_key,
          digest: digest,
          store_owner: owner,
          expires_at_ms: now + @ttl_ms,
          sequence: System.unique_integer([:positive, :monotonic])
        }

        result =
          CoreDB.write_durable(fn conn ->
            with {:ok, rows} <-
                   Sqlite.query_all(
                     conn,
                     "SELECT token, preview_json FROM session_reset_previews"
                   ),
                 :ok <- evict_conn(conn, rows, owner, now),
                 :ok <-
                   Sqlite.exec(
                     conn,
                     """
                     INSERT INTO session_reset_previews
                       (token, session_key, preview_json, version, expires_at_ms)
                     VALUES (?1, ?2, ?3, 1, ?4)
                     """,
                     [token, session_key, CoreDB.encode_json!(entry), entry.expires_at_ms]
                   ) do
              {:ok, token}
            end
          end)

        case result do
          {:ok, ^token} ->
            if CoreDB.owner_token() == owner,
              do: {:ok, token},
              else: {:error, :session_store_unavailable}

          _ ->
            {:error, :session_store_unavailable}
        end
      else
        {:error, :session_store_unavailable}
      end
    end)
  end

  @spec consume(String.t(), String.t(), String.t()) ::
          :ok | {:error, :confirmation_mismatch | :session_store_unavailable}
  def consume(session_key, token, expected_digest)
      when is_binary(session_key) and is_binary(token) and is_binary(expected_digest) do
    locked(fn ->
      result =
        CoreDB.write_durable(
          fn conn ->
            case Sqlite.query_one(
                   conn,
                   "SELECT preview_json, version FROM session_reset_previews WHERE token = ?1",
                   [token]
                 ) do
              {:ok, [json, version]} ->
                with {:ok, entry} when is_map(entry) <- CoreDB.decode_json(json),
                     {:ok, 1} <-
                       Sqlite.exec_changes(
                         conn,
                         "DELETE FROM session_reset_previews WHERE token = ?1 AND version = ?2",
                         [token, version]
                       ) do
                  {:ok, entry}
                else
                  {:ok, 0} -> {:error, :mismatch}
                  {:error, reason} -> {:error, reason}
                  _ -> {:error, :mismatch}
                end

              {:ok, nil} ->
                {:error, :not_found}

              {:error, reason} ->
                {:error, reason}
            end
          end,
          [:not_found, :mismatch]
        )

      case result do
        {:ok, entry} ->
          now = System.system_time(:millisecond)

          if entry[:session_key] == session_key and
               entry[:store_owner] == CoreDB.owner_token() and
               is_integer(entry[:expires_at_ms]) and
               entry.expires_at_ms > now and
               secure_equal?(entry[:digest], expected_digest) do
            :ok
          else
            {:error, :confirmation_mismatch}
          end

        {:error, reason} when reason in [:not_found, :mismatch] ->
          {:error, :confirmation_mismatch}

        _ ->
          {:error, :session_store_unavailable}
      end
    end)
  end

  defp evict_conn(conn, rows, owner, now) do
    entries =
      Enum.map(rows, fn [token, json] ->
        case CoreDB.decode_json(json) do
          {:ok, entry} -> {token, entry}
          _ -> {token, nil}
        end
      end)

    {live, expired} =
      Enum.split_with(entries, fn {_, entry} ->
        is_map(entry) and entry[:store_owner] == owner and
          is_integer(entry[:expires_at_ms]) and entry.expires_at_ms > now
      end)

    evicted =
      live
      |> Enum.sort_by(fn {_, entry} -> entry.sequence end, :desc)
      |> Enum.drop(@max_previews - 1)

    Enum.reduce_while(expired ++ evicted, :ok, fn {token, _entry}, :ok ->
      case Sqlite.exec(conn, "DELETE FROM session_reset_previews WHERE token = ?1", [token]) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp locked(fun) do
    case :global.trans({{__MODULE__, :previews}, self()}, fun, [node()], 3) do
      :aborted -> {:error, :session_store_unavailable}
      result -> result
    end
  end

  defp secure_equal?(left, right) when is_binary(left) and is_binary(right),
    do: byte_size(left) == byte_size(right) and :crypto.hash_equals(left, right)

  defp secure_equal?(_left, _right), do: false
end
