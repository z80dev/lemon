defmodule LemonCore.TerminalOutbox do
  @moduledoc """
  Bounded replay of committed run completions backed by `run_terminals` and
  `run_terminal_pending` in `LemonRuntime.DB`.

  Notification and projections have independent acknowledgements; no
  acknowledgement can rewrite a decision. Normal publication is serialized and
  happens once. A crash between broadcast and its durable acknowledgement can
  cause replay with the same `meta.event_id`.
  """
  use GenServer

  alias LemonCore.{Bus, Event, Events, RunStore, Sqlite, Store}
  alias LemonRuntime.CoreDB

  @table :run_terminal_pending
  @batch_size 8
  @interval_ms 5_000
  @live_grace_ms 30_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc false
  def put_decision_for_test(run_id, decision) when is_map(decision) do
    now = Map.get(decision, :finalized_at_ms) || System.system_time(:millisecond)
    digest = Map.get(decision, :digest) || ""
    session_key = Map.get(decision, :session_key)

    CoreDB.exec(
      """
      INSERT INTO run_terminals (run_id, session_key, digest, decision_json, finalized_at_ms)
      VALUES (?1, ?2, ?3, ?4, ?5)
      ON CONFLICT(run_id) DO UPDATE SET
        session_key = excluded.session_key,
        digest = excluded.digest,
        decision_json = excluded.decision_json,
        finalized_at_ms = excluded.finalized_at_ms
      """,
      [normalize_run_key(run_id), session_key, digest, CoreDB.encode_json!(decision), now]
    )
  end

  @doc false
  def delete_decision_for_test(run_id) do
    CoreDB.exec("DELETE FROM run_terminals WHERE run_id = ?1", [normalize_run_key(run_id)])
  end

  @doc "Read the immutable, content-free decision, independently of volatile run data."
  def decision(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      case CoreDB.query_one(
             "SELECT decision_json FROM run_terminals WHERE run_id = ?1",
             [normalize_run_key(run_id)]
           ) do
        {:ok, nil} -> {:ok, nil}
        {:ok, [json]} -> decode_or_unavailable(json)
        {:error, _} -> {:error, :store_unavailable}
      end
    else
      Store.fetch(server, :run_terminals, run_id)
    end
  end

  @doc "Read the committed replay source while an effect remains unacknowledged."
  def pending(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      with {:ok, %{digest: digest}} <- decision(server, run_id),
           {:ok, row} <- fetch_pending_row(run_id) do
        case row do
          %{digest: ^digest} -> {:ok, row}
          nil -> {:ok, nil}
          _ -> {:error, :invalid_terminal_payload}
        end
      else
        {:ok, nil} -> {:ok, nil}
        {:ok, _} -> {:error, :invalid_terminal_payload}
        {:error, _} = error -> error
      end
    else
      Store.terminal_pending(server, run_id)
    end
  end

  @doc false
  def update_effect(server \\ Store, run_id, effect, status) do
    if CoreDB.default_db?(server) do
      update_effect_db(run_id, effect, status)
    else
      Store.update_terminal_effect(server, run_id, effect, status)
    end
  end

  @doc "Read effect status and retry counts without exposing the replay payload."
  def delivery_status(run_id) do
    with {:ok, %{digest: _}} <- decision(run_id),
         {:ok, row} <- pending(run_id) do
      case row do
        nil -> {:ok, %{state: :not_pending}}
        %{} -> {:ok, Map.take(row, [:notification, :projections, :presentation, :failures])}
      end
    end
  end

  @doc "Retry pending router presentation without resubmitting execution."
  def repair_delivery(run_id) do
    with_pending(Store, run_id, fn
      %{record: record, presentation: status} when status != :done ->
        repair_presentation(Store, run_id, record)

      _ ->
        :ok
    end)
  end

  @doc "Repair the session index and finalization hooks from a committed replay source."
  def repair(server \\ Store, run_id) do
    with_pending(server, run_id, &repair_projections(server, run_id, &1))
  end

  defp repair_projections(server, run_id, %{projections: status, record: %{summary: summary}})
       when status != :done do
    case RunStore.finalize(server, run_id, summary) do
      :ok ->
        case pending(server, run_id) do
          {:ok, %{projections: status}} when status != :done -> {:error, :projections_pending}
          {:ok, _} -> :ok
          error -> error
        end

      error ->
        _ = update_effect(server, run_id, :projections, :failed)
        error
    end
  end

  defp repair_projections(_server, _run_id, _row), do: :ok

  @doc false
  def with_history_deletion(server \\ Store, session_key, delete_history) do
    session_lock(server, session_key, fn ->
      if CoreDB.default_db?(server) do
        with :ok <- delete_session_pending_db(session_key) do
          delete_history.()
        end
      else
        with {:ok, removed?} <- remove_session_payloads(server, session_key, nil, false),
             :ok <- if(removed?, do: Store.sync(server), else: :ok) do
          delete_history.()
        end
      end
    end)
  end

  defp delete_session_pending_db(session_key) do
    CoreDB.write_durable(fn conn ->
      Sqlite.exec(
        conn,
        "DELETE FROM run_terminal_pending WHERE session_key = ?1",
        [session_key]
      )
    end)
  end

  defp remove_session_payloads(server, session_key, cursor, removed?) do
    with {:ok, rows} <- Store.terminal_pending_page(server, cursor, @batch_size) do
      entries =
        for {run_id, %{record: %{summary: %{session_key: ^session_key}}} = row} <- rows,
            do: {@table, run_id, row}

      with :ok <- if(entries == [], do: :ok, else: Store.compare_and_delete_many(server, entries)) do
        removed? = removed? or entries != []

        if length(rows) == @batch_size,
          do: remove_session_payloads(server, session_key, elem(List.last(rows), 0), removed?),
          else: {:ok, removed?}
      end
    end
  end

  defp with_pending(server, run_id, fun) do
    case pending(server, run_id) do
      {:ok, %{record: %{summary: %{session_key: session_key}}}} when is_binary(session_key) ->
        session_lock(server, session_key, fn ->
          with :ok <- replay_admitted(server, session_key),
               {:ok, row} <- pending(server, run_id) do
            fun.(row)
          end
        end)

      {:ok, %{}} ->
        # Session-less completions still serialize live notification with replay.
        session_lock(server, {:run, run_id}, fn ->
          with {:ok, row} <- pending(server, run_id), do: fun.(row)
        end)

      {:ok, row} ->
        fun.(row)

      error ->
        error
    end
  end

  defp replay_admitted(Store, session_key),
    do: LemonCore.LifecycleFenceStore.check_admission(session_key)

  defp replay_admitted(_store, _session_key), do: :ok

  defp session_lock(server, session_key, fun) do
    # Only local detached effects need serializing against history deletion.
    # The router lifecycle fence excludes active run owners during deletion.
    case :global.trans({{__MODULE__, server, session_key}, self()}, fun, [node()], 3) do
      :aborted -> {:error, :outcome_unknown}
      result -> result
    end
  end

  @doc false
  def publish(server \\ Store, run_id, %Event{type: :run_completed, ts_ms: ts_ms}) do
    with_pending(server, run_id, &publish_pending(server, run_id, &1, ts_ms))
  end

  defp publish_pending(
         server,
         run_id,
         %{notification: status, record: %{summary: summary}},
         ts_ms
       )
       when status != :done do
    with {:ok, %{attempt_id: attempt_id}} <- decision(server, run_id),
         event = completion_event(run_id, summary, ts_ms),
         :ok <- Bus.publish_run_lifecycle(Event.identify_run(event, run_id, attempt_id)) do
      # Publishing succeeded; if acknowledging fails replay can duplicate it.
      _ = update_effect(server, run_id, :notification, :done)
      :ok
    end
  end

  defp publish_pending(_server, _run_id, _row, _ts_ms), do: :ok

  @doc false
  def event(run_id, %{completed: completed} = summary) when is_map(completed) do
    run_id
    |> completion_event(summary, Event.now_ms())
    |> Event.identify_run(run_id, summary[:attempt_id])
  end

  defp completion_event(run_id, summary, ts_ms) do
    meta =
      Map.merge(summary[:terminal_event_meta] || %{}, %{
        run_id: run_id,
        session_key: summary[:session_key],
        engine: summary[:engine]
      })

    Event.new_with_ts(
      :run_completed,
      summary[:completed_at_ms] || ts_ms,
      Events.RunCompleted.new(%{
        completed: Events.Completion.from_map(summary.completed),
        duration_ms: summary[:duration_ms]
      }),
      meta
    )
  end

  @impl true
  def init(opts) do
    store = Keyword.get(opts, :store, Store)
    if CoreDB.default_db?(store), do: CoreDB.register_default_sweeps()
    Process.send_after(self(), :replay, @interval_ms)

    {:ok,
     %{
       cursor: nil,
       boot_ms: System.system_time(:millisecond),
       store: store
     }}
  end

  @impl true
  def handle_info(:replay, state) do
    cutoff = max(System.system_time(:millisecond) - @live_grace_ms, state.boot_ms)

    cursor =
      case pending_page(state.store, state.cursor, @batch_size) do
        {:ok, rows} ->
          Enum.each(rows, &replay(state.store, &1, cutoff))
          if length(rows) == @batch_size, do: elem(List.last(rows), 0), else: nil

        {:error, _} ->
          state.cursor
      end

    Process.send_after(self(), :replay, @interval_ms)
    {:noreply, %{state | cursor: cursor}}
  end

  defp pending_page(server, cursor, limit) do
    if CoreDB.default_db?(server) do
      sql =
        if is_nil(cursor) do
          "SELECT run_id, payload_json FROM run_terminal_pending ORDER BY run_id ASC LIMIT ?1"
        else
          """
          SELECT run_id, payload_json
          FROM run_terminal_pending
          WHERE run_id > ?1
          ORDER BY run_id ASC
          LIMIT ?2
          """
        end

      params = if is_nil(cursor), do: [limit], else: [normalize_run_key(cursor), limit]

      case CoreDB.query_all(sql, params) do
        {:ok, rows} -> decode_pending_rows(rows, [])
        {:error, _} -> {:error, :store_unavailable}
      end
    else
      Store.terminal_pending_page(server, cursor, limit)
    end
  end

  defp replay(server, {run_id, %{digest: digest}}, cutoff) do
    with {:ok, %{digest: ^digest, committed_at_ms: committed}} when committed <= cutoff <-
           decision(server, run_id) do
      with_pending(server, run_id, fn
        %{digest: ^digest} = row ->
          _ = publish_pending(server, run_id, row, Event.now_ms())

          _ = if retryable?(row, :projections), do: repair_projections(server, run_id, row)
          if retryable?(row, :presentation), do: repair_presentation(server, run_id, row.record)

        _ ->
          :ok
      end)
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp retryable?(row, effect) do
    Map.fetch!(row, effect) != :done and
      Map.get(Map.get(row, :failures, %{}), effect, 0) < Store.terminal_effect_retry_limit()
  end

  defp repair_presentation(server, run_id, record) do
    case LemonRouter.RunProcess.replay_presentation(run_id, record) do
      :ok -> update_effect(server, run_id, :presentation, :done)
      :busy -> {:error, :presentation_busy}
      {:error, _} -> presentation_failed(server, run_id)
    end
  rescue
    _ -> presentation_failed(server, run_id)
  catch
    :exit, _ -> presentation_failed(server, run_id)
  end

  defp presentation_failed(server, run_id) do
    _ = update_effect(server, run_id, :presentation, :failed)
    {:error, :presentation_failed}
  end

  # -- DB helpers --------------------------------------------------------------

  defp fetch_pending_row(run_id) do
    case CoreDB.query_one(
           "SELECT payload_json FROM run_terminal_pending WHERE run_id = ?1",
           [normalize_run_key(run_id)]
         ) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_or_unavailable(json)
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp update_effect_db(run_id, effect, status) do
    run_key = normalize_run_key(run_id)

    CoreDB.write_durable(fn conn ->
      with {:ok, [digest]} <-
             Sqlite.query_one(conn, "SELECT digest FROM run_terminals WHERE run_id = ?1", [
               run_key
             ]),
           {:ok, [json, version]} <-
             Sqlite.query_one(
               conn,
               "SELECT payload_json, version FROM run_terminal_pending WHERE run_id = ?1",
               [run_key]
             ),
           {:ok, %{digest: ^digest} = row} <- CoreDB.decode_json(json) do
        replacement =
          case {Map.fetch!(row, effect), status} do
            {:done, _} -> row
            {_, :failed} -> row |> Map.put(effect, :failed) |> count_terminal_failure(effect)
            {_, :done} -> Map.put(row, effect, :done)
          end

        cond do
          Enum.all?([:notification, :projections, :presentation], &(replacement[&1] == :done)) ->
            Sqlite.exec(
              conn,
              "DELETE FROM run_terminal_pending WHERE run_id = ?1 AND version = ?2",
              [run_key, version]
            )

          replacement == row ->
            :ok

          true ->
            now = System.system_time(:millisecond)
            total_failures = replacement |> Map.get(:failures, %{}) |> Map.values() |> Enum.sum()

            Sqlite.exec(
              conn,
              """
              UPDATE run_terminal_pending
              SET notification = ?1,
                  projections = ?2,
                  presentation = ?3,
                  failures = ?4,
                  payload_json = ?5,
                  version = version + 1,
                  updated_at_ms = ?6
              WHERE run_id = ?7 AND version = ?8
              """,
              [
                Atom.to_string(replacement.notification),
                Atom.to_string(replacement.projections),
                Atom.to_string(replacement.presentation),
                total_failures,
                CoreDB.encode_json!(replacement),
                now,
                run_key,
                version
              ]
            )
        end
      else
        {:ok, nil} -> :ok
        {:error, reason} -> {:error, reason}
        _ -> {:error, :invalid_terminal_payload}
      end
    end)
  end

  defp count_terminal_failure(row, effect) do
    counts = Map.get(row, :failures, %{})
    count = min(Map.get(counts, effect, 0) + 1, Store.terminal_effect_retry_limit())
    Map.put(row, :failures, Map.put(counts, effect, count))
  end

  defp decode_pending_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_pending_rows([[run_id, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, row} -> decode_pending_rows(rest, [{run_id, row} | acc])
      _ -> {:error, :store_unavailable}
    end
  end

  defp decode_or_unavailable(json) do
    case CoreDB.decode_json(json) do
      {:ok, value} -> {:ok, value}
      _ -> {:error, :store_unavailable}
    end
  end

  defp normalize_run_key(id) when is_binary(id), do: id
  defp normalize_run_key(id), do: inspect(id)
end
