defmodule CodingAgent.Session do
  @moduledoc """
  Main orchestrator GenServer that wraps `LemonAgent.Agent` and integrates all
  CodingAgent session subsystems.

  Provides session persistence (`SessionManager`), tool management, bounded
  event broadcasting (`CodingAgent.Session.Notifier`), steering and follow-up
  queues (`CodingAgent.Session.Turns`), branch navigation/rewind
  (`CodingAgent.Session.Navigation`), non-blocking manual compaction/branch
  summaries (`CodingAgent.Session.ManualOperation`), and per-turn recalled
  context framing (`CodingAgent.Session.RecalledContext`).

  Prompt admission and completion share GenServer state: `prompt/3` marks the
  turn streaming before replying `:ok`, including deferred dispatch, and rejects
  another prompt with `{:error, :busy}`. `streaming?/1` reads only that boolean,
  without copying the transcript or querying the agent.

  The `LemonAgent.Agent` is linked to the session and is never replaced in place.
  When it exits for any reason the session broadcasts
  `{:error, {:agent_exit, reason}, %{messages: []}}` and stops; the next run
  rehydrates from the JSONL journal.
  """

  use GenServer

  @impl true
  def format_status(status) do
    LemonCore.StatusRedaction.gen_server(status, [
      :run_id,
      :session_key,
      :agent_id,
      :is_streaming,
      :turn_index
    ])
  end

  @reset_abort_wait_ms 5_000
  # The caller outlasts the session's own bounded abort wait plus the reset
  # work after it, so a slow abort returns `:ok` or `{:error, :busy}` instead
  # of exiting the caller while the reset may still complete.
  @reset_call_timeout_ms @reset_abort_wait_ms + 10_000
  @prompt_call_timeout_ms 15_000
  @todo_call_timeout_ms 30_000

  # Calls that report `{:error, :busy}` while a manual compaction/summary runs.
  @manual_operation_busy_calls [
    :compact,
    :summarize_branch,
    :rewind,
    :navigate_tree,
    :navigate_entry
  ]

  alias CodingAgent.Extensions
  alias CodingAgent.Messages.CustomMessage

  alias CodingAgent.Session.{
    Boot,
    CompactionLifecycle,
    EventLog,
    Invocation,
    ManualOperation,
    Navigation,
    Notifier,
    OverflowRecovery,
    Persistence,
    Planning,
    Queries,
    RecalledContext,
    ResponsesTransport,
    RootLifecycle,
    RuntimeEvents,
    State,
    StreamRules,
    Todos,
    ToolIntentGate,
    Turns
  }

  alias CodingAgent.SessionManager.Session
  alias LemonAgent.ContextRegistry
  alias LemonAgent.Types.AgentTool

  # ============================================================================
  # State
  # ============================================================================

  # Session owns runtime state across transport, prompt, tool, and persistence subsystems.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct [
    :agent,
    :session_manager,
    :run_id,
    :session_key,
    :agent_id,
    :settings_manager,
    :budget_limits,
    :budget_usage,
    :cwd,
    :tools,
    :model,
    :model_origin,
    :thinking_level,
    :system_prompt,
    :base_system_prompt,
    :prompt_sections,
    :journaled_prompt,
    :response_system_prompt,
    :base_tools,
    :prompt_environment,
    :relevant_skill_keys,
    :explicit_system_prompt,
    :prompt_template,
    :workspace_dir,
    :profile_instructions,
    :mcp_session_id,
    :acp_mcp_session_id,
    :extra_tools,
    :tool_opts,
    :tool_disclosure,
    :tool_catalog,
    :session_scope,
    :project_memory_capture,
    :task_child,
    :task_depth,
    :task_allowed_agents,
    :context_frozen,
    :is_streaming,
    :pending_prompt_timer_ref,
    :event_listeners,
    :event_streams,
    :event_log,
    :abort_signal,
    :steering_queue,
    :follow_up_queue,
    :turn_index,
    :started_at,
    :session_file,
    :register_session,
    :session_registry,
    :convert_to_llm,
    :transform_context,
    :tool_policy,
    :execution_context,
    :approval_context,
    :secret_obfuscator,
    :extensions,
    :hooks,
    :extension_status_report,
    :plan_gate,
    :terminal_event,
    :bot_folder_root,
    :config_cwd,
    :native_source_profile_id,
    branch_generation: 0,
    input_journal: %{},
    recovery_requests: %{},
    todo_projection: {:ok, []},
    tool_started_at: %{},
    pending_tool_intents: %{},
    auto_compaction: %CompactionLifecycle.State{},
    manual_operation: nil,
    overflow_recovery: %OverflowRecovery.State{},
    # True from accepting a prompt until the agent starts its run: every agent
    # event before that `{:agent_start}` belongs to an earlier run and must not
    # end the accepted prompt.
    awaiting_agent_start: false,
    root_idle_token: nil,
    root_idle_timer: nil,
    root_retention_ttl: nil,
    root_idle_waiter: nil,
    # Set while an idle async follow-up's turn holds this session's
    # `LemonCore.SessionActivity` registration: `%{registration: ref, waiter: ref | nil}`.
    lifecycle_activity: nil
  ]

  @type session_signature ::
          {String.t(), String.t() | nil, non_neg_integer(), non_neg_integer(), term(), term()}

  @type t :: %__MODULE__{
          agent: pid() | nil,
          session_manager: Session.t(),
          run_id: String.t() | nil,
          session_key: String.t() | nil,
          agent_id: String.t(),
          settings_manager: term() | nil,
          budget_limits: map(),
          budget_usage: map(),
          cwd: String.t(),
          tools: [AgentTool.t()],
          model: LemonAi.Types.Model.t(),
          # Where `model` came from (`CodingAgent.ModelProvenance`); updated with it.
          model_origin: CodingAgent.ModelProvenance.t(),
          thinking_level: LemonAgent.Types.thinking_level(),
          system_prompt: String.t(),
          base_system_prompt: String.t(),
          prompt_sections: [CodingAgent.SystemPrompt.section()],
          journaled_prompt: map() | nil,
          response_system_prompt: LemonAi.SystemPrompt.t() | nil,
          base_tools: [AgentTool.t()],
          prompt_environment: String.t() | nil,
          relevant_skill_keys: [String.t()],
          explicit_system_prompt: String.t() | nil,
          prompt_template: String.t() | nil,
          workspace_dir: String.t(),
          profile_instructions: %{String.t() => String.t()} | nil,
          mcp_session_id: String.t() | nil,
          acp_mcp_session_id: String.t() | nil,
          extra_tools: [AgentTool.t()],
          tool_opts: keyword(),
          tool_disclosure: keyword() | map() | nil,
          tool_catalog: CodingAgent.ToolDisclosure.catalog(),
          session_scope: :main | :subagent,
          project_memory_capture: boolean(),
          task_child: boolean(),
          task_depth: non_neg_integer() | nil,
          task_allowed_agents: :all | [String.t()] | nil,
          context_frozen: boolean(),
          is_streaming: boolean(),
          pending_prompt_timer_ref: reference() | nil,
          event_listeners: [{pid(), reference(), LemonCore.Bus.Delivery.t(), :agent | :canonical}],
          event_streams: %{
            reference() => %{pid: pid(), stream: pid(), delivery: LemonCore.Bus.Delivery.t()}
          },
          abort_signal: reference() | nil,
          steering_queue: :queue.queue(),
          follow_up_queue: :queue.queue(),
          turn_index: non_neg_integer(),
          input_journal: map(),
          session_file: String.t() | nil,
          register_session: boolean(),
          session_registry: atom(),
          convert_to_llm: (list() -> list()),
          transform_context: (list(), reference() | nil ->
                                list() | {:ok, list()} | {:error, term()}),
          tool_policy: LemonCore.ToolPolicy.t(),
          execution_context: LemonCore.ExecutionContext.t(),
          approval_context: map() | nil,
          secret_obfuscator: CodingAgent.Security.SecretObfuscator.t() | nil,
          extensions: [module()],
          hooks: keyword([function()]),
          extension_status_report: Extensions.extension_status_report() | nil,
          plan_gate: :atomics.atomics_ref() | nil,
          terminal_event:
            {:agent_end, list()}
            | {:error, term(), term()}
            | {:canceled, term()}
            | {:turn_end, LemonAi.Types.AssistantMessage.t(), list()}
            | nil,
          bot_folder_root: String.t() | nil,
          config_cwd: String.t() | nil,
          native_source_profile_id: String.t() | nil,
          branch_generation: non_neg_integer(),
          todo_projection: {:ok, [map()]} | {:error, term()},
          tool_started_at: %{String.t() => integer()},
          auto_compaction: CompactionLifecycle.State.t(),
          manual_operation: ManualOperation.State.t() | nil,
          overflow_recovery: OverflowRecovery.State.t(),
          awaiting_agent_start: boolean()
        }

  @type event_handler_callbacks :: %{
          required(:complete_event_streams) => (t(), term() -> :ok),
          required(:broadcast_event) => (t(), term() -> :ok),
          required(:maybe_trigger_compaction) => (t() -> t()),
          required(:persist_message) => (t(), term() -> t())
        }

  # ============================================================================
  # Client API
  # ============================================================================

  @doc """
  Starts a new Session GenServer.

  Admits journal ownership in `init/1` and completes journal load, settings,
  extensions, and MCP initialization in `handle_continue/2`, returning only
  after initialization finishes. See `CodingAgent.Session.Lifecycle` for
  supported options (`:cwd`, `:execution_context`, `:model`, `:system_prompt`,
  `:session_file`, `:thinking_level`, `:tools`, `:extra_tools`, etc.).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    ref = make_ref()

    with {:ok, opts} <- validate_execution_options(opts),
         {:ok, pid} <- start_owner(opts, {self(), ref}) do
      await_initialized(pid, ref)
    end
  end

  @doc false
  @spec start_owner(keyword(), {pid(), reference()}) :: GenServer.on_start()
  defdelegate start_owner(opts, reply_to), to: Boot

  @doc false
  @spec await_initialized(pid(), reference()) :: {:ok, pid()} | {:error, term()}
  defdelegate await_initialized(pid, ref), to: Boot

  @doc false
  defdelegate validate_execution_options(opts), to: Boot

  @doc false
  defdelegate validate_live_execution_options(opts, manager), to: Boot

  @doc "Send a user prompt to the session."
  @spec prompt(GenServer.server(), String.t(), keyword()) :: :ok | {:error, :busy}
  def prompt(session, text, opts \\ []),
    do: GenServer.call(session, {:prompt, text, opts}, @prompt_call_timeout_ms)

  @doc "Subscribe and accept a prompt in one session operation. Returns `{:ok, subscription}`."
  def subscribe_prompt(session, text, prompt_opts \\ [], subscription_opts \\ []),
    do:
      GenServer.call(
        session,
        {:subscribe_prompt, self(), text, prompt_opts, subscription_opts},
        @prompt_call_timeout_ms
      )

  @doc "Inject a steering message to interrupt the agent mid-run."
  @spec steer(GenServer.server(), String.t(), keyword()) :: :ok | {:ok, map()} | {:error, term()}
  def steer(session, text, opts \\ []), do: GenServer.call(session, {:steer, text, opts})

  @doc "Withdraw an accepted steer that has not been bound to a model turn."
  @spec withdraw_steer(GenServer.server(), String.t()) :: :ok | {:error, :not_found}
  def withdraw_steer(session, id), do: GenServer.call(session, {:withdraw_steer, id})

  @doc "Return the durable pending steering receipts in acceptance order."
  def pending_steers(session), do: GenServer.call(session, :pending_steers)

  @doc "Requeue the loaded journal's pending inputs without starting a run; idle only."
  def replay_pending_inputs(session), do: GenServer.call(session, :replay_pending_inputs)

  @doc false
  defdelegate request_steering(session, text, reply_to), to: Turns

  @doc false
  defdelegate await_steering(pending), to: Turns

  @doc "Redirect the agent mid-run: cancel the in-flight model request, append correction, and retry."
  @spec redirect(GenServer.server(), String.t()) :: :ok
  def redirect(session, text), do: GenServer.cast(session, {:redirect, text})

  @doc "Add a follow-up message to be processed after the agent finishes."
  @spec follow_up(GenServer.server(), String.t(), keyword()) ::
          :ok | {:ok, map()} | {:error, term()}
  def follow_up(session, text, opts \\ []), do: GenServer.call(session, {:follow_up, text, opts})

  @doc "Deliver a child clarification question to its parent session."
  @spec deliver_parent_question(GenServer.server(), String.t()) ::
          :ok | {:error, :session_unavailable}
  def deliver_parent_question(session, text) do
    GenServer.call(session, {:deliver_parent_question, text}, 5_000)
  catch
    :exit, _reason -> {:error, :session_unavailable}
  end

  @doc "Add a structured async follow-up message to the session."
  @spec handle_async_followup(GenServer.server(), CustomMessage.t() | String.t() | map()) :: :ok
  def handle_async_followup(session, message_or_attrs),
    do: GenServer.call(session, {:handle_async_followup, message_or_attrs})

  @doc "Abort the current operation, signaling cancellation to tools and stopping the agent loop."
  @spec abort(GenServer.server()) :: :ok
  def abort(session), do: GenServer.cast(session, :abort)

  @doc """
  Subscribe to session events (`:direct` or `:stream` mode).
  Events are delivered as `{:session_event, session_id, event, cursor}`.
  """
  @spec subscribe(GenServer.server(), keyword()) ::
          (-> :ok) | {(-> :ok), LemonCore.Bus.Delivery.t()} | {:ok, pid()}
  def subscribe(session, opts \\ []) do
    mode = Keyword.get(opts, :mode, :direct)
    GenServer.call(session, {:subscribe, self(), mode, opts})
  end

  @doc "Return whether the session has an accepted prompt still in progress."
  @spec streaming?(GenServer.server()) :: boolean()
  def streaming?(session), do: GenServer.call(session, :streaming?)

  @doc "Get the current session state."
  @spec get_state(GenServer.server()) :: t()
  def get_state(session), do: GenServer.call(session, :get_state)

  @doc "Return whether this invocation has pending steering, without consuming it."
  @spec has_steering_messages?(GenServer.server(), reference() | nil) :: boolean()
  def has_steering_messages?(session, signal),
    do: GenServer.call(session, {:has_steering_messages, signal}, 2_000)

  @doc "Get session statistics including message count, turn count, and model."
  @spec get_stats(GenServer.server()) :: map()
  def get_stats(session), do: GenServer.call(session, :get_stats)

  @doc "Return detailed diagnostics for the session."
  @spec diagnostics(GenServer.server()) :: map()
  def diagnostics(session), do: GenServer.call(session, :diagnostics)

  @doc "Get the extension status report from session startup."
  @spec get_extension_status_report(GenServer.server()) :: Extensions.extension_status_report()
  def get_extension_status_report(session),
    do: GenServer.call(session, :get_extension_status_report)

  @doc "Reload extensions without restarting the session."
  @spec reload_extensions(GenServer.server()) ::
          {:ok, Extensions.extension_status_report()}
          | {:error, :already_streaming | {:extension_load_failed, String.t()}}
  def reload_extensions(session), do: GenServer.call(session, :reload_extensions)

  @doc "Reset the session, clearing all messages and restarting."
  @spec reset(GenServer.server()) :: :ok | {:error, :busy}
  def reset(session), do: GenServer.call(session, :reset, @reset_call_timeout_ms)

  @doc "Switch to a different model."
  @spec switch_model(GenServer.server(), LemonAi.Types.Model.t()) :: :ok
  def switch_model(session, model), do: GenServer.call(session, {:switch_model, model})

  @doc "Set the thinking/reasoning level (`:off`, `:minimal`, `:low`, `:medium`, `:high`, `:auto`)."
  @spec set_thinking_level(GenServer.server(), LemonAgent.Types.thinking_level()) :: :ok
  def set_thinking_level(session, level),
    do: GenServer.call(session, {:set_thinking_level, level})

  @doc "Trigger non-blocking context compaction."
  @spec compact(GenServer.server(), keyword()) :: :ok | {:error, term()}
  def compact(session, opts \\ []), do: GenServer.call(session, {:compact, opts}, :infinity)

  @doc "Inspect (`:status`), enter (`:enter`) or leave (`:exit`) plan mode."
  def plan(session, action \\ :status, opts \\ []),
    do: GenServer.call(session, {:plan, action, opts}, :infinity)

  @doc "The selected branch's todo list and revision. See `CodingAgent.Session.Todos`."
  @spec todos(GenServer.server()) :: Todos.read_result()
  def todos(session), do: GenServer.call(session, :todos, @todo_call_timeout_ms)

  @doc "Journal `todos` as the complete list of the selected branch."
  @spec write_todos(GenServer.server(), [map()], Todos.revision()) ::
          {:ok, [map()], Todos.revision()}
          | {:error, :stale_revision | :journal_write_failed | :aborted}
  def write_todos(session, todos, revision) when is_list(todos),
    do: GenServer.call(session, {:write_todos, todos, revision}, @todo_call_timeout_ms)

  @doc "Current context usage and the configured automatic-compaction budget."
  def context_budget(session), do: GenServer.call(session, :context_budget)

  @doc "Durably fence web egress before an exempt workspace read executes."
  @spec record_workspace_read_fence(GenServer.server()) ::
          :ok | {:error, :journal_write_failed | :fence_unavailable}
  def record_workspace_read_fence(session),
    do: GenServer.call(session, :record_workspace_read_fence)

  @doc "Per-category context-window usage of the request this session would send."
  def context_usage(session), do: GenServer.call(session, :context_usage)

  @doc "Navigate to a different point in the session tree (`entry_id` or `:root`)."
  @spec navigate_tree(GenServer.server(), String.t() | :root, keyword()) :: :ok | {:error, term()}
  def navigate_tree(session, entry_id, opts \\ []),
    do: GenServer.call(session, {:navigate_tree, entry_id, opts})

  @doc "Navigate to an entry and return its receipt from the same session turn."
  def navigate_entry(session, entry_id, opts \\ []),
    do: GenServer.call(session, {:navigate_entry, entry_id, opts})

  @doc "Bookmark an entry with a label, or clear it with `nil`."
  @spec label_entry(GenServer.server(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, :entry_not_found}
  def label_entry(session, entry_id, label),
    do: GenServer.call(session, {:label_entry, entry_id, label})

  @doc "Label an entry and return its strictly projected receipt atomically."
  def label_entry_receipt(session, entry_id, label),
    do: GenServer.call(session, {:label_entry_receipt, entry_id, label})

  @doc "Preview or confirm rewind to immediately before an earlier user message."
  @spec rewind(GenServer.server(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def rewind(session, entry_id, opts \\ []),
    do: GenServer.call(session, {:rewind, entry_id, opts}, :infinity)

  @doc "List paginated session tree entries and branch leaves."
  def tree(session, opts \\ []), do: GenServer.call(session, {:tree, opts})

  @doc "Get the current messages in the session."
  @spec get_messages(GenServer.server()) :: [map()]
  def get_messages(session), do: GenServer.call(session, :get_messages)

  @doc "Take one atomic, read-only snapshot of the transcript and model context."
  @spec context_snapshot(GenServer.server()) :: map()
  def context_snapshot(session), do: GenServer.call(session, :context_snapshot, 5_000)

  @doc "Current model and settings for auxiliary tool completions, without conversation data."
  @spec model_context(GenServer.server()) :: map()
  def model_context(session), do: GenServer.call(session, :model_context)

  @doc "Read selected-branch recovery state without exposing model context or mutating the session."
  def recovery_snapshot(session), do: GenServer.call(session, :recovery_snapshot, 5_000)

  @doc "Replay events strictly after a versioned native-session cursor, in broadcast order."
  def replay_events(session, cursor, limit \\ 100),
    do: GenServer.call(session, {:replay_events, cursor, limit}, 5_000)

  @doc "Resolve a session tool for the `eval` code-mode bridge (`tools.<name>(...)`)."
  @spec bridge_tool(GenServer.server(), String.t()) :: {:ok, AgentTool.t()} | {:error, String.t()}
  def bridge_tool(session, name) when is_binary(name) do
    GenServer.call(session, {:eval_bridge_tool, name}, 5_000)
  catch
    :exit, _reason -> {:error, "session unavailable"}
  end

  @doc false
  @spec lookup_bridge_tool(map(), String.t(), pid()) ::
          {:ok, AgentTool.t()} | {:error, String.t()}
  defdelegate lookup_bridge_tool(state, name, session_pid), to: Queries

  @doc "Save the session to disk."
  @spec save(GenServer.server()) :: :ok | {:error, term()}
  def save(session), do: GenServer.call(session, :save)

  @doc "Create a non-blocking summary for the current branch."
  @spec summarize_current_branch(GenServer.server(), keyword()) :: :ok | {:error, term()}
  def summarize_current_branch(session, opts \\ []),
    do: GenServer.call(session, {:summarize_branch, opts}, :infinity)

  @doc "Attach this turn's `:user_message` recalled context sections to an outgoing message."
  @spec attach_recalled_context(message, [ContextRegistry.section()]) :: message when message: var
  defdelegate attach_recalled_context(message, sections), to: RecalledContext, as: :attach

  @doc "Strip any session-attached recalled context block from a message."
  @spec strip_recalled_context(message) :: message when message: var
  @spec strip_recalled_context(message, String.t()) :: message when message: var
  def strip_recalled_context(message), do: RecalledContext.strip(message)
  def strip_recalled_context(message, marker), do: RecalledContext.strip(message, marker)

  @doc false
  @spec recalled_context_stripper() :: (map() -> map())
  defdelegate recalled_context_stripper(), to: RecalledContext, as: :stripper

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(args), do: Boot.init(args)

  @impl true
  def handle_continue(:initialize, starting), do: Boot.handle_continue_initialize(starting)

  @spec handle_call(term(), GenServer.from(), t()) ::
          {:reply, term(), t()} | {:noreply, t()} | {:stop, term(), term(), t()}
  @impl true
  def handle_call(request, _from, %{manual_operation: %ManualOperation.State{}} = state)
      when is_tuple(request) and elem(request, 0) in @manual_operation_busy_calls,
      do: {:reply, {:error, :busy}, state}

  def handle_call({:prepare_root_turn, opts}, _from, state),
    do: RootLifecycle.prepare_root_turn(state, opts)

  def handle_call({:retain_root, ttl}, _from, state),
    do: RootLifecycle.retain_root(state, ttl)

  def handle_call({:park_root, token}, _from, state),
    do: RootLifecycle.park_root(state, token)

  def handle_call({:invocation_stream, model, options}, _from, state) do
    # Stream options are bound once per checkout (#564); only the volatile
    # Responses transport handle is attached at provider dispatch.
    stream_fn = Invocation.stream_fn(state)
    {state, options} = ResponsesTransport.prepare(state, model, options)
    {:reply, {stream_fn, options}, state}
  end

  def handle_call({:record_tool_intent, data, signal, parent_id}, from, state),
    do: ToolIntentGate.request(state, data, signal, parent_id, from)

  def handle_call(:context_budget, _from, state),
    do: {:reply, Queries.context_budget(state), state}

  def handle_call({:plan, action, opts}, _from, state) do
    if action != :status and
         (state.is_streaming or state.auto_compaction.in_progress or
            ManualOperation.in_flight?(state)) do
      {:reply, {:error, :busy}, state}
    else
      case Planning.transition_session(state, action, opts) do
        {:ok, plan, state} -> {:reply, {:ok, plan}, state}
        {:error, _} = error -> {:reply, error, state}
      end
    end
  end

  # Called from the running `propose_plan` tool once the user decided.
  def handle_call({:resolve_plan_proposal, decision, proposal}, _from, state)
      when decision in [:approve, :refine] do
    case Planning.resolve_proposal(state, decision, proposal) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:available_stream_rules, rules}, _from, state),
    do: {:reply, StreamRules.available(state.session_manager, rules), state}

  def handle_call({:inject_stream_rule, rule}, _from, state) do
    case StreamRules.inject(state, rule) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  # Called from the todo tools; this process is the only journal writer.
  def handle_call(:todos, _from, state), do: {:reply, Todos.read(state), state}

  def handle_call({:write_todos, todos, revision}, {caller, _tag}, state) do
    # A killed or timed-out tool task may already have queued its journal call.
    if Process.alive?(caller) do
      case Todos.write(state, todos, revision) do
        {:ok, todos, revision, state} -> {:reply, {:ok, todos, revision}, state}
        {:error, _} = error -> {:reply, error, state}
      end
    else
      {:reply, {:error, :aborted}, state}
    end
  end

  def handle_call(:record_workspace_read_fence, _from, state),
    do: Navigation.record_workspace_read_fence(state)

  def handle_call({:prompt, text, opts}, _from, state),
    do: Turns.prompt(state, text, opts)

  def handle_call({:subscribe_prompt, pid, text, opts, subscription_opts}, _from, state),
    do: Turns.subscribe_prompt(state, pid, text, opts, subscription_opts)

  def handle_call({:handle_async_followup, message_or_attrs}, _from, state),
    do: Turns.handle_async_followup(state, message_or_attrs)

  def handle_call({:steer, text, opts}, _from, state) when is_list(opts),
    do: Turns.steer(state, text, opts)

  def handle_call({:follow_up, text, opts}, _from, state),
    do: Turns.follow_up(state, text, opts)

  def handle_call({:withdraw_steer, id}, _from, state),
    do: Turns.withdraw_steer(state, id)

  def handle_call(:pending_steers, _from, state),
    do: Turns.pending_steers(state)

  def handle_call(:replay_pending_inputs, _from, state),
    do: Turns.replay_pending_inputs(state)

  def handle_call({:deliver_parent_question, text}, _from, state),
    do: Turns.deliver_parent_question(state, text)

  def handle_call({:replay_events, cursor, limit}, _from, state),
    do: {:reply, EventLog.replay(state.event_log, cursor, limit), state}

  def handle_call({:subscribe, pid, :stream, opts}, _from, state),
    do: Queries.subscribe_stream(state, pid, opts)

  def handle_call({:subscribe, pid, :direct, opts}, _from, state),
    do: Queries.subscribe_direct(state, pid, opts)

  # Legacy subscribe call for backwards compatibility
  def handle_call({:subscribe, pid}, _from, state),
    do: Queries.subscribe_direct(state, pid)

  def handle_call(:streaming?, _from, state), do: {:reply, state.is_streaming, state}
  def handle_call(:get_state, _from, state), do: {:reply, state, state}

  def handle_call(:canonical_terminal, _from, state),
    do: {:reply, EventLog.terminal(state.event_log), state}

  def handle_call({:has_steering_messages, signal}, _from, state),
    do: {:reply, LemonAgent.Agent.has_steering_messages?(state.agent, signal), state}

  def handle_call(:get_stats, _from, state), do: {:reply, Queries.get_stats(state), state}
  def handle_call(:diagnostics, _from, state), do: {:reply, State.build_diagnostics(state), state}

  def handle_call(:get_extension_status_report, _from, state),
    do: {:reply, state.extension_status_report, state}

  def handle_call({:eval_bridge_tool, name}, _from, state),
    do: {:reply, Queries.lookup_bridge_tool(state, name, self()), state}

  def handle_call(:reload_extensions, _from, state), do: Boot.reload_extensions(state)
  def handle_call(:reset, _from, state), do: Boot.reset(state, @reset_abort_wait_ms)

  def handle_call({:switch_model, model}, _from, state),
    do: Navigation.switch_model(state, model)

  def handle_call({:set_thinking_level, level}, _from, state),
    do: Navigation.set_thinking_level(state, level)

  def handle_call({:compact, opts}, from, state),
    do: RuntimeEvents.start_manual_compaction(state, from, opts)

  def handle_call({:tree, opts}, _from, state), do: Navigation.tree(state, opts)

  def handle_call({:context_checkpoint, operation, id, value}, _from, state),
    do: Navigation.context_checkpoint(state, operation, id, value)

  def handle_call({:context_checkpoint_projection, rewind_id}, _from, state),
    do: Navigation.context_checkpoint_projection(state, rewind_id)

  def handle_call({:rewind, entry_id, opts}, _from, state),
    do: Navigation.rewind(state, entry_id, opts)

  def handle_call({:navigate_tree, entry_id, opts}, _from, state),
    do: Navigation.navigate_tree(state, entry_id, opts)

  def handle_call({:navigate_entry, entry_id, opts}, _from, state),
    do: Navigation.navigate_entry(state, entry_id, opts)

  def handle_call({:label_entry, entry_id, label}, _from, state),
    do: Navigation.label_entry(state, entry_id, label)

  def handle_call({:label_entry_receipt, entry_id, label}, _from, state),
    do: Navigation.label_entry_receipt(state, entry_id, label)

  def handle_call(:get_messages, _from, state), do: {:reply, Queries.get_messages(state), state}

  def handle_call(:recovery_snapshot, from, state),
    do: Queries.request_recovery_snapshot(state, from)

  def handle_call(:context_snapshot, _from, state),
    do: {:reply, Queries.context_snapshot(state), state}

  def handle_call(:model_context, _from, state),
    do: {:reply, Queries.model_context(state), state}

  def handle_call(:save, _from, state) do
    case Persistence.save(state) do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, reason, unchanged_state} -> {:reply, {:error, reason}, unchanged_state}
    end
  end

  def handle_call(:context_usage, _from, state),
    do: {:reply, Queries.context_usage(state), state}

  def handle_call({:summarize_branch, opts}, from, state) do
    case ManualOperation.start_branch_summary(state, from, opts) do
      {:ok, new_state} -> {:noreply, new_state}
      {:error, reason, new_state} -> {:reply, {:error, reason}, new_state}
    end
  end

  @spec handle_cast(term(), t()) :: {:noreply, t()}
  @impl true
  def handle_cast({:steer, text, false, reply_to, token}, state),
    do: Turns.steer_cast(state, text, reply_to, token)

  def handle_cast({:redirect, text}, state), do: Turns.redirect(state, text)
  def handle_cast(:abort, state), do: Turns.abort(state, &RuntimeEvents.terminalize/2)

  def handle_cast({:unsubscribe, pid, ref}, state),
    do: {:noreply, Notifier.unsubscribe_direct(state, pid, ref)}

  def handle_cast({:unsubscribe, pid}, state),
    do: {:noreply, Notifier.unsubscribe_direct(state, pid)}

  @spec handle_info(term(), t()) :: {:noreply, t()} | {:stop, term(), t()}
  @impl true
  def handle_info(message, state), do: RuntimeEvents.handle_info(message, state)

  @spec terminate(term(), t() | {:starting, keyword(), {pid(), reference()}, String.t()}) :: :ok
  @impl true
  def terminate(reason, state), do: Boot.terminate(reason, state)
end
