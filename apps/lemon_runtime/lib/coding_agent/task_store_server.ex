defmodule CodingAgent.TaskStoreServer do
  @moduledoc """
  GenServer that owns the TaskStore ETS read mirror and persists tasks to
  `LemonRuntime.DB` (`coding_tasks`).

  All record, event, lifecycle, and followup-suppression mutations pass
  through the server mailbox, so a mutation always reads the latest tuple and
  writes one coherent ETS + SQLite snapshot.

  ## Restart semantics

  On an unexpected crash restart within a live runtime, the restarted owner
  reloads rows from `coding_tasks` without applying boot normalization: queued
  and running tasks keep their status and their workers' later finishes are
  accepted. Followup join reservations are owner-local state, so reclaim drops
  their tokens.

  On a boot (first start, application restart, or a clean owner stop), loaded
  non-terminal tasks (`:queued`, `:running`, `:tracking_lost`, `:interrupted`)
  become `:lost` (or `:interrupted` when crash resume can continue them), and
  that outcome is durably persisted.
  """

  use GenServer

  require Logger

  alias CodingAgent.{ExpiryIndex, RuntimeTables, StoreCodec}
  alias LemonCore.Sqlite
  alias LemonRuntime.DB

  @table :coding_agent_tasks
  @default_ttl_seconds 86_400
  @default_cleanup_interval_seconds 300
  @max_events 100
  @terminal_statuses [:completed, :error, :lost, :killed, :cancelled]

  @upsert_sql """
  INSERT INTO coding_tasks (
    task_id, session_key, parent_run_id, status, record_json, events_json,
    created_at_ms, updated_at_ms, expires_at_ms
  ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
  ON CONFLICT(task_id) DO UPDATE SET
    session_key = excluded.session_key,
    parent_run_id = excluded.parent_run_id,
    status = excluded.status,
    record_json = excluded.record_json,
    events_json = excluded.events_json,
    created_at_ms = excluded.created_at_ms,
    updated_at_ms = excluded.updated_at_ms,
    expires_at_ms = excluded.expires_at_ms
  """

  # Client API

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case GenServer.start_link(__MODULE__, opts, name: name) do
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  @doc "Returns the ETS table name for direct access by TaskStore API."
  def table_name, do: @table

  @doc "Ensure the table is initialized. Called by TaskStore API functions."
  def ensure_table(server \\ __MODULE__) do
    GenServer.call(server, :ensure_table, 5_000)
  end

  @doc "Insert or replace a complete task tuple through the serialized owner."
  @spec insert_record(String.t(), map(), [term()], GenServer.server()) :: :ok
  def insert_record(task_id, record, events, server \\ __MODULE__) do
    GenServer.call(server, {:insert_record, task_id, record, events}, 10_000)
  end

  @doc "Atomically update a task record while preserving its current events."
  @spec update_record(String.t(), (map() -> map()), GenServer.server()) :: :ok
  def update_record(task_id, update_fn, server \\ __MODULE__) do
    GenServer.call(server, {:update_record, task_id, update_fn}, 10_000)
  end

  @doc "Atomically append a bounded event while preserving the current record."
  @spec append_event(String.t(), term(), GenServer.server()) :: :ok
  def append_event(task_id, event, server \\ __MODULE__) do
    GenServer.call(server, {:append_event, task_id, event}, 10_000)
  end

  @doc "Apply a monotonic, idempotent lifecycle transition."
  @spec transition(String.t(), atom(), (map() -> map()), GenServer.server()) :: :ok
  def transition(task_id, target_status, update_fn, server \\ __MODULE__) do
    GenServer.call(server, {:transition, task_id, target_status, update_fn}, 10_000)
  end

  @doc "Start another turn only on a successfully completed idle or parked child."
  def begin_agent_turn(task_id) do
    GenServer.call(__MODULE__, {:begin_agent_turn, task_id}, 10_000)
  end

  @doc "Durably checkpoint a data-only launch before the child's first prompt."
  def checkpoint_launch(task_id, session_id, descriptor) do
    GenServer.call(__MODULE__, {:checkpoint_launch, task_id, session_id, descriptor}, 10_000)
  end

  @doc "Consume one crash continuation attempt without reopening terminal results."
  def claim_restore(task_id, parent_run_id, owner) do
    GenServer.call(__MODULE__, {:claim_restore, task_id, parent_run_id, owner}, 10_000)
  end

  @doc "Atomically reserve task followups for a join owned by the calling process."
  @spec begin_auto_followup_join([String.t()], reference(), GenServer.server()) :: :ok
  def begin_auto_followup_join(task_ids, join_token, server \\ __MODULE__) do
    GenServer.call(server, {:begin_auto_followup_join, task_ids, join_token}, 10_000)
  end

  @doc "Resolve a join reservation and permanently suppress the selected task followups."
  @spec finish_auto_followup_join(
          [String.t()],
          [String.t()],
          reference(),
          GenServer.server()
        ) :: :ok
  def finish_auto_followup_join(task_ids, suppressed_task_ids, join_token, server \\ __MODULE__) do
    GenServer.call(
      server,
      {:finish_auto_followup_join, task_ids, suppressed_task_ids, join_token},
      10_000
    )
  end

  @doc "Delete a task from ETS and SQLite through the serialized owner."
  @spec delete_task(String.t(), GenServer.server()) :: :ok
  def delete_task(task_id, server \\ __MODULE__) do
    GenServer.call(server, {:delete_task, task_id}, 10_000)
  end

  @doc false
  def session_snapshot(session_key),
    do: GenServer.call(__MODULE__, {:session_snapshot, session_key})

  @doc false
  def delete_session(session_key, snapshot) do
    GenServer.call(__MODULE__, {:delete_session, session_key, snapshot}, 10_000)
  end

  @doc false
  def restore_session(session_key, snapshot) do
    GenServer.call(__MODULE__, {:restore_session, session_key, snapshot}, 10_000)
  end

  @doc "Trigger a cleanup of expired tasks."
  def cleanup(server \\ __MODULE__, ttl_seconds \\ @default_ttl_seconds) do
    GenServer.call(server, {:cleanup, ttl_seconds}, 30_000)
  end

  @doc "Clear all tasks from both ETS and SQLite."
  def clear(server \\ __MODULE__) do
    GenServer.call(server, :clear, 5_000)
  end

  @doc "Get storage status for debugging."
  def storage_status(server \\ __MODULE__) do
    GenServer.call(server, :storage_status, 5_000)
  end

  @doc false
  def dets_status(server \\ __MODULE__), do: storage_status(server)

  @doc "Return whether durable SQLite storage is available."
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
      reclaimed: reclaimed?,
      join_reservations: %{},
      join_monitor_refs: %{}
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

  def handle_call({:insert_record, task_id, record, events}, _from, state) do
    state = ensure_tables(state)
    do_insert_record(state, task_id, record, events)
    {:reply, :ok, state}
  end

  def handle_call({:update_record, task_id, update_fn}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, task_id) do
      [{^task_id, record, events}] ->
        updated =
          record
          |> update_fn.()
          |> Map.put(:updated_at, System.system_time(:second))

        do_insert_record(state, task_id, updated, events)
        {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:append_event, task_id, event}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, task_id) do
      [{^task_id, record, events}] ->
        updated_events = [event | events] |> Enum.take(@max_events)
        updated_record = Map.put(record, :updated_at, System.system_time(:second))
        do_insert_record(state, task_id, updated_record, updated_events)
        {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:transition, task_id, target_status, update_fn}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, task_id) do
      [{^task_id, record, events}] ->
        if transition_allowed?(Map.get(record, :status, :queued), target_status) do
          updated =
            record
            |> update_fn.()
            |> Map.put(:updated_at, System.system_time(:second))

          mode =
            if target_status in @terminal_statuses and
                 (is_map(record[:launch_descriptor]) or
                    (record[:orchestration_worker] == true and
                       CodingAgent.TaskRuntime.Restore.enabled?())),
               do: durable_mode(state),
               else: :write

          do_insert_record(state, task_id, updated, events, mode)
        end

        {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:checkpoint_launch, task_id, session_id, descriptor}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, task_id) do
      [{^task_id, %{status: :running} = record, events}] ->
        record =
          record
          |> Map.put(:session_id, session_id)
          |> Map.put(:launch_descriptor, descriptor)
          |> Map.put(:session_file, descriptor && descriptor.start_opts[:session_file])

        do_insert_record(state, task_id, record, events, durable_mode(state))

      _ ->
        :ok
    end

    {:reply, :ok, state}
  end

  def handle_call({:claim_restore, task_id, parent_run_id, owner}, _from, state) do
    state = ensure_tables(state)

    reply =
      case :ets.lookup(state.table, task_id) do
        [{^task_id, %{status: :interrupted, parent_run_id: ^parent_run_id} = record, events}] ->
          attempts = Map.get(record, :restart_attempt, 0)

          if CodingAgent.TaskRuntime.Restore.enabled?() and
               CodingAgent.TaskRuntime.Restore.resumable?(record[:launch_descriptor]) and
               attempts < CodingAgent.TaskRuntime.Restore.max_attempts() and
               db_writable?(state.db) do
            updated =
              record
              |> Map.drop([:error, :completed_at])
              |> Map.merge(%{
                status: :running,
                agent_state: :running,
                owner: owner,
                parent_session_id: elem(owner, 0),
                restart_attempt: attempts + 1,
                updated_at: System.system_time(:second)
              })
              |> Map.update(:agent_turn, 1, &(&1 + 1))

            do_insert_record(state, task_id, updated, events, :sync)
            {:ok, updated}
          else
            {:error, :not_resumable}
          end

        _ ->
          {:error, :not_interrupted}
      end

    {:reply, reply, state}
  end

  def handle_call({:begin_agent_turn, task_id}, _from, state) do
    state = ensure_tables(state)

    case :ets.lookup(state.table, task_id) do
      [{^task_id, %{status: :completed, agent_state: phase} = record, events}]
      when phase in [:idle, :parked] ->
        now = System.system_time(:second)

        record =
          record
          |> Map.drop([
            :result,
            :error,
            :completed_at,
            :auto_followup_suppressed_at,
            :wait_observed_at,
            :auto_followup_join_tokens
          ])
          |> Map.merge(%{
            status: :running,
            agent_state: :running,
            started_at: now,
            updated_at: now
          })
          |> Map.update(:agent_turn, 1, &(&1 + 1))

        do_insert_record(state, task_id, record, events)
        {:reply, :ok, state}

      _ ->
        {:reply, {:error, "Child cannot start another turn; read history://#{task_id}"}, state}
    end
  end

  def handle_call({:begin_auto_followup_join, task_ids, join_token}, {owner, _tag}, state) do
    state = ensure_tables(state)
    task_ids = Enum.uniq(task_ids)

    Enum.each(task_ids, fn task_id ->
      update_task_record(state, task_id, fn record ->
        tokens = Map.get(record, :auto_followup_join_tokens, [])
        Map.put(record, :auto_followup_join_tokens, Enum.uniq([join_token | tokens]))
      end)
    end)

    state = track_join_reservation(state, join_token, owner, task_ids)
    {:reply, :ok, state}
  end

  def handle_call(
        {:finish_auto_followup_join, task_ids, suppressed_task_ids, join_token},
        _from,
        state
      ) do
    state = ensure_tables(state)
    suppressed = MapSet.new(suppressed_task_ids)

    Enum.each(Enum.uniq(task_ids), fn task_id ->
      update_task_record(state, task_id, fn record ->
        current_turn? = join_token in Map.get(record, :auto_followup_join_tokens, [])
        record = remove_join_token(record, join_token)

        if current_turn? and MapSet.member?(suppressed, task_id) do
          Map.put(record, :auto_followup_suppressed_at, System.system_time(:second))
        else
          record
        end
      end)
    end)

    {:reply, :ok, release_join_reservation(state, join_token)}
  end

  def handle_call({:delete_task, task_id}, _from, state) do
    state = ensure_tables(state)
    record = :ets.lookup_element(state.table, task_id, 2, %{})
    delete_row(state, task_id)
    notify_change(task_id, record)
    {:reply, :ok, state}
  end

  def handle_call({:session_snapshot, session_key}, _from, state) do
    state = ensure_tables(state)

    {:reply, with_task_storage(state, fn -> {:ok, session_rows(state.table, session_key)} end),
     state}
  end

  def handle_call({:delete_session, session_key, snapshot}, _from, state) do
    state = ensure_tables(state)

    reply =
      with_task_storage(state, fn ->
        ids = MapSet.new(snapshot, &elem(&1, 0))
        current = session_rows(state.table, session_key)

        if Enum.all?(current, &(elem(&1, 0) in ids)) do
          result =
            DB.write_durable(state.db, fn conn ->
              Enum.reduce_while(current, :ok, fn {id, _record, _events}, :ok ->
                case Sqlite.exec(conn, "DELETE FROM coding_tasks WHERE task_id = ?1", [id]) do
                  :ok -> {:cont, :ok}
                  {:error, _} = err -> {:halt, err}
                end
              end)
            end)

          case result do
            :ok ->
              Enum.each(current, fn {id, record, _events} ->
                :ets.delete(state.table, id)
                ExpiryIndex.delete(state.expiry_index, id)
                notify_change(id, record)
              end)

              :ok

            {:error, _} ->
              {:error, :task_store_unavailable}
          end
        else
          {:error, :task_rows_changed}
        end
      end)

    {:reply, reply, state}
  end

  def handle_call({:restore_session, session_key, snapshot}, _from, state) do
    state = ensure_tables(state)

    reply =
      with_task_storage(state, fn ->
        if Enum.all?(snapshot, fn {id, _record, _events} ->
             case :ets.lookup(state.table, id) do
               [] -> true
               [{^id, %{session_key: ^session_key}, _}] -> true
               _ -> false
             end
           end) do
          to_restore = Enum.reject(snapshot, fn {id, _, _} -> :ets.member(state.table, id) end)

          result =
            DB.write_durable(state.db, fn conn ->
              Enum.reduce_while(to_restore, :ok, fn {id, record, events}, :ok ->
                case upsert_in_conn(conn, id, record, events) do
                  :ok -> {:cont, :ok}
                  {:error, _} = err -> {:halt, err}
                end
              end)
            end)

          case result do
            :ok ->
              Enum.each(to_restore, fn {id, record, events} ->
                put_mirror(state, id, record, events)
                notify_change(id, record)
              end)

              :ok

            {:error, _} ->
              {:error, :task_store_unavailable}
          end
        else
          {:error, :task_restore_conflict}
        end
      end)

    {:reply, reply, state}
  end

  def handle_call({:cleanup, ttl_seconds}, _from, state) do
    state = ensure_tables(state)
    deleted_count = do_cleanup(state, ttl_seconds)
    {:reply, {:ok, deleted_count}, state}
  end

  def handle_call(:clear, _from, state) do
    state = ensure_tables(state)
    state = release_all_join_reservations(state)
    :ets.delete_all_objects(state.table)
    ExpiryIndex.clear(state.expiry_index)
    if db_writable?(state.db), do: _ = DB.exec(state.db, "DELETE FROM coding_tasks", [])
    {:reply, :ok, state}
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
    ttl = Application.get_env(:coding_agent, :task_store_ttl_seconds, @default_ttl_seconds)
    _ = do_cleanup(state, ttl)
    schedule_cleanup()
    {:noreply, state}
  end

  def handle_info({:DOWN, monitor_ref, :process, _pid, _reason}, state) do
    case Map.pop(state.join_monitor_refs, monitor_ref) do
      {nil, _join_monitor_refs} ->
        {:noreply, state}

      {join_token, join_monitor_refs} ->
        {reservation, join_reservations} = Map.pop(state.join_reservations, join_token)

        Enum.each(reservation.task_ids, fn task_id ->
          update_task_record(state, task_id, &remove_join_token(&1, join_token))
        end)

        {:noreply,
         %{state | join_reservations: join_reservations, join_monitor_refs: join_monitor_refs}}
    end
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

    case DB.query_all(
           state.db,
           "SELECT task_id, record_json, events_json FROM coding_tasks",
           []
         ) do
      {:ok, rows} ->
        normalized_for_persist =
          Enum.reduce(rows, [], fn [task_id, record_json, events_json], persist_acc ->
            with {:ok, record} <- StoreCodec.decode(record_json),
                 {:ok, events} <- StoreCodec.decode(events_json),
                 true <- is_map(record) and is_list(events) do
              row = {task_id, record, events}

              {^task_id, final_record, final_events} =
                if state.reclaimed,
                  do: reclaim_row(row, state),
                  else: normalize_row(row, state)

              put_mirror(state, task_id, final_record, final_events)

              if not state.reclaimed and final_record[:status] in [:lost, :interrupted] do
                [{task_id, final_record, final_events} | persist_acc]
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
                case upsert_in_conn(conn, id, rec, evs) do
                  :ok -> {:cont, :ok}
                  {:error, _} = err -> {:halt, err}
                end
              end)
            end)
        end

        %{state | storage_initialized: true, loaded_from_storage: true}

      {:error, reason} ->
        Logger.warning("TaskStoreServer load failed: #{inspect(reason)}")
        %{state | storage_initialized: false, loaded_from_storage: false}
    end
  end

  # Owner crash restart only: live task state stands; join reservations died with
  # the previous owner.
  @doc false
  def reclaim_row({task_id, record, events}, _state) do
    if Map.has_key?(record, :auto_followup_join_tokens),
      do: {task_id, Map.delete(record, :auto_followup_join_tokens), events},
      else: {task_id, record, events}
  end

  # Boot only: no worker survived, so non-terminal tasks are resolved.
  @doc false
  def normalize_row({task_id, record, events}, _state) do
    record =
      record
      |> Map.delete(:auto_followup_join_tokens)
      |> then(fn record ->
        if record[:agent_state] in [:running, :idle, :parked],
          do: Map.put(record, :agent_state, :aborted),
          else: record
      end)
      |> then(fn record ->
        status = Map.get(record, :status)

        if status in [:queued, :running, :tracking_lost, :interrupted] do
          resumable? =
            status in [:running, :interrupted] and
              CodingAgent.TaskRuntime.Restore.enabled?() and
              CodingAgent.TaskRuntime.Restore.resumable?(record[:launch_descriptor]) and
              Map.get(record, :restart_attempt, 0) <
                CodingAgent.TaskRuntime.Restore.max_attempts()

          record
          |> Map.put(:status, if(resumable?, do: :interrupted, else: :lost))
          |> Map.put(:error, if(resumable?, do: :outcome_unknown, else: :lost_on_restart))
          |> Map.put(:completed_at, System.system_time(:second))
        else
          record
        end
      end)

    {task_id, record, events}
  end

  defp with_task_storage(state, fun) do
    if db_writable?(state.db), do: fun.(), else: {:error, :task_store_unavailable}
  end

  defp session_rows(table, key) do
    :ets.select(table, [{{:_, %{session_key: key}, :_}, [], [:"$_"]}])
  end

  defp do_insert_record(state, task_id, record, events, mode \\ :write) do
    if mode == :sync do
      :ok =
        DB.write_durable(state.db, fn conn ->
          upsert_in_conn(conn, task_id, record, events)
        end)
    end

    put_mirror(state, task_id, record, events)

    if mode == :write and db_writable?(state.db) do
      :ok = DB.exec(state.db, @upsert_sql, row_params(task_id, record, events))
    end

    notify_change(task_id, record)
  end

  defp put_mirror(state, task_id, record, events) do
    :ets.insert(state.table, {task_id, record, events})
    ExpiryIndex.put(state.expiry_index, task_id, expiry_timestamp({task_id, record, events}))
    :ok
  end

  defp upsert_in_conn(conn, task_id, record, events) do
    Sqlite.exec(conn, @upsert_sql, row_params(task_id, record, events))
  end

  defp row_params(task_id, record, events) do
    now_ms = System.system_time(:millisecond)
    persisted_record = Map.delete(record, :auto_followup_join_tokens)

    ttl_seconds =
      Application.get_env(:coding_agent, :task_store_ttl_seconds, @default_ttl_seconds)

    expires_at_ms =
      case expiry_timestamp({task_id, persisted_record, events}) do
        ts when is_integer(ts) -> ts + ttl_seconds * 1_000
        nil -> nil
      end

    [
      task_id,
      record[:session_key],
      record[:parent_run_id],
      StoreCodec.status_string(record[:status], "queued"),
      StoreCodec.encode!(persisted_record),
      StoreCodec.encode!(events),
      StoreCodec.seconds_to_ms(record[:inserted_at], now_ms),
      StoreCodec.seconds_to_ms(record[:updated_at], now_ms),
      expires_at_ms
    ]
  end

  defp delete_row(state, task_id) do
    :ets.delete(state.table, task_id)
    ExpiryIndex.delete(state.expiry_index, task_id)

    if db_writable?(state.db) do
      :ok = DB.exec(state.db, "DELETE FROM coding_tasks WHERE task_id = ?1", [task_id])
    end

    :ok
  end

  defp do_cleanup(state, ttl_seconds) do
    cutoff = System.system_time(:millisecond) - ttl_seconds * 1_000
    ids = ExpiryIndex.expired_ids(state.expiry_index, cutoff)

    Enum.count(ids, fn task_id ->
      record = :ets.lookup_element(state.table, task_id, 2, %{})
      :ok = delete_row(state, task_id)
      notify_change(task_id, record)
      true
    end)
  end

  defp schedule_cleanup do
    interval =
      Application.get_env(
        :coding_agent,
        :task_store_cleanup_interval_seconds,
        @default_cleanup_interval_seconds
      )

    Process.send_after(self(), :cleanup, interval * 1_000)
  end

  defp durable_mode(state), do: if(db_writable?(state.db), do: :sync, else: :write)

  defp notify_change(task_id, record) do
    LemonCore.Bus.broadcast("task_state:#{task_id}", {:task_state, :changed, task_id})

    if is_binary(record[:parent_run_id]) do
      LemonCore.Bus.broadcast(
        LemonCore.Bus.run_topic(record.parent_run_id),
        {:task_state, :changed, task_id}
      )
    end

    :ok
  end

  defp update_task_record(state, task_id, update_fn) do
    case :ets.lookup(state.table, task_id) do
      [{^task_id, record, events}] ->
        updated =
          record
          |> update_fn.()
          |> Map.put(:updated_at, System.system_time(:second))

        do_insert_record(state, task_id, updated, events)

      _ ->
        :ok
    end
  end

  defp track_join_reservation(state, join_token, owner, task_ids) do
    case Map.get(state.join_reservations, join_token) do
      nil ->
        monitor_ref = Process.monitor(owner)

        reservation = %{
          owner: owner,
          monitor_ref: monitor_ref,
          task_ids: task_ids
        }

        %{
          state
          | join_reservations: Map.put(state.join_reservations, join_token, reservation),
            join_monitor_refs: Map.put(state.join_monitor_refs, monitor_ref, join_token)
        }

      _reservation ->
        state
    end
  end

  defp release_join_reservation(state, join_token) do
    case Map.pop(state.join_reservations, join_token) do
      {nil, _join_reservations} ->
        state

      {%{monitor_ref: monitor_ref}, join_reservations} ->
        Process.demonitor(monitor_ref, [:flush])

        %{
          state
          | join_reservations: join_reservations,
            join_monitor_refs: Map.delete(state.join_monitor_refs, monitor_ref)
        }
    end
  end

  defp release_all_join_reservations(state) do
    Enum.each(state.join_reservations, fn {_join_token, %{monitor_ref: monitor_ref}} ->
      Process.demonitor(monitor_ref, [:flush])
    end)

    %{state | join_reservations: %{}, join_monitor_refs: %{}}
  end

  defp remove_join_token(record, join_token) do
    Map.update(record, :auto_followup_join_tokens, [], fn tokens ->
      Enum.reject(tokens, &(&1 == join_token))
    end)
  end

  defp transition_allowed?(status, _target_status) when status in @terminal_statuses,
    do: false

  defp transition_allowed?(:running, :running), do: false
  defp transition_allowed?(:queued, :running), do: true
  defp transition_allowed?(status, :tracking_lost) when status in [:queued, :running], do: true

  defp transition_allowed?(:tracking_lost, target_status),
    do: target_status in @terminal_statuses

  defp transition_allowed?(status, target_status)
       when status in [:queued, :running, :interrupted],
       do: target_status in @terminal_statuses

  defp transition_allowed?(_status, _target_status), do: false

  @doc false
  def expiry_timestamp({_id, record, _events}) do
    if record[:status] in [:interrupted | @terminal_statuses] and record[:agent_state] != :idle,
      do: StoreCodec.terminal_timestamp_ms(record)
  end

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
