defmodule CodingAgent.RunGraphServer do
  @moduledoc """
  GenServer that owns the RunGraph ETS read mirror and persists run graph state
  to `LemonRuntime.DB` (`coding_run_graph`).

  ## Restart Semantics

  On an unexpected crash restart within a live runtime, the restarted owner
  reloads rows from `coding_run_graph` unchanged: queued and running runs keep
  their status and their workers' later transitions are accepted.

  On a boot (first start, application restart, or a clean owner stop), loaded
  `:queued` and `:running` rows become `:lost` with `:lost_on_restart`, and
  that outcome is durably persisted so waiting joins return instead of hanging.

  ## Serialized Writes

  All state-mutating operations are serialized through this GenServer's
  mailbox to guarantee atomic read-modify-write semantics. Read operations go
  directly to ETS (`:public` table with `read_concurrency: true`).

  ## State Change Notifications

  On every status change, a `{:run_graph, :state_changed, run_id}` message
  is broadcast via `LemonCore.Bus` to the topic `"run_graph:<run_id>"`.

  ## Startup Readiness

  SQLite loading completes synchronously in `init/1`. `start_link/1` does not
  return, and no call can observe or mutate the ETS table, until the persisted
  snapshot has been loaded and boot normalization has been persisted.
  """

  use GenServer

  require Logger

  alias CodingAgent.{ExpiryIndex, RunGraph, RuntimeTables, StoreCodec}
  alias LemonCore.Sqlite
  alias LemonRuntime.DB

  @table :coding_agent_run_graph
  @default_ttl_seconds 86_400
  @default_stale_ttl_seconds 604_800
  @default_cleanup_interval_seconds 300

  @upsert_sql """
  INSERT INTO coding_run_graph (
    run_id, parent_run_id, status, record_json, updated_at_ms, expires_at_ms
  ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
  ON CONFLICT(run_id) DO UPDATE SET
    parent_run_id = excluded.parent_run_id,
    status = excluded.status,
    record_json = excluded.record_json,
    updated_at_ms = excluded.updated_at_ms,
    expires_at_ms = excluded.expires_at_ms
  """

  # Client API

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the ETS table name for direct access by RunGraph API."
  def table_name, do: @table

  @doc "Ensure the table is initialized. Called by RunGraph API functions."
  def ensure_table(server \\ __MODULE__) do
    GenServer.call(server, :ensure_table, 5_000)
  end

  @doc "Atomically update a run record through the GenServer."
  @spec atomic_update(RunGraph.run_id(), (map() -> map()), GenServer.server()) :: :ok
  def atomic_update(run_id, update_fn, server \\ __MODULE__) do
    GenServer.call(server, {:atomic_update, run_id, update_fn}, 10_000)
  end

  @doc "Atomically modify a run and return an operation-specific reply."
  @spec atomic_modify(
          RunGraph.run_id(),
          (map() -> {:ok, map(), term()} | {:error, term()}),
          GenServer.server()
        ) :: term() | {:error, term()}
  def atomic_modify(run_id, modify_fn, server \\ __MODULE__) do
    GenServer.call(server, {:atomic_modify, run_id, modify_fn}, 10_000)
  end

  @doc "Atomically transition a run to a new status with monotonic enforcement."
  @spec atomic_transition(RunGraph.run_id(), atom(), (map() -> map()), GenServer.server()) ::
          :ok | {:error, :invalid_transition}
  def atomic_transition(run_id, target_status, update_fn, server \\ __MODULE__) do
    GenServer.call(server, {:atomic_transition, run_id, target_status, update_fn}, 10_000)
  end

  @doc "Insert or update a record directly."
  @spec insert_record(RunGraph.run_id(), map(), GenServer.server()) :: :ok
  def insert_record(run_id, record, server \\ __MODULE__) do
    GenServer.call(server, {:insert_record, run_id, record}, 10_000)
  end

  @doc "Delete a run from both ETS and SQLite."
  @spec delete_run(RunGraph.run_id(), GenServer.server()) :: :ok
  def delete_run(run_id, server \\ __MODULE__) do
    GenServer.call(server, {:delete_run, run_id}, 10_000)
  end

  @doc "Clear all runs from ETS and SQLite."
  def clear(server \\ __MODULE__) do
    GenServer.call(server, :clear, 5_000)
  end

  @doc "Get table statistics."
  def stats(server \\ __MODULE__) do
    GenServer.call(server, :stats, 5_000)
  end

  @doc "Trigger a cleanup of expired runs."
  def cleanup(server \\ __MODULE__, ttl_seconds \\ @default_ttl_seconds) do
    GenServer.call(server, {:cleanup, ttl_seconds}, 30_000)
  end

  @doc "Get storage status for debugging."
  def storage_status(server \\ __MODULE__) do
    GenServer.call(server, :storage_status, 5_000)
  end

  @doc false
  def dets_status(server \\ __MODULE__), do: storage_status(server)

  @doc "Check if durable SQLite storage is available."
  @spec storage_open?(GenServer.server()) :: boolean()
  def storage_open?(server \\ __MODULE__) do
    GenServer.call(server, :storage_open?, 5_000)
  end

  @doc false
  @spec dets_open?(GenServer.server()) :: boolean()
  def dets_open?(server \\ __MODULE__), do: storage_open?(server)

  # Server Callbacks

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
    before_load = Keyword.get(opts, :before_load)
    reclaimed? = crash_restarted?(table)

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    end

    state = %{
      table: table,
      db: db,
      before_load: before_load,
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

  def handle_call({:atomic_update, run_id, update_fn}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, run_id) do
      [{^run_id, record}] ->
        updated =
          record
          |> update_fn.()
          |> Map.put(:updated_at, System.system_time(:second))

        do_insert_record(state, run_id, updated)

        status_changed? = Map.get(record, :status) != Map.get(updated, :status)
        event = if(status_changed?, do: :status_changed, else: :updated)
        broadcast_state_change(run_id, updated, event)

        {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:atomic_modify, run_id, modify_fn}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, run_id) do
      [{^run_id, record}] ->
        case modify_fn.(record) do
          {:ok, updated_record, reply} ->
            updated = Map.put(updated_record, :updated_at, System.system_time(:second))
            do_insert_record(state, run_id, updated)

            status_changed? = Map.get(record, :status) != Map.get(updated, :status)
            event = if(status_changed?, do: :status_changed, else: :updated)
            broadcast_state_change(run_id, updated, event)
            {:reply, reply, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:atomic_transition, run_id, target_status, update_fn}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, run_id) do
      [{^run_id, record}] ->
        current_status = Map.get(record, :status, :queued)

        if RunGraph.valid_transition?(current_status, target_status) do
          updated =
            record
            |> update_fn.()
            |> Map.put(:updated_at, System.system_time(:second))

          do_insert_record(state, run_id, updated)
          broadcast_state_change(run_id, updated, :status_changed)
          {:reply, :ok, state}
        else
          {:reply, {:error, :invalid_transition}, state}
        end

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:insert_record, run_id, record}, _from, state) do
    state = ensure_tables(state)
    do_insert_record(state, run_id, record)
    {:reply, :ok, state}
  end

  def handle_call({:delete_run, run_id}, _from, state) do
    state = ensure_tables(state)
    delete_row(state, run_id)
    {:reply, :ok, state}
  end

  def handle_call(:clear, _from, state) do
    state = ensure_tables(state)
    :ets.delete_all_objects(state.table)
    ExpiryIndex.clear(state.expiry_index)
    if db_writable?(state.db), do: _ = DB.exec(state.db, "DELETE FROM coding_run_graph", [])
    {:reply, :ok, state}
  end

  def handle_call(:stats, _from, state) do
    state = ensure_tables(state)

    stats =
      if state.ets_initialized do
        info = :ets.info(state.table)

        %{
          size: info[:size] || 0,
          memory: info[:memory] || 0,
          initialized: true
        }
      else
        %{initialized: false}
      end

    {:reply, stats, state}
  end

  def handle_call({:cleanup, ttl_seconds}, _from, state) do
    state = ensure_tables(state)
    deleted_count = do_cleanup(state, ttl_seconds)
    {:reply, {:ok, deleted_count}, state}
  end

  def handle_call(:storage_status, _from, state) do
    {:reply, build_status(state), state}
  end

  def handle_call(:storage_open?, _from, state) do
    {:reply, db_writable?(state.db), state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    state = ensure_tables(state)
    _ = do_cleanup(state, ttl_seconds())
    schedule_cleanup()
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  # Private Functions

  defp ensure_tables(state) do
    available? = db_available?(state.db)

    if available? and not state.loaded_from_storage do
      load_from_storage(%{state | storage_initialized: true})
    else
      %{state | storage_initialized: available?}
    end
  end

  defp load_from_storage(state) do
    if is_function(state.before_load, 0), do: state.before_load.()

    case DB.query_all(state.db, "SELECT run_id, record_json FROM coding_run_graph", []) do
      {:ok, rows} ->
        normalized_for_persist =
          Enum.reduce(rows, [], fn [run_id, record_json], persist_acc ->
            case StoreCodec.decode(record_json) do
              {:ok, record} when is_map(record) ->
                {^run_id, final_record} =
                  if state.reclaimed,
                    do: {run_id, record},
                    else: normalize_row({run_id, record}, state)

                put_mirror(state, run_id, final_record)

                if not state.reclaimed and
                     final_record[:status] == :lost and
                     final_record[:error] == :lost_on_restart do
                  [{run_id, final_record} | persist_acc]
                else
                  persist_acc
                end

              _ ->
                persist_acc
            end
          end)

        if normalized_for_persist != [] and db_writable?(state.db) do
          _ =
            DB.write_durable(state.db, fn conn ->
              Enum.reduce_while(normalized_for_persist, :ok, fn {id, rec}, :ok ->
                case Sqlite.exec(conn, @upsert_sql, row_params(id, rec)) do
                  :ok -> {:cont, :ok}
                  {:error, _} = err -> {:halt, err}
                end
              end)
            end)
        end

        %{state | storage_initialized: true, loaded_from_storage: true}

      {:error, reason} ->
        Logger.warning("RunGraphServer load failed: #{inspect(reason)}")
        %{state | storage_initialized: false, loaded_from_storage: false}
    end
  end

  defp do_insert_record(state, run_id, record) do
    put_mirror(state, run_id, record)

    if db_writable?(state.db) do
      :ok = DB.exec(state.db, @upsert_sql, row_params(run_id, record))
    end

    :ok
  end

  defp put_mirror(state, run_id, record) do
    :ets.insert(state.table, {run_id, record})
    ExpiryIndex.put(state.expiry_index, run_id, expiry_timestamp({run_id, record}))
    :ok
  end

  defp row_params(run_id, record) do
    now_ms = System.system_time(:millisecond)

    expires_at_ms =
      case expiry_timestamp({run_id, record}) do
        ts when is_integer(ts) -> ts + ttl_seconds() * 1_000
        nil -> nil
      end

    [
      run_id,
      get_record_field(record, :parent),
      StoreCodec.status_string(record[:status], "queued"),
      StoreCodec.encode!(record),
      StoreCodec.seconds_to_ms(record[:updated_at], now_ms),
      expires_at_ms
    ]
  end

  defp delete_row(state, run_id) do
    :ets.delete(state.table, run_id)
    ExpiryIndex.delete(state.expiry_index, run_id)

    if db_writable?(state.db) do
      :ok = DB.exec(state.db, "DELETE FROM coding_run_graph WHERE run_id = ?1", [run_id])
    end

    :ok
  end

  defp do_cleanup(state, ttl_secs) do
    cutoff = System.system_time(:millisecond) - ttl_secs * 1_000
    ids = ExpiryIndex.expired_ids(state.expiry_index, cutoff)
    Enum.count(ids, fn id -> expire_run(state, id) == :ok end)
  end

  defp schedule_cleanup do
    interval =
      Application.get_env(
        :coding_agent,
        :run_graph_cleanup_interval_seconds,
        @default_cleanup_interval_seconds
      )

    Process.send_after(self(), :cleanup, interval * 1_000)
  end

  defp broadcast_state_change(run_id, record, event) do
    try do
      LemonCore.Bus.broadcast(
        "run_graph:#{run_id}",
        {:run_graph, :state_changed, run_id}
      )

      payload = %{
        run_id: run_id,
        parent_run_id: get_record_field(record, :parent),
        session_key: get_record_field(record, :session_key),
        status: get_record_field(record, :status),
        event: event,
        timestamp_ms: System.system_time(:millisecond)
      }

      meta = %{
        run_id: run_id,
        parent_run_id: get_record_field(record, :parent),
        session_key: get_record_field(record, :session_key)
      }

      event_message = LemonCore.Event.new(:run_graph_changed, payload, meta)
      LemonCore.Bus.broadcast("run:#{run_id}", event_message)

      parent_run_id = get_record_field(record, :parent)

      if is_binary(parent_run_id) and parent_run_id != run_id do
        LemonCore.Bus.broadcast("run:#{parent_run_id}", event_message)
      end
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end

  defp get_record_field(nil, _key), do: nil

  defp get_record_field(record, key) when is_map(record) do
    cond do
      Map.has_key?(record, key) ->
        Map.get(record, key)

      is_atom(key) and Map.has_key?(record, Atom.to_string(key)) ->
        Map.get(record, Atom.to_string(key))

      true ->
        nil
    end
  rescue
    _ -> nil
  end

  defp get_record_field(_record, _key), do: nil

  # Boot only: a queued or running run's worker did not survive the restart.
  @doc false
  def normalize_row({run_id, record}, _state) do
    record =
      if RunGraph.normalize_status(record[:status]) in [:queued, :running] do
        record
        |> Map.put(:status, :lost)
        |> Map.put(:error, :lost_on_restart)
        |> Map.put(:completed_at, System.system_time(:second))
      else
        record
      end

    {run_id, record}
  end

  @doc false
  def expiry_timestamp({_id, record}) do
    if terminal?(record) do
      StoreCodec.terminal_timestamp_ms(record)
    else
      case StoreCodec.terminal_timestamp_ms(record) do
        timestamp when is_integer(timestamp) ->
          timestamp + (stale_ttl_seconds() - ttl_seconds()) * 1_000

        nil ->
          nil
      end
    end
  end

  defp terminal?(record) do
    RunGraph.normalize_status(record[:status]) in [
      :completed,
      :error,
      :lost,
      :killed,
      :cancelled
    ]
  end

  # A stale non-terminal run becomes terminal (and re-indexed as such) rather
  # than disappearing under a waiting join; only terminal rows are deleted.
  defp expire_run(state, run_id) do
    case :ets.lookup(state.table, run_id) do
      [{^run_id, record}] ->
        if terminal?(record) do
          delete_row(state, run_id)
        else
          updated =
            Map.merge(record, %{
              status: :lost,
              error: :stale,
              completed_at: System.system_time(:second),
              updated_at: System.system_time(:second)
            })

          do_insert_record(state, run_id, updated)
          broadcast_state_change(run_id, updated, :status_changed)
          :retained
        end

      [] ->
        :ok
    end
  end

  defp ttl_seconds,
    do: Application.get_env(:coding_agent, :run_graph_ttl_seconds, @default_ttl_seconds)

  defp stale_ttl_seconds,
    do:
      Application.get_env(:coding_agent, :run_graph_stale_ttl_seconds, @default_stale_ttl_seconds)

  defp build_status(state) do
    info =
      if db_available?(state.db) do
        %{backend: :sqlite, status: :open, path: DB.location(state.db)}
      else
        %{status: :not_initialized}
      end

    %{info: info, state: Map.drop(state, [:table, :expiry_index, :before_load])}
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
