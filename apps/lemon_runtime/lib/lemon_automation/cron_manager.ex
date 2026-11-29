defmodule LemonAutomation.CronManager do
  @moduledoc """
  GenServer that manages cron job scheduling and execution.

  The CronManager is responsible for:

  - Loading jobs from persistent storage on startup
  - Computing next run times for all jobs
  - Arming one timer for the earliest enabled job
  - Executing due jobs via LemonRouter
  - Tracking run history

  Durable startup restoration runs in a monitored supervised worker. The manager
  answers OTP status and cached `pause_status/0` during slow restoration, while
  ordinary calls and events queue until the worker finishes. This prevents a
  partial inventory or a stale restoration result from overwriting mutations.
  Failed restoration retains its dispatch hold and retries with bounded backoff.

  ## Tick Behavior

  The earliest next-run timer drives dispatch. A five-minute safety sweep
  recovers orphaned runs and wall-clock changes. Job mutations re-arm the timer.
  Tests may inject a module implementing `now_ms/0` via the `:clock` start option,
  including for startup schedule restoration.
  Each dispatch:

  1. Computes which jobs are due
  2. Applies jitter if configured
  3. Submits runs to LemonRouter
  4. Updates next run times
  5. Emits events for monitoring

  Prompt jobs use `cwd` as the native coding session's repository. Each run
  owns a fixed router ID before submission. Once its submission has started
  (`meta.submission_started`), wait timeouts, worker death, and ambiguous
  submissions or aborts retain active ownership with
  `meta.outcome_unknown: true`; ticks and restart reconcile the durable router
  result rather than scheduling another editor. A claim whose submission never
  started (a restart or worker crash before submit) is released as a retryable
  failure with a `claim_released` audit. Only confirmed terminal failures are
  retryable. Pausing prevents future scheduled runs; aborting cancels the exact
  owned router run and does not repeat an ambiguous abort.

  Scheduled retries use `LemonCore.Retry.Policy` for their shared retry budget
  and fixed, jitter-free delay. Durable lineage, claims and timers remain here.

  ## API

      # List all jobs
      CronManager.list()

      # Add a new job
      CronManager.add(%{name: "Daily", schedule: "0 9 * * *", ...})

      # Update a job
      CronManager.update("cron_abc", %{enabled: false})

      # Remove a job
      CronManager.remove("cron_abc")

      # Trigger immediate run
      CronManager.run_now("cron_abc")

      # Abort an active cron run
      CronManager.abort_run("run_abc")

      # Get run history
      CronManager.runs("cron_abc", limit: 10)

      # Accept the current global default model for an unpinned job
      CronManager.refresh_captured_model("cron_abc")

      # Pause or resume every job; the pause is durable across restarts
      CronManager.pause_all()
      CronManager.resume_all()
      CronManager.pause_status()

  ## Global Pause

  `pause_all/0` holds back every cron job at once, across all profiles:
  scheduled slots are not claimed, persisted retries wait, and `wake/2` is
  refused. The marker is stored durably (`CronStore.global_pause/0`), so a daemon
  restart keeps the pause and leaves stored schedules untouched. It is separate
  from each job's own `enabled` flag, which neither switch changes. Runs already
  in flight finish normally and an explicit `run_now/1` still works.

  `resume_all/0` never catches up. Every slot and retry that fell inside the
  pause is skipped and audited (expired one-shot jobs retire), and each job
  continues at its next scheduled time. An unreadable marker blocks dispatch.
  Startup restoration failures also hold dispatch independently of the marker;
  `pause_status/0` exposes this as `restoration_pending`. Manual runs remain
  available, and resume may clear the marker before restoration completes.

  ## Job Quality Features

  - **Monitor mode** (`monitor: true`) - completed runs whose normalized output
    is unchanged are suppressed instead of forwarded (see
    `LemonAutomation.CronMonitor`).
  - **Job chaining** (`context_from: "cron_other"`) - the source job's latest
    completed output is prepended to this job's prompt (see
    `LemonAutomation.CronContext`).
  - **Model pin / drift guard** (`model:`, `captured_default_model:`) - unpinned
    jobs fail closed when the global default model changes underneath them
    until the operator pins a model or calls `refresh_captured_model/1`.
  - **Pre-dispatch preflight** - target, session, router, and provider
    readiness are checked before any submitter runs (see
    `LemonAutomation.CronPreflight`).
  - **Delivery** (`deliver_to:`) - finished results go to the originating
    chat, an explicit target, or the paired owner chat; `"none"` opts out (see
    `LemonAutomation.CronDelivery`).
  - **One-shot jobs** (`once: true`) - disabled when the scheduled run is
    claimed, deleted once that run has finished.
  - **Heartbeats** (`meta.heartbeat: true`) - `HEARTBEAT_OK` results are
    suppressed instead of delivered (see `LemonAutomation.Heartbeat`).
  """

  use GenServer

  @impl true
  def format_status(status) do
    LemonCore.StatusRedaction.gen_server(status, [
      :restoration_pending,
      :standalone_mode,
      :state_vsn
    ])
  end

  @vsn 3

  alias LemonAutomation.{CronJob, CronRun, CronStore}

  alias LemonAutomation.CronManager.{
    Execution,
    Jobs,
    Restoration,
    Retries,
    RunLifecycle,
    Support
  }

  @call_timeout_ms 10_000
  @task_supervisor LemonAutomation.TaskSupervisor

  @typedoc "Durable pause plus the manager's independent startup restoration hold."
  @type pause_status :: %{
          paused: boolean(),
          paused_at_ms: non_neg_integer() | nil,
          restoration_pending: boolean()
        }

  # ============================================================================
  # Client API
  # ============================================================================

  @doc """
  Start the CronManager GenServer.
  """
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  List all cron jobs.
  """
  @spec list() :: [CronJob.t()]
  def list do
    GenServer.call(__MODULE__, :list, @call_timeout_ms)
  end

  @doc """
  Add a new cron job.

  ## Required Parameters

  - `:name` - Human-readable job name
  - `:schedule` - Cron expression
  - `:agent_id` - Target agent ID
  - `:session_key` - Session key for routing
  - `:prompt` - The prompt to send

  ## Optional Parameters

  - `:enabled` - Whether job is active (default: true)
  - `:timezone` - `"UTC"` (default), `"local"` (server clock), or an available IANA name
  - `:jitter_sec` - Random delay spread (default: 0)
  - `:timeout_ms` - Execution timeout (default: 300000)
  - `:deliver_to` - `nil` (default target), `"none"`, or `"telegram:<id>[:<thread>]"`
    / `"discord:<id>[:<thread>]"`
  - `:once` - One-shot job (default: false)
  - `:meta` - Additional metadata (`heartbeat: true` marks a heartbeat)
  - `:authority` - Launcher authority of a prompt job created from an agent
    session (`LemonAutomation.CronAuthority.from_session/2`); immutable after
    creation except through `update_from_session/3`
  """
  @spec add(map()) :: {:ok, CronJob.t()} | {:error, term()}
  def add(params) do
    GenServer.call(__MODULE__, {:add, params}, @call_timeout_ms)
  end

  @doc """
  Add a cron job only when its explicit stable ID is unused.

  This is the collision-safe creation primitive for confirmed automation
  blueprints. It validates through the same path as `add/1`, claims durable
  storage before updating scheduler state, and never overwrites an existing
  job. Callers must supply a non-empty `id`.
  """
  @spec add_new(map()) :: {:ok, CronJob.t()} | {:error, term()}
  def add_new(params) do
    GenServer.call(__MODULE__, {:add_new, params}, @call_timeout_ms)
  end

  @doc """
  Update an existing cron job. `:authority` cannot be patched.
  """
  @spec update(binary(), map()) ::
          {:ok, CronJob.t()}
          | {:error, :not_found | :store_unavailable | :outcome_unknown}
          | {:error, {:immutable_fields, [atom()]}}
  def update(job_id, params) do
    GenServer.call(__MODULE__, {:update, job_id, params}, @call_timeout_ms)
  end

  @doc """
  Update a prompt job on behalf of the agent session principal
  `session_opts[:session_key]`. Only a job that principal owns
  (`CronAuthority.owned_by?/2`) is reachable; any other job, including every
  operator and command job, is `{:error, :not_found}`. The job's launcher
  authority is atomically intersected with the session's effective tool policy
  (`:tool_policy`, `:execution_context`), so the job never runs with more
  authority than the session that rewrote it.
  """
  @spec update_from_session(binary(), map(), keyword()) :: {:ok, CronJob.t()} | {:error, term()}
  def update_from_session(job_id, params, session_opts) when is_list(session_opts) do
    GenServer.call(
      __MODULE__,
      {:update_from_session, job_id, params, session_opts},
      @call_timeout_ms
    )
  end

  @doc "Update only the exact job revision inspected by an operator."
  def update(job_id, params, expected_revision) do
    GenServer.call(__MODULE__, {:update, job_id, params, expected_revision}, @call_timeout_ms)
  end

  @doc "Opaque revision for a job or run; never exposes its private content."
  def control_revision(record) do
    record
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc """
  Re-capture the current global default model for an unpinned agent job.

  This is the operator's "accept the new default" escape hatch when the model
  drift guard has started skipping a job's runs.
  """
  @spec refresh_captured_model(binary()) ::
          {:ok, CronJob.t()} | {:error, :not_found | :store_unavailable | :outcome_unknown}
  def refresh_captured_model(job_id) do
    GenServer.call(__MODULE__, {:refresh_captured_model, job_id}, @call_timeout_ms)
  end

  @doc """
  Remove a cron job.
  """
  @spec remove(binary()) :: :ok | {:error, :not_found | :store_unavailable | :outcome_unknown}
  def remove(job_id) do
    GenServer.call(__MODULE__, {:remove, job_id}, @call_timeout_ms)
  end

  @doc "Remove only the exact job revision inspected by an operator."
  @spec remove(binary(), binary()) ::
          :ok | {:error, :not_found | :stale | :store_unavailable | :outcome_unknown}
  def remove(job_id, expected_revision) do
    GenServer.call(__MODULE__, {:remove, job_id, expected_revision}, @call_timeout_ms)
  end

  @doc """
  Trigger a job to run immediately.
  """
  @spec run_now(binary()) ::
          {:ok, CronRun.t()} | {:error, :not_found | :outcome_unknown | :store_unavailable}
  def run_now(job_id) do
    GenServer.call(__MODULE__, {:run_now, job_id}, @call_timeout_ms)
  end

  @doc "Run only the exact job revision inspected by an operator."
  def run_now(job_id, expected_revision) do
    GenServer.call(__MODULE__, {:run_now, job_id, expected_revision}, @call_timeout_ms)
  end

  @doc """
  Trigger a job immediately under the caller's fixed cron run ID.

  The caller allocates `run_id` before the call, so a reply lost to a timeout
  still names the run to reconcile with `cron.runs`. The ID is claimed with
  `CronStore.claim_run/1`: an ID that already exists is `{:error, :exists}` and
  never overwrites the earlier run.

  An earlier run of the job whose outcome is unknown blocks the trigger before
  the ID is claimed: that is `{:error, {:prior_run_unresolved, prior_run_id}}`
  (`nil` when the active runs cannot be read), and `run_id` was never used.
  `{:error, :outcome_unknown}` means the claim write of `run_id` itself is
  unconfirmed.
  """
  @spec run_now_with_id(binary(), binary()) ::
          {:ok, CronRun.t()}
          | {:error,
             :not_found
             | :exists
             | :outcome_unknown
             | :store_unavailable
             | {:prior_run_unresolved, binary() | nil}}
  def run_now_with_id(job_id, run_id) when is_binary(run_id) and run_id != "" do
    GenServer.call(__MODULE__, {:run_now_with_id, job_id, run_id}, @call_timeout_ms)
  end

  @doc """
  Trigger a job on behalf of the agent session principal
  `session_opts[:session_key]`. Only a job that principal owns is reachable
  (others are `{:error, :not_found}`), and the run also executes within the
  triggering session's effective tool policy (`:tool_policy`,
  `:execution_context`), recorded as the run's `meta.trigger_policy`.
  """
  @spec run_now_from_session(binary(), keyword()) ::
          {:ok, CronRun.t()} | {:error, :not_found | :outcome_unknown | :store_unavailable}
  def run_now_from_session(job_id, session_opts) when is_list(session_opts) do
    GenServer.call(__MODULE__, {:run_now_from_session, job_id, session_opts}, @call_timeout_ms)
  end

  @doc false
  def wake(job_id, opts \\ []) do
    GenServer.call(__MODULE__, {:wake, job_id, opts}, @call_timeout_ms)
  end

  @doc """
  Abort an active cron run by cron run ID.
  """
  @spec abort_run(binary()) ::
          {:ok, CronRun.t()}
          | {:error, :not_found | :not_active | :outcome_unknown | :store_unavailable}
  def abort_run(run_id) do
    GenServer.call(__MODULE__, {:abort_run, run_id}, @call_timeout_ms)
  end

  @doc "Abort only the exact invocation revision inspected by an operator."
  def abort_run(run_id, expected_revision) do
    GenServer.call(__MODULE__, {:abort_run, run_id, expected_revision}, @call_timeout_ms)
  end

  @doc """
  Pause every cron job until `resume_all/0`.

  The pause is durable and idempotent: pausing again keeps the original
  `paused_at_ms`.
  """
  @spec pause_all() :: {:ok, pause_status()} | {:error, :store_unavailable}
  def pause_all do
    GenServer.call(__MODULE__, :pause_all, @call_timeout_ms)
  end

  @doc """
  Lift the global pause, skipping every run missed while it was in effect.

  Returns how many jobs lost a missed slot and how many pending retries were
  dropped. Resuming a scheduler that is not paused is a no-op.
  """
  @spec resume_all() ::
          {:ok,
           %{
             resumed: boolean(),
             skipped_job_count: non_neg_integer(),
             skipped_retry_count: non_neg_integer()
           }}
          | {:error, :store_unavailable}
  def resume_all do
    GenServer.call(__MODULE__, :resume_all, @call_timeout_ms)
  end

  @doc """
  Report the durable global pause and the manager-owned startup restoration hold.
  """
  @spec pause_status() :: {:ok, pause_status()} | {:error, :store_unavailable}
  def pause_status do
    GenServer.call(__MODULE__, :pause_status, @call_timeout_ms)
  end

  @doc """
  Get run history for a job.

  ## Options

  - `:limit` - Maximum number of runs (default: 100)
  - `:status` - Filter by status
  - `:since_ms` - Filter by start time
  - `:strict` - Return `{:ok, runs}` or a store error, never false empty history
  """
  @spec runs(binary(), keyword()) :: [CronRun.t()] | {:ok, [CronRun.t()]} | {:error, term()}
  def runs(job_id, opts \\ []) do
    GenServer.call(__MODULE__, {:runs, job_id, opts}, @call_timeout_ms)
  end

  @doc """
  Recent runs of up to 100 jobs in one call (`CronStore.list_runs_for/2`):
  `{:ok, %{job_id => runs}}` or a store error, never false empty history.
  `:limit` applies per job.
  """
  @spec runs_for([binary()], keyword()) ::
          {:ok, %{binary() => [CronRun.t()]}} | {:error, term()}
  def runs_for(job_ids, opts \\ []) when is_list(job_ids) and length(job_ids) <= 100 do
    GenServer.call(__MODULE__, {:runs_for, job_ids, opts}, @call_timeout_ms)
  end

  @doc """
  Force a tick cycle (mainly for testing).
  """
  @spec tick() :: :ok
  def tick do
    GenServer.cast(__MODULE__, :tick)
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    clock = Keyword.get(opts, :clock, LemonCore.Clock)

    state = %{
      jobs: %{},
      tasks: %{},
      task_refs: %{},
      retry_timer: nil,
      schedule_timer: nil,
      clock: clock,
      restoration_pending: true,
      restoration_backoff_ms: 250,
      restoration_timer: nil,
      restoration_task: nil,
      restoration_token: nil,
      restoration_initial: true,
      restoration_pause: nil,
      restoration_deferred: :queue.new(),
      catch_up_slots: %{},
      last_cleanup_at_ms: clock.now_ms(),
      run_retention_per_job: 100,
      audit_retention_max: CronStore.audit_retention_max(),
      task_supervisor:
        Keyword.get(
          opts,
          :task_supervisor,
          Application.get_env(:lemon_automation, :cron_task_supervisor, @task_supervisor)
        ),
      standalone_mode:
        Keyword.get(
          opts,
          :standalone_mode,
          Application.get_env(:lemon_automation, :cron_standalone_mode, false)
        ),
      state_vsn: @vsn
    }

    {:ok, state, {:continue, :restore_startup}}
  end

  @impl true
  def handle_continue(:restore_startup, state) do
    Support.schedule_tick()
    {:noreply, Restoration.start_restoration(state)}
  end

  def handle_continue(:drain_restoration, state) do
    case :queue.out(state.restoration_deferred) do
      {:empty, _queue} ->
        {:noreply, state}

      {{:value, message}, queue} ->
        state = %{state | restoration_deferred: queue}

        result =
          case message do
            {:call, message, from} ->
              case handle_call(message, from, state) do
                {:reply, reply, state} ->
                  GenServer.reply(from, reply)
                  {:noreply, state}

                result ->
                  result
              end

            {:cast, message} ->
              handle_cast(message, state)

            {:info, message} ->
              handle_info(message, state)
          end

        case result do
          {:noreply, %{restoration_task: nil} = state} -> Restoration.restoration_replay(state)
          result -> result
        end
    end
  end

  @impl true
  def code_change(old_vsn, state, _extra) do
    {:ok, Support.migrate_state(old_vsn, state)}
  end

  @impl true
  def handle_call(
        :pause_status,
        _from,
        %{restoration_task: task, restoration_initial: initial?} = state
      )
      when initial? or not is_nil(task) do
    {:reply, Restoration.pause_status_during_restoration(state), state}
  end

  def handle_call(
        message,
        from,
        %{restoration_task: task, restoration_initial: initial?} = state
      )
      when initial? or not is_nil(task) do
    {:noreply, Restoration.defer_restoration(state, {:call, message, from})}
  end

  def handle_call(:list, _from, state) do
    {:reply, Jobs.list(state), state}
  end

  def handle_call({:add, params}, _from, state), do: Jobs.add(params, state)

  def handle_call({:add_new, params}, _from, state), do: Jobs.add_new(params, state)

  def handle_call({:update, job_id, params, expected}, from, state) do
    with_job_revision(job_id, expected, state, fn ->
      handle_call({:update, job_id, params}, from, state)
    end)
  end

  def handle_call({:update, job_id, params}, _from, state),
    do: Jobs.update(job_id, params, nil, state)

  def handle_call({:update_from_session, job_id, params, session_opts}, _from, state),
    do: Jobs.update(job_id, params, session_opts, state)

  def handle_call({:refresh_captured_model, job_id}, _from, state),
    do: Jobs.refresh_captured_model(job_id, state)

  def handle_call({:remove, job_id}, _from, state), do: Jobs.remove(job_id, state)

  def handle_call({:remove, job_id, expected}, from, state) do
    with_job_revision(job_id, expected, state, fn ->
      handle_call({:remove, job_id}, from, state)
    end)
  end

  def handle_call({:run_now, job_id, expected}, from, state) do
    with_job_revision(job_id, expected, state, fn ->
      handle_call({:run_now, job_id}, from, state)
    end)
  end

  def handle_call({:run_now, job_id}, _from, state), do: Execution.run_now(job_id, [], state)

  def handle_call({:run_now_with_id, job_id, run_id}, _from, state),
    do: Execution.run_now(job_id, [run_id: run_id], state)

  def handle_call({:run_now_from_session, job_id, session_opts}, _from, state),
    do: Execution.run_now_from_session(job_id, session_opts, state)

  def handle_call({:wake, job_id, opts}, _from, state), do: Execution.wake(job_id, opts, state)

  def handle_call({:claim_submission, cron_id, router_id, session_key}, _from, state),
    do: Execution.claim_submission(cron_id, router_id, session_key, state)

  def handle_call({:abort_run, run_id, expected}, from, state) do
    case CronStore.get_run(run_id) do
      %CronRun{} = run ->
        if expected == control_revision(run) do
          handle_call({:abort_run, run_id}, from, state)
        else
          {:reply, {:error, :stale}, state}
        end

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:abort_run, run_id}, _from, state), do: RunLifecycle.abort_run(run_id, state)

  def handle_call(:pause_status, _from, state),
    do: {:reply, Support.read_pause_status(state), state}

  def handle_call(:pause_all, _from, state), do: Restoration.pause_all(state)

  def handle_call(:resume_all, _from, state), do: Restoration.resume_all(state)

  def handle_call({:runs, job_id, opts}, _from, state) do
    {:reply, CronStore.list_runs(job_id, opts), state}
  end

  def handle_call({:runs_for, job_ids, opts}, _from, state) do
    {:reply, CronStore.list_runs_for(job_ids, opts), state}
  end

  @impl true
  def handle_cast(message, %{restoration_task: task, restoration_initial: initial?} = state)
      when initial? or not is_nil(task) do
    {:noreply, Restoration.defer_restoration(state, {:cast, message})}
  end

  def handle_cast(:tick, state) do
    {:noreply, Execution.do_tick(state)}
  end

  @impl true
  def handle_info({:restoration_pause, token, result}, %{restoration_token: token} = state) do
    {:noreply, %{state | restoration_pause: result}}
  end

  def handle_info({ref, result}, %{restoration_task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    Restoration.finish_restoration(state, result)
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{restoration_task: %Task{ref: ref}} = state
      ) do
    Restoration.finish_restoration(state, {:failed, nil})
  end

  def handle_info(message, %{restoration_task: %Task{}} = state) do
    {:noreply, Restoration.defer_restoration(state, {:info, message})}
  end

  def handle_info(message, %{restoration_initial: true} = state)
      when message != :restore_schedules do
    {:noreply, Restoration.defer_restoration(state, {:info, message})}
  end

  def handle_info(:restore_schedules, %{restoration_pending: true} = state) do
    if state.restoration_timer, do: Process.cancel_timer(state.restoration_timer)
    {:noreply, Restoration.start_restoration(%{state | restoration_timer: nil})}
  end

  def handle_info({:scheduled_tick, token}, %{schedule_timer: {_timer, token}} = state) do
    {:noreply, Execution.do_tick(%{state | schedule_timer: nil})}
  end

  def handle_info({:scheduled_tick, _stale_token}, state), do: {:noreply, state}

  def handle_info(:tick, state) do
    state = Execution.do_tick(state)
    Support.schedule_tick()
    {:noreply, state}
  end

  def handle_info({:execute_job, job_id, triggered_by}, state) do
    {:noreply, Execution.handle_execute_job(job_id, triggered_by, state)}
  end

  def handle_info({:submit_claimed_run, job_id, run_id}, state) do
    {:noreply, Execution.handle_submit_claimed_run(job_id, run_id, state)}
  end

  def handle_info(:retry_tick, state) do
    state = %{state | retry_timer: nil}
    state = state |> Retries.dispatch_due_retries() |> Retries.schedule_retry_tick()
    {:noreply, state}
  end

  def handle_info({:run_complete, run_id, result}, state) do
    {_run, state} = RunLifecycle.terminalize_run_id(state, run_id, result)
    {:noreply, Support.stop_tracked_task(state, run_id)}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    case Map.get(state.task_refs, ref) do
      nil ->
        {:noreply, state}

      run_id ->
        Process.demonitor(ref, [:flush])
        state = Support.remove_tracked_task(state, run_id, ref)
        {_run, state} = RunLifecycle.terminalize_run_id(state, run_id, result)
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.get(state.task_refs, ref) do
      nil ->
        {:noreply, state}

      run_id ->
        state = Support.remove_tracked_task(state, run_id, ref)

        {_run, state} =
          RunLifecycle.terminalize_run_id(
            state,
            run_id,
            {:worker_down, :worker_exited},
            audit_action: :worker_down
          )

        {:noreply, state}
    end
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if task = Map.get(state, :restoration_task), do: Process.exit(task.pid, :kill)
    :ok
  end

  defp with_job_revision(job_id, expected, state, fun) do
    case Map.fetch(state.jobs, job_id) do
      {:ok, job} ->
        if expected == control_revision(job) do
          fun.()
        else
          {:reply, {:error, :stale}, state}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end
end
