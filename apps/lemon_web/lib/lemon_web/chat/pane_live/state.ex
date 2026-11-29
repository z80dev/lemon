defmodule LemonWeb.Chat.PaneLive.State do
  @moduledoc """
  Shared state constants, workspace/metadata loaders, settings mutators, and
  socket helper utilities for `LemonWeb.Chat.PaneLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [push_event: 3, start_async: 3, stream_insert: 4]

  alias LemonCore.{Bus, SessionKey}
  alias LemonCore.Bus.Delivery
  alias LemonWeb.Chat.{Backend, Setup, Transcript}
  alias LemonWeb.{Rpc, SessionCwd}

  @terminal_run_limit 128
  @session_events_topic "session_events"
  @control_modes [:followup, :steer, :redirect]
  @thinking_levels ~w(off minimal low medium high xhigh auto)
  @tool_profiles [
    {"full_access", "Full access", "All tools"},
    {"safe_mode", "Safe mode", "No dangerous tools"},
    {"read_only", "Read only", "Read and search tools only"},
    {"minimal_core", "Minimal core", "Core file and shell tools"},
    {"no_external", "No external", "No network tools"},
    {"subagent_restricted", "Subagent restricted", "Edits need approval"}
  ]
  @approval_tools ~w(bash write edit patch)
  @workspace_unavailable {:error,
                          %{
                            code: :unavailable,
                            message: "Session workspace is unavailable",
                            details: nil
                          }}

  def terminal_run_limit, do: @terminal_run_limit
  def control_modes, do: @control_modes
  def thinking_levels, do: @thinking_levels
  def tool_profiles, do: @tool_profiles
  def approval_tools, do: @approval_tools
  def workspace_unavailable, do: @workspace_unavailable

  # A session started from home may mount before its first prompt reaches
  # history; show that prompt once, without duplicating it later.
  def with_intro(items, intro) when is_binary(intro) and intro != "" do
    if Enum.any?(items, &(&1.kind == :user and String.trim(&1.text) == String.trim(intro))),
      do: items,
      else: items ++ [Transcript.user_item(intro)]
  end

  def with_intro(items, _intro), do: items

  def idle_run, do: %{status: :idle, run_id: nil, started_at_ms: nil, model: nil}

  # `cursor` is the last applied sequenced batch. Without one, `adopt` decides
  # how a batch may start the pipeline: `:wait` buffers until the snapshot
  # reports the owner's cursor; `:from_start` (no live owner when state was
  # read) accepts a stream's first event or replays that stream from its
  # start; `:first_seen` (the owner could not report a cursor) starts at the
  # first batch delivered since this subscription. `replay` is the reference
  # of the in-flight `sessions.events` read; batches arriving meanwhile wait in
  # `pending`.
  def new_event_stream, do: %{cursor: nil, adopt: :wait, pending: %{}, replay: nil}

  # A brand-new session records its workspace when its first run starts.
  def ensure_cwd(%{assigns: %{cwd_recorded?: true}} = socket), do: socket

  def ensure_cwd(socket) do
    {cwd, recorded?} = resolve_cwd(socket.assigns.session_key)
    assign(socket, cwd: cwd, cwd_recorded?: recorded?)
  end

  def resolve_cwd(key) do
    case SessionCwd.recorded(key) do
      {:ok, cwd} -> {cwd, true}
      :error -> {SessionCwd.default(), false}
      {:error, :unavailable} -> {nil, false}
    end
  end

  def load_history(_key, nil), do: {:error, "Session workspace is unavailable"}

  def load_history(key, cwd) do
    case Backend.history(key, cwd) do
      {:ok, rows} -> {:ok, Transcript.from_history(rows)}
      {:error, error} -> {:error, Rpc.message(error)}
    end
  end

  def load_meta(key) do
    case Backend.session_meta(key) do
      {:ok, meta} -> meta
      {:error, _} -> empty_meta()
    end
  end

  def empty_meta do
    %{
      title: nil,
      pinned: false,
      archived: false,
      model: nil,
      model_override: nil,
      provider: nil,
      context_window: nil,
      thinking_level: nil,
      agent_id: nil
    }
  end

  def reload_meta(socket), do: assign(socket, :meta, load_meta(socket.assigns.session_key))

  # ── Bus delivery ────────────────────────────────────────────────────────

  def delivery_topics(key),
    do: [Bus.session_topic(key), @session_events_topic, "exec_approvals", "system"]

  # One handle bounds every topic. `session_events` carries all sessions'
  # sequenced batches (filtered here by key); 1 MiB matches the owner's
  # per-event replay budget, so a large tool result does not fence delivery.
  def subscribe_delivery(key) do
    delivery =
      Delivery.new(self(),
        tagged: true,
        max_queue: 256,
        max_bytes: 1_048_576,
        overflow_message: {:stream_resync, :overflow}
      )

    Enum.each(delivery_topics(key), &Bus.subscribe(&1, delivery: delivery))
    delivery
  end

  def replace_delivery(socket) do
    if socket.assigns.bus_delivery do
      Delivery.close(socket.assigns.bus_delivery)
      Enum.each(delivery_topics(socket.assigns.session_key), &Bus.unsubscribe/1)
    end

    assign(socket, :bus_delivery, subscribe_delivery(socket.assigns.session_key))
  end

  # ── Plan / context ──────────────────────────────────────────────────────

  # The full plan comes from `sessions.plan`, never the snapshot's bounded
  # preview.
  def load_plan(socket) do
    socket = ensure_cwd(socket)
    key = socket.assigns.session_key
    cwd = socket.assigns.cwd

    if is_binary(cwd),
      do: start_async(socket, :plan, fn -> Backend.plan(key, cwd, "status") end),
      else:
        assign(socket, :plan, %{socket.assigns.plan | error: "Session workspace is unavailable"})
  end

  def change_plan(socket, action) do
    socket = ensure_cwd(socket)

    result =
      if is_binary(socket.assigns.cwd),
        do: Backend.plan(socket.assigns.session_key, socket.assigns.cwd, action),
        else: @workspace_unavailable

    case result do
      {:ok, plan} ->
        text =
          if plan.mode == "plan",
            do: "Plan mode on — the agent works read-only and asks before executing a plan.",
            else: "Plan mode off. Nothing was approved or executed."

        socket |> assign(:plan, Map.put(plan, :error, nil)) |> toast(:info, text)

      {:error, %{details: %{"reason" => "busy"}}} ->
        toast(socket, :warning, "Stop the current run before toggling plan mode.")

      {:error, error} ->
        toast(socket, :danger, "Plan mode did not change: " <> Rpc.message(error))
    end
  end

  def load_context(socket) do
    socket = ensure_cwd(socket)
    key = socket.assigns.session_key
    cwd = socket.assigns.cwd

    socket
    |> assign(:context, %{socket.assigns.context | status: :loading})
    |> start_async(:context, fn ->
      if is_binary(cwd), do: Backend.context(key, cwd), else: @workspace_unavailable
    end)
  end

  # ── Routing settings ────────────────────────────────────────────────────

  def set_thinking(socket, level) do
    case Backend.patch(socket.assigns.session_key, %{"thinkingLevel" => level}) do
      :ok ->
        socket
        |> assign(:meta, %{socket.assigns.meta | thinking_level: level})
        |> toast(:info, "Thinking: #{level}")

      {:error, error} ->
        toast(socket, :danger, Rpc.message(error))
    end
  end

  # The toggles derive a whole policy from the displayed one; never derive it
  # from a projection of a row that could not be read.
  def set_tool_policy(%{assigns: %{tool_policy: %{readable: false}}} = socket, _profile, _ask?) do
    toast(
      socket,
      :danger,
      "The session's tool policy could not be read. Reopen the chat before changing it."
    )
  end

  def set_tool_policy(socket, profile, ask?) do
    policy =
      %{"profile" => profile}
      |> then(fn policy ->
        if ask?,
          do: Map.put(policy, "approvals", Map.new(@approval_tools, &{&1, "always"})),
          else: policy
      end)

    case Backend.patch(socket.assigns.session_key, %{"toolPolicy" => policy}) do
      :ok ->
        socket
        |> assign(:tool_policy, %{profile: profile, ask: ask?, readable: true})
        |> toast(
          :info,
          "Tool policy: #{profile_label(profile)}#{if ask?, do: " · ask before commands and edits"}"
        )

      {:error, error} ->
        toast(socket, :danger, Rpc.message(error))
    end
  end

  def metadata(socket, patch, text) do
    case Backend.metadata_patch(socket.assigns.session_key, patch) do
      :ok ->
        notify_parent(socket, :sessions_changed)
        socket |> reload_meta() |> toast(:success, text)

      {:error, error} ->
        toast(socket, :danger, Rpc.message(error))
    end
  end

  # ── Transcript & composer helpers ───────────────────────────────────────

  def insert(socket, item) do
    socket
    |> stream_insert(:items, item, limit: -Transcript.max_items())
    |> assign(:transcript_empty?, false)
  end

  def notice_item(socket, tone, text), do: insert(socket, Transcript.notice_item(tone, text))

  # A canonical profile session runs in the profile's own workspace; other
  # sessions keep their recorded workspace on every turn.
  def send_opts(socket, extra) do
    cwd =
      if socket.assigns.cwd_recorded? and not SessionKey.main?(socket.assigns.session_key),
        do: socket.assigns.cwd

    Keyword.merge([cwd: cwd], extra)
  end

  def clear_composer(socket) do
    socket
    |> assign(:draft, "")
    |> push_event("chat:composer-reset", %{pane: socket.assigns.dom_key})
  end

  # ── Misc helpers ────────────────────────────────────────────────────────

  def refresh_setup(socket) do
    state = Setup.status()
    assign(socket, setup_state: state, setup_ready?: Setup.ready?(state), submit_error: nil)
  end

  def notice(socket, tone, text), do: assign(socket, :control_notice, %{tone: tone, text: text})

  def toast(socket, tone, text),
    do: assign(socket, :toast, %{tone: tone, text: text, id: System.unique_integer([:positive])})

  # Workspace-level effects (navigation, split, sidebar refresh) belong to the
  # parent `LemonWeb.ChatLive`.
  def notify_parent(socket, message) do
    if is_pid(socket.parent_pid),
      do: send(socket.parent_pid, {:chat_pane, socket.assigns.role, message})

    :ok
  end

  def now, do: System.system_time(:millisecond)

  def dom_key(key),
    do: :crypto.hash(:sha256, key) |> Base.url_encode64(padding: false) |> binary_part(0, 10)

  def model_value(model), do: "#{model.provider}:#{model.id}"

  def profile_label(profile) do
    case Enum.find(@tool_profiles, &(elem(&1, 0) == profile)) do
      {_, label, _} -> label
      nil -> "Default"
    end
  end
end
