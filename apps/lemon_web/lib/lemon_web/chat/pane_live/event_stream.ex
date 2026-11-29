defmodule LemonWeb.Chat.PaneLive.EventStream do
  @moduledoc """
  Sequenced session event pipeline, gap replay, live delta coalescing, tool and
  reasoning item updates, and completion reduction for `LemonWeb.Chat.PaneLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, start_async: 3]

  alias LemonControlPlane.EventBridge
  alias LemonWeb.Chat.{Backend, Tool, Transcript}
  alias LemonWeb.Chat.PaneLive.{Approvals, Recovery, State}

  @flush_ms 40
  @pending_batch_limit 512
  @live_answer_bytes 65_536

  @cancel_reasons [
    :aborted,
    :cancelled,
    :canceled,
    :acp_cancel,
    :user_requested,
    :assistant_aborted,
    "aborted",
    "cancelled",
    "canceled",
    "acp_cancel",
    "user_requested",
    "assistant_aborted",
    "Cancelled by user",
    "Cancelled: acp_cancel",
    "Cancelled: user_requested"
  ]

  # ── Cursors & sequenced batches ─────────────────────────────────────────

  def adopt_cursor(socket, cursor) do
    events = socket.assigns.events

    cond do
      is_map(events.cursor) -> socket
      cursor?(cursor) -> assign(socket, :events, %{events | cursor: cursor})
      true -> adopt_without_cursor(socket, :from_start)
    end
  end

  def adopt_without_cursor(socket, adopt) do
    events = socket.assigns.events

    if is_nil(events.cursor) and events.adopt == :wait,
      do: assign(socket, :events, %{events | adopt: adopt}),
      else: socket
  end

  # Delivery fenced itself. Missed sequenced batches are replayed from the
  # cursor; approvals are reread because their events may be among the lost.
  # Without a cursor there is nothing to continue from, so reread everything.
  def handle_overflow(socket) do
    socket = State.replace_delivery(socket)
    cursor = socket.assigns.events.cursor

    if is_map(cursor) do
      {:noreply,
       socket
       |> assign(:approvals, Approvals.load(socket.assigns.session_key))
       |> start_replay(cursor)}
    else
      {:noreply, Recovery.full_resync(socket)}
    end
  end

  def handle_session_event(%LemonCore.Event{meta: meta} = event, socket) do
    if is_map(meta) and meta[:session_key] == socket.assigns.session_key do
      case live_batch(event) do
        {:ok, batch} -> {:noreply, on_batch(socket, batch)}
        :error -> {:noreply, Recovery.full_resync(socket)}
      end
    else
      {:noreply, socket}
    end
  end

  def live_batch(%LemonCore.Event{payload: %{cursor: cursor, events: events}})
      when is_list(events) do
    if cursor?(cursor) do
      inner =
        Enum.flat_map(events, fn event ->
          case safe_project(event) do
            {name, payload} when is_map(payload) -> [{name, payload, event}]
            _ -> []
          end
        end)

      {:ok, %{cursor: cursor, events: inner}}
    else
      :error
    end
  end

  def live_batch(_event), do: :error

  def on_batch(socket, batch) do
    events = socket.assigns.events
    cursor = events.cursor
    seq = batch.cursor["seq"]

    cond do
      events.replay != nil ->
        buffer_batch(socket, batch)

      is_map(cursor) and same_stream?(cursor, batch.cursor) ->
        cond do
          seq <= cursor["seq"] -> socket
          seq == cursor["seq"] + 1 -> apply_batch(socket, batch)
          true -> socket |> buffer_batch(batch) |> start_replay(cursor)
        end

      # A new owner process starts its own stream at 1. Any other stream
      # change (a rewound or switched branch) invalidates the transcript.
      is_map(cursor) ->
        if seq == 1, do: apply_batch(socket, batch), else: Recovery.full_resync(socket)

      events.adopt == :wait ->
        buffer_batch(socket, batch)

      events.adopt == :from_start and seq > 1 ->
        socket |> buffer_batch(batch) |> start_replay(Map.put(batch.cursor, "seq", 0))

      true ->
        apply_batch(socket, batch)
    end
  end

  def drain_pending(socket) do
    events = socket.assigns.events

    if events.replay != nil or events.pending == %{} or
         (is_nil(events.cursor) and events.adopt == :wait) do
      socket
    else
      events.pending
      |> Map.values()
      |> Enum.sort_by(& &1.cursor["seq"])
      |> Enum.reduce(assign(socket, :events, %{events | pending: %{}}), &on_batch(&2, &1))
    end
  end

  def start_replay(socket, from) do
    events = socket.assigns.events

    if events.replay do
      socket
    else
      ref = make_ref()
      key = socket.assigns.session_key

      socket
      |> assign(:events, %{events | replay: ref})
      |> start_async(:replay, fn -> {ref, from, Backend.events(key, from)} end)
    end
  end

  def install_replay(socket, from, {:ok, %{entries: entries, cursor: last, more?: more?}}) do
    socket = assign(socket, :events, %{socket.assigns.events | cursor: from, replay: nil})

    with {:ok, batches} <- replay_batches(entries),
         %Phoenix.LiveView.Socket{} = socket <- apply_replayed(socket, batches),
         ^last <- socket.assigns.events.cursor do
      if more?, do: start_replay(socket, last), else: drain_pending(socket)
    else
      _ -> Recovery.full_resync(socket)
    end
  end

  def install_replay(socket, _from, _result), do: Recovery.full_resync(socket)

  def safe_project(event) do
    EventBridge.project(event)
  rescue
    _ -> nil
  end

  # ── Unsequenced session-topic events ────────────────────────────────────

  def on_unsequenced_started(socket, payload) do
    if mine?(socket, payload) and payload["parentRunId"] not in [nil, ""],
      do: Recovery.request_snapshot(socket),
      else: socket
  end

  # A run that never reached the native session (for example a runtime
  # failure) has no sequenced completion. Every other unsequenced completion
  # is either already applied, still on its way as a batch, or a child run
  # whose state the snapshot reports.
  def on_unsequenced_completed(socket, payload, event) do
    run_id = payload["runId"]
    events = socket.assigns.events

    cond do
      not mine?(socket, payload) or not is_binary(run_id) ->
        socket

      run_id in socket.assigns.terminal_runs or
          MapSet.member?(socket.assigns.sequenced_runs, run_id) ->
        socket

      run_id != socket.assigns.run.run_id or events.replay != nil or events.pending != %{} or
          (is_nil(events.cursor) and events.adopt == :wait) ->
        Recovery.request_snapshot(socket)

      true ->
        apply_completed(socket, payload, event)
    end
  end

  # ── Run reducer & live streaming ────────────────────────────────────────

  # The one run-state reducer shared by live events and snapshots. The same
  # run keeps its status, so a requested stop survives; a different run
  # consumes the oldest queued follow-up.
  def run_started(socket, run_id, model) do
    run = socket.assigns.run

    if run.run_id == run_id and run.status in [:running, :stopping] do
      assign(socket, :run, %{run | model: model || run.model})
    else
      queued =
        if run.run_id != run_id,
          do: Enum.drop(socket.assigns.queued, 1),
          else: socket.assigns.queued

      assign(socket,
        run: %{status: :running, run_id: run_id, started_at_ms: State.now(), model: model},
        last_run_id: run_id,
        queued: queued
      )
    end
  end

  def flush(socket) do
    _ = if socket.assigns.flush_timer, do: Process.cancel_timer(socket.assigns.flush_timer)

    socket.assigns.dirty
    |> Enum.reduce(socket, fn run_id, socket ->
      case socket.assigns.segments[run_id] do
        nil -> socket
        segment -> State.insert(socket, segment)
      end
    end)
    |> assign(dirty: MapSet.new(), flush_timer: nil)
  end

  # ── Private helpers ─────────────────────────────────────────────────────

  defp cursor?(%{"version" => 1, "sessionId" => id, "streamId" => stream, "seq" => seq} = cursor)
       when map_size(cursor) == 4 and is_binary(id) and is_binary(stream) and is_integer(seq) and
              seq >= 0,
       do: true

  defp cursor?(_), do: false

  defp same_stream?(a, b),
    do: a["sessionId"] == b["sessionId"] and a["streamId"] == b["streamId"]

  defp replay_batches(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn
      %{"cursor" => cursor, "events" => events}, {:ok, acc} when is_list(events) ->
        if cursor?(cursor) do
          inner =
            for %{"event" => name, "payload" => payload} when is_map(payload) <- events,
                do: {name, payload, nil}

          {:cont, {:ok, [%{cursor: cursor, events: inner} | acc]}}
        else
          {:halt, :error}
        end

      _entry, _acc ->
        {:halt, :error}
    end)
    |> case do
      {:ok, batches} -> {:ok, Enum.reverse(batches)}
      :error -> :error
    end
  end

  defp buffer_batch(socket, batch) do
    events = socket.assigns.events
    pending = Map.put(events.pending, {batch.cursor["streamId"], batch.cursor["seq"]}, batch)

    cond do
      map_size(pending) <= @pending_batch_limit ->
        assign(socket, :events, %{events | pending: pending})

      # Everything buffered follows the cursor; the replay rereads it.
      is_map(events.cursor) ->
        assign(socket, :events, %{events | pending: %{}})

      true ->
        Recovery.full_resync(socket)
    end
  end

  defp apply_batch(socket, batch) do
    key = socket.assigns.session_key
    socket = assign(socket, :events, %{socket.assigns.events | cursor: batch.cursor})

    Enum.reduce(batch.events, socket, fn {name, payload, raw}, socket ->
      apply_session_event(socket, name, Map.put(payload, "sessionKey", key), raw)
    end)
  end

  defp apply_session_event(socket, "chat", %{"type" => "delta"} = payload, _raw),
    do: socket |> sequenced(payload) |> on_delta(payload)

  defp apply_session_event(socket, "agent", %{"type" => "started"} = payload, _raw),
    do: socket |> sequenced(payload) |> on_started(payload)

  defp apply_session_event(socket, "agent", %{"type" => "tool_use"} = payload, _raw),
    do: socket |> sequenced(payload) |> on_tool(payload)

  defp apply_session_event(socket, "agent", %{"type" => "completed"} = payload, raw),
    do: apply_completed(socket, payload, raw)

  defp apply_session_event(socket, _name, _payload, _raw), do: socket

  defp sequenced(socket, %{"runId" => run_id}) when is_binary(run_id) do
    if run_id in socket.assigns.terminal_runs,
      do: socket,
      else: assign(socket, :sequenced_runs, MapSet.put(socket.assigns.sequenced_runs, run_id))
  end

  defp sequenced(socket, _payload), do: socket

  defp apply_replayed(socket, batches) do
    Enum.reduce_while(batches, socket, fn batch, socket ->
      cursor = socket.assigns.events.cursor

      if same_stream?(cursor, batch.cursor) and batch.cursor["seq"] == cursor["seq"] + 1,
        do: {:cont, apply_batch(socket, batch)},
        else: {:halt, :gap}
    end)
  end

  defp mine?(socket, payload) do
    case payload["sessionKey"] do
      nil -> true
      key -> key == socket.assigns.session_key
    end
  end

  defp on_delta(socket, payload) do
    run_id = payload["runId"] || socket.assigns.run.run_id || "run"
    text = payload["text"]

    cond do
      run_id in socket.assigns.terminal_runs or
          MapSet.member?(socket.assigns.clipped_runs, run_id) ->
        socket

      not mine?(socket, payload) or not is_binary(text) or text == "" ->
        socket

      true ->
        append_live_delta(socket, run_id, text)
    end
  end

  # The live segment is bounded; past the bound the run's full text is
  # reloaded from history when it ends.
  defp append_live_delta(socket, run_id, text) do
    segment = socket.assigns.segments[run_id] || Transcript.assistant_item(run_id, "", true)

    if byte_size(segment.text) + byte_size(text) > @live_answer_bytes do
      socket
      |> close_segment(run_id)
      |> assign(:clipped_runs, MapSet.put(socket.assigns.clipped_runs, run_id))
      |> State.notice_item(
        "info",
        "This reply is too long to stream here. Its full text appears when the run finishes."
      )
    else
      segment = %{segment | text: segment.text <> text}

      socket
      |> assign(
        segments: Map.put(socket.assigns.segments, run_id, segment),
        dirty: MapSet.put(socket.assigns.dirty, run_id),
        streamed_runs: MapSet.put(socket.assigns.streamed_runs, run_id)
      )
      |> mark_running(run_id)
      |> schedule_flush()
    end
  end

  defp on_started(socket, payload) do
    run_id = payload["runId"]

    cond do
      run_id in socket.assigns.terminal_runs ->
        socket

      not mine?(socket, payload) or not is_binary(run_id) ->
        socket

      payload["parentRunId"] not in [nil, ""] ->
        Recovery.request_snapshot(socket)

      true ->
        socket
        |> run_started(run_id, payload["model"])
        |> assign(control_notice: nil, approval_notice: nil)
        |> State.ensure_cwd()
    end
  end

  defp mark_running(socket, run_id) do
    case socket.assigns.run do
      %{status: status}
      when status in [:idle, :unavailable] and is_binary(run_id) and run_id != "run" ->
        assign(socket,
          run: %{status: :running, run_id: run_id, started_at_ms: State.now(), model: nil},
          last_run_id: run_id
        )

      _ ->
        socket
    end
  end

  defp on_tool(socket, payload) do
    action = payload["action"] || %{}
    kind = to_string(Tool.f(action, :kind) || "")
    run_id = payload["runId"] || socket.assigns.run.run_id || "run"

    cond do
      run_id in socket.assigns.terminal_runs ->
        socket

      not mine?(socket, payload) ->
        socket

      kind == "approval" ->
        socket

      kind == "reasoning" ->
        on_reasoning(socket, run_id, action, payload)

      true ->
        case Tool.from_live(payload, State.now()) do
          nil ->
            socket

          tool ->
            socket =
              if tool.phase == "started", do: close_segment(socket, run_id), else: flush(socket)

            merged = Tool.merge(socket.assigns.tools[tool.id], tool)

            socket
            |> assign(:tools, bounded_tools(socket.assigns.tools, merged))
            |> mark_running(payload["runId"])
            |> State.insert(merged)
        end
    end
  end

  defp bounded_tools(tools, tool) do
    tools = Map.put(tools, tool.id, tool)

    if map_size(tools) > Transcript.max_items() do
      {oldest, _} =
        Enum.min_by(tools, fn {id, entry} -> {entry.started_ms || 0, id} end)

      Map.delete(tools, oldest)
    else
      tools
    end
  end

  defp on_reasoning(socket, run_id, action, payload) do
    reasoning = Tool.f(Tool.f(action, :detail) || %{}, :reasoning) || %{}
    text = Tool.f(reasoning, :text)
    action_id = to_string(Tool.f(action, :id) || "reasoning")

    if is_binary(text) and String.trim(text) != "" do
      done? = payload["phase"] in [:completed, "completed"]
      State.insert(socket, Transcript.thinking_item(run_id, action_id, text, not done?))
    else
      socket
    end
  end

  # `event` is the raw completion for live batches and nil for replayed ones,
  # whose projected answer is a bounded preview. A preview or a clipped live
  # segment is never shown as the answer: history supplies the full text.
  defp apply_completed(socket, payload, event) do
    run_id = payload["runId"] || socket.assigns.run.run_id || "run"

    if mine?(socket, payload) and run_id not in socket.assigns.terminal_runs do
      full = full_answer(event)
      answer = full || payload["answer"]
      streamed? = MapSet.member?(socket.assigns.streamed_runs, run_id)
      segment = socket.assigns.segments[run_id]

      reload? =
        MapSet.member?(socket.assigns.clipped_runs, run_id) or
          (not streamed? and is_nil(full) and is_binary(answer) and byte_size(answer) > 500)

      socket =
        cond do
          reload? ->
            close_segment(socket, run_id)

          # Joined mid-run (mount/reconnect): replace the partial tail with the
          # whole answer instead of appending it a second time.
          segment && MapSet.member?(socket.assigns.resumed_runs, run_id) && is_binary(answer) &&
            answer != segment.text && String.ends_with?(answer, segment.text) ->
            socket
            |> assign(
              :segments,
              Map.put(socket.assigns.segments, run_id, %{segment | text: answer})
            )
            |> assign(:dirty, MapSet.put(socket.assigns.dirty, run_id))
            |> close_segment(run_id)

          true ->
            socket = close_segment(socket, run_id)

            if not streamed? and is_binary(answer) and String.trim(answer) != "" and
                 payload["ok"] != false,
               do: State.insert(socket, Transcript.assistant_item(run_id, answer, false)),
               else: socket
        end

      ok? = payload["ok"] == true
      current? = socket.assigns.run.run_id in [nil, run_id]

      socket =
        socket
        |> maybe_failure_notice(ok?, payload, event)
        |> State.insert(
          Transcript.run_item(run_id, %{
            ok: ok?,
            model:
              payload["model"] || (current? && socket.assigns.run.model) ||
                socket.assigns.meta.model,
            duration_ms: payload["durationMs"],
            usage: payload["usage"]
          })
        )
        |> assign(
          streamed_runs: MapSet.delete(socket.assigns.streamed_runs, run_id),
          sequenced_runs: MapSet.delete(socket.assigns.sequenced_runs, run_id),
          clipped_runs: MapSet.delete(socket.assigns.clipped_runs, run_id),
          terminal_runs:
            Enum.take([run_id | socket.assigns.terminal_runs], State.terminal_run_limit()),
          resumed_runs: MapSet.delete(socket.assigns.resumed_runs, run_id)
        )

      socket =
        if current?,
          do: assign(socket, run: State.idle_run(), control_notice: nil, last_run_id: run_id),
          else: socket

      State.notify_parent(socket, :sessions_changed)

      socket
      |> State.ensure_cwd()
      |> then(fn socket ->
        cond do
          not connected?(socket) ->
            socket

          reload? ->
            socket
            |> State.load_context()
            |> State.load_plan()
            |> Recovery.request_snapshot(:full)

          true ->
            socket
            |> State.load_context()
            |> State.load_plan()
            |> Recovery.request_terminal_snapshot(run_id)
        end
      end)
    else
      socket
    end
  end

  defp full_answer(%LemonCore.Event{payload: payload}) do
    completed = Tool.f(payload, :completed) || payload

    case Tool.f(completed, :answer) do
      answer when is_binary(answer) -> answer
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp full_answer(_event), do: nil

  defp maybe_failure_notice(socket, true, _payload, _event), do: socket

  defp maybe_failure_notice(socket, _ok, payload, event) do
    if payload["cancelled"] == true or cancelled_reason?(event),
      do: State.insert(socket, Transcript.notice_item("info", "Run stopped.")),
      else: State.insert(socket, Transcript.notice_item("danger", failure_text(event)))
  end

  defp cancelled_reason?(event), do: failure_reason(event) == :cancelled

  defp failure_text(event) do
    case failure_reason(event) do
      :runtime ->
        "The run could not start because the execution runtime is unavailable. Check runtime status and try again."

      :timeout ->
        "The run timed out before it finished. Try again or use a smaller request."

      _ ->
        "The run did not finish. Check runtime status and try again."
    end
  end

  defp failure_reason(%LemonCore.Event{payload: payload}) do
    completed = Tool.f(payload, :completed) || payload
    error = Tool.f(completed, :error)
    reason = Tool.f(error, :reason) || Tool.f(error, :type) || error

    cond do
      reason in @cancel_reasons ->
        :cancelled

      reason in [
        :runtime_unavailable,
        :runtime_submission_failed,
        "runtime_unavailable",
        "runtime_submission_failed"
      ] ->
        :runtime

      reason in [:timeout, :timed_out, "timeout", "timed_out"] ->
        :timeout

      true ->
        :other
    end
  rescue
    _ -> :other
  end

  defp failure_reason(_event), do: :other

  defp schedule_flush(%{assigns: %{flush_timer: nil}} = socket),
    do: assign(socket, :flush_timer, Process.send_after(self(), :flush, @flush_ms))

  defp schedule_flush(socket), do: socket

  # A tool starting ends the text segment before it: later deltas open a new
  # reply below the tool card, in the order the agent produced them.
  defp close_segment(socket, run_id) do
    socket = flush(socket)

    case Map.pop(socket.assigns.segments, run_id) do
      {nil, _} ->
        socket

      {segment, rest} ->
        socket |> assign(:segments, rest) |> State.insert(%{segment | streaming: false})
    end
  end
end
