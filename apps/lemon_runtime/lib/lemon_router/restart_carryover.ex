defmodule LemonRouter.RestartCarryover do
  @moduledoc """
  Router side of a runtime drain (`LemonCore.Drain`): finish, suspend and carry
  conversation work across a restart.

  In the `:work` phase the router holds queued submissions, gives active runs
  the grace period to finish, then asks each remaining `RunProcess` to stop at
  the next point where no effectful action (tool, command, file change, web
  search, subagent) is executing. Shortly before the deadline any run still
  inside such an action is stopped anyway and marked uncertain. Admission is
  then sealed and one record per conversation is persisted in the
  `:router_restart_carryover` Store table:

    * an interrupted run continues the same native session with a short
      notice. When an action was cut off the model is told its outcome is
      unknown and must not repeat it without asking;
    * a submission the runtime never started is replayed with its original
      request.

  Each item gets its run ID when it is persisted. `replay/0` runs after the
  next boot and submits every item under that fixed ID, so a crash during
  replay can never start the same item twice; a record is deleted once all of
  its items are settled. Pids, references and ports at the top level of request
  meta (an originating connection, a reply target) are dropped: nothing is
  behind them after the restart. A request holding any other process-bound
  term (including funs) cannot outlive the VM and is skipped and counted.
  """

  use GenServer

  @impl true
  def format_status(status), do: LemonCore.StatusRedaction.gen_server(status, [])

  @behaviour LemonCore.Drain

  require Logger

  alias LemonCore.{RunRequest, Sqlite, Store}
  alias LemonRouter.{AdmissionStore, RunProcess, SessionCoordinator, Submission}
  alias LemonRuntime.CoreDB

  @table :router_restart_carryover
  @admission_table __MODULE__
  @poll_ms 100
  @force_margin_ms 3_000
  @settle_margin_ms 1_000
  @max_replay_attempts 3
  @identity_meta_keys [
    :router_request_identity,
    :router_replay_identity,
    :router_replay_content_identity
  ]

  @doc false
  def table, do: @table

  @doc "Whether queued work must stay queued (a drain is in progress)."
  @spec holding?() :: boolean()
  def holding?, do: admission() != :open

  @doc "Whether new submissions must be refused (the carryover is persisted)."
  @spec sealed?() :: boolean()
  def sealed?, do: admission() == :sealed

  @doc false
  # Tests only: reopen admission and restart held queues.
  def reset do
    :ok = GenServer.call(__MODULE__, {:admission, :open})
    SessionCoordinator.resume_all()
    :ok
  end

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    :ets.new(@admission_table, [:named_table, :protected, read_concurrency: true])
    # Losing the owner during a runtime drain must never reopen admission.
    admission = if LemonCore.Drain.draining?(), do: :sealed, else: :open
    :ets.insert(@admission_table, {:admission, admission})
    {:ok, nil}
  end

  @impl GenServer
  def handle_call({:admission, admission}, _from, state)
      when admission in [:open, :holding, :sealed] do
    :ets.insert(@admission_table, {:admission, admission})
    {:reply, :ok, state}
  end

  defp admission do
    case :ets.lookup(@admission_table, :admission) do
      [{:admission, admission}] -> admission
      [] -> :sealed
    end
  rescue
    ArgumentError -> :sealed
  end

  # ── Drain ────────────────────────────────────────────────────────────────

  @impl LemonCore.Drain
  def drain(:ingress, _ctx), do: :ok

  def drain(:work, ctx) do
    :ok = GenServer.call(__MODULE__, {:admission, :holding})
    await_no_runs(ctx.grace_deadline_ms)

    %{snapshots: before} = SessionCoordinator.restart_snapshots()
    active = active_runs(before)

    outcomes =
      active
      |> Map.new(fn {run_id, entry} -> {run_id, entry.pid} end)
      |> suspend_runs(ctx.deadline_ms)

    await_no_runs(ctx.deadline_ms - @settle_margin_ms)
    :ok = GenServer.call(__MODULE__, {:admission, :sealed})

    %{snapshots: after_suspend, unavailable: unavailable} =
      SessionCoordinator.restart_snapshots()

    {records, skipped} = build_records(active, outcomes, after_suspend)
    persisted = persist(records)

    kinds = Enum.frequencies_by(outcomes, fn {_run_id, outcome} -> outcome_kind(outcome) end)

    {:ok,
     %{
       clean: Map.get(kinds, :clean, 0),
       uncertain: Map.get(kinds, :uncertain, 0),
       not_started: Map.get(kinds, :not_started, 0),
       finished: Map.get(kinds, :completed, 0) + Map.get(kinds, :not_running, 0),
       carried: persisted,
       skipped: skipped,
       unavailable_coordinators: unavailable
     }}
  end

  defp outcome_kind({:uncertain, _titles}), do: :uncertain
  defp outcome_kind(outcome), do: outcome

  defp await_no_runs(deadline_ms) do
    cond do
      run_count() == 0 ->
        :ok

      now() >= deadline_ms ->
        :timeout

      true ->
        Process.sleep(@poll_ms)
        await_no_runs(deadline_ms)
    end
  end

  defp run_count do
    Registry.count(LemonRouter.RunRegistry)
  rescue
    ArgumentError -> 0
  end

  defp active_runs(snapshots) do
    for %{active: %{run_id: run_id} = active} = snapshot <- snapshots,
        is_binary(run_id),
        into: %{} do
      {run_id,
       %{
         pid: active.pid,
         submission: active.submission,
         conversation_key: snapshot.conversation_key
       }}
    end
  end

  # Ask every run to stop at a tool boundary; shortly before the deadline force
  # the ones still inside an action. A run that exits without answering
  # finished on its own.
  defp suspend_runs(pids, deadline_ms) do
    monitors =
      for {run_id, pid} <- pids, is_pid(pid), into: %{} do
        RunProcess.suspend_for_restart(pid, self(), :boundary)
        {Process.monitor(pid), run_id}
      end

    outcomes =
      Map.new(pids, fn {run_id, pid} -> {run_id, if(is_pid(pid), do: nil, else: :not_running)} end)

    outcomes = collect(outcomes, monitors, deadline_ms - @force_margin_ms)

    for {run_id, nil} <- outcomes, pid = pids[run_id], Process.alive?(pid) do
      RunProcess.suspend_for_restart(pid, self(), :now)
    end

    outcomes = collect(outcomes, monitors, deadline_ms - @settle_margin_ms)
    Enum.each(monitors, fn {monitor, _run_id} -> Process.demonitor(monitor, [:flush]) end)
    Map.new(outcomes, fn {run_id, outcome} -> {run_id, outcome || :uncertain} end)
  end

  defp collect(outcomes, monitors, deadline_ms) do
    if Enum.all?(outcomes, fn {_id, outcome} -> outcome != nil end) do
      outcomes
    else
      receive do
        {:restart_suspended, run_id, outcome, titles} when is_map_key(outcomes, run_id) ->
          outcome =
            if titles == [] or outcome != :uncertain, do: outcome, else: {:uncertain, titles}

          collect(Map.put(outcomes, run_id, outcome), monitors, deadline_ms)

        {:DOWN, monitor, :process, _pid, _reason} when is_map_key(monitors, monitor) ->
          run_id = monitors[monitor]

          outcomes =
            if outcomes[run_id] == nil, do: Map.put(outcomes, run_id, :completed), else: outcomes

          collect(outcomes, monitors, deadline_ms)
      after
        max(deadline_ms - now(), 0) -> outcomes
      end
    end
  end

  # ── Records ──────────────────────────────────────────────────────────────

  defp build_records(active, outcomes, snapshots) do
    queued_by_conversation =
      Map.new(snapshots, fn snapshot -> {snapshot.conversation_key, snapshot} end)

    interrupted_by_conversation =
      Enum.group_by(active, fn {_run_id, entry} -> entry.conversation_key end)

    conversations =
      Enum.uniq(Map.keys(interrupted_by_conversation) ++ Map.keys(queued_by_conversation))

    Enum.map_reduce(conversations, 0, fn conversation_key, skipped ->
      interrupted =
        interrupted_by_conversation
        |> Map.get(conversation_key, [])
        |> Enum.flat_map(fn {run_id, entry} ->
          interrupted_item(entry.submission, outcome(outcomes, run_id))
        end)

      snapshot = Map.get(queued_by_conversation, conversation_key, %{active: nil, queued: []})
      still_active = still_active_item(snapshot.active, active)
      queued = Enum.map(snapshot.queued, &replay_item/1)
      {items, dropped} = Enum.split_with(interrupted ++ still_active ++ queued, &is_map/1)
      {%{items: items}, skipped + length(dropped)}
    end)
    |> then(fn {records, skipped} -> {Enum.reject(records, &(&1.items == [])), skipped} end)
  end

  defp outcome(outcomes, run_id) do
    case Map.get(outcomes, run_id, :uncertain) do
      {:uncertain, titles} -> {:uncertain, titles}
      :uncertain -> {:uncertain, []}
      other -> other
    end
  end

  # A run active at seal time was never confirmed stopped; the VM stop ends it.
  defp still_active_item(%{run_id: run_id, submission: submission}, active)
       when is_map_key(active, run_id) == false do
    interrupted_item(submission, {:uncertain, []})
  end

  defp still_active_item(_active, _known), do: []

  defp interrupted_item(%Submission{} = submission, :clean),
    do: [continue_item(submission, :clean)]

  defp interrupted_item(%Submission{} = submission, {:uncertain, _titles} = outcome),
    do: [continue_item(submission, outcome)]

  defp interrupted_item(%Submission{} = submission, :not_started), do: [replay_item(submission)]
  defp interrupted_item(_submission, _finished_or_unknown), do: []

  defp continue_item(%Submission{request: %RunRequest{} = request} = submission, outcome) do
    meta =
      (request.meta || %{})
      |> Map.drop([:disable_auto_resume, "disable_auto_resume"])
      |> Map.put(:restart_continuation, true)

    prompt = continue_prompt(outcome, request.prompt)

    carry(%RunRequest{request | prompt: prompt, images: [], queue_mode: :collect, meta: meta},
      kind: :continue,
      outcome: outcome_kind(outcome),
      interrupted_run_id: submission.run_id
    )
  end

  defp continue_item(_submission, _outcome), do: :skipped

  defp replay_item(%Submission{request: %RunRequest{} = request} = submission),
    do: carry(request, kind: :replay, outcome: :queued, interrupted_run_id: submission.run_id)

  defp replay_item(_submission), do: :skipped

  defp carry(%RunRequest{} = request, fields) do
    request = %{request | run_id: LemonCore.Id.run_id()}

    case portable_request(request) do
      {:ok, request} ->
        Map.new(fields) |> Map.put(:request, request)

      {:error, :process_bound} ->
        :skipped
    end
  end

  @doc false
  def portable_request(%RunRequest{} = request) do
    meta =
      (request.meta || %{})
      |> Map.drop(@identity_meta_keys)
      |> Map.reject(fn {_key, value} ->
        is_pid(value) or is_reference(value) or is_port(value)
      end)

    request = %RunRequest{request | meta: meta}

    case bound_path(request) do
      nil ->
        {:ok, request}

      path ->
        Logger.warning(
          "Restart carryover skipped a request holding a process-bound term at " <>
            "#{inspect(path, limit: 8)} session_key=#{inspect(request.session_key)}"
        )

        {:error, :process_bound}
    end
  end

  @quoted_request_bytes 2_000

  @doc false
  # The interrupted request is quoted because a run stopped during its first
  # model call may not have written it to the session journal yet.
  def continue_prompt(outcome, original_prompt) do
    notice(outcome) <> "\n\nThe interrupted request was:\n" <> quote_request(original_prompt)
  end

  defp notice(:clean) do
    "[Lemon restarted while you were working on the request below. Your progress in this " <>
      "conversation was saved. Continue the task from where you stopped and do not redo " <>
      "steps that already finished.]"
  end

  defp notice({:uncertain, titles}) do
    listed =
      case titles do
        [] -> "an action"
        titles -> Enum.map_join(titles, "; ", &"`#{&1}`")
      end

    "[Lemon restarted while #{listed} was still running for the request below. Its " <>
      "outcome is unknown: it may have finished, partly run, or not run at all. Do not " <>
      "repeat it automatically. Check the current state where you can, tell the user what " <>
      "was interrupted, and ask before redoing anything that changes state.]"
  end

  defp quote_request(prompt) when is_binary(prompt) and prompt != "" do
    text =
      if byte_size(prompt) > @quoted_request_bytes,
        do: String.slice(prompt, 0, @quoted_request_bytes) <> "…",
        else: prompt

    text |> String.split("\n") |> Enum.map_join("\n", &("> " <> &1))
  end

  defp quote_request(_prompt), do: "> (no text)"

  # nil when `term` survives a VM restart; otherwise the key path (keys and list
  # indexes only) to the first pid, reference, port or fun.
  defp bound_path(term)
       when is_pid(term) or is_reference(term) or is_port(term) or is_function(term),
       do: []

  defp bound_path(%_{} = struct), do: struct |> Map.from_struct() |> bound_path()

  defp bound_path(term) when is_map(term) do
    Enum.find_value(term, fn {key, value} ->
      with nil <- bound_path(key),
           nil <- bound_path(value) do
        nil
      else
        path -> [path_key(key) | path]
      end
    end)
  end

  defp bound_path(term) when is_tuple(term), do: term |> Tuple.to_list() |> list_path(0)
  defp bound_path(term) when is_list(term), do: list_path(term, 0)
  defp bound_path(_term), do: nil

  # Improper lists (iodata) are valid terms too.
  defp list_path([], _index), do: nil

  defp list_path([head | tail], index) do
    case bound_path(head) do
      nil -> list_path(tail, index + 1)
      path -> [index | path]
    end
  end

  defp list_path(tail, index), do: if(bound_path(tail), do: [index])

  defp path_key(key) when is_atom(key) or is_binary(key) or is_integer(key), do: key
  defp path_key(_key), do: :key

  defp persist(records) do
    recorded_at = System.system_time(:millisecond)

    persisted =
      records
      |> Enum.with_index()
      |> Enum.count(fn {record, index} ->
        value = Map.merge(record, %{version: 1, recorded_at_ms: recorded_at, attempts: 0})

        case put_carryover(Store, {recorded_at, index}, value, durable: false) do
          :ok -> true
          _ -> false
        end
      end)

    _ = CoreDB.sync()
    persisted
  end

  @doc false
  def fetch_all(store \\ Store) do
    if CoreDB.default_db?(store) do
      case CoreDB.query_all("""
           SELECT recorded_at_ms, seq_index, record_json
           FROM router_restart_carryover
           ORDER BY recorded_at_ms ASC, seq_index ASC
           """) do
        {:ok, rows} -> decode_carryover_rows(rows, [])
        {:error, _} -> {:error, :store_unavailable}
      end
    else
      Store.fetch_all(store, @table)
    end
  end

  @doc false
  def put_carryover(store \\ Store, {recorded_at, index} = key, value, opts \\ [durable: true]) do
    if CoreDB.default_db?(store) do
      json = CoreDB.encode_json!(value)

      sql = """
      INSERT INTO router_restart_carryover (recorded_at_ms, seq_index, record_json, version)
      VALUES (?1, ?2, ?3, 1)
      ON CONFLICT(recorded_at_ms, seq_index) DO UPDATE SET
        record_json = excluded.record_json,
        version = router_restart_carryover.version + 1
      """

      if Keyword.get(opts, :durable, true) do
        CoreDB.write_durable(fn conn -> Sqlite.exec(conn, sql, [recorded_at, index, json]) end)
      else
        CoreDB.exec(sql, [recorded_at, index, json])
      end
    else
      if Keyword.get(opts, :durable, true),
        do: Store.put(store, @table, key, value, durable: true),
        else: Store.put(store, @table, key, value)
    end
  end

  @doc false
  def delete_carryover(store \\ Store, {recorded_at, index} = key, opts \\ [durable: true]) do
    if CoreDB.default_db?(store) do
      sql = "DELETE FROM router_restart_carryover WHERE recorded_at_ms = ?1 AND seq_index = ?2"

      if Keyword.get(opts, :durable, true) do
        CoreDB.write_durable(fn conn -> Sqlite.exec(conn, sql, [recorded_at, index]) end)
      else
        CoreDB.exec(sql, [recorded_at, index])
      end
    else
      if Keyword.get(opts, :durable, true),
        do: Store.delete(store, @table, key, durable: true),
        else: Store.delete(store, @table, key)
    end
  end

  defp cas_carryover(store, {recorded_at, index} = key, expected, replacement) do
    if CoreDB.default_db?(store) do
      json = CoreDB.encode_json!(replacement)

      CoreDB.write_durable(fn conn ->
        case Sqlite.query_one(
               conn,
               """
               SELECT record_json, version
               FROM router_restart_carryover
               WHERE recorded_at_ms = ?1 AND seq_index = ?2
               """,
               [recorded_at, index]
             ) do
          {:ok, [stored_json, version]} ->
            with {:ok, current} <- CoreDB.decode_json(stored_json),
                 true <- current == expected do
              case Sqlite.exec_changes(
                     conn,
                     """
                     UPDATE router_restart_carryover
                     SET record_json = ?1, version = version + 1
                     WHERE recorded_at_ms = ?2 AND seq_index = ?3 AND version = ?4
                     """,
                     [json, recorded_at, index, version]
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
      Store.compare_and_swap(store, @table, key, expected, replacement, durable: true)
    end
  end

  defp decode_carryover_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_carryover_rows([[recorded_at, seq_index, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, record} -> decode_carryover_rows(rest, [{{recorded_at, seq_index}, record} | acc])
      _ -> {:error, :store_unavailable}
    end
  end

  # ── Replay ───────────────────────────────────────────────────────────────

  @doc """
  Submit every persisted carryover item in recorded order and delete settled
  records. Returns counts; a store failure leaves records for the next boot.

  Options `:submit` and `:store` select the submission callback and Store instance;
  the defaults use the live router and its ordinary Store. Isolated recovery
  tests must keep both boundaries scoped to their own fixture.
  """
  @spec replay(keyword()) :: {:ok, map()} | {:error, term()}
  def replay(opts \\ []) do
    submit = Keyword.get(opts, :submit, &LemonRouter.submit/1)
    store = Keyword.get(opts, :store, Store)

    with {:ok, rows} <- fetch_all(store) do
      summary =
        rows
        |> Enum.sort_by(fn {key, _record} -> key end)
        |> Enum.reduce(%{submitted: 0, rejected: 0, pending: 0}, fn {key, record}, acc ->
          replay_record(store, key, record, submit, acc)
        end)

      if rows != [], do: Logger.warning("Restart carryover replayed: #{inspect(summary)}")
      {:ok, summary}
    end
  end

  defp replay_record(store, key, %{items: items} = record, submit, acc) do
    attempts = Map.get(record, :attempts, 0)

    if attempts >= @max_replay_attempts do
      _ = delete_carryover(store, key, durable: true)
      %{acc | rejected: acc.rejected + length(items)}
    else
      claimed = Map.put(record, :attempts, attempts + 1)

      case cas_carryover(store, key, record, claimed) do
        :ok -> replay_claimed_record(store, key, claimed, items, submit, acc)
        _ -> %{acc | pending: acc.pending + length(items)}
      end
    end
  end

  defp replay_record(store, key, _malformed, _submit, acc) do
    _ = delete_carryover(store, key, durable: false)
    acc
  end

  defp replay_claimed_record(store, key, record, items, submit, acc) do
    {remaining, acc} =
      Enum.reduce(items, {[], acc}, fn item, {remaining, acc} ->
        case submit_carried_item(store, item, submit) do
          {:ok, _run_id} ->
            {remaining, %{acc | submitted: acc.submitted + 1}}

          {:error, :outcome_unknown} ->
            # The fixed run ID makes a later attempt idempotent.
            {[item | remaining], %{acc | pending: acc.pending + 1}}

          {:error, reason} ->
            Logger.warning(
              "Restart carryover item rejected: #{inspect(reason, limit: 5)} " <>
                "session_key=#{inspect(item.request.session_key)}"
            )

            {remaining, %{acc | rejected: acc.rejected + 1}}
        end
      end)

    attempts = Map.fetch!(record, :attempts)

    _ =
      if remaining == [] or attempts >= @max_replay_attempts do
        delete_carryover(store, key, durable: true)
      else
        put_carryover(store, key, %{record | items: Enum.reverse(remaining)}, durable: true)
      end

    acc
  end

  defp submit_carried_item(store, item, submit) do
    ids = Enum.uniq([item.request.run_id, Map.get(item, :interrupted_run_id)])

    preflight =
      ids
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce_while(:ok, fn run_id, :ok ->
        case AdmissionStore.fetch_abort_tombstone(store, run_id) do
          {:ok, nil} -> {:cont, :ok}
          {:ok, %{}} -> {:halt, {:error, :aborted}}
          _ -> {:halt, {:error, :outcome_unknown}}
        end
      end)

    case preflight do
      :ok -> submit_fixed_id(submit, item.request)
      error -> error
    end
  end

  # An exited submit may still have admitted the item under its fixed run ID;
  # it stays pending so a later replay settles it idempotently.
  defp submit_fixed_id(submit, request) do
    submit.(request)
  catch
    :exit, _reason -> {:error, :outcome_unknown}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
