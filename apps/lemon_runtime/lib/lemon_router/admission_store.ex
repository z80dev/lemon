defmodule LemonRouter.AdmissionStore do
  @moduledoc false

  alias LemonCore.{MapHelpers, Sqlite, Store}
  alias LemonRuntime.CoreDB

  @admission_table :router_run_admissions
  @tombstone_table :router_abort_tombstones

  # ── router_run_admissions ────────────────────────────────────────────────

  def get_admission(server \\ Store, run_id) do
    case fetch_admission(server, run_id) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  def fetch_admission(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      case CoreDB.query_one(
             "SELECT entry_json FROM router_run_admissions WHERE run_id = ?1",
             [run_id]
           ) do
        {:ok, nil} -> {:ok, nil}
        {:ok, [json]} -> decode_or_unavailable(json)
        {:error, _} -> {:error, :store_unavailable}
      end
    else
      Store.fetch(server, @admission_table, run_id)
    end
  end

  def fetch_all_admissions(server \\ Store) do
    if CoreDB.default_db?(server) do
      case CoreDB.query_all("SELECT run_id, entry_json FROM router_run_admissions") do
        {:ok, rows} -> decode_pair_rows(rows, [])
        {:error, _} -> {:error, :store_unavailable}
      end
    else
      Store.fetch_all(server, @admission_table)
    end
  end

  def list_admissions(server \\ Store) do
    case fetch_all_admissions(server) do
      {:ok, rows} -> rows
      {:error, _} -> []
    end
  end

  def put_admission_new(server \\ Store, run_id, entry) do
    if CoreDB.default_db?(server) do
      {session_key, state, terminal} = admission_columns(entry)
      now = System.system_time(:millisecond)
      json = CoreDB.encode_json!(entry)

      CoreDB.write_durable(
        LemonRuntime.DB,
        fn conn ->
          case Sqlite.exec_changes(
                 conn,
                 """
                 INSERT OR IGNORE INTO router_run_admissions
                   (run_id, session_key, state, terminal, entry_json, version, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6)
                 """,
                 [run_id, session_key, state, terminal, json, now]
               ) do
            {:ok, 1} -> :ok
            {:ok, 0} -> {:error, :exists}
            {:error, reason} -> {:error, reason}
          end
        end,
        [:exists, :mismatch],
        %{table: :router_run_admissions, op: :put_new, run_id: run_id}
      )
    else
      Store.put_new(server, @admission_table, run_id, entry, durable: true)
    end
  end

  def put_admission(server \\ Store, run_id, entry) do
    if CoreDB.default_db?(server) do
      {session_key, state, terminal} = admission_columns(entry)
      now = System.system_time(:millisecond)
      json = CoreDB.encode_json!(entry)

      CoreDB.write_durable(fn conn ->
        Sqlite.exec(
          conn,
          """
          INSERT INTO router_run_admissions
            (run_id, session_key, state, terminal, entry_json, version, updated_at_ms)
          VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6)
          ON CONFLICT(run_id) DO UPDATE SET
            session_key = excluded.session_key,
            state = excluded.state,
            terminal = excluded.terminal,
            entry_json = excluded.entry_json,
            version = router_run_admissions.version + 1,
            updated_at_ms = excluded.updated_at_ms
          """,
          [run_id, session_key, state, terminal, json, now]
        )
      end)
    else
      Store.put(server, @admission_table, run_id, entry, durable: true)
    end
  end

  def cas_admission(server \\ Store, run_id, expected, replacement) do
    if CoreDB.default_db?(server) do
      {session_key, state, terminal} = admission_columns(replacement)
      now = System.system_time(:millisecond)
      json = CoreDB.encode_json!(replacement)

      CoreDB.write_durable(
        LemonRuntime.DB,
        fn conn ->
          case Sqlite.query_one(
                 conn,
                 "SELECT entry_json, version FROM router_run_admissions WHERE run_id = ?1",
                 [run_id]
               ) do
            {:ok, [stored_json, version]} ->
              with {:ok, current} <- CoreDB.decode_json(stored_json),
                   true <- current == expected do
                case Sqlite.exec_changes(
                       conn,
                       """
                       UPDATE router_run_admissions
                       SET session_key = ?1,
                           state = ?2,
                           terminal = ?3,
                           entry_json = ?4,
                           version = version + 1,
                           updated_at_ms = ?5
                       WHERE run_id = ?6 AND version = ?7
                       """,
                       [session_key, state, terminal, json, now, run_id, version]
                     ) do
                  {:ok, 1} -> :ok
                  {:ok, 0} -> {:error, :mismatch}
                  {:error, reason} -> {:error, reason}
                end
              else
                false -> {:error, :mismatch}
                {:error, _} -> {:error, :outcome_unknown}
              end

            {:ok, nil} ->
              {:error, :mismatch}

            {:error, reason} ->
              {:error, reason}
          end
        end,
        [:exists, :mismatch],
        %{table: :router_run_admissions, op: :cas, run_id: run_id}
      )
    else
      Store.compare_and_swap(server, @admission_table, run_id, expected, replacement,
        durable: true
      )
    end
  end

  def compare_and_delete_admission(server \\ Store, run_id, expected) do
    if CoreDB.default_db?(server) do
      CoreDB.write_durable(fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT entry_json, version FROM router_run_admissions WHERE run_id = ?1",
               [run_id]
             ) do
          {:ok, [stored_json, version]} ->
            with {:ok, current} <- CoreDB.decode_json(stored_json),
                 true <- current == expected do
              case Sqlite.exec_changes(
                     conn,
                     "DELETE FROM router_run_admissions WHERE run_id = ?1 AND version = ?2",
                     [run_id, version]
                   ) do
                {:ok, 1} -> :ok
                {:ok, 0} -> {:error, :mismatch}
                {:error, reason} -> {:error, reason}
              end
            else
              false -> {:error, :mismatch}
              {:error, _} -> {:error, :outcome_unknown}
            end

          {:ok, nil} ->
            {:error, :mismatch}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    else
      Store.compare_and_delete(server, @admission_table, run_id, expected, durable: true)
    end
  end

  def delete_admission(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      CoreDB.exec("DELETE FROM router_run_admissions WHERE run_id = ?1", [run_id])
    else
      Store.delete(server, @admission_table, run_id)
    end
  end

  # ── router_abort_tombstones ──────────────────────────────────────────────

  def get_abort_tombstone(server \\ Store, run_id) do
    case fetch_abort_tombstone(server, run_id) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  def fetch_abort_tombstone(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      case CoreDB.query_one(
             "SELECT tombstone_json FROM router_abort_tombstones WHERE run_id = ?1",
             [run_id]
           ) do
        {:ok, nil} -> {:ok, nil}
        {:ok, [json]} -> decode_or_unavailable(json)
        {:error, _} -> {:error, :store_unavailable}
      end
    else
      Store.fetch(server, @tombstone_table, run_id)
    end
  end

  def list_abort_tombstones(server \\ Store) do
    if CoreDB.default_db?(server) do
      case CoreDB.query_all("SELECT run_id, tombstone_json FROM router_abort_tombstones") do
        {:ok, rows} ->
          case decode_pair_rows(rows, []) do
            {:ok, decoded} -> decoded
            {:error, _} -> []
          end

        {:error, _} ->
          []
      end
    else
      Store.list(server, @tombstone_table)
    end
  end

  def put_abort_tombstone(server \\ Store, run_id, tombstone) do
    if CoreDB.default_db?(server) do
      now = System.system_time(:millisecond)
      expires_at_ms = tombstone_expires_at(tombstone)
      json = CoreDB.encode_json!(tombstone)

      CoreDB.write_durable(fn conn ->
        Sqlite.exec(
          conn,
          """
          INSERT INTO router_abort_tombstones
            (run_id, tombstone_json, version, updated_at_ms, expires_at_ms)
          VALUES (?1, ?2, 1, ?3, ?4)
          ON CONFLICT(run_id) DO UPDATE SET
            tombstone_json = excluded.tombstone_json,
            version = router_abort_tombstones.version + 1,
            updated_at_ms = excluded.updated_at_ms,
            expires_at_ms = excluded.expires_at_ms
          """,
          [run_id, json, now, expires_at_ms]
        )
      end)
    else
      Store.put(server, @tombstone_table, run_id, tombstone, durable: true)
    end
  end

  def cas_abort_tombstone(server \\ Store, run_id, expected, replacement) do
    if CoreDB.default_db?(server) do
      now = System.system_time(:millisecond)
      expires_at_ms = tombstone_expires_at(replacement)
      json = CoreDB.encode_json!(replacement)

      CoreDB.write_durable(fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT tombstone_json, version FROM router_abort_tombstones WHERE run_id = ?1",
               [run_id]
             ) do
          {:ok, [stored_json, version]} ->
            with {:ok, current} <- CoreDB.decode_json(stored_json),
                 true <- current == expected do
              case Sqlite.exec_changes(
                     conn,
                     """
                     UPDATE router_abort_tombstones
                     SET tombstone_json = ?1,
                         version = version + 1,
                         updated_at_ms = ?2,
                         expires_at_ms = ?3
                     WHERE run_id = ?4 AND version = ?5
                     """,
                     [json, now, expires_at_ms, run_id, version]
                   ) do
                {:ok, 1} -> :ok
                {:ok, 0} -> {:error, :mismatch}
                {:error, reason} -> {:error, reason}
              end
            else
              false -> {:error, :mismatch}
              {:error, _} -> {:error, :outcome_unknown}
            end

          {:ok, nil} ->
            {:error, :mismatch}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    else
      Store.compare_and_swap(server, @tombstone_table, run_id, expected, replacement,
        durable: true
      )
    end
  end

  def delete_abort_tombstone(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      CoreDB.exec("DELETE FROM router_abort_tombstones WHERE run_id = ?1", [run_id])
    else
      Store.delete(server, @tombstone_table, run_id)
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  defp admission_columns(entry) when is_map(entry) do
    scope = MapHelpers.get_key(entry, :scope)

    session_key =
      case scope do
        %{} -> MapHelpers.get_key(scope, :session_key)
        _ -> nil
      end

    session_key = if is_binary(session_key), do: session_key, else: nil

    state =
      case MapHelpers.get_key(entry, :state) do
        s when is_binary(s) -> s
        s when is_atom(s) and not is_nil(s) -> Atom.to_string(s)
        _ -> "unknown"
      end

    terminal = if MapHelpers.get_key(entry, :terminal) == true, do: 1, else: 0
    {session_key, state, terminal}
  end

  defp tombstone_expires_at(tombstone) when is_map(tombstone) do
    case MapHelpers.get_key(tombstone, :expires_at_ms) do
      ts when is_integer(ts) -> ts
      _ -> nil
    end
  end

  defp tombstone_expires_at(_), do: nil

  defp decode_or_unavailable(json) do
    case CoreDB.decode_json(json) do
      {:ok, value} -> {:ok, value}
      _ -> {:error, :store_unavailable}
    end
  end

  defp decode_pair_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_pair_rows([[run_id, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, value} -> decode_pair_rows(rest, [{run_id, value} | acc])
      _ -> {:error, :store_unavailable}
    end
  end
end
