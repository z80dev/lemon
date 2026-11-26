defmodule LemonControlPlane.Methods.SessionsSnapshot do
  @moduledoc """
  Bounded, read-only recovery from existing domain owners.

  `status: "ok"` contains an opaque identity and a snapshot. `status: "retry"`
  contains no snapshot: an owner changed during collection, or expectedIdentity
  no longer matches. Reconciliation compares two complete collections (except
  `consistency.eventCursor`); it is not a transaction across owners. The live
  native event cursor is read with the native projection in one owner call and
  returned only as `consistency.eventCursor`; it is owner-scoped, not
  durable/global. Clients must fence the selected session/request generation and
  replay subsequent sequenced events. Never append unsequenced text deltas to a
  replacement answer; refresh it from this authority.

  Revision is an equality token, not an ordered counter. A live attempt is an
  opaque native execution-instance token; retained attempts use their fixed run
  ID (or nil when no attempt can be authoritatively associated). Unavailable
  domain reads remain unavailable, not an invented empty/idle state. Collections
  report truncation; complete tool receipts take precedence over started rows.

  `continuationFrom` optionally binds an acknowledged run ID and a previously
  accepted identity. `continuation` is true only for that run's canonical terminal
  on the same native session with the old leaf in its full selected journal.
  Live execution tokens must match for the same run; retained-owner handoff may
  replace the token with that run's fixed ID. Revisions and leaves may advance.
  This proves branch continuity, not client selection: clients still fence their
  pre-read projection, events and selection before advancing known-unsent work.
  """
  @behaviour LemonControlPlane.Method

  alias LemonControlPlane.Auth.Authorize
  alias LemonControlPlane.Methods.{ChatHistory, ExecApprovalsGet, NativeSessions}
  alias LemonControlPlane.SessionLifecycle
  alias CodingAgent.ControlPlaneProvider
  alias LemonCore.{ExecApprovalStore, RunHistoryStore, RunStore, Store}

  @max_bytes 131_072
  @identity_fields ~w(sessionKey sessionId branchId revision runId attempt)
  @row_fields ~w(id role content timestampMs ok truncated toolCallId toolName title
    arguments phase cancelled durationMs details runId)
  # Without `operator.content` rows keep only identity, role, timing and status.
  @metadata_row_fields ~w(id role timestampMs ok toolCallId toolName phase cancelled
    durationMs runId)
  @metadata_todo_fields ~w(id status priority dependencies)
  @private_keys ~w(__struct__ path cwd owner pid thinking state config callback)
  @argument_fields ~w(command query pattern limit offset timeout timeout_ms max_output_chars)
  @detail_fields ~w(status exit_code exitCode truncated timed_out timedOut background
    process_id processId run_id runId session_id sessionId session_key sessionKey
    tool_call_id toolCallId action_id actionId name count total duration_ms durationMs
    cancelled outcome reason execution_duration_ms)
  @approval_action_fields ~w(title plan command cmd path file_path command_hash commandHash
    cwd_hash cwdHash env_keys checkpoint_hash kind reason authorization_url)
  # An approval card must show the target it authorizes; every other private
  # key stays dropped, including from the argument preview.
  @approval_private_keys @private_keys -- ["path"]
  @approval_preview_bytes 2_048
  @todo_fields ~w(id content status priority dependencies)
  @public_key_atoms Map.new(
                      @argument_fields ++
                        @detail_fields ++ @approval_action_fields ++ @todo_fields,
                      &{&1, String.to_atom(&1)}
                    )

  @impl true
  def name, do: "sessions.snapshot"
  @impl true
  def scopes, do: [:read]
  @impl true
  def dispatch_mode, do: :async

  @impl true
  def handle(params, ctx) do
    params = params || %{}

    with {:ok, key} <- NativeSessions.string(params, "sessionKey", 1024),
         {:ok, limit} <- NativeSessions.integer(params, "limit", 50, 1, 100),
         {:ok, cwd} <- cwd(params),
         :ok <- expected(params["expectedIdentity"]),
         {:ok, continuation} <- continuation(params["continuationFrom"]),
         :ok <- authorize(ctx, key),
         {:ok, first} <- collect(key, cwd, limit, ctx, continuation),
         {:ok, second} <- collect(key, cwd, limit, ctx, continuation),
         :ok <- authorize(ctx, key) do
      cond do
        without_cursor(first) != without_cursor(second) ->
          retry(key, second["identity"], "snapshot_raced")

        params["expectedIdentity"] not in [nil, second["identity"]] ->
          retry(key, second["identity"], "identity_changed")

        true ->
          {:ok, second}
      end
    end
  rescue
    _ -> unavailable()
  catch
    _, _ -> unavailable()
  end

  # The event cursor is read with the native projection in one owner call, so a
  # live event between collections only advances it; clients replay past it.
  defp without_cursor(result), do: put_in(result, ["consistency", "eventCursor"], nil)

  defp cwd(%{"cwd" => _} = params), do: NativeSessions.string(params, "cwd", 4096)
  defp cwd(_), do: {:ok, nil}

  defp expected(nil), do: :ok

  defp expected(value) when is_map(value) do
    if Enum.sort(Map.keys(value)) == Enum.sort(@identity_fields) and
         Enum.all?(value, fn {_k, v} -> is_nil(v) or (is_binary(v) and byte_size(v) <= 1024) end),
       do: :ok,
       else: NativeSessions.invalid("expectedIdentity must be a snapshot identity")
  end

  defp expected(_), do: NativeSessions.invalid("expectedIdentity must be a snapshot identity")

  defp continuation(nil), do: {:ok, nil}

  defp continuation(%{"identity" => identity, "runId" => run_id} = value) do
    with true <- map_size(value) == 2 and is_map(identity),
         :ok <- expected(identity),
         {:ok, ^run_id} <- NativeSessions.string(value, "runId", 1024) do
      {:ok, value}
    else
      _ -> NativeSessions.invalid("continuationFrom must contain a snapshot identity and runId")
    end
  end

  defp continuation(_),
    do: NativeSessions.invalid("continuationFrom must contain a snapshot identity and runId")

  defp authorize(%{auth: %{role: :operator} = auth}, _key) do
    Authorize.authorize(auth, name(), scopes())
  end

  defp authorize(_, _), do: {:error, {:forbidden, "Operator read authorization required", nil}}

  defp collect(key, cwd, limit, ctx, continuation) do
    case SessionLifecycle.fetch(key) do
      {:ok, session} when is_nil(session) or is_map(session) ->
        # Fresh admitted runs have a native owner before their first finalized
        # run creates the durable lifecycle index. That index is not live authority.
        case ControlPlaneProvider.query(:session_recovery_snapshot, [key, cwd]) do
          {:ok, native} when is_map(native) ->
            compose(key, native, limit, ctx, continuation)

          {:error, :session_not_found} when is_nil(session) ->
            {:error, {:not_found, "Session not found", nil}}

          _ ->
            unavailable()
        end

      _ ->
        unavailable()
    end
  end

  defp compose(key, native, limit, ctx, continuation) do
    {previous_entries, turn_entries} = split_current_turn(native.entries)
    input = List.first(turn_entries)
    {run_id, run, run_status} = current_run(key, native, input)
    completed = committed_completion(run)
    terminal = is_map(completed)
    run = if terminal, do: with_terminal_events(run, run_id), else: run

    streaming =
      native.streaming and not terminal and
        not (input_kind(input) == :async and run_status == "unknown")

    phase = phase(native, completed, streaming, run_status)

    repaired =
      if terminal,
        do: LemonControlPlane.ACP.History.reconcile_answers(turn_entries, [{run_id, run}]),
        else: turn_entries

    turn_rows =
      repaired
      |> ChatHistory.native_messages(true)
      |> append_partial(native.partial, run_id, streaming)
      |> tag_current_turn(run_id)

    rows = ChatHistory.native_messages(previous_entries, true) ++ turn_rows

    event_rows =
      if terminal,
        do: Enum.map(ChatHistory.run_messages(run_id, run), &Map.put(&1, "runId", run_id)),
        else: []

    actions = actions(rows ++ event_rows, run_id, streaming)
    content? = Authorize.content?(ctx)
    messages = rows |> Enum.take(-limit) |> Enum.map(&snapshot_row(&1, content?))
    {messages, messages_cut} = fit(messages, 40_960, true)

    {actions, actions_cut} =
      actions |> Enum.map(&snapshot_row(&1, content?)) |> fit(16_384, false)

    approvals = approvals(key, run_id, native.session_id, ctx)
    children = children(key, native.session_id, content?)
    processes = processes(native.session_id)
    todos = todos(key, native.cwd, content?)
    plan = plan(native.plan, content?)
    answer_text = if terminal, do: field(completed, :answer) || "", else: answer(turn_rows)

    answer = %{
      "text" => if(content?, do: text(answer_text, 16_384)),
      "canonical" => terminal,
      "truncated" => content? and byte_size(safe_text(answer_text)) > 16_384
    }

    identity = %{
      "sessionKey" => key,
      "sessionId" => native.session_id,
      "branchId" => native.branch_id,
      "runId" => run_id,
      "attempt" => if(is_binary(run_id), do: Map.get(native, :attempt) || run_id),
      "revision" =>
        digest({native.revision, run_id, run, approvals, children, processes, todos, plan})
    }

    result = %{
      "status" => "ok",
      "contentWithheld" => not content?,
      "sessionKey" => key,
      "identity" => identity,
      "continuation" => continues_run?(continuation, native, identity, terminal),
      "consistency" => %{
        "boundary" => "stable_owner_reads",
        "atomic" => false,
        "eventCursor" => if(Map.get(native, :live), do: Map.get(native, :event_cursor)),
        "runStatus" => run_status
      },
      "snapshot" => %{
        "phase" => phase,
        "terminal" => terminal,
        "answer" => answer,
        "messages" => messages,
        "messagesTruncated" =>
          messages_cut or length(rows) > limit or Enum.any?(messages, & &1["truncated"]),
        "actions" => actions,
        "actionsTruncated" => actions_cut or Enum.any?(actions, & &1["truncated"]),
        "approvals" => approvals,
        "children" => children,
        "processes" => processes,
        "todos" => todos,
        "plan" => plan
      }
    }

    if byte_size(Jason.encode!(result)) <= @max_bytes, do: {:ok, result}, else: unavailable()
  end

  defp continues_run?(%{"identity" => previous, "runId" => run_id}, native, identity, true) do
    live_attempt = Map.get(native, :attempt)
    retained = Map.get(native, :live) == false and not Map.has_key?(native, :attempt)

    is_binary(previous["sessionId"]) and previous["sessionId"] != "" and
      previous["sessionKey"] == identity["sessionKey"] and
      previous["sessionId"] == identity["sessionId"] and
      is_binary(previous["revision"]) and previous["revision"] != "" and
      run_id == identity["runId"] and
      is_binary(identity["branchId"]) and identity["branchId"] != "" and
      is_binary(identity["attempt"]) and identity["attempt"] != "" and
      ((Map.get(native, :live) == true and is_binary(live_attempt) and live_attempt != "") or
         retained) and
      is_binary(previous["branchId"]) and
      Enum.any?(native.entries, &(field(&1, :id) == previous["branchId"])) and
      (previous["runId"] != run_id or
         (is_binary(previous["attempt"]) and previous["attempt"] != "" and
            (previous["attempt"] == identity["attempt"] or
               (retained and identity["attempt"] == run_id))))
  end

  defp continues_run?(_, _, _, _), do: false

  defp current_run(key, %{run_id: id} = native, input) when is_binary(id) do
    async = input_kind(input) == :async

    if async and
         bound_run_id(field(field(input, :details), :lemonRun), native.session_id, key) != id do
      current_run(key, Map.delete(native, :run_id), input)
    else
      case RunStore.fetch(id) do
        {:ok, run} when is_map(run) ->
          summary = field(run, :summary)

          owned =
            if async do
              field(run, :session_key) in [nil, key] and
                (is_nil(summary) or field(summary, :session_key) == key)
            else
              is_nil(summary) or (field(run, :session_key) || field(summary, :session_key)) == key
            end

          cond do
            not owned ->
              {nil, nil, if(async, do: "unknown", else: "unavailable")}

            native.streaming ->
              {id, run, "ok"}

            elem(match_branch_run(native.entries, [{id, run}], native.session_id, key, input), 0) ==
                id ->
              {id, run, "ok"}

            # An idle live session retains its invocation run_id after rewind.
            # That ID cannot select an answer from the abandoned branch.
            true ->
              current_run(key, Map.delete(native, :run_id), input)
          end

        {:ok, nil} ->
          if native.streaming,
            do: {id, nil, "unavailable"},
            else: current_run(key, Map.delete(native, :run_id), input)

        _ ->
          {if(native.streaming, do: id), nil, "unavailable"}
      end
    end
  end

  defp current_run(key, native, input) do
    if input_kind(input) == :async and
         is_nil(bound_run_id(field(field(input, :details), :lemonRun), native.session_id, key)) do
      {nil, nil, "unknown"}
    else
      case RunHistoryStore.fetch(key, limit: 200) do
        {:ok, runs} -> match_branch_run(native.entries, runs, native.session_id, key, input)
        _ -> {nil, nil, "unavailable"}
      end
    end
  end

  # Both managed human and asynchronous peer inputs bind their own invocation.
  # Peer provenance (notably details.run_id) never owns the receiving turn.
  defp match_branch_run(entries, runs, native_id, key, input) do
    case input_kind(input) do
      :async ->
        match_bound_run(field(field(input, :details), :lemonRun), runs, native_id, key)

      :user ->
        message = field(input, :message)

        if Map.has_key?(message, "lemonRun") or Map.has_key?(message, :lemonRun),
          do: match_bound_run(field(message, :lemonRun), runs, native_id, key),
          else: match_legacy_branch_run(entries, runs)

      nil ->
        {nil, nil, "ok"}
    end
  end

  defp match_bound_run(binding, runs, native_id, key) do
    case bound_run_id(binding, native_id, key) do
      nil ->
        {nil, nil, "unknown"}

      id ->
        case Enum.filter(runs, fn {run_id, run} ->
               run_id == id and field(field(run, :summary), :session_key) == key and
                 field(run, :session_key) in [nil, key]
             end) do
          [{^id, run}] -> {id, run, "ok"}
          _ -> {nil, nil, "unknown"}
        end
    end
  end

  defp bound_run_id(binding, native_id, key) do
    case binding do
      %{"id" => id, "sessionKey" => ^key, "sessionId" => ^native_id}
      when is_binary(id) and id != "" ->
        id

      _ ->
        nil
    end
  end

  # The selected branch, not the latest session run, determines offline identity.
  # Match the exact prompt and start interval just as ACP history reconciliation
  # does; ambiguity is unknown, never an abandoned branch's answer.
  defp match_legacy_branch_run(entries, runs) do
    users = Enum.filter(entries, &(field(field(&1, :message), :role) in [:user, "user"]))

    case Enum.take(users, -2) do
      [] ->
        {nil, nil, "ok"}

      users ->
        user = List.last(users)
        previous = if length(users) == 2, do: entry_ms(hd(users))
        timestamp = entry_ms(user)
        prompt = message_text(field(user, :message))

        matches =
          Enum.filter(runs, fn {_id, run} ->
            started = milliseconds(field(run, :started_at))

            field(field(run, :summary), :prompt) == prompt and is_integer(started) and
              is_integer(timestamp) and started <= timestamp and
              (is_nil(previous) or started > previous)
          end)

        case matches do
          [{id, run}] -> {id, run, "ok"}
          _ -> {nil, nil, "unknown"}
        end
    end
  end

  # RunStore summaries are immutable and published only by synchronous finalize.
  # A malformed completion map is unknown, not proof of a terminal transition.
  defp committed_completion(run) do
    completed = field(field(run, :summary), :completed)
    if is_map(completed) and is_boolean(field(completed, :ok)), do: completed
  end

  # History rows already carry their retained events. The strict live read
  # selects the committed run but omits its event buffer; attach that buffer
  # only from a display read of the same record.
  defp with_terminal_events(%{events: _} = run, _run_id), do: run

  defp with_terminal_events(%{summary: summary, started_at: started_at} = run, run_id) do
    case Store.get_run_with_events(run_id) do
      %{summary: ^summary, started_at: ^started_at, events: events} ->
        Map.put(run, :events, events)

      _ ->
        run
    end
  end

  defp with_terminal_events(run, _run_id), do: run

  defp phase(_native, completed, _streaming, _status) when is_map(completed) do
    cond do
      cancelled?(completed) -> "cancelled"
      field(completed, :ok) == true -> "completed"
      true -> "failed"
    end
  end

  defp phase(_native, _completed, true, _status), do: "running"
  defp phase(%{entries: []}, _completed, false, "ok"), do: "idle"
  defp phase(_, _, _, _), do: "unknown"

  defp cancelled?(completed) do
    error = field(completed, :error)

    field(field(completed, :meta), :cancelled) == true or
      Enum.any?([error, field(error, :reason), field(error, :type)], fn reason ->
        reason in [
          :aborted,
          :cancelled,
          :canceled,
          :acp_cancel,
          "aborted",
          "cancelled",
          "canceled",
          "acp_cancel"
        ]
      end)
  end

  defp append_partial(rows, partial, run_id, true) when is_map(partial) do
    entry = %{type: :message, id: "snapshot:#{run_id}:partial", message: partial}
    rows ++ ChatHistory.native_messages([entry], true)
  end

  defp append_partial(rows, _, _, _), do: rows

  # Project each side of the actual journal boundary separately. Async inputs
  # have no human row in ChatHistory, so a last-user/content heuristic would
  # incorrectly relabel the preceding human answer and unfinished tool calls.
  defp split_current_turn(entries) do
    {boundary, _count} =
      Enum.reduce(entries, {nil, 0}, fn entry, {boundary, index} ->
        {if(input_kind(entry), do: index, else: boundary), index + 1}
      end)

    if is_nil(boundary), do: {entries, []}, else: Enum.split(entries, boundary)
  end

  defp input_kind(entry) do
    cond do
      field(entry, :type) in [:message, "message"] and
          field(field(entry, :message), :role) in [:user, "user"] ->
        :user

      field(entry, :type) in [:custom_message, "customMessage"] and
          (field(entry, :custom_type) || field(entry, :customType)) == "async_followup" ->
        :async

      true ->
        nil
    end
  end

  defp tag_current_turn(rows, nil), do: rows
  defp tag_current_turn(rows, run_id), do: Enum.map(rows, &Map.put(&1, "runId", run_id))

  defp actions(rows, run_id, streaming) do
    rows
    |> Enum.filter(&(&1["role"] in ["tool_use", "tool_result"]))
    |> Enum.reduce(%{}, fn row, actions ->
      id = row["toolCallId"]
      old = Map.get(actions, id)

      if old && old["phase"] == "completed" && row["phase"] != "completed",
        do: actions,
        else: Map.put(actions, id, row)
    end)
    |> Map.values()
    |> Enum.sort_by(&(&1["toolCallId"] || ""))
    |> Enum.map(fn row ->
      active_attempt = streaming and is_binary(run_id) and row["runId"] == run_id

      if not active_attempt and row["phase"] == "started",
        do: row |> Map.put("phase", "unknown") |> Map.put("ok", nil),
        else: row
    end)
  end

  defp approvals(key, run_id, owner, %{auth: auth}) do
    if Authorize.authorize(auth, "exec.approvals.get", [:approvals]) == :ok do
      read(fn ->
        now = LemonCore.Clock.now_ms()
        {:ok, pending} = ExecApprovalStore.fetch_pending_list()
        runs = approval_runs(key, run_id, owner)

        items =
          pending
          |> Enum.filter(fn {_id, p} ->
            expiry = field(p, :expires_at_ms)

            field(p, :session_key) == key and
              MapSet.member?(runs, field(p, :run_id)) and
              (field(p, :run_id) != run_id or field(p, :session_id) == owner) and
              (is_nil(expiry) or (is_integer(expiry) and expiry > now))
          end)
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {_id, p} -> approval(ExecApprovalsGet.format_pending(p)) end)

        collection(items, 16_384, @approval_private_keys)
      end)
    else
      %{"status" => "forbidden"}
    end
  end

  # Allowlisted display fields (command, path, plan, hashes) plus a bounded
  # preview of the remaining arguments. `truncated` reports a field clipped by
  # the collection's 4 KiB string bound or a cut preview, `planTruncated` a
  # clipped plan, so a client never approves what it could not show in full.
  defp approval(projected) do
    action = if is_map(projected["action"]), do: projected["action"], else: %{}
    public = public_fields(action, @approval_action_fields)

    preview =
      approval_preview(Map.drop(action, @approval_action_fields ++ @approval_private_keys))

    plan_cut = clipped?(public["plan"])

    cut =
      plan_cut or clipped?(Map.delete(public, "plan")) or clipped?(projected["rationale"]) or
        (is_binary(preview) and byte_size(preview) > @approval_preview_bytes)

    projected
    |> Map.put("action", public)
    |> Map.put("argumentsPreview", preview && text(preview, @approval_preview_bytes))
    |> Map.put("planTruncated", plan_cut)
    |> Map.put("truncated", cut)
  end

  defp approval_preview(arguments) when map_size(arguments) == 0, do: nil

  defp approval_preview(arguments) do
    case Jason.encode(arguments, pretty: true) do
      {:ok, json} -> safe_text(json)
      {:error, _} -> arguments |> inspect(limit: 50, printable_limit: 4_096) |> safe_text()
    end
  end

  defp approval_runs(key, run_id, owner) when is_binary(run_id) and run_id != "" do
    case ControlPlaneProvider.query(:list_tasks, []) do
      tasks when is_list(tasks) ->
        tasks =
          Enum.filter(tasks, fn {_id, task} ->
            field(task, :session_key) == key and is_binary(field(task, :run_id))
          end)

        lineage = task_lineage(tasks, MapSet.new([run_id]), run_id, owner)

        Enum.reduce(tasks, MapSet.new([run_id]), fn {_id, task}, runs ->
          id = field(task, :run_id)

          if MapSet.member?(lineage, id) and field(task, :status) in [:queued, :running] do
            MapSet.put(runs, id)
          else
            runs
          end
        end)

      _ ->
        raise "task lineage unavailable"
    end
  end

  defp approval_runs(_key, _run_id, _owner), do: MapSet.new()

  defp task_lineage(tasks, runs, root_run, owner) do
    expanded =
      Enum.reduce(tasks, runs, fn {_id, task}, acc ->
        parent = field(task, :parent_run_id)

        if MapSet.member?(runs, parent) and
             (parent != root_run or field(task, :parent_session_id) == owner) do
          MapSet.put(acc, field(task, :run_id))
        else
          acc
        end
      end)

    if MapSet.equal?(expanded, runs),
      do: runs,
      else: task_lineage(tasks, expanded, root_run, owner)
  end

  defp children(key, owner, content?) do
    case ControlPlaneProvider.query(:list_tasks, []) do
      tasks when is_list(tasks) ->
        items =
          tasks
          |> Enum.filter(fn {_id, record} ->
            (field(record, :session_key) == key and
               field(record, :parent_session_id) == owner) or
              field(record, :parent_session_key) == key
          end)
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {id, record} ->
            status = field(record, :status)

            %{
              "taskId" => id,
              "runId" => field(record, :run_id),
              "parentRunId" => field(record, :parent_run_id),
              "status" => label(status),
              "terminal" => status in [:completed, :error, :cancelled, :timeout, :aborted],
              "sessionId" => field(record, :session_id),
              "answer" => if(content?, do: child_answer(field(record, :result)))
            }
          end)

        collection(items, 8_192)

      _ ->
        %{"status" => "unavailable"}
    end
  end

  defp child_answer(%{answer: answer}) when is_binary(answer), do: answer
  defp child_answer(%{"answer" => answer}) when is_binary(answer), do: answer
  defp child_answer(answer) when is_binary(answer), do: answer
  defp child_answer(_), do: nil

  defp processes(owner) do
    case ControlPlaneProvider.query(:session_process_receipts, [owner]) do
      {:ok, receipts} when is_list(receipts) ->
        items =
          Enum.map(receipts, fn receipt ->
            %{
              "identity" => field(receipt, :identity),
              "classification" => label(field(receipt, :classification)),
              "reason" => label(field(receipt, :reason)),
              "status" => label(field(receipt, :status))
            }
          end)

        collection(items, 8_192)

      _ ->
        %{"status" => "unavailable"}
    end
  end

  defp todos(key, cwd, content?) do
    case ControlPlaneProvider.query(:session_todos, [key, cwd]) do
      {:ok, items, revision} when is_list(items) ->
        fields = if content?, do: @todo_fields, else: @metadata_todo_fields
        items = Enum.map(items, &public_fields(&1, fields))
        collection(items, 8_192) |> Map.put("revision", clean_revision(revision))

      _ ->
        %{"status" => "unavailable"}
    end
  end

  defp clean_revision({generation, entry}),
    do: [generation, if(is_binary(entry), do: text(entry, 1024))]

  defp clean_revision(_), do: nil

  defp plan(value, content?) when is_map(value) do
    content = field(value, :content)

    if is_nil(content) and not is_nil(field(value, :path)) do
      %{"status" => "unavailable"}
    else
      %{
        "status" => "ok",
        "value" => %{
          "mode" => field(value, :mode),
          "content" => if(content? and is_binary(content), do: text(content, 8_192)),
          "truncated" => content? and is_binary(content) and byte_size(safe_text(content)) > 8_192
        }
      }
    end
  end

  defp plan(_, _content?), do: %{"status" => "unavailable"}

  defp collection(items, budget, drop_keys \\ @private_keys) do
    projected =
      items |> Enum.take(100) |> Enum.map(&LemonCore.Redact.project(&1, drop_keys: drop_keys))

    {bounded, cut} = fit(projected, budget, false)

    %{
      "status" => "ok",
      "items" => bounded,
      "truncated" => cut or length(items) > 100 or Enum.any?(items, &clipped?/1)
    }
  end

  defp fit(items, budget, newest) do
    ordered = if newest, do: Enum.reverse(items), else: items

    {kept, _left, cut} =
      Enum.reduce(ordered, {[], budget - 2, false}, fn item, {kept, left, cut} ->
        size = byte_size(Jason.encode!(item)) + 1
        if size <= left, do: {[item | kept], left - size, cut}, else: {kept, left, true}
      end)

    {if(newest, do: kept, else: Enum.reverse(kept)), cut}
  end

  defp snapshot_row(row, false),
    do:
      row |> Map.take(@metadata_row_fields) |> LemonCore.Redact.project(drop_keys: @private_keys)

  defp snapshot_row(row, true) do
    public =
      row
      |> Map.take(@row_fields)
      |> Map.put("arguments", public_fields(row["arguments"], @argument_fields))
      |> Map.put("details", public_fields(row["details"], @detail_fields))

    projected = LemonCore.Redact.project(public, drop_keys: @private_keys)
    Map.put(projected, "truncated", row["truncated"] == true or clipped?(public))
  end

  defp public_fields(value, fields) when is_map(value) do
    Enum.flat_map(fields, fn key ->
      found =
        case Map.fetch(value, key) do
          :error -> Map.fetch(value, Map.fetch!(@public_key_atoms, key))
          present -> present
        end

      case found do
        {:ok, item} -> [{key, public_scalar(item)}]
        :error -> []
      end
    end)
    |> Map.new()
  end

  defp public_fields(_, _), do: %{}

  defp public_scalar(value) when is_binary(value) or is_number(value) or is_atom(value), do: value

  defp public_scalar(value) when is_list(value),
    do: Enum.map(Enum.take(value, 100), &public_scalar/1)

  defp public_scalar(_), do: nil

  defp clipped?(value) when is_binary(value), do: byte_size(safe_text(value)) > 4_096

  defp clipped?(value) when is_map(value),
    do: Enum.any?(value, fn {_key, item} -> clipped?(item) end)

  defp clipped?(value) when is_list(value),
    do: length(value) > 100 or Enum.any?(value, &clipped?/1)

  defp clipped?(_), do: false

  defp answer(rows) do
    # The caller supplies only this input's projected rows, including async
    # turns whose custom-message boundary has no human transcript row.
    rows
    |> Enum.reverse()
    |> Enum.take_while(&(&1["role"] != "user"))
    |> Enum.find(&(&1["role"] == "assistant"))
    |> field(:content)
    |> then(&(&1 || ""))
  end

  defp message_text(message) do
    case field(message, :content) do
      text when is_binary(text) ->
        text

      blocks when is_list(blocks) ->
        blocks
        |> Enum.filter(&(field(&1, :type) in [:text, "text"]))
        |> Enum.map(&(field(&1, :text) || ""))
        |> Enum.join("\n")

      _ ->
        ""
    end
  end

  defp field(value, key) when is_map(value),
    do: Map.get(value, key, Map.get(value, Atom.to_string(key)))

  defp field(_, _), do: nil

  defp entry_ms(entry),
    do: milliseconds(field(field(entry, :message), :timestamp) || field(entry, :timestamp))

  defp milliseconds(%DateTime{} = value), do: DateTime.to_unix(value, :millisecond)

  defp milliseconds(value) when is_integer(value) and value > 0 and value < 100_000_000_000,
    do: value * 1000

  defp milliseconds(value) when is_integer(value), do: value
  defp milliseconds(_), do: nil
  defp label(nil), do: nil
  defp label(value) when is_atom(value), do: Atom.to_string(value)
  defp label(value) when is_binary(value), do: text(value, 128)
  defp label(_), do: "unknown"
  defp safe_text(value) when is_binary(value), do: LemonCore.Redact.text(value)
  defp safe_text(_), do: ""
  defp text(value, limit), do: value |> safe_text() |> String.slice(0, limit) |> clip(limit)
  defp clip(value, limit) when byte_size(value) <= limit, do: value

  defp clip(value, limit),
    do:
      value
      |> String.codepoints()
      |> Enum.reduce_while({[], 0}, fn char, {chars, size} ->
        if size + byte_size(char) <= limit,
          do: {:cont, {[char | chars], size + byte_size(char)}},
          else: {:halt, {chars, size}}
      end)
      |> elem(0)
      |> Enum.reverse()
      |> IO.iodata_to_binary()

  defp digest(value),
    do:
      value
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

  defp retry(key, identity, reason),
    do:
      {:ok,
       %{
         "status" => "retry",
         "sessionKey" => key,
         "identity" => identity,
         "reason" => reason,
         "retrySafe" => true
       }}

  defp unavailable, do: {:error, {:unavailable, "Session snapshot authority unavailable", nil}}

  defp read(fun) do
    fun.()
  rescue
    _ -> %{"status" => "unavailable"}
  catch
    _, _ -> %{"status" => "unavailable"}
  end
end
