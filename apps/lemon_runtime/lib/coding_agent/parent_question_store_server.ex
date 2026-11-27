defmodule CodingAgent.ParentQuestionStoreServer do
  @moduledoc """
  GenServer that owns the ParentQuestions ETS read mirror and persists requests
  to `LemonRuntime.DB` (`coding_parent_questions`).

  Waiting parent-question requests cannot be resumed after a restart because the
  child tool execution task is gone, so any `:waiting` entries loaded on boot
  are marked as `:error` with `:lost_on_restart` and persisted back to SQLite.
  Uniqueness of at most one `:waiting` request per `child_scope_id` is enforced
  both in the serialized owner and by SQLite's `idx_coding_pq_waiting_scope`
  partial unique index.
  """

  use GenServer

  require Logger

  alias CodingAgent.{ExpiryIndex, RuntimeTables, StoreCodec}
  alias LemonCore.Sqlite
  alias LemonRuntime.DB

  @table :coding_agent_parent_questions
  @default_ttl_seconds 86_400
  @default_cleanup_interval_seconds 300
  @max_events 100

  @insert_sql """
  INSERT INTO coding_parent_questions (
    request_id, child_scope_id, child_run_id, status, record_json, events_json,
    updated_at_ms, expires_at_ms
  ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
  """

  @upsert_sql """
  INSERT INTO coding_parent_questions (
    request_id, child_scope_id, child_run_id, status, record_json, events_json,
    updated_at_ms, expires_at_ms
  ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
  ON CONFLICT(request_id) DO UPDATE SET
    child_scope_id = excluded.child_scope_id,
    child_run_id = excluded.child_run_id,
    status = excluded.status,
    record_json = excluded.record_json,
    events_json = excluded.events_json,
    updated_at_ms = excluded.updated_at_ms,
    expires_at_ms = excluded.expires_at_ms
  """

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case GenServer.start_link(__MODULE__, opts, name: name) do
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  def table_name, do: @table

  def ensure_table(server \\ __MODULE__) do
    GenServer.call(server, :ensure_table, 5_000)
  end

  def cleanup(server \\ __MODULE__, ttl_seconds \\ @default_ttl_seconds) do
    GenServer.call(server, {:cleanup, ttl_seconds}, 30_000)
  end

  def clear(server \\ __MODULE__) do
    GenServer.call(server, :clear, 5_000)
  end

  @doc "Delete a single parent question record (used by test cleanup)."
  @spec delete(String.t(), GenServer.server()) :: :ok
  def delete(request_id, server \\ __MODULE__) when is_binary(request_id) do
    GenServer.call(server, {:delete, request_id}, 5_000)
  end

  @doc "Return whether durable SQLite storage is available."
  @spec storage_open?(GenServer.server()) :: boolean()
  def storage_open?(server \\ __MODULE__) do
    GenServer.call(server, :storage_open?, 5_000)
  end

  @doc "Atomically create a request when its child scope has no open request."
  @spec create(map(), GenServer.server()) :: {:ok, map()} | {:error, :already_waiting}
  def create(record, server \\ __MODULE__) when is_map(record) do
    GenServer.call(server, {:create, record}, 10_000)
  end

  @doc "Acknowledge parent enqueueing before a waiting request can release its task join."
  @spec mark_delivered(String.t(), GenServer.server()) :: :ok | {:error, :not_found}
  def mark_delivered(request_id, server \\ __MODULE__) when is_binary(request_id) do
    GenServer.call(server, {:mark_delivered, request_id}, 10_000)
  end

  @doc "Atomically transition a waiting request and return the winning record."
  @spec transition(String.t(), atom(), map(), term(), GenServer.server()) ::
          {:ok, map()} | {:error, term()}
  def transition(request_id, status, updates, authorization \\ :none, server \\ __MODULE__)
      when is_binary(request_id) and is_atom(status) and is_map(updates) do
    GenServer.call(
      server,
      {:transition, request_id, status, updates, authorization},
      10_000
    )
  end

  @doc "Atomically append a bounded lifecycle event."
  @spec append_event(String.t(), term(), GenServer.server()) :: :ok
  def append_event(request_id, event, server \\ __MODULE__) when is_binary(request_id) do
    GenServer.call(server, {:append_event, request_id, event}, 10_000)
  end

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, _} -> {:state, :redacted}
      {:message, _} -> {:message, :redacted}
      {:reason, _} -> {:reason, :redacted}
      {:log, _} -> {:log, []}
      pair -> pair
    end)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    table = Keyword.get(opts, :table, @table)
    db = Keyword.get(opts, :db, DB)
    reclaimed? = crash_restarted?(table)

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    end

    state = %{
      table: table,
      db: db,
      expiry_index: ExpiryIndex.new(),
      ets_initialized: true,
      storage_initialized: false,
      loaded_from_storage: false,
      reclaimed: reclaimed?
    }

    state = ensure_tables(state)
    mark_store_alive(table)
    schedule_cleanup()
    {:ok, state}
  end

  @impl true
  def terminate(reason, state) do
    if clean_stop?(reason) do
      clear_store_alive(state.table)
    end

    :ok
  end

  @impl true
  def handle_call(:ensure_table, _from, state) do
    state = ensure_tables(state)
    {:reply, :ok, state}
  end

  def handle_call({:create, record}, _from, state) do
    state = ensure_tables(state)
    child_scope_id = Map.fetch!(record, :child_scope_id)

    if waiting_for_child_scope?(state.table, child_scope_id) do
      {:reply, {:error, :already_waiting}, state}
    else
      request_id = Map.fetch!(record, :id)

      case insert_new_record(state, request_id, record, []) do
        :ok -> {:reply, {:ok, record}, state}
        {:error, :already_waiting} -> {:reply, {:error, :already_waiting}, state}
      end
    end
  end

  def handle_call({:mark_delivered, request_id}, _from, state) do
    state = ensure_tables(state)

    reply =
      case :ets.lookup(state.table, request_id) do
        [{^request_id, %{status: :waiting} = record, events}] ->
          updated = %{record | delivery_pending: false, updated_at: System.system_time(:second)}
          do_upsert_record(state, request_id, updated, events)

          if is_binary(updated[:child_run_id]) do
            LemonCore.Bus.broadcast(
              LemonCore.Bus.run_topic(updated.child_run_id),
              {:parent_question, :delivered, request_id}
            )
          end

          :ok

        [{^request_id, _terminal_record, _events}] ->
          :ok

        [] ->
          {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call(
        {:transition, request_id, status, updates, authorization},
        _from,
        state
      ) do
    state = ensure_tables(state)

    reply =
      case :ets.lookup(state.table, request_id) do
        [{^request_id, %{status: :waiting} = record, events}] ->
          with :ok <- authorize(record, authorization) do
            now = System.system_time(:second)

            updated =
              record
              |> Map.merge(updates)
              |> Map.put(:status, status)
              |> Map.put(:completed_at, now)
              |> Map.put(:updated_at, now)

            do_upsert_record(state, request_id, updated, events)
            {:ok, updated}
          end

        [{^request_id, record, _events}] ->
          {:error, {:invalid_status, Map.get(record, :status)}}

        _ ->
          {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call({:append_event, request_id, event}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, request_id) do
      [{^request_id, record, events}] ->
        updated_events = [event | events] |> Enum.take(@max_events)
        updated_record = Map.put(record, :updated_at, System.system_time(:second))
        do_upsert_record(state, request_id, updated_record, updated_events)

      _ ->
        :ok
    end

    {:reply, :ok, state}
  end

  def handle_call({:delete, request_id}, _from, state) do
    state = ensure_tables(state)
    delete_row(state, request_id)
    {:reply, :ok, state}
  end

  def handle_call({:cleanup, ttl_seconds}, _from, state) do
    state = ensure_tables(state)
    {:reply, {:ok, do_cleanup(state, ttl_seconds)}, state}
  end

  def handle_call(:clear, _from, state) do
    state = ensure_tables(state)
    :ets.delete_all_objects(state.table)
    ExpiryIndex.clear(state.expiry_index)

    if db_writable?(state.db),
      do: _ = DB.exec(state.db, "DELETE FROM coding_parent_questions", [])

    {:reply, :ok, state}
  end

  def handle_call(:storage_open?, _from, state) do
    {:reply, db_writable?(state.db), state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    state = ensure_tables(state)

    ttl =
      Application.get_env(:coding_agent, :parent_question_store_ttl_seconds, @default_ttl_seconds)

    _ = do_cleanup(state, ttl)
    schedule_cleanup()
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  defp ensure_tables(state) do
    available? = db_available?(state.db)

    if available? and not state.loaded_from_storage do
      load_from_storage(%{state | storage_initialized: true})
    else
      %{state | storage_initialized: available?}
    end
  end

  defp load_from_storage(state) do
    case DB.query_all(
           state.db,
           "SELECT request_id, record_json, events_json FROM coding_parent_questions",
           []
         ) do
      {:ok, rows} ->
        normalized_for_persist =
          Enum.reduce(rows, [], fn [request_id, record_json, events_json], persist_acc ->
            with {:ok, record} <- StoreCodec.decode(record_json),
                 {:ok, events} <- StoreCodec.decode(events_json),
                 true <- is_map(record) and is_list(events) do
              {^request_id, final_record, final_events} =
                if state.reclaimed,
                  do: {request_id, record, events},
                  else: normalize_row({request_id, record, events}, state)

              put_mirror(state, request_id, final_record, final_events)

              if not state.reclaimed and record[:status] == :waiting do
                [{request_id, final_record, final_events} | persist_acc]
              else
                persist_acc
              end
            else
              _ -> persist_acc
            end
          end)

        if normalized_for_persist != [] and db_writable?(state.db) do
          _ =
            DB.write_durable(state.db, fn conn ->
              Enum.reduce_while(normalized_for_persist, :ok, fn {id, rec, evs}, :ok ->
                case Sqlite.exec(conn, @upsert_sql, row_params(id, rec, evs)) do
                  :ok -> {:cont, :ok}
                  {:error, _} = err -> {:halt, err}
                end
              end)
            end)
        end

        %{state | storage_initialized: true, loaded_from_storage: true}

      {:error, reason} ->
        Logger.warning("ParentQuestionStoreServer load failed: #{inspect(reason)}")
        %{state | storage_initialized: false, loaded_from_storage: false}
    end
  end

  @doc false
  def normalize_row({request_id, record, events}, _state) do
    record =
      if record[:status] == :waiting do
        record
        |> Map.put(:status, :error)
        |> Map.put(:error, :lost_on_restart)
        |> Map.put(:completed_at, System.system_time(:second))
      else
        record
      end

    {request_id, record, events}
  end

  defp waiting_for_child_scope?(table, child_scope_id) do
    :ets.foldl(
      fn
        {_id, %{child_scope_id: ^child_scope_id, status: :waiting}, _events}, _acc -> true
        _entry, acc -> acc
      end,
      false,
      table
    )
  end

  defp insert_new_record(state, request_id, record, events) do
    if db_writable?(state.db) do
      case DB.exec(state.db, @insert_sql, row_params(request_id, record, events)) do
        :ok ->
          put_mirror(state, request_id, record, events)
          :ok

        {:error, reason} ->
          if unique_waiting_constraint?(reason) do
            {:error, :already_waiting}
          else
            raise "failed to insert parent question: #{inspect(reason)}"
          end
      end
    else
      put_mirror(state, request_id, record, events)
      :ok
    end
  end

  defp do_upsert_record(state, request_id, record, events) do
    put_mirror(state, request_id, record, events)

    if db_writable?(state.db) do
      :ok = DB.exec(state.db, @upsert_sql, row_params(request_id, record, events))
    end

    :ok
  end

  defp put_mirror(state, request_id, record, events) do
    :ets.insert(state.table, {request_id, record, events})

    ExpiryIndex.put(
      state.expiry_index,
      request_id,
      expiry_timestamp({request_id, record, events})
    )

    :ok
  end

  defp row_params(request_id, record, events) do
    now_ms = System.system_time(:millisecond)

    ttl_seconds =
      Application.get_env(:coding_agent, :parent_question_store_ttl_seconds, @default_ttl_seconds)

    expires_at_ms =
      case expiry_timestamp({request_id, record, events}) do
        ts when is_integer(ts) -> ts + ttl_seconds * 1_000
        nil -> nil
      end

    [
      request_id,
      record[:child_scope_id] || "",
      record[:child_run_id],
      StoreCodec.status_string(record[:status], "waiting"),
      StoreCodec.encode!(record),
      StoreCodec.encode!(events),
      StoreCodec.seconds_to_ms(record[:updated_at], now_ms),
      expires_at_ms
    ]
  end

  defp unique_waiting_constraint?(reason) when is_binary(reason) do
    String.contains?(reason, "UNIQUE constraint failed")
  end

  defp unique_waiting_constraint?(reason),
    do: String.contains?(inspect(reason), "UNIQUE constraint failed")

  defp delete_row(state, request_id) do
    :ets.delete(state.table, request_id)
    ExpiryIndex.delete(state.expiry_index, request_id)

    if db_writable?(state.db) do
      :ok =
        DB.exec(state.db, "DELETE FROM coding_parent_questions WHERE request_id = ?1", [
          request_id
        ])
    end

    :ok
  end

  defp do_cleanup(state, ttl_seconds) do
    cutoff = System.system_time(:millisecond) - ttl_seconds * 1_000
    ids = ExpiryIndex.expired_ids(state.expiry_index, cutoff)
    Enum.count(ids, fn id -> delete_row(state, id) == :ok end)
  end

  defp schedule_cleanup do
    interval =
      Application.get_env(
        :coding_agent,
        :parent_question_store_cleanup_interval_seconds,
        @default_cleanup_interval_seconds
      )

    Process.send_after(self(), :cleanup, interval * 1_000)
  end

  defp authorize(_record, :none), do: :ok

  defp authorize(record, {:parent, session_key, agent_id}) do
    if non_empty_binary?(session_key) and non_empty_binary?(agent_id) and
         session_key == Map.get(record, :parent_session_key) and
         agent_id == Map.get(record, :parent_agent_id) do
      :ok
    else
      {:error, :wrong_parent}
    end
  end

  defp authorize(_record, _authorization), do: {:error, :wrong_parent}

  defp non_empty_binary?(value), do: is_binary(value) and String.trim(value) != ""

  @doc false
  def expiry_timestamp({_id, record, _events}) do
    if record[:status] in [:answered, :timed_out, :cancelled, :error],
      do: StoreCodec.terminal_timestamp_ms(record)
  end

  defp db_available?(db) do
    not is_nil(GenServer.whereis(db))
  rescue
    _ -> false
  end

  defp db_writable?(db) do
    db_available?(db) and DB.write_access(db) == :ok
  catch
    :exit, _ -> false
  end

  defp crash_restarted?(table) do
    RuntimeTables.available?() and
      :ets.member(:coding_agent_runtime_cache, {:store_alive, table})
  rescue
    ArgumentError -> false
  end

  defp mark_store_alive(table) do
    if RuntimeTables.available?() do
      RuntimeTables.fetch({:store_alive, table}, fn -> true end)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp clear_store_alive(table) do
    if RuntimeTables.available?() do
      RuntimeTables.delete({:store_alive, table})
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp clean_stop?(reason),
    do: reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)
end
