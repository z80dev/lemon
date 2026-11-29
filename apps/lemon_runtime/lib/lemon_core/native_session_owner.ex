defmodule LemonCore.NativeSessionOwner do
  @moduledoc """
  Authoritative binding from a native session to the session key (chat or
  principal) that created it, persisted in `LemonRuntime.DB`.

  The router binds a native session the first time it is attached to a run
  (`LemonRouter.ResumeResolver.bind/3`), using that run's own session key.
  The first binding wins and is never rewritten: binding the same session to
  another key is `{:error, :resume_owner_conflict}`.
  """

  alias LemonCore.{ResumeToken, Sqlite, Store}
  alias LemonRuntime.CoreDB

  @table :native_session_owners

  @doc false
  def delete_for_test(key) do
    CoreDB.exec(
      "DELETE FROM native_session_owners WHERE resume_key = ?1",
      [CoreDB.encode_json!(key)]
    )
  end

  @doc "Bind `resume` to `session_key` once; a different existing owner is a conflict."
  @spec bind(Store.server(), ResumeToken.t(), binary()) :: :ok | {:error, term()}
  def bind(store \\ Store, %ResumeToken{} = resume, session_key)
      when is_binary(session_key) and session_key != "" do
    if CoreDB.default_db?(store) do
      bind_db(resume, session_key)
    else
      bind_store(store, resume, session_key)
    end
  end

  @doc "The session key bound to `resume`, `{:ok, nil}` when unbound."
  @spec fetch(Store.server(), ResumeToken.t()) ::
          {:ok, binary() | nil} | {:error, :store_unavailable}
  def fetch(store \\ Store, %ResumeToken{} = resume) do
    if CoreDB.default_db?(store) do
      case CoreDB.query_one(
             "SELECT session_key FROM native_session_owners WHERE resume_key = ?1",
             [encode_key(resume)]
           ) do
        {:ok, nil} -> {:ok, nil}
        {:ok, [session_key]} -> {:ok, session_key}
        {:error, _} -> {:error, :store_unavailable}
      end
    else
      Store.fetch(store, @table, key(resume))
    end
  end

  @doc false
  def fetch_bindings do
    case CoreDB.query_all("SELECT resume_key, session_key FROM native_session_owners") do
      {:ok, rows} -> decode_binding_rows(rows, [])
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc false
  def delete_bindings(session_key, bindings) do
    keys = for {token, ^session_key} <- bindings, do: encode_tuple_key(token)

    result =
      CoreDB.write_durable(
        fn conn ->
          with :ok <- delete_keys(conn, keys, session_key),
               {:ok, nil} <-
                 Sqlite.query_one(
                   conn,
                   "SELECT 1 FROM native_session_owners WHERE session_key = ?1 LIMIT 1",
                   [session_key]
                 ) do
            :ok
          else
            {:ok, [_]} -> {:error, :native_bindings_remain}
            {:error, reason} -> {:error, reason}
          end
        end,
        [:native_bindings_remain]
      )

    result
  end

  @doc "Whether `resume` is bound to exactly `session_key`; unavailable reads are `false`."
  @spec owned_by?(Store.server(), ResumeToken.t(), term()) :: boolean()
  def owned_by?(store \\ Store, resume, session_key)

  def owned_by?(store, %ResumeToken{} = resume, session_key)
      when is_binary(session_key) and session_key != "" do
    fetch(store, resume) == {:ok, session_key}
  end

  def owned_by?(_store, _resume, _session_key), do: false

  defp bind_db(resume, session_key) do
    resume_key = encode_key(resume)
    now = System.system_time(:millisecond)

    CoreDB.write_durable(
      fn conn ->
        case Sqlite.exec_changes(
               conn,
               """
               INSERT OR IGNORE INTO native_session_owners (resume_key, session_key, created_at_ms)
               VALUES (?1, ?2, ?3)
               """,
               [resume_key, session_key, now]
             ) do
          {:ok, 1} ->
            :ok

          {:ok, 0} ->
            case Sqlite.query_one(
                   conn,
                   "SELECT session_key FROM native_session_owners WHERE resume_key = ?1",
                   [resume_key]
                 ) do
              {:ok, [^session_key]} -> :ok
              {:ok, [_other]} -> {:error, :resume_owner_conflict}
              {:ok, nil} -> {:error, :outcome_unknown}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end,
      [:resume_owner_conflict]
    )
  end

  defp bind_store(store, resume, session_key) do
    k = key(resume)

    case Store.put_new(store, @table, k, session_key, durable: true) do
      :ok ->
        :ok

      {:error, :exists} ->
        case Store.fetch(store, @table, k) do
          {:ok, ^session_key} -> Store.confirm_durable(store)
          {:ok, _other} -> {:error, :resume_owner_conflict}
          {:error, _reason} = error -> error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp delete_keys(_conn, [], _session_key), do: :ok

  defp delete_keys(conn, keys, session_key) do
    Enum.reduce_while(keys, :ok, fn resume_key, :ok ->
      case Sqlite.exec(
             conn,
             "DELETE FROM native_session_owners WHERE resume_key = ?1 AND session_key = ?2",
             [resume_key, session_key]
           ) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp decode_binding_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_binding_rows([[resume_key, session_key] | rest], acc) do
    case Jason.decode(resume_key) do
      {:ok, [engine, value]} ->
        decode_binding_rows(rest, [{{engine, value}, session_key} | acc])

      _ ->
        {:error, :store_unavailable}
    end
  end

  defp key(%ResumeToken{engine: engine, value: value}), do: {engine, value}
  defp encode_key(%ResumeToken{engine: engine, value: value}), do: Jason.encode!([engine, value])
  defp encode_tuple_key({engine, value}), do: Jason.encode!([engine, value])
  defp encode_tuple_key(other) when is_binary(other), do: other
end
