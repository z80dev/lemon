defmodule LemonAutomation.CronStore do
  @moduledoc """
  Persistent storage for cron jobs and run history.

  Backed by `LemonRuntime.DB` relational SQLite tables:

  - `cron_jobs` - `CronJob` definitions keyed by `job_id`
  - `cron_runs` - `CronRun` history keyed by `run_id`
  - `cron_audit_events` - Durable lifecycle audit events
  - `cron_job_states` - Per-job durable state partitioned by `kind`
    (`"monitor"`, `"preflight_notice"`, `"failure_alert"`)
  - `cron_failure_notices` - Latest unread undelivered failure notice per job
  - `cron_settings` - Scheduler-wide switches; `"global_pause"` holds the
    durable pause-all marker

  Retry intent is stored on the terminal source run (`retry_due_at_ms`,
  `retry_next_attempt`, and root/source lineage). The retry run itself uses a
  deterministic ID derived from the root run and attempt number, so rebuilding
  timers after a manager restart cannot create a duplicate attempt.

  ## Examples

      # Store a job
      CronStore.put_job(job)

      # Get all jobs
      jobs = CronStore.list_jobs()

      # Get runs for a job
      runs = CronStore.list_runs("cron_abc123", limit: 10)
  """

  alias LemonAutomation.{CronJob, CronRun}
  alias LemonCore.Sqlite
  alias LemonRuntime.{CoreDB, DB}

  @global_pause_key "global_pause"
  @monitor_kind "monitor"
  @preflight_notice_kind "preflight_notice"
  @failure_alert_kind "failure_alert"
  @audit_retention_max 10_000
  @failure_notice_retention_max 200
  @fault_hook_key {__MODULE__, :fault_hook}

  @admission_keys %{
    "url" => :url,
    "token_secret" => :token_secret,
    "routine_id" => :routine_id,
    "creator_id" => :creator_id,
    "workspace_id" => :workspace_id
  }

  @job_meta_atom_keys %{
    "source" => :source
  }

  @run_meta_atom_keys %{
    "mode" => :mode,
    "agent_id" => :agent_id,
    "session_key" => :session_key,
    "job_name" => :job_name,
    "cwd" => :cwd,
    "scheduled_for_ms" => :scheduled_for_ms,
    "retry_attempt" => :retry_attempt,
    "retry_root_id" => :retry_root_id,
    "retry_of" => :retry_of,
    "retry_due_at_ms" => :retry_due_at_ms,
    "retry_next_attempt" => :retry_next_attempt,
    "retry_dispatched_run_id" => :retry_dispatched_run_id,
    "retry_abandoned" => :retry_abandoned,
    "source_triggered_by" => :source_triggered_by,
    "router_session_key" => :router_session_key,
    "abort_requested" => :abort_requested,
    "submission_started" => :submission_started,
    "outcome_unknown" => :outcome_unknown,
    "catch_up" => :catch_up,
    "wake_context" => :wake_context,
    "trigger_policy" => :trigger_policy,
    "preflight_failure" => :preflight_failure,
    "admission_outcome" => :admission_outcome,
    "source" => :source,
    "profile_id" => :profile_id,
    "reason" => :reason,
    "aborted_at_ms" => :aborted_at_ms,
    "released_at_ms" => :released_at_ms,
    "release_reason" => :release_reason,
    "reconciled_at_ms" => :reconciled_at_ms,
    "command_exit_code" => :command_exit_code,
    "completion_outcome_unknown" => :completion_outcome_unknown,
    "abort_outcome_unknown" => :abort_outcome_unknown,
    "original_scheduled_for_ms" => :original_scheduled_for_ms
  }

  @preflight_classes %{
    "model_drift" => :model_drift,
    "invalid_target" => :invalid_target,
    "undeliverable" => :undeliverable,
    "router_unavailable" => :router_unavailable,
    "no_ready_provider" => :no_ready_provider
  }

  @terminal_statuses %{
    "completed" => :completed,
    "failed" => :failed,
    "timeout" => :timeout,
    "aborted" => :aborted
  }

  @notice_reasons %{
    "no_route" => :no_route,
    "delivery_failed" => :delivery_failed
  }

  # ============================================================================
  # Job Operations
  # ============================================================================

  @doc """
  Store or update a cron job.
  """
  @spec put_job(CronJob.t()) :: :ok | {:error, term()}
  def put_job(%CronJob{} = job) do
    storage_map = CronJob.to_storage_map(job)

    with :ok <- check_fault({:put, :cron_jobs, job.id, storage_map}) do
      db_exec(
        """
        INSERT INTO cron_jobs (job_id, enabled, next_run_at_ms, job_json, updated_at_ms)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(job_id) DO UPDATE SET
          enabled = excluded.enabled,
          next_run_at_ms = excluded.next_run_at_ms,
          job_json = excluded.job_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [
          job.id,
          bool_to_int(job.enabled),
          job.next_run_at_ms,
          CoreDB.encode_json!(storage_map),
          job.updated_at_ms || LemonCore.Clock.now_ms()
        ]
      )
    end
  end

  @doc """
  Atomically store a cron job only when its stable ID is unused.

  Blueprint activation uses this create-once boundary so a concurrent or
  restarted activator cannot replace an unrelated job after its collision
  preview. Normal operator updates continue to use `put_job/1` through
  `CronManager.update/2`.
  """
  @spec claim_job(CronJob.t()) :: :ok | {:error, :exists} | {:error, term()}
  def claim_job(%CronJob{} = job) do
    storage_map = CronJob.to_storage_map(job)

    with :ok <- check_fault({:put_new, :cron_jobs, job.id, storage_map}) do
      case db_exec_changes(
             """
             INSERT INTO cron_jobs (job_id, enabled, next_run_at_ms, job_json, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(job_id) DO NOTHING
             """,
             [
               job.id,
               bool_to_int(job.enabled),
               job.next_run_at_ms,
               CoreDB.encode_json!(storage_map),
               job.updated_at_ms || LemonCore.Clock.now_ms()
             ]
           ) do
        {:ok, 1} -> :ok
        {:ok, 0} -> {:error, :exists}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Get a cron job by ID.
  """
  @spec get_job(binary()) :: CronJob.t() | nil
  def get_job(job_id) do
    with :ok <- check_fault({:get, :cron_jobs, job_id}),
         {:ok, [json]} <-
           db_query_one("SELECT job_json FROM cron_jobs WHERE job_id = ?1", [job_id]) do
      decode_job(json)
    else
      _ -> nil
    end
  end

  @doc """
  Delete a cron job by ID.
  """
  @spec delete_job(binary()) :: :ok | {:error, term()}
  def delete_job(job_id) do
    with :ok <- delete_failure_alert_state(job_id),
         :ok <- check_fault({:delete, :cron_jobs, job_id}) do
      db_exec("DELETE FROM cron_jobs WHERE job_id = ?1", [job_id])
    end
  end

  @doc "Read the durable failure incident state for a job."
  def get_failure_alert_state(job_id) do
    with :ok <- check_fault({:get, :cron_failure_alert_state, job_id}),
         {:ok, [json]} <-
           db_query_one(
             "SELECT state_json FROM cron_job_states WHERE job_id = ?1 AND kind = ?2",
             [job_id, @failure_alert_kind]
           ),
         {:ok, decoded} when is_map(decoded) <- DB.decode_json(json) do
      normalize_failure_alert_state(decoded)
    else
      _ -> %{}
    end
  end

  @doc "Persist bounded incident state (owned by RunNotifications)."
  def put_failure_alert_state(job_id, state) when is_map(state) do
    with :ok <- check_fault({:put, :cron_failure_alert_state, job_id, state}) do
      put_job_state(job_id, @failure_alert_kind, state)
    end
  end

  @doc "Clear incidents after recovery or job removal."
  def delete_failure_alert_state(job_id) do
    with :ok <- check_fault({:delete, :cron_failure_alert_state, job_id}) do
      delete_job_state(job_id, @failure_alert_kind)
    end
  end

  @doc "Record the latest unread undelivered failure per job, keeping at most 200 jobs."
  def record_failure_notice(job_id, notice) when is_binary(job_id) and is_map(notice) do
    with :ok <- check_fault({:put, :cron_failure_notices, job_id, notice}) do
      ts_ms =
        monitor_get(notice, :ts_ms)
        |> case do
          value when is_integer(value) -> value
          _ -> LemonCore.Clock.now_ms()
        end

      json = DB.encode_json!(notice)

      case db_transaction(fn conn ->
             with :ok <-
                    Sqlite.exec(
                      conn,
                      """
                      INSERT INTO cron_failure_notices (notice_id, job_id, notice_json, created_at_ms)
                      VALUES (?1, ?2, ?3, ?4)
                      ON CONFLICT(notice_id) DO UPDATE SET
                        job_id = excluded.job_id,
                        notice_json = excluded.notice_json,
                        created_at_ms = excluded.created_at_ms
                      """,
                      [job_id, job_id, json, ts_ms]
                    ) do
               Sqlite.exec(
                 conn,
                 """
                 DELETE FROM cron_failure_notices
                 WHERE notice_id NOT IN (
                   SELECT notice_id
                   FROM cron_failure_notices
                   ORDER BY created_at_ms DESC, notice_id DESC
                   LIMIT ?1
                 )
                 """,
                 [@failure_notice_retention_max]
               )
             end
           end) do
        :ok -> :ok
        {:error, _} = error -> error
      end
    end
  end

  @doc "Read outstanding local failure notices."
  def list_failure_notices do
    case fetch_failure_notices() do
      {:ok, notices} -> notices
      {:error, _} -> []
    end
  end

  @doc "Resolve the local notice after recovery or successful alert admission."
  def clear_failure_notice(job_id) do
    with :ok <- check_fault({:delete, :cron_failure_notices, job_id}) do
      db_exec(
        "DELETE FROM cron_failure_notices WHERE notice_id = ?1 OR job_id = ?1",
        [job_id]
      )
    end
  end

  @doc """
  List all cron jobs.
  """
  @spec list_jobs() :: [CronJob.t()]
  def list_jobs do
    case list_jobs_result() do
      {:ok, jobs} -> jobs
      {:error, _} -> raise "Store could not list :cron_jobs"
    end
  end

  @doc """
  Strictly enumerate all cron jobs. An unreadable inventory is not an empty one.
  """
  @spec list_jobs_result() :: {:ok, [CronJob.t()]} | {:error, :store_unavailable}
  def list_jobs_result do
    with :ok <- check_fault({:list, :cron_jobs}),
         {:ok, rows} <- db_query_all("SELECT job_json FROM cron_jobs") do
      jobs =
        rows
        |> Enum.map(fn [json] -> decode_job(json) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(& &1.created_at_ms, :desc)

      {:ok, jobs}
    else
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc false
  @spec list_job_maps() :: [%{id: binary(), data: map()}]
  def list_job_maps do
    with :ok <- check_fault({:list, :cron_jobs}),
         {:ok, rows} <- db_query_all("SELECT job_id, job_json FROM cron_jobs") do
      Enum.map(rows, fn [job_id, json] ->
        data =
          case CoreDB.decode_json(json) do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end

        %{id: to_string(job_id), data: data}
      end)
    else
      _ -> []
    end
  end

  @doc """
  List all enabled cron jobs.
  """
  @spec list_enabled_jobs() :: [CronJob.t()]
  def list_enabled_jobs do
    list_jobs()
    |> Enum.filter(& &1.enabled)
  end

  @doc """
  Get jobs that are due to run.
  """
  @spec list_due_jobs() :: [CronJob.t()]
  def list_due_jobs do
    list_enabled_jobs()
    |> Enum.filter(&CronJob.due?/1)
  end

  # ============================================================================
  # Global Pause
  # ============================================================================

  @doc """
  Read the durable pause-all marker.

  `{:ok, nil}` means the scheduler is running; an unavailable store is an error,
  never "not paused". A marker whose contents cannot be read still reports
  paused, with an unknown start time.
  """
  @spec global_pause() ::
          {:ok, %{paused_at_ms: non_neg_integer() | nil} | nil} | {:error, :store_unavailable}
  def global_pause do
    with :ok <- check_fault({:get, :cron_settings, :global_pause}),
         {:ok, row} <-
           db_query_one(
             "SELECT value_json FROM cron_settings WHERE setting_key = ?1",
             [@global_pause_key]
           ) do
      case row do
        nil ->
          {:ok, nil}

        [json] ->
          paused_at =
            case DB.decode_json(json) do
              {:ok, marker} -> marker |> paused_at_ms() |> valid_timestamp()
              {:error, _} -> nil
            end

          {:ok, %{paused_at_ms: paused_at}}
      end
    else
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc """
  Atomically record the pause-all marker. An existing marker is never replaced,
  so the original pause time survives repeated pause requests.
  """
  @spec put_global_pause(non_neg_integer()) :: :ok | {:error, :exists} | {:error, term()}
  def put_global_pause(paused_at_ms) when is_integer(paused_at_ms) and paused_at_ms >= 0 do
    marker = %{paused_at_ms: paused_at_ms}

    with :ok <- check_fault({:put_new, :cron_settings, :global_pause, marker}) do
      case db_exec_changes(
             """
             INSERT INTO cron_settings (setting_key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(setting_key) DO NOTHING
             """,
             [@global_pause_key, DB.encode_json!(marker), LemonCore.Clock.now_ms()]
           ) do
        {:ok, 1} -> :ok
        {:ok, 0} -> {:error, :exists}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Remove the pause-all marker.
  """
  @spec clear_global_pause() :: :ok | {:error, term()}
  def clear_global_pause do
    with :ok <- check_fault({:delete, :cron_settings, :global_pause}) do
      db_exec("DELETE FROM cron_settings WHERE setting_key = ?1", [@global_pause_key])
    end
  end

  # ============================================================================
  # Run Operations
  # ============================================================================

  @doc """
  Store or update a cron run.
  """
  @spec put_run(CronRun.t()) :: :ok | {:error, term()}
  def put_run(%CronRun{} = run) do
    run_map = CronRun.to_map(run)

    with :ok <- check_fault({:put, :cron_runs, run.id, run_map}) do
      db_exec(
        """
        INSERT INTO cron_runs (run_id, job_id, status, started_at_ms, retry_due_at_ms, run_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6)
        ON CONFLICT(run_id) DO UPDATE SET
          job_id = excluded.job_id,
          status = excluded.status,
          started_at_ms = excluded.started_at_ms,
          retry_due_at_ms = excluded.retry_due_at_ms,
          run_json = excluded.run_json
        """,
        [
          run.id,
          run.job_id,
          Atom.to_string(run.status),
          run.started_at_ms || 0,
          indexed_retry_due_at_ms(run),
          CoreDB.encode_json!(run_map)
        ]
      )
    end
  end

  @doc """
  Store a cron run only if its ID has not already been claimed.
  """
  @spec claim_run(CronRun.t()) :: :ok | {:error, :exists} | {:error, term()}
  def claim_run(%CronRun{} = run) do
    run_map = CronRun.to_map(run)

    with :ok <- check_fault({:put_new, :cron_runs, run.id, run_map}) do
      case db_exec_changes(
             """
             INSERT INTO cron_runs (run_id, job_id, status, started_at_ms, retry_due_at_ms, run_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(run_id) DO NOTHING
             """,
             [
               run.id,
               run.job_id,
               Atom.to_string(run.status),
               run.started_at_ms || 0,
               indexed_retry_due_at_ms(run),
               CoreDB.encode_json!(run_map)
             ]
           ) do
        {:ok, 1} -> :ok
        {:ok, 0} -> {:error, :exists}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Atomically claim the deterministic run slot for a scheduled job occurrence.
  """
  @spec claim_scheduled_run(CronJob.t(), non_neg_integer(), binary() | nil) ::
          {:ok, CronRun.t()} | {:error, :exists} | {:error, term()}
  def claim_scheduled_run(%CronJob{} = job, scheduled_for_ms, router_run_id)
      when is_integer(scheduled_for_ms) and scheduled_for_ms >= 0 do
    run_id = scheduled_run_id(job.id, scheduled_for_ms)

    run =
      job.id
      |> CronRun.new(:schedule)
      |> Map.put(:id, run_id)
      |> Map.put(:meta, %{
        mode: CronJob.execution_mode(job),
        agent_id: job.agent_id,
        session_key: job.session_key,
        job_name: job.name,
        cwd: job.cwd,
        scheduled_for_ms: scheduled_for_ms,
        retry_attempt: 0,
        retry_root_id: run_id
      })
      |> CronRun.start(router_run_id)

    case claim_run(run) do
      :ok -> {:ok, run}
      {:error, _} = error -> error
    end
  end

  @doc """
  Atomically claim one persisted retry attempt.

  The source run must contain retry intent metadata written by CronManager.
  The deterministic run ID is the uniqueness invariant for `{root, attempt}`.
  """
  @spec claim_retry_run(CronJob.t(), CronRun.t(), binary() | nil) ::
          {:ok, CronRun.t()} | {:error, :exists | :invalid_retry_intent} | {:error, term()}
  def claim_retry_run(%CronJob{} = job, %CronRun{} = source_run, router_run_id) do
    with attempt when is_integer(attempt) and attempt > 0 <-
           meta_value(source_run.meta, :retry_next_attempt),
         root_id when is_binary(root_id) and root_id != "" <-
           meta_value(source_run.meta, :retry_root_id) || source_run.id do
      run_id = retry_run_id(root_id, attempt)

      run =
        job.id
        |> CronRun.new(:retry)
        |> Map.put(:id, run_id)
        |> Map.put(:meta, %{
          mode: CronJob.execution_mode(job),
          agent_id: job.agent_id,
          session_key: job.session_key,
          job_name: job.name,
          cwd: job.cwd,
          retry_attempt: attempt,
          retry_of: source_run.id,
          retry_root_id: root_id,
          source_triggered_by: source_run.triggered_by
        })
        |> CronRun.start(router_run_id)

      case claim_run(run) do
        :ok -> {:ok, run}
        {:error, _} = error -> error
      end
    else
      _ -> {:error, :invalid_retry_intent}
    end
  end

  @doc """
  Return the deterministic run ID for a scheduled job occurrence.
  """
  @spec scheduled_run_id(binary(), non_neg_integer()) :: binary()
  def scheduled_run_id(job_id, scheduled_for_ms) when is_integer(scheduled_for_ms) do
    digest =
      :crypto.hash(:sha256, "#{job_id}:#{scheduled_for_ms}")
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 24)

    "cron_sched_#{digest}"
  end

  @doc """
  Return the deterministic ID for one retry lineage attempt.
  """
  @spec retry_run_id(binary(), pos_integer()) :: binary()
  def retry_run_id(root_run_id, attempt)
      when is_binary(root_run_id) and is_integer(attempt) and attempt > 0 do
    digest =
      :crypto.hash(:sha256, "#{root_run_id}:retry:#{attempt}")
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 24)

    "cron_retry_#{digest}"
  end

  @doc """
  Get a cron run by ID.
  """
  @spec get_run(binary()) :: CronRun.t() | nil
  def get_run(run_id) do
    with :ok <- check_fault({:get, :cron_runs, run_id}),
         {:ok, [json]} <-
           db_query_one("SELECT run_json FROM cron_runs WHERE run_id = ?1", [run_id]) do
      decode_run(json)
    else
      _ -> nil
    end
  end

  @doc """
  Delete a cron run by ID.
  """
  @spec delete_run(binary()) :: :ok | {:error, term()}
  def delete_run(run_id) do
    with :ok <- check_fault({:delete, :cron_runs, run_id}) do
      db_exec("DELETE FROM cron_runs WHERE run_id = ?1", [run_id])
    end
  end

  @doc """
  List runs for a specific job.

  ## Options

  - `:limit` - Maximum number of runs to return (default: 100)
  - `:status` - Filter by status atom
  - `:since_ms` - Only include runs started after this timestamp
  - `:strict` - Return `{:ok, runs}` or a store error instead of collapsing failure to an empty list
  """
  @spec list_runs(binary(), keyword()) :: [CronRun.t()] | {:ok, [CronRun.t()]} | {:error, term()}
  def list_runs(job_id, opts \\ []) do
    query_runs(opts, job_id)
  end

  @doc """
  Recent runs of up to 100 jobs in one store read: `{:ok, %{job_id => runs}}`
  (every requested job present, `[]` when it has none) or
  `{:error, :store_unavailable}`, never false empty history. Accepts the
  `list_runs/2` filters; `:limit` (default 100) applies per job.
  """
  @spec list_runs_for([binary()], keyword()) ::
          {:ok, %{binary() => [CronRun.t()]}} | {:error, :store_unavailable}
  def list_runs_for(job_ids, opts \\ [])
  def list_runs_for([], _opts), do: {:ok, %{}}

  def list_runs_for(job_ids, opts) when is_list(job_ids) and length(job_ids) <= 100 do
    limit = Keyword.get(opts, :limit, 100)
    status = Keyword.get(opts, :status)
    since_ms = Keyword.get(opts, :since_ms)
    unique_ids = Enum.uniq(job_ids)
    placeholders = Enum.map_join(1..length(unique_ids), ", ", &"?#{&1}")

    {clauses, params} =
      {["job_id IN (#{placeholders})"], unique_ids}
      |> append_status_filter(status)
      |> append_since_filter(since_ms)

    sql =
      "SELECT run_json FROM cron_runs WHERE #{Enum.join(clauses, " AND ")} ORDER BY started_at_ms DESC"

    with :ok <- check_fault({:list, :cron_runs}),
         {:ok, rows} <- db_query_all(sql, params) do
      grouped =
        rows
        |> Enum.map(fn [json] -> decode_run(json) end)
        |> Enum.reject(&is_nil/1)
        |> maybe_filter_since(since_ms)
        |> Enum.group_by(& &1.job_id)
        |> Map.new(fn {job_id, runs} ->
          {job_id, runs |> Enum.sort_by(& &1.started_at_ms, :desc) |> Enum.take(limit)}
        end)

      {:ok, Map.merge(Map.new(job_ids, fn id -> {id, []} end), grouped)}
    else
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc """
  List all runs across all jobs.

  ## Options

  - `:limit` - Maximum number of runs to return (default: 100)
  - `:status` - Filter by status atom
  - `:since_ms` - Only include runs started after this timestamp
  - `:strict` - Return `{:ok, runs}` or a store error instead of collapsing failure to an empty list
  """
  @spec list_all_runs(keyword()) :: [CronRun.t()] | {:ok, [CronRun.t()]} | {:error, term()}
  def list_all_runs(opts \\ []) do
    query_runs(opts, nil)
  end

  @doc false
  @spec list_run_maps() :: [%{id: binary(), data: map()}]
  def list_run_maps do
    with :ok <- check_fault({:list, :cron_runs}),
         {:ok, rows} <- db_query_all("SELECT run_id, run_json FROM cron_runs") do
      Enum.map(rows, fn [run_id, json] ->
        data =
          case CoreDB.decode_json(json) do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end

        %{id: to_string(run_id), data: data}
      end)
    else
      _ -> []
    end
  end

  @doc """
  Get all currently active runs, optionally restricted to a job.
  """
  @spec active_runs(binary() | nil) :: [CronRun.t()]
  def active_runs(job_id \\ nil) do
    case fetch_active_runs(job_id) do
      {:ok, runs} -> runs
      {:error, _} -> raise "Store could not list :cron_runs"
    end
  end

  @doc "Strictly enumerate all active runs, failing closed when the store cannot be read."
  @spec active_runs_result() :: {:ok, [CronRun.t()]} | {:error, :store_unavailable}
  def active_runs_result do
    fetch_active_runs(nil)
  end

  @doc """
  List terminal source runs with durable retry intent that has not been marked
  dispatched. The caller still atomically claims the deterministic retry run.
  """
  @spec pending_retries() :: [CronRun.t()]
  def pending_retries do
    case pending_retries_result() do
      {:ok, runs} -> runs
      {:error, _} -> raise "Store could not list :cron_runs"
    end
  end

  @doc """
  Strictly enumerate every undispatched retry intent without a history limit.
  A failed read is not an empty retry queue.
  """
  @spec pending_retries_result() :: {:ok, [CronRun.t()]} | {:error, :store_unavailable}
  def pending_retries_result do
    with :ok <- check_fault({:list, :cron_runs}),
         {:ok, rows} <-
           db_query_all(
             "SELECT run_json FROM cron_runs WHERE retry_due_at_ms IS NOT NULL ORDER BY retry_due_at_ms ASC"
           ) do
      runs =
        rows
        |> Enum.map(fn [json] -> decode_run(json) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(&retry_pending?/1)
        |> Enum.sort_by(&meta_value(&1.meta, :retry_due_at_ms), :asc)

      {:ok, runs}
    else
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc """
  Permanently skip a source run's undispatched retry. The run stays in history;
  no retry attempt is ever claimed for it.
  """
  @spec abandon_retry(CronRun.t(), atom()) :: :ok | {:error, term()}
  def abandon_retry(%CronRun{} = source_run, reason) when is_atom(reason) do
    meta = Map.put(source_run.meta || %{}, :retry_abandoned, Atom.to_string(reason))
    put_run(%{source_run | meta: meta})
  end

  @doc """
  Clean up old terminal runs, keeping the most recent N per job. Active runs
  (including `outcome_unknown` runs, which stay `:running` until reconciled)
  and terminal runs with an undispatched retry are always retained.

  `CronStore` is the only owner of cron run retention: the core store sweep
  never deletes cron runs.
  """
  @spec cleanup_old_runs(non_neg_integer()) :: :ok | {:error, term()}
  def cleanup_old_runs(keep_per_job \\ 100)
      when is_integer(keep_per_job) and keep_per_job >= 0 do
    with :ok <- check_fault({:list, :cron_runs}),
         {:ok, rows} <-
           db_query_all(
             "SELECT run_json FROM cron_runs WHERE status NOT IN ('pending', 'running') AND retry_due_at_ms IS NULL"
           ) do
      ids_to_delete =
        rows
        |> Enum.map(fn [json] -> decode_run(json) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(fn run -> CronRun.finished?(run) and not retry_undispatched?(run) end)
        |> Enum.group_by(& &1.job_id)
        |> Enum.flat_map(fn {_job_id, runs} ->
          runs
          |> Enum.sort_by(& &1.started_at_ms, :desc)
          |> Enum.drop(keep_per_job)
          |> Enum.map(& &1.id)
        end)

      delete_run_ids(ids_to_delete)
    else
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc "Default number of cron audit events kept by `cleanup_audit_events/1`."
  @spec audit_retention_max() :: pos_integer()
  def audit_retention_max, do: @audit_retention_max

  @doc """
  Prune the cron audit log to the newest `max_events` events, bounding
  `cron.audit`, `cron.status` and the doctor check.
  """
  @spec cleanup_audit_events(non_neg_integer()) :: :ok | {:error, term()}
  def cleanup_audit_events(max_events \\ @audit_retention_max)
      when is_integer(max_events) and max_events >= 0 do
    with :ok <- check_fault({:list, :cron_audit_events}) do
      if max_events == 0 do
        db_exec("DELETE FROM cron_audit_events")
      else
        db_exec(
          """
          DELETE FROM cron_audit_events
          WHERE event_id NOT IN (
            SELECT event_id
            FROM cron_audit_events
            ORDER BY ts_ms DESC, event_id DESC
            LIMIT ?1
          )
          """,
          [max_events]
        )
      end
    end
  end

  # ============================================================================
  # Audit Operations
  # ============================================================================

  @doc """
  Record a durable cron lifecycle audit event.
  """
  @spec record_audit(atom() | binary(), map()) :: map()
  def record_audit(action, attrs \\ %{}) when is_map(attrs) do
    event =
      attrs
      |> normalize_audit_attrs()
      |> Map.merge(%{
        id: "cron_audit_#{LemonCore.Id.uuid()}",
        action: normalize_audit_value(action),
        ts_ms: LemonCore.Clock.now_ms()
      })

    :ok = put_audit_event(event)
    LemonAutomation.Events.emit_lifecycle_action(event)
    event
  end

  @doc false
  @spec put_audit_event(map()) :: :ok | {:error, term()}
  def put_audit_event(event) when is_map(event) do
    normalized = normalize_audit_attrs(event)
    event_id = Map.fetch!(normalized, :id)
    ts_ms = Map.get(normalized, :ts_ms, 0)
    job_id = Map.get(normalized, :job_id)

    with :ok <- check_fault({:put, :cron_audit_events, event_id, normalized}) do
      db_exec(
        """
        INSERT INTO cron_audit_events (event_id, job_id, ts_ms, event_json)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(event_id) DO UPDATE SET
          job_id = excluded.job_id,
          ts_ms = excluded.ts_ms,
          event_json = excluded.event_json
        """,
        [event_id, job_id, ts_ms, CoreDB.encode_json!(normalized)]
      )
    end
  end

  @doc """
  List durable cron lifecycle audit events, newest first.

  ## Options

  - `:limit` - Maximum number of events to return (default: 100)
  - `:before_ts_ms` - Page cursor: only events strictly older than this timestamp
  - `:job_id` - Filter by job ID
  - `:run_id` - Filter by cron run ID
  - `:action` - Filter by action string/atom
  - `:strict` - Return `{:ok, events}` or a store error instead of collapsing failure to an empty list
  """
  @spec list_audit_events(keyword()) :: [map()] | {:ok, [map()]} | {:error, term()}
  def list_audit_events(opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)
    before = Keyword.get(opts, :before_ts_ms)
    job_id = Keyword.get(opts, :job_id)
    run_id = Keyword.get(opts, :run_id)
    action = Keyword.get(opts, :action)

    {clauses, params} =
      {[], []}
      |> maybe_append_clause(job_id, "job_id = ?")
      |> maybe_append_int_lt_clause(before, "ts_ms < ?")

    where =
      case clauses do
        [] -> ""
        list -> " WHERE " <> Enum.join(list, " AND ")
      end

    sql = "SELECT event_json FROM cron_audit_events#{where} ORDER BY ts_ms DESC, event_id DESC"

    result =
      with :ok <- check_fault({:list, :cron_audit_events}),
           {:ok, rows} <- db_query_all(sql, params) do
        events =
          rows
          |> Enum.map(fn [json] -> decode_audit_event(json) end)
          |> Enum.reject(&is_nil/1)
          |> filter_audit(:job_id, job_id)
          |> filter_audit(:run_id, run_id)
          |> filter_audit(:action, normalize_optional_audit_value(action))
          |> filter_before(before)
          |> Enum.sort_by(&Map.get(&1, :ts_ms, 0), :desc)
          |> Enum.take(limit)

        {:ok, events}
      else
        {:error, _} -> {:error, :store_unavailable}
      end

    if opts[:strict] do
      result
    else
      case result do
        {:ok, events} -> events
        {:error, _} -> []
      end
    end
  end

  defp filter_before(events, before) when is_integer(before),
    do: Enum.filter(events, &(Map.get(&1, :ts_ms, 0) < before))

  defp filter_before(events, _before), do: events

  @doc """
  Delete an audit event by ID.
  """
  @spec delete_audit_event(binary()) :: :ok | {:error, term()}
  def delete_audit_event(event_id) do
    with :ok <- check_fault({:delete, :cron_audit_events, event_id}) do
      db_exec("DELETE FROM cron_audit_events WHERE event_id = ?1", [event_id])
    end
  end

  # ============================================================================
  # Monitor State Operations
  # ============================================================================

  @doc """
  Store the monitor-mode fingerprint state for a job.

  Monitor state lives in the durable cron store (not the prompt-facing cron
  memory file), so output suppression survives restarts.
  """
  @spec put_monitor_state(binary(), map()) :: :ok | {:error, term()}
  def put_monitor_state(job_id, state) when is_binary(job_id) and is_map(state) do
    normalized = normalize_monitor_state(state)

    with :ok <- check_fault({:put, :cron_monitor_state, job_id, normalized}) do
      put_job_state(job_id, @monitor_kind, normalized)
    end
  end

  @doc """
  Get the monitor-mode fingerprint state for a job, or `nil` when absent.
  """
  @spec get_monitor_state(binary()) :: map() | nil
  def get_monitor_state(job_id) when is_binary(job_id) do
    with :ok <- check_fault({:get, :cron_monitor_state, job_id}),
         {:ok, [json]} <-
           db_query_one(
             "SELECT state_json FROM cron_job_states WHERE job_id = ?1 AND kind = ?2",
             [job_id, @monitor_kind]
           ),
         {:ok, map} when is_map(map) <- DB.decode_json(json) do
      normalize_monitor_state(map)
    else
      _ -> nil
    end
  end

  @doc """
  Delete the monitor-mode fingerprint state for a job.
  """
  @spec delete_monitor_state(binary()) :: :ok | {:error, term()}
  def delete_monitor_state(job_id) when is_binary(job_id) do
    with :ok <- check_fault({:delete, :cron_monitor_state, job_id}) do
      delete_job_state(job_id, @monitor_kind)
    end
  end

  # ============================================================================
  # Preflight Notice State Operations
  # ============================================================================

  @doc """
  Store the preflight-failure notice fingerprint for a job.

  Stored under its own kind (`"preflight_notice"`) in `cron_job_states` so an
  output fingerprint and a failure fingerprint can never occupy the same slot.
  """
  @spec put_preflight_notice_state(binary(), map()) :: :ok | {:error, term()}
  def put_preflight_notice_state(job_id, state) when is_binary(job_id) and is_map(state) do
    normalized = normalize_preflight_notice_state(state)

    with :ok <- check_fault({:put, :cron_preflight_notice_state, job_id, normalized}) do
      put_job_state(job_id, @preflight_notice_kind, normalized)
    end
  end

  @doc """
  Get the preflight-failure notice fingerprint for a job, or `nil` when absent.
  """
  @spec get_preflight_notice_state(binary()) :: map() | nil
  def get_preflight_notice_state(job_id) when is_binary(job_id) do
    with :ok <- check_fault({:get, :cron_preflight_notice_state, job_id}),
         {:ok, [json]} <-
           db_query_one(
             "SELECT state_json FROM cron_job_states WHERE job_id = ?1 AND kind = ?2",
             [job_id, @preflight_notice_kind]
           ),
         {:ok, map} when is_map(map) <- DB.decode_json(json) do
      normalize_preflight_notice_state(map)
    else
      _ -> nil
    end
  end

  @doc """
  Delete the preflight-failure notice fingerprint for a job.
  """
  @spec delete_preflight_notice_state(binary()) :: :ok | {:error, term()}
  def delete_preflight_notice_state(job_id) when is_binary(job_id) do
    with :ok <- check_fault({:delete, :cron_preflight_notice_state, job_id}) do
      delete_job_state(job_id, @preflight_notice_kind)
    end
  end

  # ============================================================================
  # Test Fault Seam (internal)
  # ============================================================================

  @doc false
  @spec set_fault_hook((term() -> nil | term()) | nil) :: :ok
  def set_fault_hook(nil) do
    LemonCore.RuntimeCache.put(@fault_hook_key, nil)
    :ok
  end

  def set_fault_hook(fun) when is_function(fun, 1) do
    LemonCore.RuntimeCache.put(@fault_hook_key, fun)
    :ok
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp check_fault(op) do
    case LemonCore.RuntimeCache.get(@fault_hook_key, nil) do
      nil ->
        :ok

      fun when is_function(fun, 1) ->
        case fun.(op) do
          nil -> :ok
          :ok -> :ok
          {:error, _} = error -> error
          reason -> {:error, reason}
        end
    end
  end

  defp put_job_state(job_id, kind, state) do
    db_exec(
      """
      INSERT INTO cron_job_states (job_id, kind, state_json, updated_at_ms)
      VALUES (?1, ?2, ?3, ?4)
      ON CONFLICT(job_id, kind) DO UPDATE SET
        state_json = excluded.state_json,
        updated_at_ms = excluded.updated_at_ms
      """,
      [job_id, kind, DB.encode_json!(state), LemonCore.Clock.now_ms()]
    )
  end

  defp delete_job_state(job_id, kind) do
    db_exec(
      "DELETE FROM cron_job_states WHERE job_id = ?1 AND kind = ?2",
      [job_id, kind]
    )
  end

  defp fetch_active_runs(job_id) do
    {sql, params} =
      if is_nil(job_id) do
        {"SELECT run_json FROM cron_runs WHERE status IN ('pending', 'running') ORDER BY started_at_ms DESC",
         []}
      else
        {"SELECT run_json FROM cron_runs WHERE status IN ('pending', 'running') AND job_id = ?1 ORDER BY started_at_ms DESC",
         [job_id]}
      end

    with :ok <- check_fault({:list, :cron_runs}),
         {:ok, rows} <- db_query_all(sql, params) do
      runs =
        rows
        |> Enum.map(fn [json] -> decode_run(json) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(&CronRun.active?/1)
        |> Enum.sort_by(& &1.started_at_ms, :desc)

      {:ok, runs}
    else
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp fetch_failure_notices do
    with :ok <- check_fault({:list, :cron_failure_notices}),
         {:ok, rows} <-
           db_query_all(
             "SELECT notice_json FROM cron_failure_notices ORDER BY created_at_ms DESC, notice_id DESC"
           ) do
      notices =
        rows
        |> Enum.map(fn [json] -> decode_failure_notice(json) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&Map.get(&1, :ts_ms, 0), :desc)

      {:ok, notices}
    else
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp delete_run_ids([]), do: :ok

  defp delete_run_ids(ids) do
    db_transaction(fn conn ->
      Enum.reduce_while(ids, :ok, fn id, :ok ->
        case Sqlite.exec(conn, "DELETE FROM cron_runs WHERE run_id = ?1", [id]) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end)
  end

  defp query_runs(opts, job_id) do
    status = Keyword.get(opts, :status)
    since_ms = Keyword.get(opts, :since_ms)
    limit = Keyword.get(opts, :limit, 100)

    {clauses, params} =
      {[], []}
      |> maybe_append_clause(job_id, "job_id = ?")
      |> append_status_filter(status)
      |> append_since_filter(since_ms)

    where =
      case clauses do
        [] -> ""
        list -> " WHERE " <> Enum.join(list, " AND ")
      end

    sql = "SELECT run_json FROM cron_runs#{where} ORDER BY started_at_ms DESC"

    result =
      with :ok <- check_fault({:list, :cron_runs}),
           {:ok, rows} <- db_query_all(sql, params) do
        runs =
          rows
          |> Enum.map(fn [json] -> decode_run(json) end)
          |> Enum.reject(&is_nil/1)
          |> maybe_filter_status(status)
          |> maybe_filter_since(since_ms)
          |> Enum.sort_by(& &1.started_at_ms, :desc)
          |> Enum.take(limit)

        {:ok, runs}
      else
        {:error, _} -> {:error, :store_unavailable}
      end

    if opts[:strict] do
      result
    else
      case result do
        {:ok, runs} -> runs
        {:error, _} -> raise "Store could not list :cron_runs"
      end
    end
  end

  defp append_status_filter(acc, nil), do: acc

  defp append_status_filter({clauses, params}, status) do
    idx = length(params) + 1
    {clauses ++ ["status = ?#{idx}"], params ++ [to_string(status)]}
  end

  defp append_since_filter({clauses, params}, since_ms)
       when is_integer(since_ms) and since_ms > 0 do
    idx = length(params) + 1
    {clauses ++ ["started_at_ms >= ?#{idx}"], params ++ [since_ms]}
  end

  defp append_since_filter(acc, _since_ms), do: acc

  defp maybe_append_clause(acc, nil, _template), do: acc

  defp maybe_append_clause({clauses, params}, value, template) do
    idx = length(params) + 1
    {clauses ++ [String.replace(template, "?", "?#{idx}")], params ++ [value]}
  end

  defp maybe_append_int_lt_clause({clauses, params}, value, template) when is_integer(value) do
    idx = length(params) + 1
    {clauses ++ [String.replace(template, "?", "?#{idx}")], params ++ [value]}
  end

  defp maybe_append_int_lt_clause(acc, _value, _template), do: acc

  defp decode_job(json) when is_binary(json) do
    case CoreDB.decode_json(json) do
      {:ok, map} when is_map(map) ->
        job = CronJob.from_map(map)
        %{job | admission: restore_admission(job.admission), meta: restore_job_meta(job.meta)}

      _ ->
        nil
    end
  end

  defp decode_run(json) when is_binary(json) do
    case CoreDB.decode_json(json) do
      {:ok, map} when is_map(map) ->
        run = CronRun.from_map(map)
        %{run | meta: restore_run_meta(run.meta)}

      _ ->
        nil
    end
  end

  defp decode_audit_event(json) when is_binary(json) do
    case CoreDB.decode_json(json) do
      {:ok, map} when is_map(map) -> normalize_audit_attrs(map)
      _ -> nil
    end
  end

  defp decode_failure_notice(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, map} when is_map(map) -> normalize_failure_notice(map)
      _ -> nil
    end
  end

  defp restore_admission(admission) when is_map(admission) do
    Map.new(admission, fn {k, v} ->
      {Map.get(@admission_keys, k, k), v}
    end)
  end

  defp restore_admission(other), do: other

  defp restore_job_meta(meta) when is_map(meta) do
    Map.new(meta, fn {k, v} ->
      {Map.get(@job_meta_atom_keys, k, k), v}
    end)
  end

  defp restore_job_meta(other), do: other

  defp restore_run_meta(meta) when is_map(meta) do
    Map.new(meta, fn {k, v} ->
      key = Map.get(@run_meta_atom_keys, k, k)
      {key, restore_run_meta_value(key, v)}
    end)
  end

  defp restore_run_meta(other), do: other

  defp restore_run_meta_value(:mode, "agent"), do: :agent
  defp restore_run_meta_value(:mode, "command"), do: :command
  defp restore_run_meta_value(:source_triggered_by, "schedule"), do: :schedule
  defp restore_run_meta_value(:source_triggered_by, "manual"), do: :manual
  defp restore_run_meta_value(:source_triggered_by, "wake"), do: :wake
  defp restore_run_meta_value(:source_triggered_by, "retry"), do: :retry
  defp restore_run_meta_value(:admission_outcome, "denied"), do: :denied

  defp restore_run_meta_value(:admission_outcome, "admission_unavailable"),
    do: :admission_unavailable

  defp restore_run_meta_value(:preflight_failure, failure) when is_map(failure) do
    %{
      class: restore_preflight_class(monitor_get(failure, :class)),
      detail: monitor_get(failure, :detail)
    }
  end

  defp restore_run_meta_value(_key, value), do: value

  defp restore_preflight_class(class) when is_atom(class), do: class

  defp restore_preflight_class(class) when is_binary(class) do
    case Map.fetch(@preflight_classes, class) do
      {:ok, atom} -> atom
      :error -> safe_existing_atom(class)
    end
  end

  defp restore_preflight_class(other), do: other

  defp safe_existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> value
  end

  defp normalize_failure_alert_state(state) when is_map(state) do
    %{
      incidents: monitor_get(state, :incidents) || %{},
      alerted: monitor_get(state, :alerted) == true,
      last_error_label: monitor_get(state, :last_error_label)
    }
  end

  defp normalize_failure_notice(notice) when is_map(notice) do
    %{
      job_id: monitor_get(notice, :job_id),
      run_id: monitor_get(notice, :run_id),
      ts_ms: monitor_get(notice, :ts_ms),
      error_label: monitor_get(notice, :error_label),
      summary: monitor_get(notice, :summary),
      failure_streak: monitor_get(notice, :failure_streak),
      last_status: restore_terminal_status(monitor_get(notice, :last_status)),
      reason: restore_notice_reason(monitor_get(notice, :reason))
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp restore_terminal_status(status) when is_atom(status), do: status

  defp restore_terminal_status(status) when is_binary(status),
    do: Map.get(@terminal_statuses, status, status)

  defp restore_terminal_status(other), do: other

  defp restore_notice_reason(reason) when is_atom(reason), do: reason

  defp restore_notice_reason(reason) when is_binary(reason),
    do: Map.get(@notice_reasons, reason, reason)

  defp restore_notice_reason(other), do: other

  defp indexed_retry_due_at_ms(%CronRun{} = run) do
    if retry_pending?(run), do: meta_value(run.meta, :retry_due_at_ms), else: nil
  end

  defp bool_to_int(true), do: 1
  defp bool_to_int(_), do: 0

  defp db_exec(sql, params \\ []) do
    DB.exec(sql, params)
  catch
    :exit, reason -> {:error, {:db_exit, reason}}
  end

  defp db_exec_changes(sql, params) do
    DB.exec_changes(sql, params)
  catch
    :exit, reason -> {:error, {:db_exit, reason}}
  end

  defp db_query_one(sql, params) do
    DB.query_one(sql, params)
  catch
    :exit, reason -> {:error, {:db_exit, reason}}
  end

  defp db_query_all(sql, params \\ []) do
    DB.query_all(sql, params)
  catch
    :exit, reason -> {:error, {:db_exit, reason}}
  end

  defp db_transaction(fun) do
    DB.transaction(fun)
  catch
    :exit, reason -> {:error, {:db_exit, reason}}
  end

  defp normalize_preflight_notice_state(state) when is_map(state) do
    %{
      class: restore_preflight_class(monitor_get(state, :class)),
      detail_hash: monitor_get(state, :detail_hash),
      first_seen_at_ms: monitor_get(state, :first_seen_at_ms),
      last_notified_at_ms: monitor_get(state, :last_notified_at_ms),
      occurrences: monitor_get(state, :occurrences) || 0,
      notifications: monitor_get(state, :notifications) || 0
    }
  end

  defp normalize_monitor_state(state) when is_map(state) do
    %{
      last_hash: monitor_get(state, :last_hash),
      last_run_id: monitor_get(state, :last_run_id),
      last_changed_at_ms: monitor_get(state, :last_changed_at_ms),
      updated_at_ms: monitor_get(state, :updated_at_ms),
      runs_since_change: monitor_get(state, :runs_since_change) || 0
    }
  end

  defp monitor_get(map, key) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end

  defp meta_value(meta, key) when is_map(meta) do
    case Map.fetch(meta, key) do
      {:ok, value} -> value
      :error -> Map.get(meta, Atom.to_string(key))
    end
  end

  defp meta_value(_meta, _key), do: nil

  defp retry_pending?(%CronRun{meta: meta} = run) do
    is_integer(meta_value(meta, :retry_next_attempt)) and retry_undispatched?(run)
  end

  # Intent that no retry attempt was claimed for and nobody abandoned.
  defp retry_undispatched?(%CronRun{meta: meta}) do
    is_integer(meta_value(meta, :retry_due_at_ms)) and
      is_nil(meta_value(meta, :retry_dispatched_run_id)) and
      is_nil(meta_value(meta, :retry_abandoned))
  end

  defp paused_at_ms(marker) when is_map(marker), do: monitor_get(marker, :paused_at_ms)
  defp paused_at_ms(_marker), do: nil

  defp valid_timestamp(value) when is_integer(value) and value >= 0, do: value
  defp valid_timestamp(_value), do: nil

  defp maybe_filter_status(runs, nil), do: runs

  defp maybe_filter_status(runs, status) do
    Enum.filter(runs, fn run -> run.status == status end)
  end

  defp maybe_filter_since(runs, nil), do: runs

  defp maybe_filter_since(runs, since_ms) do
    Enum.filter(runs, fn run ->
      run.started_at_ms != nil and run.started_at_ms >= since_ms
    end)
  end

  defp normalize_audit_attrs(attrs) when is_map(attrs) do
    %{
      id: audit_get(attrs, :id),
      action: normalize_optional_audit_value(audit_get(attrs, :action)),
      ts_ms: audit_integer(audit_get(attrs, :ts_ms)),
      job_id: audit_get(attrs, :job_id),
      run_id: audit_get(attrs, :run_id),
      router_run_id: audit_get(attrs, :router_run_id),
      source: normalize_optional_audit_value(audit_get(attrs, :source)),
      status: normalize_optional_audit_value(audit_get(attrs, :status)),
      triggered_by: normalize_optional_audit_value(audit_get(attrs, :triggered_by)),
      reason: audit_get(attrs, :reason),
      changed_fields: audit_list(audit_get(attrs, :changed_fields))
    }
    |> Enum.reject(fn {_key, value} -> value in [nil, []] end)
    |> Map.new()
  end

  defp filter_audit(events, _key, nil), do: events

  defp filter_audit(events, key, expected) do
    Enum.filter(events, &(Map.get(&1, key) == expected))
  end

  defp audit_get(map, key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp audit_integer(value) when is_integer(value), do: value

  defp audit_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp audit_integer(_), do: nil

  defp audit_list(nil), do: []

  defp audit_list(values) when is_list(values) do
    values
    |> Enum.map(&normalize_audit_value/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.sort()
  end

  defp audit_list(value) when (is_atom(value) and not is_nil(value)) or is_binary(value),
    do: [normalize_audit_value(value)]

  defp audit_list(_), do: []

  defp normalize_optional_audit_value(nil), do: nil
  defp normalize_optional_audit_value(value), do: normalize_audit_value(value)

  defp normalize_audit_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_audit_value(value) when is_binary(value), do: value
  defp normalize_audit_value(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_audit_value(_), do: ""
end
