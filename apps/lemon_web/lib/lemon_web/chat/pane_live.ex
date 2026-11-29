defmodule LemonWeb.Chat.PaneLive do
  @moduledoc """
  One chat pane: header, transcript, approvals, composer and inspector for a
  single session. `LemonWeb.ChatLive` nests one pane (or two in split view)
  with `live_render/3`; each pane is its own process with its own session
  subscription, so two sessions stream side by side independently.

  Session contract (`live_render` session): `"session_key"` (validated
  here again), `"role"` (`"primary"` or `"secondary"`) and `"split"`.

  Lifecycle rules (apps/lemon_web/AGENTS.md):

    * subscribe only when connected; events are scoped to the session topic and
      approvals to the session key;
    * one transcript pipeline: `chat.history` (full text, private chat) is read
      once per mount, then sequenced `session.event` batches after the
      `sessions.snapshot` event cursor append live text, tools and completion.
      Each batch must continue the pane's cursor exactly; a gap is replayed
      with `sessions.events`, and only an expired cursor or a changed stream
      reloads history. Unsequenced text deltas are never rendered;
    * the snapshot supplies state only (identity, phase, approvals, todos,
      processes, children) and goes through the same run reducer as live
      events, so a stopping run, queued follow-ups and terminal runs survive
      it. Live text never triggers a snapshot: at most one is read per run, at
      its end; `not_found` is an empty idle session, `unknown` an explicit
      unavailable state, and failures back off instead of polling;
    * the active run is reconciled on mount and before every active control;
      only an explicit "no run" answer means idle, lookup failures keep the
      last known running/stopping state and the draft;
    * deltas are coalesced (~40 ms) and only the streaming message is
      re-inserted; a run's final answer is appended only when nothing was
      streamed for it, so completion never duplicates the reply;
    * setup readiness is checked before uploads are consumed or any call is made.
  """

  use LemonWeb, :live_view

  require Logger

  alias LemonCore.Bus.Delivery
  alias LemonCore.SessionKey

  alias LemonWeb.Chat.{
    Backend,
    Inspector,
    Setup,
    Transcript,
    Uploads
  }

  alias LemonWeb.Chat.PaneLive.{
    Approvals,
    Composer,
    EventStream,
    Recovery,
    State,
    View
  }

  alias LemonWeb.{Rpc, SessionCwd}

  on_mount({__MODULE__, :require_operator})

  @thinking_levels ~w(off minimal low medium high xhigh auto)

  @doc """
  Operator check for a nested pane. Only the root LiveView can read
  `connect_info`, so a pane relies on its parent (`LemonWeb.ChatLive`, which
  `LemonWeb.LiveAuth` verifies on every mount):

    * disconnected render: the parent's verified `operator_access` is
      inherited through `assign_new/3`;
    * connected mount: the signed child token binds the pane to the parent
      process that rendered it (LiveView refuses the join when that parent is
      gone), so a live `parent_pid` means an authenticated parent.

  A pane rendered or joined any other way is refused.
  """
  def on_mount(:require_operator, _params, _session, socket) do
    socket = Phoenix.Component.assign_new(socket, :operator_access, fn -> nil end)

    cond do
      socket.assigns.operator_access in [:token, :tokenless_loopback] ->
        {:cont, socket}

      connected?(socket) and is_pid(socket.parent_pid) and Process.alive?(socket.parent_pid) ->
        {:cont, Phoenix.Component.assign(socket, :operator_access, :inherited)}

      true ->
        {:halt, redirect(socket, to: "/login")}
    end
  end

  # ── Mount ───────────────────────────────────────────────────────────────

  @impl true
  def mount(:not_mounted_at_router, session, socket) do
    key = session["session_key"]

    if is_binary(key) and SessionKey.valid?(key) do
      {:ok, init(socket, key, session)}
    else
      {:ok, assign(socket, invalid: true, dom_key: "invalid"), layout: false}
    end
  end

  defp init(socket, key, session) do
    connected? = connected?(socket)
    delivery = if connected?, do: State.subscribe_delivery(key), else: nil
    setup = Setup.status()
    {cwd, cwd_recorded?} = State.resolve_cwd(key)

    # History is read once per open, on the connected mount: the static render
    # only reserves the transcript.
    {items, history_error} =
      if connected? do
        case State.load_history(key, cwd) do
          {:ok, items} -> {State.with_intro(items, session["intro"]), nil}
          {:error, message} -> {State.with_intro([], session["intro"]), message}
        end
      else
        {State.with_intro([], session["intro"]), nil}
      end

    run =
      case Backend.active_run(key) do
        {:ok, run_id} -> %{status: :running, run_id: run_id, started_at_ms: nil, model: nil}
        :none -> State.idle_run()
        :unavailable -> %{State.idle_run() | status: :unavailable}
      end

    socket
    |> assign(
      invalid: false,
      session_key: key,
      dom_key: State.dom_key(key),
      role: session["role"] || "primary",
      split: session["split"] == true,
      agent_id: SessionKey.agent_id(key) || "default",
      cwd: cwd,
      cwd_recorded?: cwd_recorded?,
      setup_state: setup,
      setup_ready?: Setup.ready?(setup),
      meta: State.load_meta(key),
      tool_policy: Backend.tool_policy(key),
      run: run,
      last_run_id: run.run_id,
      resumed_runs: if(run.run_id, do: MapSet.new([run.run_id]), else: MapSet.new()),
      segments: %{},
      dirty: MapSet.new(),
      flush_timer: nil,
      streamed_runs: MapSet.new(),
      sequenced_runs: MapSet.new(),
      clipped_runs: MapSet.new(),
      terminal_runs: [],
      bus_delivery: delivery,
      events: State.new_event_stream(),
      recovery: %{
        identity: nil,
        generation: 0,
        inflight: nil,
        queued: nil,
        status: :loading,
        failures: 0,
        timer: nil,
        refreshed_runs: []
      },
      state_notice: nil,
      processes: %{"status" => "unavailable", "items" => []},
      todos: %{"status" => "unavailable", "items" => []},
      tools: Map.new(for(%{kind: :tool} = tool <- items, do: {tool.id, tool})),
      history_loaded?: connected?,
      history_error: history_error,
      transcript_empty?: items == [],
      approvals: Approvals.load(key),
      approval_notice: nil,
      plan: %{mode: nil, path: nil, content: nil, error: nil},
      plan_exit_confirm: false,
      context: %{status: :idle, data: nil, error: nil},
      compacting: false,
      subagents: %{status: :available, nodes: [], truncated?: false, active_count: 0},
      inspector_open: false,
      inspector_tab: "context",
      draft: "",
      control_mode: :followup,
      control_notice: nil,
      submit_error: nil,
      queued: [],
      models: nil,
      model_picker: false,
      model_filter: "",
      renaming: false,
      toast: nil
    )
    |> Uploads.allow()
    |> stream_configure(:items, dom_id: & &1.id)
    |> stream(:items, items, limit: -Transcript.max_items())
    |> then(fn socket ->
      if connected? do
        socket
        |> State.load_plan()
        |> State.load_context()
        |> Recovery.request_snapshot(:state)
      else
        socket
      end
    end)
  end

  # ── Events: composer ────────────────────────────────────────────────────

  @impl true
  def handle_event("composer-change", params, socket) do
    chat = params["chat"] || %{}

    socket =
      socket
      |> assign(:draft, chat["prompt"] || socket.assigns.draft)
      |> Composer.maybe_assign_mode(chat["mode"])

    {:noreply, socket}
  end

  def handle_event("set-mode", %{"mode" => mode}, socket),
    do: {:noreply, Composer.maybe_assign_mode(socket, mode)}

  def handle_event("cancel-upload", %{"ref" => ref}, socket),
    do: {:noreply, socket |> cancel_upload(:files, ref) |> assign(:submit_error, nil)}

  def handle_event("refresh-setup", _params, socket), do: {:noreply, State.refresh_setup(socket)}

  def handle_event("send", params, socket), do: Composer.send_message(params, socket)

  def handle_event("refresh-run-status", _params, socket),
    do: Composer.refresh_run_status(socket)

  def handle_event("stop", _params, socket), do: Composer.stop(socket)

  def handle_event("dismiss-notice", _params, socket),
    do: {:noreply, assign(socket, :control_notice, nil)}

  def handle_event("dismiss-toast", _params, socket), do: {:noreply, assign(socket, :toast, nil)}

  # ── Events: approvals & plan ────────────────────────────────────────────

  # Approving what the operator could not see in full is refused here too,
  # not only by the disabled control; denying stays available.
  def handle_event("resolve-approval", %{"id" => id, "decision" => decision}, socket)
      when decision in ~w(approve_once approve_session approve_global deny) do
    approval = Enum.find(socket.assigns.approvals, &(&1.id == id))

    if decision != "deny" and match?(%{truncated?: true}, approval) do
      {:noreply, assign(socket, :approval_notice, "Load the full request before approving it.")}
    else
      text =
        if match?(%{plan?: true}, approval) and decision != "deny",
          do: "Plan approved. Lemon is implementing it."

      {:noreply, Approvals.resolve(socket, id, decision, text)}
    end
  end

  def handle_event("resolve-approval", _params, socket), do: {:noreply, socket}

  def handle_event("reload-approvals", _params, socket) do
    socket = Approvals.complete(socket)

    if Enum.any?(socket.assigns.approvals, & &1.truncated?),
      do:
        {:noreply,
         assign(socket, :approval_notice, "Lemon could not load the full request. Try again.")},
      else: {:noreply, socket}
  end

  def handle_event("refine-plan", %{"id" => id}, socket) do
    socket =
      Approvals.resolve(
        socket,
        id,
        "deny",
        "Plan sent back. Tell Lemon what to change and send it as a message."
      )

    {:noreply, push_event(socket, "chat:focus-composer", %{pane: socket.assigns.dom_key})}
  end

  def handle_event("toggle-plan", _params, socket) do
    cond do
      socket.assigns.run.status in [:running, :stopping] ->
        {:noreply,
         State.toast(socket, :warning, "Stop the current run before toggling plan mode.")}

      socket.assigns.plan.mode == "plan" and is_binary(socket.assigns.plan.content) ->
        {:noreply, assign(socket, :plan_exit_confirm, true)}

      socket.assigns.plan.mode == "plan" ->
        {:noreply, State.change_plan(socket, "exit")}

      true ->
        {:noreply, State.change_plan(socket, "enter")}
    end
  end

  def handle_event("confirm-plan-exit", _params, socket),
    do: {:noreply, socket |> assign(:plan_exit_confirm, false) |> State.change_plan("exit")}

  def handle_event("cancel-plan-exit", _params, socket),
    do: {:noreply, assign(socket, :plan_exit_confirm, false)}

  def handle_event("refresh-plan", _params, socket), do: {:noreply, State.load_plan(socket)}

  # ── Events: inspector & context ─────────────────────────────────────────

  def handle_event("toggle-inspector", _params, socket) do
    open? = not socket.assigns.inspector_open
    socket = assign(socket, :inspector_open, open?)
    {:noreply, if(open?, do: on_tab_open(socket, socket.assigns.inspector_tab), else: socket)}
  end

  def handle_event("inspector-tab", %{"tab" => tab}, socket) do
    if tab in Inspector.tab_ids() do
      {:noreply, socket |> assign(inspector_open: true, inspector_tab: tab) |> on_tab_open(tab)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close-inspector", _params, socket),
    do: {:noreply, assign(socket, :inspector_open, false)}

  def handle_event("refresh-context", _params, socket), do: {:noreply, State.load_context(socket)}

  def handle_event("compact", _params, socket) do
    cond do
      is_nil(socket.assigns.cwd) ->
        {:noreply, State.toast(socket, :warning, "Session workspace is unavailable")}

      socket.assigns.compacting ->
        {:noreply, socket}

      socket.assigns.run.status in [:running, :stopping] ->
        {:noreply,
         State.toast(socket, :warning, "Compaction is available when the run finishes.")}

      true ->
        key = socket.assigns.session_key
        cwd = socket.assigns.cwd

        {:noreply,
         socket
         |> assign(:compacting, true)
         |> start_async(:compact, fn -> Backend.compact(key, cwd) end)}
    end
  end

  # ── Events: pickers ─────────────────────────────────────────────────────

  def handle_event("open-model-picker", _params, socket) do
    socket = assign(socket, model_picker: true, model_filter: "")

    socket =
      if is_list(socket.assigns.models),
        do: socket,
        else:
          socket |> assign(:models, :loading) |> start_async(:models, fn -> Backend.models() end)

    {:noreply, socket}
  end

  def handle_event("close-model-picker", _params, socket),
    do: {:noreply, assign(socket, :model_picker, false)}

  def handle_event("model-filter", %{"filter" => filter}, socket),
    do: {:noreply, assign(socket, :model_filter, String.slice(filter, 0, 100))}

  def handle_event("pick-model", %{"model" => model}, socket) do
    if is_list(socket.assigns.models) and
         Enum.any?(socket.assigns.models, &(State.model_value(&1) == model)) do
      socket = assign(socket, :model_picker, false)

      case Backend.patch(socket.assigns.session_key, %{"model" => model}) do
        :ok ->
          {:noreply,
           socket
           |> State.reload_meta()
           |> State.toast(:success, "Model set to #{model}. It applies from the next run.")}

        {:error, error} ->
          {:noreply, State.toast(socket, :danger, Rpc.message(error))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("set-thinking", %{"level" => level}, socket) when level in @thinking_levels,
    do: {:noreply, State.set_thinking(socket, level)}

  def handle_event("cycle-thinking", _params, socket) do
    current = socket.assigns.meta.thinking_level
    index = Enum.find_index(@thinking_levels, &(&1 == current))
    next = Enum.at(@thinking_levels, rem((index || -1) + 1, length(@thinking_levels)))
    {:noreply, State.set_thinking(socket, next)}
  end

  def handle_event("set-tool-profile", %{"profile" => profile}, socket) do
    if Enum.any?(State.tool_profiles(), &(elem(&1, 0) == profile)),
      do: {:noreply, State.set_tool_policy(socket, profile, socket.assigns.tool_policy.ask)},
      else: {:noreply, socket}
  end

  def handle_event("toggle-ask", _params, socket) do
    policy = socket.assigns.tool_policy
    {:noreply, State.set_tool_policy(socket, policy.profile || "full_access", not policy.ask)}
  end

  # ── Events: session actions ─────────────────────────────────────────────

  def handle_event("start-rename", _params, socket),
    do: {:noreply, assign(socket, :renaming, true)}

  def handle_event("cancel-rename", _params, socket),
    do: {:noreply, assign(socket, :renaming, false)}

  def handle_event("rename", %{"title" => title}, socket) do
    title = String.trim(title)
    value = if title == "", do: nil, else: String.slice(title, 0, 160)

    case Backend.metadata_patch(socket.assigns.session_key, %{"title" => value}) do
      :ok ->
        State.notify_parent(socket, :sessions_changed)

        {:noreply,
         socket
         |> assign(:renaming, false)
         |> assign(:meta, %{socket.assigns.meta | title: value})}

      {:error, error} ->
        {:noreply, socket |> assign(:renaming, false) |> State.toast(:danger, Rpc.message(error))}
    end
  end

  def handle_event("set-pinned", %{"value" => value}, socket),
    do:
      {:noreply,
       State.metadata(
         socket,
         %{"pinned" => value == "true"},
         if(value == "true", do: "Pinned.", else: "Unpinned.")
       )}

  def handle_event("set-archived", %{"value" => value}, socket),
    do:
      {:noreply,
       State.metadata(
         socket,
         %{"archived" => value == "true"},
         if(value == "true", do: "Archived.", else: "Restored.")
       )}

  def handle_event("fork", params, socket) do
    socket = State.ensure_cwd(socket)

    result =
      if is_binary(socket.assigns.cwd),
        do: Backend.fork(socket.assigns.session_key, socket.assigns.cwd),
        else: State.workspace_unavailable()

    case result do
      {:ok, child} ->
        SessionCwd.remember(child, socket.assigns.cwd)

        State.notify_parent(
          socket,
          {:open_session, child, if(params["split"] == "true", do: :split, else: :replace),
           socket.assigns.cwd}
        )

        State.notify_parent(socket, :sessions_changed)
        {:noreply, State.toast(socket, :success, "Forked into a new session.")}

      {:error, {:outcome_unknown, _child}} ->
        {:noreply,
         State.toast(
           socket,
           :warning,
           "Lemon could not confirm the fork. Check Sessions before trying again."
         )}

      {:error, error} ->
        {:noreply, State.toast(socket, :danger, Rpc.message(error))}
    end
  end

  def handle_event("toggle-split", _params, socket) do
    State.notify_parent(socket, {:toggle_split, socket.assigns.session_key, socket.assigns.role})
    {:noreply, socket}
  end

  def handle_event("close-pane", _params, socket) do
    State.notify_parent(socket, {:close_pane, socket.assigns.role})
    {:noreply, socket}
  end

  def handle_event("focus-pane", _params, socket), do: {:noreply, socket}

  # ── Async results ───────────────────────────────────────────────────────

  @impl true
  def handle_async(:models, {:ok, {:ok, models}}, socket),
    do: {:noreply, assign(socket, :models, models)}

  def handle_async(:models, {:ok, {:error, error}}, socket) do
    Logger.info("chat models unavailable: #{inspect(error)}")

    {:noreply,
     assign(
       socket,
       :models,
       {:error, "Models are unavailable. Try again, or check /diagnostics."}
     )}
  end

  def handle_async(:models, {:exit, reason}, socket) do
    Logger.info("chat models task failed: #{inspect(reason)}")

    {:noreply,
     assign(
       socket,
       :models,
       {:error, "Models are unavailable. Try again, or check /diagnostics."}
     )}
  end

  def handle_async(:context, {:ok, {:ok, data}}, socket),
    do: {:noreply, assign(socket, :context, %{status: :ok, data: data, error: nil})}

  def handle_async(:context, {:ok, {:error, error}}, socket),
    do:
      {:noreply,
       assign(socket, :context, %{
         socket.assigns.context
         | status: :unavailable,
           error: Rpc.message(error)
       })}

  def handle_async(:context, {:exit, _}, socket),
    do:
      {:noreply,
       assign(socket, :context, %{socket.assigns.context | status: :unavailable, error: nil})}

  def handle_async(:plan, {:ok, {:ok, plan}}, socket),
    do: {:noreply, assign(socket, :plan, Map.put(plan, :error, nil))}

  def handle_async(:plan, {:ok, {:error, error}}, socket),
    do: {:noreply, assign(socket, :plan, %{socket.assigns.plan | error: Rpc.message(error)})}

  def handle_async(:plan, {:exit, _}, socket),
    do:
      {:noreply,
       assign(socket, :plan, %{socket.assigns.plan | error: "Plan status is unavailable."})}

  def handle_async(:compact, {:ok, :ok}, socket) do
    {:noreply,
     socket
     |> assign(:compacting, false)
     |> State.toast(:success, "Context compacted.")
     |> State.load_context()}
  end

  def handle_async(:compact, {:ok, {:error, error}}, socket) do
    Logger.info("chat compaction refused: #{inspect(error)}")

    {:noreply,
     socket
     |> assign(:compacting, false)
     |> State.toast(:danger, "Compaction did not complete. Try again, or check /diagnostics.")}
  end

  def handle_async(:compact, {:exit, reason}, socket) do
    Logger.info("chat compaction task failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:compacting, false)
     |> State.toast(:danger, "Compaction did not complete. Try again, or check /diagnostics.")}
  end

  def handle_async(:recovery, {:ok, payload}, socket),
    do: Recovery.handle_async_ok(payload, socket)

  def handle_async(:recovery, {:exit, _}, socket),
    do: Recovery.handle_async_exit(socket)

  def handle_async(:replay, {:ok, {ref, from, result}}, socket) do
    if socket.assigns.events.replay == ref,
      do: {:noreply, EventStream.install_replay(socket, from, result)},
      else: {:noreply, socket}
  end

  def handle_async(:replay, {:exit, _}, socket) do
    if socket.assigns.events.replay,
      do: {:noreply, Recovery.full_resync(socket)},
      else: {:noreply, socket}
  end

  # ── Bus events ──────────────────────────────────────────────────────────

  @impl true
  def handle_info({:lemon_bus_delivery, gate, message}, socket) do
    if Delivery.matches?(socket.assigns.bus_delivery, gate),
      do: handle_info(message, socket),
      else: {:noreply, socket}
  end

  def handle_info(:flush, socket),
    do: {:noreply, socket |> assign(:flush_timer, nil) |> EventStream.flush()}

  def handle_info({:snapshot_retry, ref}, socket),
    do: Recovery.handle_retry_timer(ref, socket)

  def handle_info({:stream_resync, :overflow}, socket),
    do: EventStream.handle_overflow(socket)

  def handle_info(%LemonCore.Event{type: :session_event} = event, socket),
    do: EventStream.handle_session_event(event, socket)

  def handle_info(%LemonCore.Event{type: type}, socket)
      when type in [:config_reloaded, :secret_changed],
      do: {:noreply, State.refresh_setup(socket)}

  # Session-topic run events are unsequenced: their text and tools arrive as
  # sequenced batches. They only reveal subagent lifecycle and runs that ended
  # before reaching the native session.
  def handle_info(%LemonCore.Event{} = event, socket) do
    case EventStream.safe_project(event) do
      {"agent", %{"type" => "started"} = payload} ->
        {:noreply, EventStream.on_unsequenced_started(socket, payload)}

      {"agent", %{"type" => "completed"} = payload} ->
        {:noreply, EventStream.on_unsequenced_completed(socket, payload, event)}

      {"exec.approval.requested", payload} ->
        {:noreply, Approvals.on_requested(socket, payload)}

      {"exec.approval.resolved", payload} ->
        {:noreply, Approvals.on_resolved(socket, payload)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # ── Render ──────────────────────────────────────────────────────────────

  @impl true
  def render(assigns), do: View.render(assigns)

  # ── Private helpers ─────────────────────────────────────────────────────

  # The subagent tree is the snapshot's children projection; opening the tab
  # reads it again.
  defp on_tab_open(socket, "subagents"), do: Recovery.request_snapshot(socket)
  defp on_tab_open(socket, "plan"), do: State.load_plan(socket)

  defp on_tab_open(socket, "context") do
    if socket.assigns.context.status in [:loading], do: socket, else: State.load_context(socket)
  end

  defp on_tab_open(socket, _tab), do: socket
end
