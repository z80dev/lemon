defmodule LemonAutomation.CronManager.RunLifecycle do
  @moduledoc """
  Run terminalization, unknown-outcome ownership retention, unsubmitted claim
  release, operator abort handling, and active-run reconciliation for
  `LemonAutomation.CronManager`.
  """

  alias LemonAutomation.{
    CronJob,
    CronMonitor,
    CronPreflight,
    CronRun,
    CronStore,
    Events,
    Heartbeat
  }

  alias LemonAutomation.CronManager.{Jobs, Notifications, Retries, Support}
  alias LemonCore.RunStore

  require Logger

  @not_submitted_error "cron run was never submitted"
  # Margin past a job's jitter window before an untracked, unsubmitted claim
  # counts as orphaned (its submit message can no longer be pending).
  @orphan_claim_grace_ms 5_000

  def abort_run(run_id, state) do
    case CronStore.get_run(run_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %CronRun{} = run ->
        if CronRun.active?(run) do
          if Support.meta_value(run.meta, :abort_requested) do
            {:reply, {:error, :outcome_unknown}, state}
          else
            run = %{run | meta: Map.put(run.meta || %{}, :abort_requested, true)}

            with {:persisted, :ok} <- {:persisted, CronStore.put_run(run)},
                 :ok <- abort_unsubmitted_or_router(run) do
              {aborted, state} =
                terminalize_run(state, run, {:aborted, "Run aborted by operator"},
                  audit_action: :run_aborted
                )

              # A terminal write that failed is not reported as an abort. The
              # persisted `abort_requested` lets recovery finish the run later.
              reply =
                if CronRun.finished?(aborted),
                  do: {:ok, aborted},
                  else: {:error, :outcome_unknown}

              {:reply, reply, Support.stop_tracked_task(state, run.id)}
            else
              {:persisted, {:error, _} = error} ->
                {:reply, {:error, Support.store_error(error)}, state}

              _ ->
                {_run, state} = retain_unknown_run(state, run, :abort_outcome_unknown)
                {:reply, {:error, :outcome_unknown}, Support.stop_tracked_task(state, run.id)}
            end
          end
        else
          {:reply, {:error, :not_active}, state}
        end
    end
  end

  # Every terminal path enters here: normal task replies, task start failures,
  # monitored `:DOWN`, operator aborts, wake completions, and stale recovery.
  # The persisted terminal status is the idempotency boundary; late messages
  # observe a finished run and cannot re-apply monitor, delivery, or retry policy.
  def terminalize_run_id(state, run_id, result, opts \\ []) do
    case CronStore.get_run(run_id) do
      %CronRun{} = run -> terminalize_run(state, run, result, opts)
      nil -> {nil, state}
    end
  end

  def terminalize_run(state, run, result, opts \\ [])

  def terminalize_run(state, %CronRun{run_id: run_id} = run, result, opts)
      when is_binary(run_id) and
             (result == :timeout or elem(result, 0) == :worker_down) do
    retain_unknown_run(state, run, :completion_outcome_unknown, opts)
  end

  def terminalize_run(state, run, {:error, {:outcome_unknown, _run_id}}, opts) do
    retain_unknown_run(state, run, :completion_outcome_unknown, opts)
  end

  def terminalize_run(state, %CronRun{} = run, result, opts) do
    if CronRun.finished?(run) do
      {run, state}
    else
      job = Map.get(state.jobs, run.job_id) || CronStore.get_job(run.job_id)
      updated_run = terminal_result(run, result)
      {updated_run, deliver?} = CronMonitor.apply_policy(job, updated_run)

      {updated_run, deliver?} =
        case CronMonitor.apply_preflight_policy(job, updated_run) do
          {policy_run, true} -> {policy_run, deliver?}
          {policy_run, false} -> {policy_run, false}
        end

      {updated_run, heartbeat_deliver?} = Heartbeat.apply_policy(job, updated_run)
      deliver? = deliver? and heartbeat_deliver?

      {updated_run, retry_intent} = Retries.persist_retry_intent(job, updated_run)

      updated_run =
        %{
          updated_run
          | error: if(updated_run.status == :completed, do: nil, else: updated_run.error)
        }

      updated_run =
        %{
          updated_run
          | meta:
              (updated_run.meta || %{})
              |> Map.put(:terminalization_applied, true)
              |> Map.put(:outcome_unknown, false)
        }

      case CronStore.put_run(updated_run) do
        :ok ->
          announce_terminal_run(state, run, updated_run, job, deliver?, retry_intent, opts)

        {:error, _} ->
          # Only a confirmed terminal is announced, delivered or acted on. After
          # a failed write the row stays active for recovery; after an
          # outcome-unknown write that landed, the stored row is the record.
          Logger.warning("[CronManager] Failed to persist terminal state for #{run.id}")
          {run, state}
      end
    end
  end

  # `outcome_unknown` is only for a run whose submission may have reached the
  # router. `claim_submission` persists `submission_started` before the worker
  # may submit, so without it the run definitely never left this node: release
  # it as a retryable failure instead of locking the job.
  def retain_unknown_run(state, run, reason, opts \\ []) do
    run = CronStore.get_run(run.id) || run

    cond do
      CronRun.finished?(run) ->
        {run, state}

      not Support.submission_started?(run) ->
        release_unsubmitted_claim(state, run, opts)

      true ->
        meta = Map.put(run.meta || %{}, :outcome_unknown, true)
        updated = %{run | status: :running, error: Atom.to_string(reason), meta: meta}

        case CronStore.put_run(updated) do
          :ok ->
            maybe_record_terminal_audit(Keyword.get(opts, :audit_action), updated)
            {updated, state}

          {:error, _} ->
            # The row is still active and owned; recovery retries the marker.
            {run, state}
        end
    end
  end

  def release_unsubmitted_claim(state, run, opts) do
    result =
      if Support.meta_value(run.meta || %{}, :abort_requested),
        do: {:aborted, "Run stopped before submission"},
        else: {:not_submitted, @not_submitted_error}

    {released, state} =
      terminalize_run(state, run, result, Keyword.put(opts, :audit_action, :claim_released))

    {released, Support.stop_tracked_task(state, run.id)}
  end

  # `startup?` is the first restoration after boot: no jitter timer or worker
  # from before the restart can still submit a claim, so every unsubmitted claim
  # is orphaned. Later passes wait out the job's jitter window first.
  def recover_stale_active_runs(state, now, results, startup? \\ false) do
    # Include orphaned runs: removing a job must not drop ownership of its editor.
    results = results || recovery_results(CronStore.active_runs())

    Enum.reduce(results, state, fn {run, outcome}, state ->
      job = Map.get(state.jobs, run.job_id)

      cond do
        not CronRun.active?(run) ->
          state

        is_binary(run.run_id) ->
          case outcome do
            {:terminal, result} ->
              result =
                if Support.meta_value(run.meta, :abort_requested),
                  do: {:aborted, "Run stopped by operator"},
                  else: result

              {_run, state} = terminalize_run(state, run, result, audit_action: :run_reconciled)
              Support.stop_tracked_task(state, run.id)

            :unknown ->
              cond do
                orphaned_claim?(run, job, state, now, startup?) ->
                  {_run, state} = release_unsubmitted_claim(state, run, [])
                  state

                Support.meta_value(run.meta, :outcome_unknown) == true or
                    stale_run?(run, job, now) ->
                  {_run, state} = retain_unknown_run(state, run, :completion_outcome_unknown)
                  state

                true ->
                  state
              end
          end

        stale_run?(run, job, now) ->
          {_run, state} =
            terminalize_run(state, run, :timeout, audit_action: :stale_run_recovered)

          Support.stop_tracked_task(state, run.id)

        true ->
          state
      end
    end)
  rescue
    _ ->
      Logger.warning("[CronManager] Active run reconciliation unavailable")
      state
  end

  def recovery_results(runs) do
    Enum.map(runs, fn run ->
      outcome = if is_binary(run.run_id), do: durable_result(run.run_id), else: :unknown
      {run, outcome}
    end)
  end

  defp announce_terminal_run(state, run, updated_run, job, deliver?, retry_intent, opts) do
    {job, state} = Jobs.update_job_outcome(job, updated_run, state)

    if job && CronJob.execution_mode(job) == :agent do
      memory_result =
        if updated_run.status == :completed,
          do: {:ok, updated_run.output},
          else: {:error, updated_run.error}

      LemonAutomation.CronMemory.append_run(
        job,
        updated_run,
        Support.meta_value(run.meta, :router_session_key) || job.session_key,
        memory_result
      )
    end

    maybe_record_terminal_audit(Keyword.get(opts, :audit_action), updated_run)
    Retries.maybe_record_retry_audit(job, updated_run, retry_intent)
    Events.emit_run_completed(updated_run)
    notification_result = Notifications.deliver_to_channel(updated_run, job)

    if deliver? and notification_result != :suppressed,
      do: Notifications.forward_summary_to_base_session(updated_run)

    state =
      state
      |> Jobs.maybe_retire_one_shot(job, updated_run, retry_intent)
      |> Retries.dispatch_due_retries()
      |> Retries.schedule_retry_tick()

    {updated_run, state}
  end

  defp abort_router_run(%CronRun{run_id: router_run_id})
       when is_binary(router_run_id) and router_run_id != "" do
    router = Application.get_env(:lemon_automation, :cron_router_mod, LemonRouter)
    router.abort_run(router_run_id, :cron_aborted)
  rescue
    _ -> {:error, :outcome_unknown}
  catch
    _, _ -> {:error, :outcome_unknown}
  end

  defp abort_router_run(_run), do: :ok

  # `abort_requested` is already persisted, so `claim_submission` refuses this
  # run: a run that never started submission is definitely not at the router.
  defp abort_unsubmitted_or_router(%CronRun{} = run) do
    if Support.submission_started?(run), do: abort_router_run(run), else: :ok
  end

  defp durable_result(run_id) do
    case RunStore.fetch(run_id) do
      {:ok, %{summary: summary}} when is_map(summary) ->
        completed = Map.get(summary, :completed) || Map.get(summary, "completed")

        if is_map(completed) do
          {:terminal,
           LemonAutomation.RunCompletionWaiter.extract_output_from_completion(completed)}
        else
          :unknown
        end

      _ ->
        :unknown
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp stale_run?(%CronRun{started_at_ms: started_at_ms}, %CronJob{timeout_ms: timeout_ms}, now)
       when is_integer(started_at_ms) and is_integer(timeout_ms) and timeout_ms > 0 do
    now - started_at_ms >= timeout_ms
  end

  defp stale_run?(_run, _job, _now), do: false

  defp orphaned_claim?(run, job, state, now, startup?) do
    not Support.submission_started?(run) and
      not Map.has_key?(Map.get(state, :tasks, %{}), run.id) and
      (startup? or orphan_window_elapsed?(run, job, now))
  end

  defp orphan_window_elapsed?(%CronRun{started_at_ms: started}, job, now)
       when is_integer(started) and is_integer(now) do
    now - started > Support.jitter_window_ms(job) + @orphan_claim_grace_ms
  end

  defp orphan_window_elapsed?(_run, _job, _now), do: false

  defp terminal_result(run, {:not_submitted, reason}), do: CronRun.fail(run, reason)
  defp terminal_result(run, {:worker_down, _reason}), do: CronRun.fail(run, "cron worker exited")
  defp terminal_result(run, {:ok, output}), do: CronRun.complete(run, output)
  defp terminal_result(run, :timeout), do: CronRun.timeout(run)
  defp terminal_result(run, {:aborted, reason}), do: CronRun.abort(run, to_error(reason))

  defp terminal_result(run, {:preflight_skip, failure}) do
    run
    |> CronRun.fail(CronPreflight.format_failure(failure))
    |> then(&%{&1 | meta: Map.put(&1.meta || %{}, :preflight_failure, failure)})
  end

  defp terminal_result(run, {:admission_failed, outcome})
       when outcome in [:denied, :admission_unavailable] do
    run
    |> CronRun.fail(Atom.to_string(outcome))
    |> then(&%{&1 | meta: Map.put(&1.meta || %{}, :admission_outcome, outcome)})
  end

  defp terminal_result(run, {:error, :admission_unavailable}),
    do: terminal_result(run, {:admission_failed, :admission_unavailable})

  defp terminal_result(run, {:error, error}), do: CronRun.fail(run, to_error(error))

  defp terminal_result(run, other),
    do: CronRun.fail(run, "unexpected cron result: #{inspect(other)}")

  defp to_error(error) when is_binary(error), do: error
  defp to_error(error), do: inspect(error, limit: 120)

  defp maybe_record_terminal_audit(nil, _run), do: :ok

  defp maybe_record_terminal_audit(action, run) do
    CronStore.record_audit(action, %{
      job_id: run.job_id,
      run_id: run.id,
      router_run_id: run.run_id,
      source: :cron_manager,
      status: run.status,
      triggered_by: run.triggered_by,
      reason: run.error
    })
  end
end
