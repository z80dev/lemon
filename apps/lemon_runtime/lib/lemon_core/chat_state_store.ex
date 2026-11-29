defmodule LemonCore.ChatStateStore do
  @moduledoc """
  Per-scope chat-state persistence in the `chat_states` table of `LemonRuntime.DB`.

  Every write stamps `:expires_at` 24 hours ahead. Reads treat an expired
  entry as absent and delete it; `LemonRuntime.DB`'s periodic sweep removes
  expired entries nobody reads again.
  """

  alias LemonCore.{ChatState, Sqlite, Store}
  alias LemonRuntime.{CoreDB, DB}

  @table :chat
  @ttl_ms 24 * 60 * 60 * 1000

  @doc """
  Fetch the chat state for `scope`, or `nil` when absent, expired, or when
  storage cannot answer. Use `fetch/2` where an unavailable read must not look
  like a scope without state.

  An expired entry is deleted only if it is still the version that was read, so
  a concurrent `put/3` that refreshed the scope is never lost.
  """
  @spec get(Store.server(), term()) :: ChatState.t() | map() | nil
  def get(server \\ Store, scope) do
    case fetch(server, scope) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  @doc """
  Fetch the chat state for `scope` without collapsing a storage failure into
  absence: `{:ok, nil}` means no unexpired state exists.
  """
  @spec fetch(Store.server(), term()) ::
          {:ok, ChatState.t() | map() | nil} | {:error, :store_unavailable}
  def fetch(server \\ Store, scope) do
    if CoreDB.default_db?(server) do
      fetch_db(scope)
    else
      with {:ok, value} <- Store.fetch(server, @table, scope) do
        {:ok, unexpired_store(server, scope, value)}
      end
    end
  end

  @doc """
  Store `state` for `scope`, stamped with a fresh `:expires_at`.

  Synchronous: once this returns `:ok`, reads observe the new value.
  """
  @spec put(Store.server(), term(), ChatState.t() | map()) :: :ok | {:error, term()}
  def put(server \\ Store, scope, state) when is_map(state) do
    stamped = stamp_expiry(state)

    if CoreDB.default_db?(server) do
      now = System.system_time(:millisecond)
      expires_at = expires_at_of(stamped)
      scope_key = encode_scope_key(scope)
      state_json = CoreDB.encode_json!(stamped)

      CoreDB.exec(
        """
        INSERT INTO chat_states (scope_key, state_json, version, updated_at_ms, expires_at_ms)
        VALUES (?1, ?2, 1, ?3, ?4)
        ON CONFLICT(scope_key) DO UPDATE SET
          state_json = excluded.state_json,
          version = chat_states.version + 1,
          updated_at_ms = excluded.updated_at_ms,
          expires_at_ms = excluded.expires_at_ms
        """,
        [scope_key, state_json, now, expires_at]
      )
    else
      Store.put(server, @table, scope, stamped)
    end
  end

  @spec delete(Store.server(), term()) :: :ok | {:error, term()}
  def delete(server \\ Store, scope) do
    if CoreDB.default_db?(server) do
      CoreDB.exec("DELETE FROM chat_states WHERE scope_key = ?1", [encode_scope_key(scope)])
    else
      Store.delete(server, @table, scope)
    end
  end

  defp fetch_db(scope) do
    scope_key = encode_scope_key(scope)

    case CoreDB.query_one(
           "SELECT state_json, version, expires_at_ms FROM chat_states WHERE scope_key = ?1",
           [scope_key]
         ) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, [state_json, version, expires_at_ms]} ->
        case CoreDB.decode_json(state_json) do
          {:ok, value} ->
            effective_expiry = expires_at_ms || expires_at_of(value)

            if is_integer(effective_expiry) and
                 System.system_time(:millisecond) > effective_expiry do
              _ =
                CoreDB.exec(
                  "DELETE FROM chat_states WHERE scope_key = ?1 AND version = ?2",
                  [scope_key, version]
                )

              {:ok, nil}
            else
              {:ok, value}
            end

          {:error, _} ->
            {:error, :store_unavailable}
        end

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @doc false
  def register_sweep(db \\ DB) do
    CoreDB.register_sweep(
      :chat_states,
      fn conn, now_ms -> DB.sweep_expired(conn, "chat_states", now_ms) end,
      db
    )
  end

  @doc false
  def put_raw_for_test(scope, state) when is_map(state) do
    now = System.system_time(:millisecond)
    expires_at = expires_at_of(state)

    CoreDB.transaction(fn conn ->
      Sqlite.exec(
        conn,
        """
        INSERT INTO chat_states (scope_key, state_json, version, updated_at_ms, expires_at_ms)
        VALUES (?1, ?2, 1, ?3, ?4)
        ON CONFLICT(scope_key) DO UPDATE SET
          state_json = excluded.state_json,
          version = chat_states.version + 1,
          updated_at_ms = excluded.updated_at_ms,
          expires_at_ms = excluded.expires_at_ms
        """,
        [encode_scope_key(scope), CoreDB.encode_json!(state), now, expires_at]
      )
    end)
  end

  defp unexpired_store(server, scope, %{expires_at: expires_at} = value)
       when is_integer(expires_at) do
    if System.system_time(:millisecond) > expires_at do
      _ = Store.compare_and_delete(server, @table, scope, value)
      nil
    else
      value
    end
  end

  defp unexpired_store(_server, _scope, value), do: value

  # Works for plain maps and `LemonCore.ChatState` structs alike.
  defp stamp_expiry(state) do
    expires_at = System.system_time(:millisecond) + @ttl_ms

    case state do
      %{__struct__: _} = struct -> %{struct | expires_at: expires_at}
      map -> Map.put(map, :expires_at, expires_at)
    end
  end

  defp expires_at_of(%{expires_at: ts}) when is_integer(ts), do: ts
  defp expires_at_of(%{"expires_at" => ts}) when is_integer(ts), do: ts
  defp expires_at_of(_), do: nil

  defp encode_scope_key(scope), do: CoreDB.encode_json!(scope)
end
