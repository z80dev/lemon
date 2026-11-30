defmodule LemonCore.RunHistoryStore do
  @moduledoc """
  Durable run-history store backed by the `run_history` table in `LemonRuntime.DB`.

  Eliminates the legacy separate `run_history.sqlite3` database file so run
  finalization, session index updates, and backups all share the unified
  `lemon.sqlite3` WAL database. Retention sweeps are registered directly with
  `LemonRuntime.DB.register_sweep/2`.

  ## Configuration

      config :lemon_runtime, LemonCore.RunHistoryStore,
        retention_ms: 7 * 24 * 3600_000,   # 7 days (default)
        max_per_session: 50                 # keep at most N entries per session_key

  ## Instances

  The store is named (default `LemonCore.RunHistoryStore`) and every public
  function takes an optional leading server argument. Additional isolated
  instances may pass `db: sqlite_server` (or `path: dir` in tests to start an
  isolated `LemonCore.Sqlite.Server` under `lemon_history_*.sqlite3`, never
  `run_history.sqlite3`).
  """

  use GenServer
  require Logger

  alias LemonCore.Sqlite
  alias LemonCore.Sqlite.Server, as: SqliteServer
  alias LemonRuntime.{CoreDB, DB}
  alias LemonRuntime.DB.Migrations
  alias LemonRuntime.DB.Safe, as: SafeDB

  @default_retention_ms 7 * 24 * 60 * 60 * 1000
  @default_max_per_session 50
  @compact_history_answer_bytes 16_000
  @compact_history_prompt_bytes 8_000

  @put_sql """
  INSERT INTO run_history (session_key, started_at_ms, run_id, summary_json, events_json)
  VALUES (?1, ?2, ?3, ?4, ?5)
  ON CONFLICT(session_key, started_at_ms, run_id) DO UPDATE SET
    summary_json = excluded.summary_json,
    events_json = excluded.events_json
  """

  @get_by_session_sql """
  SELECT run_id, summary_json, events_json
  FROM run_history
  WHERE session_key = ?1
  ORDER BY started_at_ms DESC
  LIMIT ?2
  """

  @delete_by_session_sql "DELETE FROM run_history WHERE session_key = ?1"
  @count_by_session_sql "SELECT COUNT(*) FROM run_history WHERE session_key = ?1"
  @sweep_sql "DELETE FROM run_history WHERE started_at_ms < ?1"

  @trim_session_sql """
  DELETE FROM run_history
  WHERE rowid IN (
    SELECT rowid FROM run_history
    WHERE session_key = ?1
    ORDER BY started_at_ms ASC
    LIMIT ?2
  )
  """

  # -- Public API ----------------------------------------------------------

  @typedoc "A running run-history store: its registered name or its pid."
  @type server :: atom() | pid()

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)

    unless is_atom(name) and not is_nil(name) do
      raise ArgumentError,
            "LemonCore.RunHistoryStore :name must be an atom, got: #{inspect(name)}"
    end

    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "Store a run history entry."
  @spec put(server(), String.t(), integer(), String.t() | reference(), map()) :: :ok
  def put(server \\ __MODULE__, session_key, started_at_ms, run_id, data) do
    GenServer.cast(server, {:put, session_key, started_at_ms, run_id, data})
  end

  @doc """
  `LemonCore.Store` finalize-run hook: persist the finalized run's history.
  """
  @spec handle_finalize_run(map()) :: :ok | {:error, term()}
  def handle_finalize_run(event), do: handle_finalize_run(__MODULE__, event)

  @spec handle_finalize_run(server(), map()) :: :ok | {:error, term()}
  def handle_finalize_run(server, %{
        run_id: run_id,
        session_key: session_key,
        started_at: started_at,
        record: record,
        summary: summary
      })
      when is_binary(session_key) and session_key != "" do
    data = %{
      events: Map.get(record, :events, []),
      summary: summary,
      session_key: session_key,
      run_id: run_id,
      started_at: started_at
    }

    GenServer.call(server, {:put, session_key, started_at, run_id, data})
  end

  def handle_finalize_run(_server, _event), do: :ok

  @doc """
  Fetch the most recent `limit` history entries for a session.

  Returns `[{run_id, data}, ...]` sorted by recency (newest first).
  """
  @spec get(String.t(), keyword()) :: [{term(), map()}]
  def get(session_key, opts \\ []), do: get(__MODULE__, session_key, opts)

  @spec get(server(), String.t(), keyword()) :: [{term(), map()}]
  def get(server, session_key, opts) do
    case fetch(server, session_key, Keyword.put_new(opts, :limit, 10)) do
      {:ok, rows} -> rows
      {:error, _reason} -> []
    end
  end

  @doc """
  Read retained history without confusing an unavailable owner, a failed
  SQLite read, or an undecodable row with an empty session.

  Returns `{:ok, rows}` (newest first, default limit 50) or `{:error, reason}`
  where reason is `:unavailable`, `:corrupt_history` or `:history_read_failed`.
  """
  @spec fetch(String.t(), keyword()) :: {:ok, [{term(), map()}]} | {:error, atom()}
  def fetch(session_key, opts \\ []), do: fetch(__MODULE__, session_key, opts)

  @spec fetch(server(), String.t(), keyword()) :: {:ok, [{term(), map()}]} | {:error, atom()}
  def fetch(server, session_key, opts) do
    case GenServer.call(server, {:get, session_key, Keyword.get(opts, :limit, 50)}, 5_000) do
      {:ok, rows} when is_list(rows) -> {:ok, rows}
      {:error, reason} when reason in [:corrupt_history, :history_read_failed] -> {:error, reason}
      _unexpected -> {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Count retained history rows for a session without confusing an unavailable
  owner or a failed SQLite read with an empty session.
  """
  @spec fetch_count(String.t()) ::
          {:ok, non_neg_integer()} | {:error, :history_read_failed | :unavailable}
  def fetch_count(session_key), do: fetch_count(__MODULE__, session_key)

  @spec fetch_count(server(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, :history_read_failed | :unavailable}
  def fetch_count(server, session_key) do
    case GenServer.call(server, {:count, session_key}, 5_000) do
      {:ok, count} when is_integer(count) and count >= 0 -> {:ok, count}
      {:error, :history_read_failed} -> {:error, :history_read_failed}
      _unexpected -> {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Delete all history for a session and confirm, at the owner, that none remains.
  """
  @spec delete_session(server(), String.t()) ::
          :ok | {:error, :history_delete_failed | :history_retained | :unavailable}
  def delete_session(server \\ __MODULE__, session_key) do
    case GenServer.call(server, {:delete_session, session_key}, 5_000) do
      :ok ->
        :ok

      {:error, reason} when reason in [:history_delete_failed, :history_retained] ->
        {:error, reason}

      _unexpected ->
        {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "List all entries (for migration/debug). Expensive — avoid in production hot paths."
  @spec list_all(server()) :: [{term(), map()}]
  def list_all(server \\ __MODULE__) do
    GenServer.call(server, :list_all, 30_000)
  catch
    :exit, _ -> []
  end

  # -- GenServer callbacks -------------------------------------------------

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    config =
      :lemon_runtime
      |> Application.get_env(name, [])
      |> Keyword.merge(Keyword.take(opts, [:db, :path, :retention_ms, :max_per_session]))

    retention_ms = Keyword.get(config, :retention_ms, @default_retention_ms)
    max_per_session = Keyword.get(config, :max_per_session, @default_max_per_session)

    case init_db_handle(name, opts, config) do
      {:ok, db, owns_db?, path} ->
        sweep_fun = fn conn, now_ms ->
          Sqlite.exec(conn, @sweep_sql, [now_ms - retention_ms])
        end

        CoreDB.register_sweep({:run_history, name}, sweep_fun, db)

        {:ok,
         %{
           name: name,
           db: db,
           owns_db?: owns_db?,
           path: path,
           retention_ms: retention_ms,
           max_per_session: max_per_session
         }}

      {:error, reason} ->
        Logger.error("[RunHistoryStore] init failed: #{inspect(reason)}")
        {:stop, {:init_failed, reason}}
    end
  end

  @impl true
  def handle_cast({:put, session_key, started_at_ms, run_id, data}, state) do
    _ = persist_history(state, session_key, started_at_ms, run_id, data)
    {:noreply, state}
  end

  @impl true
  def handle_call({:put, session_key, started_at_ms, run_id, data}, _from, state) do
    {:reply, persist_history(state, session_key, started_at_ms, run_id, data), state}
  end

  def handle_call({:delete_session, session_key}, _from, state) do
    result =
      case safe_db_transaction(state.db, fn conn ->
             with :ok <- Sqlite.exec(conn, @delete_by_session_sql, [session_key]),
                  {:ok, [0]} <- Sqlite.query_one(conn, @count_by_session_sql, [session_key]) do
               :ok
             else
               {:ok, [_retained]} ->
                 Logger.warning("[RunHistoryStore] delete_session left rows behind")
                 {:error, :history_retained}

               err ->
                 Logger.warning(
                   "[RunHistoryStore] delete_session failed: #{inspect(error_tag(err))}"
                 )

                 {:error, :history_delete_failed}
             end
           end) do
        :ok -> :ok
        {:error, :history_retained} -> {:error, :history_retained}
        _ -> {:error, :history_delete_failed}
      end

    {:reply, result, state}
  end

  def handle_call({:count, session_key}, _from, state) do
    result =
      case safe_db_query_one(state.db, @count_by_session_sql, [session_key]) do
        {:ok, [count]} when is_integer(count) and count >= 0 ->
          {:ok, count}

        err ->
          Logger.warning("[RunHistoryStore] count failed: #{inspect(error_tag(err))}")
          {:error, :history_read_failed}
      end

    {:reply, result, state}
  end

  def handle_call({:get, session_key, limit}, _from, state) do
    result =
      case safe_db_query_all(state.db, @get_by_session_sql, [session_key, limit]) do
        {:ok, rows} ->
          decode_rows(rows, [])

        err ->
          Logger.warning("[RunHistoryStore] get failed: #{inspect(error_tag(err))}")
          {:error, :history_read_failed}
      end

    {:reply, result, state}
  end

  def handle_call(:list_all, _from, state) do
    result =
      case safe_db_query_all(
             state.db,
             "SELECT session_key, started_at_ms, run_id, summary_json, events_json FROM run_history",
             []
           ) do
        {:ok, rows} ->
          Enum.flat_map(rows, fn [session_key, started_at_ms, run_id, summary_json, events_json] ->
            case decode_row(summary_json, events_json) do
              {:ok, data} -> [{{session_key, started_at_ms, run_id}, data}]
              {:error, _} -> []
            end
          end)

        _ ->
          []
      end

    {:reply, result, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    cutoff = System.system_time(:millisecond) - state.retention_ms
    _ = safe_db_exec(state.db, @sweep_sql, [cutoff])
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{owns_db?: true, db: pid}) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # -- Private helpers -----------------------------------------------------

  defp init_db_handle(name, opts, config) do
    cond do
      Keyword.has_key?(opts, :db) ->
        db = Keyword.fetch!(opts, :db)
        {:ok, db, false, safe_location(db)}

      Keyword.has_key?(opts, :path) ->
        start_isolated_db(name, Keyword.fetch!(opts, :path))

      Keyword.has_key?(config, :db) ->
        db = Keyword.fetch!(config, :db)
        {:ok, db, false, safe_location(db)}

      true ->
        {:ok, DB, false, safe_location(DB)}
    end
  end

  defp start_isolated_db(name, raw_path) do
    path =
      if Sqlite.memory_path?(raw_path) do
        :memory
      else
        dir = LemonCore.Paths.store_dir(raw_path)
        Path.join(dir, isolated_filename(name))
      end

    case SqliteServer.start_link(path: path, migrations: Migrations.all(), sweep: false) do
      {:ok, pid} -> {:ok, pid, true, if(path == :memory, do: nil, else: path)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp isolated_filename(name) do
    suffix =
      case Atom.to_string(name) do
        "Elixir." <> rest -> rest |> String.replace(".", "_") |> Macro.underscore()
        other -> other
      end

    "lemon_history_#{suffix}.sqlite3"
  end

  defp persist_history(state, session_key, started_at_ms, run_id, data) do
    run_id_str = normalize_run_id(run_id)
    {summary_json, events_json} = encode_row(data)

    case do_put(state.db, session_key, started_at_ms, run_id_str, summary_json, events_json) do
      :ok ->
        maybe_trim_session(state, session_key)
        :ok

      {:error, reason} ->
        if blob_too_big?(reason) do
          compact = compact_history_payload(data)
          {compact_summary, compact_events} = encode_row(compact)

          Logger.warning("[RunHistoryStore] payload too large, retrying compact write")

          case do_put(
                 state.db,
                 session_key,
                 started_at_ms,
                 run_id_str,
                 compact_summary,
                 compact_events
               ) do
            :ok ->
              :ok

            {:error, r} = error ->
              Logger.error("[RunHistoryStore] compact put failed: #{inspect(r)}")
              error
          end
        else
          Logger.error("[RunHistoryStore] put failed: #{inspect(reason)}")
          {:error, reason}
        end
    end
  end

  defp do_put(db, session_key, started_at_ms, run_id_str, summary_json, events_json) do
    safe_db_exec(db, @put_sql, [
      session_key,
      started_at_ms,
      run_id_str,
      summary_json,
      events_json
    ])
  end

  defp maybe_trim_session(state, session_key) do
    case safe_db_transaction(state.db, fn conn ->
           case Sqlite.query_one(conn, @count_by_session_sql, [session_key]) do
             {:ok, [count]} when is_integer(count) and count > state.max_per_session ->
               excess = count - state.max_per_session
               Sqlite.exec(conn, @trim_session_sql, [session_key, excess])

             _ ->
               :ok
           end
         end) do
      :ok -> :ok
      err -> Logger.warning("[RunHistoryStore] trim failed: #{inspect(err)}")
    end
  end

  defp encode_row(data) when is_map(data) do
    has_events? = Map.has_key?(data, :events)
    summary_part = Map.delete(data, :events)
    events_part = if has_events?, do: Map.get(data, :events), else: :__absent__
    {CoreDB.encode_json!(summary_part), CoreDB.encode_json!(events_part)}
  end

  defp encode_row(other) do
    {CoreDB.encode_json!(other), CoreDB.encode_json!(:__absent__)}
  end

  defp decode_row(summary_json, events_json)
       when is_binary(summary_json) and is_binary(events_json) do
    with {:ok, summary_part} <- CoreDB.decode_json(summary_json),
         {:ok, events_part} <- CoreDB.decode_json(events_json) do
      case {summary_part, events_part} do
        {map, :__absent__} when is_map(map) -> {:ok, map}
        {map, events} when is_map(map) -> {:ok, Map.put(map, :events, events)}
        {other, _} -> {:ok, other}
      end
    else
      _ -> {:error, :corrupt_data}
    end
  end

  defp decode_row(_summary_json, _events_json), do: {:error, :corrupt_data}

  # One undecodable row fails the whole read: a silently shorter history is
  # indistinguishable from a session that never ran.
  defp decode_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_rows([[run_id, summary_json, events_json] | rest], acc) do
    case decode_row(summary_json, events_json) do
      {:ok, data} ->
        decode_rows(rest, [{run_id, data} | acc])

      {:error, _} ->
        Logger.warning("[RunHistoryStore] undecodable history row")
        {:error, :corrupt_history}
    end
  end

  defp safe_db_query_all(db, sql, params) do
    DB.query_all(db, sql, params)
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_db_query_one(db, sql, params) do
    DB.query_one(db, sql, params)
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_db_exec(db, sql, params) do
    DB.exec(db, sql, params)
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_db_transaction(db, fun) do
    DB.transaction(db, fun)
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_location(db) do
    DB.location(db)
  catch
    :exit, _ -> nil
  end

  defp error_tag({:error, {:sqlite_bind_failed, _}}), do: :bind_failed
  defp error_tag({:error, _reason}), do: :sqlite_error
  defp error_tag(_other), do: :unexpected_result

  defp normalize_run_id(ref) when is_reference(ref), do: inspect(ref)
  defp normalize_run_id(id) when is_binary(id), do: id
  defp normalize_run_id(id), do: inspect(id)

  defp blob_too_big?({:sqlite_bind_failed, :blob_too_big}), do: true

  defp blob_too_big?(reason) when is_binary(reason),
    do: String.contains?(String.downcase(reason), "too big")

  defp blob_too_big?(_), do: false

  defp compact_history_payload(%{} = data) do
    summary = Map.get(data, :summary)

    data
    |> Map.put(:events, [])
    |> Map.put(:summary, compact_summary(summary))
  end

  defp compact_history_payload(other), do: other

  defp compact_summary(nil), do: nil

  defp compact_summary(summary) when is_map(summary) do
    completed =
      (Map.get(summary, :completed) || Map.get(summary, "completed"))
      |> compact_completed()

    summary
    |> put_any([:completed, "completed"], completed)
    |> truncate_any([:prompt, "prompt"], @compact_history_prompt_bytes)
  end

  defp compact_summary(other), do: other

  defp compact_completed(nil), do: nil

  defp compact_completed(completed) when is_map(completed) do
    completed
    |> truncate_any([:answer, "answer"], @compact_history_answer_bytes)
    |> truncate_any([:error, "error"], @compact_history_prompt_bytes)
  end

  defp compact_completed(other), do: other

  defp put_any(map, keys, value) when is_map(map) do
    case Enum.find(keys, &Map.has_key?(map, &1)) do
      nil -> Map.put(map, hd(keys), value)
      key -> Map.put(map, key, value)
    end
  end

  defp truncate_any(map, keys, max) when is_map(map) do
    Enum.reduce(keys, map, fn key, acc ->
      case Map.get(acc, key) do
        val when is_binary(val) and byte_size(val) > max ->
          Map.put(acc, key, binary_part(val, 0, max) <> "...[truncated]")

        _ ->
          acc
      end
    end)
  end
end
