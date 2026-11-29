defmodule LemonWeb.Chat.PaneLive.Recovery do
  @moduledoc """
  Session state snapshots (`sessions.snapshot`), full history reloads, retry
  backoff, and snapshot run-phase reduction for `LemonWeb.Chat.PaneLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, start_async: 3, stream: 4]

  alias LemonWeb.Chat.{Backend, Subagents, Transcript}
  alias LemonWeb.Chat.PaneLive.{Approvals, EventStream, State}

  @snapshot_backoff_ms [1_000, 2_000, 5_000, 10_000, 30_000, 60_000]

  # `:state` reads the owner snapshot; `:full` also reloads `chat.history`
  # and replaces the transcript (only after a stream change or an expired
  # cursor). A `:full` request supersedes an in-flight `:state` read; any other
  # request made while one is in flight runs once after it.
  def request_snapshot(socket, mode \\ :state) do
    recovery = socket.assigns.recovery

    cond do
      not connected?(socket) ->
        socket

      recovery.inflight == :full or (recovery.inflight == :state and mode == :state) ->
        assign(socket, :recovery, %{recovery | queued: queued_mode(recovery.queued, mode)})

      true ->
        start_snapshot(socket, mode)
    end
  end

  # One state read per run, after it ends: the transcript already has the
  # run's text, the snapshot refreshes approvals, todos, processes and children.
  def request_terminal_snapshot(socket, run_id) do
    recovery = socket.assigns.recovery

    if run_id in recovery.refreshed_runs do
      socket
    else
      refreshed = Enum.take([run_id | recovery.refreshed_runs], State.terminal_run_limit())

      socket
      |> assign(:recovery, %{recovery | refreshed_runs: refreshed})
      |> request_snapshot()
    end
  end

  # The stream cannot be continued (changed branch, expired cursor, failed
  # replay): reload history and state together, then follow the new cursor.
  def full_resync(socket) do
    socket
    |> assign(:events, State.new_event_stream())
    |> request_snapshot(:full)
  end

  def handle_async_ok({generation, mode, history, result}, socket) do
    recovery = socket.assigns.recovery

    if generation == recovery.generation do
      socket =
        socket
        |> assign(:recovery, %{recovery | inflight: nil})
        |> then(&if(mode == :full, do: install_history(&1, history), else: &1))
        |> install_snapshot(result)
        |> EventStream.drain_pending()

      {:noreply, run_queued_snapshot(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_async_exit(socket) do
    recovery = socket.assigns.recovery
    history = {:error, "Session history could not be reloaded. Reopen the chat to retry."}

    socket =
      socket
      |> assign(:recovery, %{recovery | inflight: nil})
      |> then(&if(recovery.inflight == :full, do: install_history(&1, history), else: &1))
      |> install_snapshot({:error, :exit})
      |> EventStream.drain_pending()

    {:noreply, run_queued_snapshot(socket)}
  end

  def handle_retry_timer(ref, socket) do
    recovery = socket.assigns.recovery

    if recovery.timer == ref,
      do: {:noreply, socket |> assign(:recovery, %{recovery | timer: nil}) |> request_snapshot()},
      else: {:noreply, socket}
  end

  defp queued_mode(:full, _mode), do: :full
  defp queued_mode(_queued, mode), do: mode

  defp start_snapshot(socket, mode) do
    socket = State.ensure_cwd(socket)
    recovery = socket.assigns.recovery
    key = socket.assigns.session_key
    cwd = socket.assigns.cwd
    generation = recovery.generation + 1

    socket
    |> assign(:recovery, %{recovery | generation: generation, inflight: mode, timer: nil})
    |> start_async(:recovery, fn ->
      history = if mode == :full, do: State.load_history(key, cwd)

      result =
        if is_binary(cwd), do: Backend.snapshot(key, cwd), else: State.workspace_unavailable()

      {generation, mode, history, result}
    end)
  end

  defp run_queued_snapshot(%{assigns: %{recovery: %{queued: nil}}} = socket), do: socket

  defp run_queued_snapshot(socket) do
    recovery = socket.assigns.recovery

    socket
    |> assign(:recovery, %{recovery | queued: nil})
    |> request_snapshot(recovery.queued)
  end

  defp schedule_snapshot_retry(socket) do
    recovery = socket.assigns.recovery
    ref = make_ref()
    delay = Enum.at(@snapshot_backoff_ms, recovery.failures, List.last(@snapshot_backoff_ms))
    Process.send_after(self(), {:snapshot_retry, ref}, delay)
    assign(socket, :recovery, %{recovery | failures: recovery.failures + 1, timer: ref})
  end

  defp install_history(socket, {:ok, items}) do
    _ = if socket.assigns.flush_timer, do: Process.cancel_timer(socket.assigns.flush_timer)
    run_id = socket.assigns.run.run_id

    socket
    |> assign(
      flush_timer: nil,
      segments: %{},
      dirty: MapSet.new(),
      streamed_runs: MapSet.new(),
      clipped_runs: MapSet.new(),
      resumed_runs: if(run_id, do: MapSet.new([run_id]), else: MapSet.new()),
      tools: Map.new(for(%{kind: :tool} = tool <- items, do: {tool.id, tool})),
      transcript_empty?: items == [],
      history_error: nil
    )
    |> stream(:items, items, reset: true, limit: -Transcript.max_items())
  end

  defp install_history(socket, {:error, message}), do: assign(socket, :history_error, message)

  defp install_snapshot(socket, {:ok, %{"identity" => identity, "snapshot" => snapshot} = result}) do
    unknown? = not known_phase?(snapshot["phase"], identity["runId"])

    socket
    |> reduce_snapshot_run(snapshot["phase"], identity["runId"])
    |> Approvals.install(snapshot["approvals"])
    |> assign(
      todos: snapshot["todos"],
      processes: snapshot["processes"],
      subagents: Subagents.from_recovery(snapshot["children"]),
      state_notice: if(unknown?, do: "Current run state is unavailable."),
      recovery: %{
        socket.assigns.recovery
        | identity: identity,
          status: if(unknown?, do: :unknown, else: :ok),
          failures: 0
      }
    )
    |> EventStream.adopt_cursor(get_in(result, ["consistency", "eventCursor"]))
  end

  # Live output races the owner's two reads. During a run the run's own end
  # reads state again; otherwise retry after a backoff, silently.
  defp install_snapshot(socket, :retry) do
    socket = EventStream.adopt_without_cursor(socket, :first_seen)

    if socket.assigns.run.status in [:running, :stopping],
      do: socket,
      else: schedule_snapshot_retry(socket)
  end

  # No owner and no lifecycle record: a session that has not started yet.
  defp install_snapshot(socket, {:error, %{code: :not_found}}) do
    run = socket.assigns.run

    socket
    |> assign(
      run: if(run.status == :unavailable, do: State.idle_run(), else: run),
      todos: %{"status" => "not_found"},
      processes: %{"status" => "not_found"},
      subagents: Subagents.from_recovery(%{"status" => "ok", "items" => []}),
      state_notice: nil,
      recovery: %{socket.assigns.recovery | identity: nil, status: :not_found, failures: 0}
    )
    |> EventStream.adopt_without_cursor(:from_start)
  end

  defp install_snapshot(socket, {:error, _}) do
    socket
    |> assign(
      state_notice: "Session state is unavailable. Lemon will try again shortly.",
      recovery: %{socket.assigns.recovery | status: :unavailable}
    )
    |> EventStream.adopt_without_cursor(:first_seen)
    |> schedule_snapshot_retry()
  end

  defp known_phase?("running", run_id), do: is_binary(run_id)
  defp known_phase?(phase, _run_id), do: phase in ~w(idle completed cancelled failed)

  # Snapshot phases go through the live run reducer: a stop request on the
  # same run survives, a newer local run is kept, and only a non-running
  # phase clears queued follow-ups. Transcript text never comes from here.
  defp reduce_snapshot_run(socket, "running", run_id) when is_binary(run_id) do
    cond do
      run_id in socket.assigns.terminal_runs ->
        socket

      socket.assigns.run.run_id == run_id ->
        EventStream.run_started(socket, run_id, nil)

      true ->
        socket
        |> EventStream.run_started(run_id, nil)
        |> assign(:resumed_runs, MapSet.put(socket.assigns.resumed_runs, run_id))
    end
  end

  # A finished run ends only that run. The active-run lookup, not a native
  # phase, decides whether an unconfirmed status becomes idle.
  defp reduce_snapshot_run(socket, phase, run_id)
       when phase in ~w(completed cancelled failed) and is_binary(run_id) do
    run = socket.assigns.run

    cond do
      run.status in [:running, :stopping] and run.run_id != run_id -> socket
      run.status in [:running, :stopping] -> assign(socket, run: State.idle_run(), queued: [])
      true -> assign(socket, :queued, [])
    end
  end

  defp reduce_snapshot_run(socket, phase, _run_id) do
    run = socket.assigns.run

    cond do
      run.status in [:running, :stopping] -> socket
      phase == "idle" -> assign(socket, :queued, [])
      true -> assign(socket, run: %{State.idle_run() | status: :unavailable}, queued: [])
    end
  end
end
