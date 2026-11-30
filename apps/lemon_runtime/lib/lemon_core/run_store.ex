defmodule LemonCore.RunStore do
  @moduledoc """
  Typed wrapper for run lifecycle and history persistence.

  Live runs remain in ephemeral in-memory ETS (`LemonCore.Store`), while
  durable `sessions_index`, `run_terminals`, and `run_terminal_pending` rows
  are persisted atomically in `LemonRuntime.DB`. Finalization is synchronous,
  retry-safe, and keeps its summary immutable; see `finalize/3` for the hook
  delivery contract.
  """

  alias LemonCore.{RunHistoryStore, RunOutcome, Sqlite, Store, TerminalOutbox}
  alias LemonCore.Store.{Hooks, ReadCache}
  alias LemonRuntime.{CoreDB, DB}

  @default_runs_retention_ms 24 * 60 * 60 * 1000
  @session_index_recent_runs 32

  @spec get(binary()) :: term()
  def get(run_id), do: Store.get_run(run_id)

  @doc """
  Fetch a run without treating an unavailable store as a missing record.

  `{:error, :evicted}` is a run that was finalized and whose record has since
  passed its retention: treat it as finished, never as absent.
  """
  @spec fetch(binary()) :: {:ok, map() | nil} | {:error, :evicted | :store_unavailable}
  def fetch(run_id) do
    case Store.fetch_run(run_id) do
      {:ok, nil} ->
        case TerminalOutbox.decision(Store, run_id) do
          {:ok, nil} -> {:ok, nil}
          {:ok, %{}} -> {:error, :evicted}
          {:error, _} -> {:error, :store_unavailable}
        end

      other ->
        other
    end
  end

  @doc "Fetch one durable session index without confusing owner failure with absence."
  def fetch_session_index(session_key) do
    case fetch_session_row(session_key) do
      {:ok, {entry, _version}} -> {:ok, entry}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc """
  Fetch the exact native session incarnation, backfilling legacy indexes by CAS.

  The opaque token is durable and independent of wall-clock timestamps. A
  missing index is never created by this operation; a concurrent delete or
  update makes the backfill retry against the latest strictly fetched row.
  """
  @spec ensure_session_incarnation(binary()) :: {:ok, map()} | {:error, atom()}
  def ensure_session_incarnation(session_key), do: ensure_session_incarnation(session_key, 64)

  defp ensure_session_incarnation(_session_key, 0), do: {:error, :session_busy}

  defp ensure_session_incarnation(session_key, attempts) do
    case fetch_session_row(session_key) do
      {:ok, {%{session_key: ^session_key} = index, version}} ->
        case Map.fetch(index, :incarnation) do
          {:ok, token} when is_binary(token) and byte_size(token) == 22 ->
            {:ok, index}

          :error ->
            updated = Map.put(index, :incarnation, new_session_incarnation())

            case cas_session_index(session_key, version, updated) do
              :ok -> {:ok, updated}
              {:error, :mismatch} -> ensure_session_incarnation(session_key, attempts - 1)
              {:error, _} -> {:error, :store_unavailable}
            end

          _invalid ->
            {:error, :invalid_session}
        end

      {:ok, {nil, _version}} ->
        {:error, :not_found}

      {:ok, {_invalid, _version}} ->
        {:error, :invalid_session}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @spec append_event(term(), term()) :: :ok | {:error, term()}
  def append_event(run_id, event) do
    case ReadCache.get(Store, :runs, run_id) do
      %{summary: summary} when not is_nil(summary) ->
        :ok

      _ ->
        Store.append_run_event(run_id, execution_projection(event))
    end
  end

  @doc """
  Finalize a run synchronously.

  `:ok` means the terminal decision, final run summary and eligible session
  index were written. The content-free decision survives loss of live run data;
  a conflicting retry is rejected. An identical retry repairs an incomplete
  index without counting it again. Finalize hooks use at-least-once delivery
  and must be idempotent by run ID. See `LemonCore.TerminalOutbox` for repair.
  """
  @spec finalize(Store.server(), term(), map()) :: :ok | {:error, term()}
  def finalize(server \\ Store, run_id, summary)

  def finalize(server, run_id, summary) when is_map(summary) do
    projected = execution_projection(summary)

    if CoreDB.default_db?(server) do
      finalize_in_db(run_id, projected)
    else
      Store.finalize_run(server, run_id, projected)
    end
  end

  def finalize(_server, _run_id, _summary), do: {:error, :invalid_summary}

  @doc """
  Recent run history for display. Returns `[]` when the history owner cannot
  answer; use `fetch_history/2` where unavailability must not look empty.
  """
  @spec history(term(), keyword()) :: list()
  def history(session_key, opts \\ []), do: RunHistoryStore.get(session_key, opts)

  @doc "Recent run history, or an error when the owner cannot read or decode it."
  @spec fetch_history(term(), keyword()) :: {:ok, list()} | {:error, term()}
  def fetch_history(session_key, opts \\ []), do: RunHistoryStore.fetch(session_key, opts)

  @doc "Count retained run-history rows for a session, failing closed on owner error."
  @spec fetch_history_count(term()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def fetch_history_count(session_key), do: RunHistoryStore.fetch_count(session_key)

  @doc "Session index rows for display; `[]` when storage cannot answer."
  @spec list_sessions(Store.server()) :: [{term(), map()}]
  def list_sessions(server \\ Store) do
    if CoreDB.default_db?(server) do
      case fetch_sessions(server) do
        {:ok, entries} -> entries
        {:error, _} -> []
      end
    else
      server
      |> Store.list(:sessions_index)
      |> Enum.map(fn {session_key, entry} -> {session_key, public_session_entry(entry)} end)
    end
  end

  @doc "Every session index row, or `{:error, :store_unavailable}` when unreadable."
  @spec fetch_sessions(Store.server()) ::
          {:ok, [{term(), map()}]} | {:error, :store_unavailable}
  def fetch_sessions(server \\ Store) do
    if CoreDB.default_db?(server) do
      with {:ok, rows} <- CoreDB.query_all("SELECT session_key, data_json FROM sessions_index") do
        decode_session_rows(rows, [])
      end
    else
      with {:ok, entries} <- Store.fetch_all(server, :sessions_index) do
        {:ok, Enum.map(entries, fn {key, entry} -> {key, public_session_entry(entry)} end)}
      end
    end
  end

  @doc "Every indexed session key, strictly."
  @spec fetch_session_keys(Store.server()) :: {:ok, [term()]} | {:error, :store_unavailable}
  def fetch_session_keys(server \\ Store) do
    if CoreDB.default_db?(server) do
      with {:ok, rows} <- CoreDB.query_all("SELECT session_key FROM sessions_index") do
        {:ok, Enum.map(rows, fn [key] -> key end)}
      end
    else
      Store.fetch_keys(server, :sessions_index)
    end
  end

  @doc "Create an empty durable session index without manufacturing a completed run."
  @spec create_session_index(String.t(), String.t(), atom()) :: :ok | {:error, term()}
  def create_session_index(session_key, agent_id, origin) do
    now = System.system_time(:millisecond)
    incarnation = new_session_incarnation()

    entry = %{
      session_key: session_key,
      incarnation: incarnation,
      agent_id: agent_id,
      origin: origin,
      created_at_ms: now,
      updated_at_ms: now,
      run_count: 0,
      __recent_run_ids__: []
    }

    CoreDB.transaction(fn conn ->
      case Sqlite.exec_changes(
             conn,
             """
             INSERT OR IGNORE INTO sessions_index
               (session_key, incarnation, run_count, last_run_id, data_json, version, updated_at_ms)
             VALUES (?1, ?2, 0, NULL, ?3, 1, ?4)
             """,
             [session_key, incarnation, CoreDB.encode_json!(entry), now]
           ) do
        {:ok, 1} -> :ok
        {:ok, 0} -> {:error, :exists}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @spec delete_session_index(term()) :: :ok | {:error, term()}
  def delete_session_index(session_key) do
    CoreDB.exec("DELETE FROM sessions_index WHERE session_key = ?1", [session_key])
  end

  @doc false
  def put_session_index_for_test(session_key, entry) when is_map(entry) do
    now = Map.get(entry, :updated_at_ms) || System.system_time(:millisecond)
    incarnation = Map.get(entry, :incarnation)
    run_count = Map.get(entry, :run_count) || 0

    CoreDB.exec(
      """
      INSERT INTO sessions_index
        (session_key, incarnation, run_count, last_run_id, data_json, version, updated_at_ms)
      VALUES (?1, ?2, ?3, NULL, ?4, 1, ?5)
      ON CONFLICT(session_key) DO UPDATE SET
        incarnation = excluded.incarnation,
        run_count = excluded.run_count,
        data_json = excluded.data_json,
        version = sessions_index.version + 1,
        updated_at_ms = excluded.updated_at_ms
      """,
      [session_key, incarnation, run_count, CoreDB.encode_json!(entry), now]
    )
  end

  @doc false
  def update_session_index_for_test(session_key, fun) when is_function(fun, 1) do
    with {:ok, {entry, version}} when is_map(entry) <- fetch_session_row(session_key) do
      updated = fun.(entry)
      cas_session_index(session_key, version, updated)
    end
  end

  @doc "Delete a session's run history; see `LemonCore.RunHistoryStore.delete_session/2`."
  @spec delete_history(term()) :: :ok | {:error, atom()}
  def delete_history(session_key) do
    TerminalOutbox.with_history_deletion(session_key, fn ->
      cutoff = System.monotonic_time()

      with :ok <- RunHistoryStore.delete_session(session_key) do
        LemonCore.Bus.broadcast(
          "sessions:lifecycle",
          {:session_history_deleted, session_key, cutoff}
        )

        :ok
      end
    end)
  end

  @doc """
  Delete a session's index row, then its history. A history failure after the
  index was deleted is `{:error, :outcome_unknown}`: the deletion partly applied.
  """
  @spec delete_session(term()) :: :ok | {:error, term()}
  def delete_session(session_key) do
    with :ok <- delete_session_index(session_key) do
      case delete_history(session_key) do
        :ok -> :ok
        {:error, _reason} -> {:error, :outcome_unknown}
      end
    end
  end

  # -- DB Finalization ---------------------------------------------------------

  defp finalize_in_db(run_id, summary) do
    run_key = normalize_run_key(run_id)
    digest = Base.encode16(CoreDB.term_digest(summary), case: :lower)
    live = Store.get_run_with_events(Store, run_id)

    commit_result =
      CoreDB.write_durable(
        DB,
        fn conn ->
          commit_terminal_tx(conn, run_id, run_key, summary, digest, live)
        end,
        [:invalid_terminal_decision, :invalid_terminal_payload, :invalid_session_index],
        %{table: :run_terminals, op: :finalize, run_id: run_id}
      )

    case commit_result do
      :already_projected ->
        :ok

      {:finalized, record, decision} ->
        mirror_live_run(run_id, record, decision)

        payload = %{
          store: Store,
          run_id: run_id,
          record: record,
          summary: summary,
          session_key: Map.get(summary, :session_key),
          started_at: record.started_at
        }

        hooks = resolve_finalize_run_hooks()

        _ =
          case Hooks.invoke_bounded(hooks, payload, op: :finalize_run, store: Store) do
            :ok -> TerminalOutbox.update_effect(Store, run_id, :projections, :done)
            {:error, _} -> TerminalOutbox.update_effect(Store, run_id, :projections, :failed)
          end

        :ok

      {:error, _} = error ->
        error
    end
  end

  defp commit_terminal_tx(conn, run_id, run_key, summary, digest, live) do
    case Sqlite.query_one(
           conn,
           "SELECT digest, decision_json FROM run_terminals WHERE run_id = ?1",
           [run_key]
         ) do
      {:ok, nil} ->
        insert_fresh_terminal(conn, run_id, run_key, summary, digest, live)

      {:ok, [^digest, decision_json]} ->
        case CoreDB.decode_json(decision_json) do
          {:ok, decision} ->
            retry_existing_terminal(conn, run_id, run_key, digest, decision, summary)

          _ ->
            {:error, :invalid_terminal_decision}
        end

      {:ok, [_other_digest, _decision_json]} ->
        {:error, {:already_finalized, run_id}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_fresh_terminal(conn, run_id, run_key, summary, digest, live) do
    now = System.system_time(:millisecond)
    started_at = (is_map(live) && Map.get(live, :started_at)) || now
    events = (is_map(live) && Map.get(live, :events, [])) || []

    record = %{
      summary: summary,
      started_at: started_at,
      events: events
    }

    outcome = RunOutcome.infer(summary)
    session_key = valid_session_key(Map.get(summary, :session_key))

    decision = %{
      run_id: run_id,
      attempt_id: terminal_attempt_id(summary, run_id),
      outcome: outcome,
      status: terminal_status(outcome),
      digest: digest,
      started_at: started_at,
      committed_at_ms: now
    }

    notification =
      if is_binary(run_id) and is_map(Map.get(summary, :completed)), do: :pending, else: :done

    presentation =
      if match?(%{meta: %{router_owned: true}}, summary), do: :pending, else: :done

    pending = %{
      record: record,
      digest: digest,
      indexed: true,
      projections: :pending,
      notification: notification,
      presentation: presentation,
      failures: %{}
    }

    with {:ok, 1} <-
           Sqlite.exec_changes(
             conn,
             """
             INSERT OR IGNORE INTO run_terminals
               (run_id, session_key, digest, decision_json, finalized_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5)
             """,
             [run_key, session_key, digest, CoreDB.encode_json!(decision), now]
           ),
         :ok <- maybe_update_sessions_index_tx(conn, session_key, run_id, summary, started_at),
         :ok <-
           Sqlite.exec(
             conn,
             """
             INSERT INTO run_terminal_pending
               (run_id, session_key, notification, projections, presentation, failures, payload_json, version, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6, 1, ?7)
             ON CONFLICT(run_id) DO UPDATE SET
               session_key = excluded.session_key,
               notification = excluded.notification,
               projections = excluded.projections,
               presentation = excluded.presentation,
               payload_json = excluded.payload_json,
               version = run_terminal_pending.version + 1,
               updated_at_ms = excluded.updated_at_ms
             """,
             [
               run_key,
               session_key,
               Atom.to_string(notification),
               "pending",
               Atom.to_string(presentation),
               CoreDB.encode_json!(pending),
               now
             ]
           ) do
      {:finalized, record, decision}
    else
      {:ok, 0} -> {:error, {:already_finalized, run_id}}
      {:error, _} = error -> error
    end
  end

  defp retry_existing_terminal(conn, run_id, run_key, digest, decision, summary) do
    case Sqlite.query_one(
           conn,
           "SELECT payload_json, version FROM run_terminal_pending WHERE run_id = ?1",
           [run_key]
         ) do
      {:ok, nil} ->
        :already_projected

      {:ok, [payload_json, version]} ->
        case CoreDB.decode_json(payload_json) do
          {:ok, %{digest: ^digest, record: original} = pending} ->
            if Map.get(pending, :indexed) == false do
              session_key = valid_session_key(Map.get(summary, :session_key))
              now = System.system_time(:millisecond)
              updated_pending = Map.put(pending, :indexed, true)

              with :ok <-
                     maybe_update_sessions_index_tx(
                       conn,
                       session_key,
                       run_id,
                       summary,
                       original.started_at
                     ),
                   :ok <-
                     Sqlite.exec(
                       conn,
                       """
                       UPDATE run_terminal_pending
                       SET payload_json = ?1, version = version + 1, updated_at_ms = ?2
                       WHERE run_id = ?3 AND version = ?4
                       """,
                       [CoreDB.encode_json!(updated_pending), now, run_key, version]
                     ) do
                {:finalized, original, decision}
              end
            else
              {:finalized, original, decision}
            end

          _ ->
            {:error, :invalid_terminal_payload}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_update_sessions_index_tx(_conn, nil, _run_id, _summary, _timestamp), do: :ok

  defp maybe_update_sessions_index_tx(conn, session_key, run_id, summary, timestamp) do
    case Sqlite.query_one(
           conn,
           "SELECT data_json, version FROM sessions_index WHERE session_key = ?1",
           [session_key]
         ) do
      {:ok, nil} ->
        agent_id = Map.get(summary, :agent_id) || parse_agent_id(session_key)
        origin = get_in(summary, [:meta, :origin]) || Map.get(summary, :origin) || :unknown
        incarnation = new_session_incarnation()

        entry = %{
          session_key: session_key,
          incarnation: incarnation,
          agent_id: agent_id,
          origin: origin,
          created_at_ms: timestamp,
          updated_at_ms: timestamp,
          run_count: 1,
          __recent_run_ids__: [run_id]
        }

        Sqlite.exec(
          conn,
          """
          INSERT INTO sessions_index
            (session_key, incarnation, run_count, last_run_id, data_json, version, updated_at_ms)
          VALUES (?1, ?2, 1, ?3, ?4, 1, ?5)
          """,
          [
            session_key,
            incarnation,
            normalize_run_key(run_id),
            CoreDB.encode_json!(entry),
            timestamp
          ]
        )

      {:ok, [json, version]} ->
        case CoreDB.decode_json(json) do
          {:ok, existing} when is_map(existing) ->
            recent = recent_run_ids(existing)

            if run_id in recent do
              :ok
            else
              next_recent = [run_id | Enum.take(recent, @session_index_recent_runs - 1)]
              next_count = (Map.get(existing, :run_count) || 0) + 1
              next_updated = max(Map.get(existing, :updated_at_ms) || timestamp, timestamp)
              incarnation = Map.get(existing, :incarnation)

              updated =
                existing
                |> Map.drop([:__indexed_run_ids__, :__legacy_run_count__])
                |> Map.put(:updated_at_ms, next_updated)
                |> Map.put(:run_count, next_count)
                |> Map.put(:__recent_run_ids__, next_recent)

              Sqlite.exec(
                conn,
                """
                UPDATE sessions_index
                SET incarnation = ?1,
                    run_count = ?2,
                    last_run_id = ?3,
                    data_json = ?4,
                    version = version + 1,
                    updated_at_ms = ?5
                WHERE session_key = ?6 AND version = ?7
                """,
                [
                  incarnation,
                  next_count,
                  normalize_run_key(run_id),
                  CoreDB.encode_json!(updated),
                  next_updated,
                  session_key,
                  version
                ]
              )
            end

          _ ->
            {:error, :invalid_session_index}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp mirror_live_run(run_id, record, decision) do
    finalized_at = decision[:committed_at_ms] || System.system_time(:millisecond)
    expires_at = finalized_at + runs_retention_ms()

    live_record =
      record
      |> Map.drop([:events, :events_dropped])
      |> Map.merge(%{finalized_at_ms: finalized_at, expires_at: expires_at})

    _ = Store.put(Store, :runs, run_id, live_record)
    _ = ReadCache.put(Store, :runs, run_id, live_record)
    :ok
  end

  defp resolve_finalize_run_hooks do
    env = Application.get_env(:lemon_core, Store, [])
    override = Application.get_env(:lemon_core, :store_runtime_override, [])
    merged = Keyword.merge(env, override)
    configured = List.wrap(Keyword.get(merged, :finalize_run_hooks, []))
    registered = Hooks.registered(Store, :finalize_run_hooks)
    Enum.uniq(configured ++ registered)
  end

  defp runs_retention_ms do
    env = Application.get_env(:lemon_core, Store, [])

    case Keyword.get(env, :runs_retention_ms, @default_runs_retention_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_runs_retention_ms
    end
  end

  defp fetch_session_row(session_key) do
    case CoreDB.query_one(
           "SELECT data_json, version FROM sessions_index WHERE session_key = ?1",
           [session_key]
         ) do
      {:ok, nil} ->
        {:ok, {nil, nil}}

      {:ok, [json, version]} ->
        case CoreDB.decode_json(json) do
          {:ok, entry} -> {:ok, {entry, version}}
          _ -> {:error, :store_unavailable}
        end

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  defp cas_session_index(session_key, version, updated) when is_integer(version) do
    now = Map.get(updated, :updated_at_ms) || System.system_time(:millisecond)
    incarnation = Map.get(updated, :incarnation)
    run_count = Map.get(updated, :run_count) || 0

    last_run_id =
      case recent_run_ids(updated) do
        [latest | _] -> normalize_run_key(latest)
        _ -> nil
      end

    CoreDB.transaction(%{table: :sessions_index, op: :cas, key: session_key}, fn conn ->
      case Sqlite.exec_changes(
             conn,
             """
             UPDATE sessions_index
             SET incarnation = ?1,
                 run_count = ?2,
                 last_run_id = ?3,
                 data_json = ?4,
                 version = version + 1,
                 updated_at_ms = ?5
             WHERE session_key = ?6 AND version = ?7
             """,
             [
               incarnation,
               run_count,
               last_run_id,
               CoreDB.encode_json!(updated),
               now,
               session_key,
               version
             ]
           ) do
        {:ok, 1} -> :ok
        {:ok, 0} -> {:error, :mismatch}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp decode_session_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_session_rows([[key, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, entry} -> decode_session_rows(rest, [{key, public_session_entry(entry)} | acc])
      _ -> {:error, :store_unavailable}
    end
  end

  defp valid_session_key(key) when is_binary(key) and key != "", do: key
  defp valid_session_key(_), do: nil

  defp recent_run_ids(entry) when is_map(entry) do
    case Map.get(entry, :__recent_run_ids__) do
      ids when is_list(ids) -> ids
      _ -> []
    end
  end

  defp parse_agent_id(session_key) when is_binary(session_key) do
    case String.split(session_key, ":") do
      ["agent", agent_id | _] -> agent_id
      _ -> "default"
    end
  end

  defp terminal_attempt_id(%{attempt_id: id}, _run_id)
       when is_binary(id) and byte_size(id) <= 256,
       do: id

  defp terminal_attempt_id(_summary, run_id) when is_binary(run_id), do: "#{run_id}:attempt:1"
  defp terminal_attempt_id(_summary, _run_id), do: nil

  defp terminal_status(outcome) when outcome in [:success, :partial], do: :completed
  defp terminal_status(:failure), do: :failed
  defp terminal_status(outcome), do: outcome

  defp normalize_run_key(id) when is_binary(id), do: id
  defp normalize_run_key(id), do: inspect(id)

  defp new_session_incarnation,
    do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  @private_execution_keys [
    :tern_pane,
    "tern_pane",
    :mcp_servers,
    "mcp_servers",
    :mcpServers,
    "mcpServers",
    :mcp_servers_json,
    "mcp_servers_json",
    :native_lineage_handle,
    "native_lineage_handle",
    :nativeLineageHandle,
    "nativeLineageHandle",
    :native_destination_pid,
    "native_destination_pid",
    :nativeDestinationPid,
    "nativeDestinationPid",
    :native_destination_generation,
    "native_destination_generation",
    :nativeDestinationGeneration,
    "nativeDestinationGeneration"
  ]

  @doc "Remove invocation-only configuration before persistence or management projection."
  @spec execution_projection(term()) :: term()
  def execution_projection(value) do
    project_execution(value, @private_execution_keys)
  end

  defp project_execution(%_{} = value, keys),
    do: Map.merge(value, project_execution(Map.from_struct(value), keys))

  defp project_execution(value, keys) when is_map(value) do
    value
    |> Map.drop(keys)
    |> Map.new(fn {key, entry} -> {key, project_execution(entry, keys)} end)
  end

  defp project_execution(value, keys) when is_list(value),
    do: Enum.map(value, &project_execution(&1, keys))

  defp project_execution(value, keys) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&project_execution(&1, keys)) |> List.to_tuple()

  defp project_execution(value, _keys), do: value

  # `:__recent_run_ids__` is the bounded finalization-idempotency marker; the
  # other two are the unbounded legacy markers it replaced.
  defp public_session_entry(entry) when is_map(entry) do
    Map.drop(entry, [:__recent_run_ids__, :__indexed_run_ids__, :__legacy_run_count__])
  end

  defp public_session_entry(entry), do: entry
end
