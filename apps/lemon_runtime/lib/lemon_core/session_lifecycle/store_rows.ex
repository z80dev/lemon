defmodule LemonCore.SessionLifecycle.StoreRows do
  @moduledoc """
  Building blocks for `LemonCore.SessionLifecycle.Participant` owners whose
  session state is rows keyed by session key.

  Migrated relational tables (`:web_session_cwds`, `:pending_compaction`,
  `:agent_messaging_sessions`) operate directly on `LemonRuntime.DB`; other
  tables continue through `LemonCore.Store`. Reads are strict: an unreadable
  table is `{:error, :store_unavailable}`, never an empty snapshot.
  """

  alias LemonCore.Store
  alias LemonRuntime.CoreDB

  @type row :: {table :: atom(), key :: term(), value :: term()}

  @doc "Strictly read the row of `session_key` in each table."
  @spec snapshot(String.t(), [atom()]) :: {:ok, [row()]} | {:error, :store_unavailable}
  def snapshot(session_key, tables) do
    Enum.reduce_while(tables, {:ok, []}, fn table, {:ok, rows} ->
      case fetch_row(table, session_key) do
        {:ok, nil} -> {:cont, {:ok, rows}}
        {:ok, value} -> {:cont, {:ok, rows ++ [{table, session_key, value}]}}
        {:error, _} -> {:halt, {:error, :store_unavailable}}
      end
    end)
  end

  @doc "Delete the snapshot's rows."
  @spec delete([row()]) :: :ok | {:error, term()}
  def delete(rows), do: each(rows, fn {table, key, _value} -> delete_row(table, key) end)

  @doc """
  Strictly verify that no table holds a row of the session and that every
  snapshot row (including rows selected through other keys) is gone.
  """
  @spec verify_deleted(String.t(), [atom()], [row()]) :: :ok | {:error, term()}
  def verify_deleted(session_key, tables, rows) do
    with {:ok, []} <- snapshot(session_key, tables),
         :ok <- each(rows, &absent/1) do
      :ok
    else
      {:ok, _remaining} -> {:error, :rows_remain}
      error -> error
    end
  end

  @doc "Write the snapshot's rows back."
  @spec restore([row()]) :: :ok | {:error, term()}
  def restore(rows), do: each(rows, fn {table, key, value} -> put_row(table, key, value) end)

  defp absent({table, key, _value}) do
    case fetch_row(table, key) do
      {:ok, nil} -> :ok
      {:ok, _remaining} -> {:error, :rows_remain}
      error -> error
    end
  end

  defp fetch_row(:web_session_cwds, key) do
    case CoreDB.query_one("SELECT cwd FROM web_session_cwds WHERE session_key = ?1", [key]) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [cwd]} -> {:ok, cwd}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp fetch_row(:pending_compaction, key) do
    case CoreDB.query_one(
           "SELECT marker_json FROM pending_compactions WHERE session_key = ?1",
           [key]
         ) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_or_unavailable(json)
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp fetch_row(:agent_messaging_sessions, key) do
    case CoreDB.query_one(
           "SELECT record_json FROM agent_messaging_sessions WHERE pair_key = ?1",
           [key]
         ) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_or_unavailable(json)
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp fetch_row(table, key), do: Store.fetch(table, key)

  defp delete_row(:web_session_cwds, key) do
    CoreDB.exec("DELETE FROM web_session_cwds WHERE session_key = ?1", [key])
  end

  defp delete_row(:pending_compaction, key) do
    CoreDB.exec("DELETE FROM pending_compactions WHERE session_key = ?1", [key])
  end

  defp delete_row(:agent_messaging_sessions, key) do
    CoreDB.exec("DELETE FROM agent_messaging_sessions WHERE pair_key = ?1", [key])
  end

  defp delete_row(table, key), do: Store.delete(table, key)

  defp put_row(:web_session_cwds, key, cwd) do
    now = System.system_time(:millisecond)

    CoreDB.exec(
      """
      INSERT INTO web_session_cwds (session_key, cwd, updated_at_ms)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(session_key) DO UPDATE SET
        cwd = excluded.cwd,
        updated_at_ms = excluded.updated_at_ms
      """,
      [key, cwd, now]
    )
  end

  defp put_row(:pending_compaction, key, marker) do
    now = System.system_time(:millisecond)

    CoreDB.exec(
      """
      INSERT INTO pending_compactions (session_key, marker_json, updated_at_ms)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(session_key) DO UPDATE SET
        marker_json = excluded.marker_json,
        updated_at_ms = excluded.updated_at_ms
      """,
      [key, CoreDB.encode_json!(marker), now]
    )
  end

  defp put_row(:agent_messaging_sessions, key, record) do
    now = System.system_time(:millisecond)

    CoreDB.exec(
      """
      INSERT INTO agent_messaging_sessions (pair_key, session_key, record_json, updated_at_ms)
      VALUES (?1, ?2, ?3, ?4)
      ON CONFLICT(pair_key) DO UPDATE SET
        session_key = excluded.session_key,
        record_json = excluded.record_json,
        updated_at_ms = excluded.updated_at_ms
      """,
      [key, key, CoreDB.encode_json!(record), now]
    )
  end

  defp put_row(table, key, value), do: Store.put(table, key, value)

  defp decode_or_unavailable(json) do
    case CoreDB.decode_json(json) do
      {:ok, value} -> {:ok, value}
      _ -> {:error, :store_unavailable}
    end
  end

  defp each(rows, fun) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fun.(row) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
