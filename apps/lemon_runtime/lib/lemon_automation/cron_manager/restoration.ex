defmodule LemonAutomation.CronManager.Restoration do
  @moduledoc """
  Startup schedule restoration, missed-slot handling, and global pause/resume
  lifecycle for `LemonAutomation.CronManager`.
  """

  alias LemonAutomation.{CronJob, CronSchedule, CronStore, Events}
  alias LemonAutomation.CronManager.{Retries, RunLifecycle, Support}
  alias LemonCore.Config.Modular, as: Config

  require Logger

  def pause_status_during_restoration(state) do
    case state.restoration_pause do
      {:ok, marker} -> {:ok, Support.pause_status(marker, state)}
      _ -> {:error, :store_unavailable}
    end
  end

  def start_restoration(state) do
    manager = self()
    token = make_ref()
    initial? = state.restoration_initial
    clock = Map.get(state, :clock, LemonCore.Clock)

    work = fn ->
      try do
        restore_startup_schedules(manager, token, initial?, clock)
      rescue
        _ -> {:failed, nil}
      catch
        _, _ -> {:failed, nil}
      end
    end

    case Support.start_monitored_task(work, state) do
      {:ok, task} ->
        %{state | restoration_task: task, restoration_token: token, restoration_pause: nil}

      {:error, _} ->
        schedule_restoration(state)
    end
  end

  def finish_restoration(state, {result, fallback, retention}) do
    initial? = state.restoration_initial

    state = %{
      state
      | restoration_task: nil,
        restoration_token: nil,
        restoration_initial: false,
        run_retention_per_job: retention
    }

    state =
      case result do
        {:ok, jobs, slots, active_runs, retries, paused?} ->
          %{
            state
            | jobs: Map.new(jobs, &{&1.id, &1}),
              catch_up_slots: slots,
              restoration_pending: false,
              restoration_backoff_ms: 250
          }
          |> RunLifecycle.recover_stale_active_runs(
            LemonCore.Clock.now_ms(),
            active_runs,
            initial?
          )
          |> Retries.schedule_restored_retries(retries, paused?)
          |> Support.schedule_next_run(paused?)

        {:error, _} ->
          state =
            case fallback do
              {:ok, jobs} -> %{state | jobs: Map.new(jobs, &{&1.id, &1})}
              _unavailable -> state
            end

          schedule_restoration(state)
      end

    restoration_replay(state)
  end

  def finish_restoration(state, {:failed, _reason}) do
    state = %{state | restoration_task: nil, restoration_token: nil}
    restoration_replay(schedule_restoration(state))
  end

  def defer_restoration(state, message) do
    %{state | restoration_deferred: :queue.in(message, state.restoration_deferred)}
  end

  def restoration_replay(%{restoration_initial: true} = state), do: {:noreply, state}

  def restoration_replay(state) do
    if :queue.is_empty(state.restoration_deferred),
      do: {:noreply, state},
      else: {:noreply, state, {:continue, :drain_restoration}}
  end

  def schedule_restoration(%{restoration_pending: true, restoration_timer: nil} = state) do
    timer = Process.send_after(self(), :restore_schedules, state.restoration_backoff_ms)

    %{
      state
      | restoration_timer: timer,
        restoration_backoff_ms: min(state.restoration_backoff_ms * 2, 5_000)
    }
  end

  def schedule_restoration(state), do: state

  def pause_all(state) do
    now = LemonCore.Clock.now_ms()

    case CronStore.put_global_pause(now) do
      :ok ->
        case invalidate_paused_claims(state) do
          {:ok, state} ->
            CronStore.record_audit(:all_jobs_paused, %{source: :cron_manager, status: :paused})
            Logger.info("[CronManager] All cron jobs paused")
            {:reply, {:ok, Support.pause_status(%{paused_at_ms: now}, state)}, state}

          {:error, state} ->
            {:reply, {:error, :store_unavailable}, state}
        end

      {:error, :exists} ->
        case invalidate_paused_claims(state) do
          {:ok, state} -> {:reply, Support.read_pause_status(state), state}
          {:error, state} -> {:reply, {:error, :store_unavailable}, state}
        end

      {:error, _} ->
        {:reply, {:error, :store_unavailable}, state}
    end
  end

  def resume_all(state) do
    case CronStore.global_pause() do
      {:ok, nil} ->
        {:reply, {:ok, %{resumed: false, skipped_job_count: 0, skipped_retry_count: 0}}, state}

      {:ok, %{paused_at_ms: paused_at_ms}} ->
        now = LemonCore.Clock.now_ms()
        # A paused restart may have loaded an empty inventory during a read
        # failure. Reload it strictly for both slot skipping and retry eligibility.
        # Keep the marker until every durable skip is confirmed; partial failures
        # only repeat idempotent mutations on the next resume attempt.
        with {:ok, jobs} <- CronStore.list_jobs_result(),
             state = %{state | jobs: Map.new(jobs, &{&1.id, &1})},
             {:ok, state} <- invalidate_paused_claims(state),
             {:ok, state, skipped_jobs} <- skip_paused_slots(state, now) do
          finish_resume(state, paused_at_ms, now, skipped_jobs)
        else
          {:error, failed_state} when is_map(failed_state) ->
            {:reply, {:error, :store_unavailable}, failed_state}

          {:error, :store_unavailable} ->
            {:reply, {:error, :store_unavailable}, state}
        end

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp restore_startup_schedules(manager, token, initial?, clock) do
    config = Config.load().automation
    marker = CronStore.global_pause()
    send(manager, {:restoration_pause, token, marker})

    result =
      with {:ok, marker} <- marker,
           {:ok, jobs} <- CronStore.list_jobs_result(),
           {:ok, jobs, slots} <-
             restore_schedules(
               jobs,
               clock.now_ms(),
               config.catch_up_missed,
               marker != nil
             ),
           {:ok, active_runs} <- CronStore.active_runs_result(),
           {:ok, retries} <- CronStore.pending_retries_result() do
        {:ok, jobs, slots, RunLifecycle.recovery_results(active_runs), retries, marker != nil}
      end

    fallback = if initial? and match?({:error, _}, result), do: CronStore.list_jobs_result()
    {result, fallback, config.run_retention_per_job}
  end

  defp restore_schedules(jobs, now, catch_up, paused) do
    Enum.reduce_while(jobs, {:ok, [], %{}}, fn job, {:ok, jobs, slots} ->
      result = if paused, do: {:keep, job, false}, else: restore_schedule(job, now, catch_up)

      case result do
        {:keep, job, true} ->
          {:cont, {:ok, [job | jobs], Map.put(slots, job.id, job.next_run_at_ms)}}

        {:keep, job, false} ->
          {:cont, {:ok, [job | jobs], slots}}

        :retired ->
          {:cont, {:ok, jobs, slots}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp restore_schedule(%CronJob{enabled: false} = job, _now, _catch_up),
    do: {:keep, job, false}

  defp restore_schedule(%CronJob{next_run_at_ms: due} = job, now, catch_up)
       when is_integer(due) and due < now do
    following =
      CronSchedule.next_run_ms(job.schedule, job.timezone,
        from: DateTime.from_unix!(due, :millisecond)
      )

    # Sparse schedules (for example leap day) may have no following slot within
    # the scheduler's 366-day search horizon; their grace is already at the cap.
    period = if is_integer(following), do: following - due, else: 14_400_000
    grace = period |> div(2) |> max(120_000) |> min(7_200_000)

    if catch_up and now - due <= grace do
      {:keep, job, true}
    else
      skip_missed_slot(job, if(catch_up, do: :outside_grace, else: :catch_up_disabled))
    end
  end

  defp restore_schedule(%CronJob{next_run_at_ms: due} = job, _now, _catch_up)
       when is_integer(due),
       do: {:keep, job, false}

  defp restore_schedule(job, _now, _catch_up), do: reanchor_schedule(job)

  defp reanchor_schedule(job) do
    next_run = CronSchedule.next_run_ms(job.schedule, job.timezone)
    job = CronJob.set_next_run(job, next_run)

    case CronStore.put_job(job) do
      :ok -> {:keep, job, false}
      {:error, _} = error -> error
    end
  end

  # Audit a slot that will never run and move the job on to its next occurrence.
  # One-shot jobs have no next occurrence and retire instead.
  defp skip_missed_slot(%CronJob{} = job, reason) do
    result =
      if job.once do
        with :ok <- CronStore.delete_monitor_state(job.id),
             :ok <- CronStore.delete_preflight_notice_state(job.id),
             :ok <- CronStore.delete_job(job.id) do
          :retired
        end
      else
        reanchor_schedule(job)
      end

    unless match?({:error, _}, result) do
      Logger.info("[CronManager] Skipping missed slot for #{job.id}")

      CronStore.record_audit(:missed_slot_skipped, %{
        job_id: job.id,
        source: :cron_manager,
        triggered_by: :schedule,
        reason: reason
      })
    end

    result
  end

  # Resume: jobs whose slot fell inside the pause are re-anchored without
  # running; slots still in the future, and jobs paused on their own, are kept.
  defp skip_paused_slots(state, now) do
    Enum.reduce_while(Map.values(state.jobs), {:ok, state, 0}, fn job, {:ok, state, skipped} ->
      if job.enabled and is_integer(job.next_run_at_ms) and job.next_run_at_ms < now do
        case skip_missed_slot(job, :global_pause) do
          {:keep, job, _catch_up} ->
            {:cont, {:ok, put_in(state.jobs[job.id], job), skipped + 1}}

          :retired ->
            Events.emit_job_deleted(job)
            {:cont, {:ok, %{state | jobs: Map.delete(state.jobs, job.id)}, skipped + 1}}

          {:error, _} ->
            {:halt, {:error, state}}
        end
      else
        {:cont, {:ok, state, skipped}}
      end
    end)
  end

  defp finish_resume(state, paused_at_ms, now, skipped_jobs) do
    with {:ok, skipped_retries} <- Retries.abandon_paused_retries(state, paused_at_ms, now),
         :ok <- CronStore.clear_global_pause() do
      CronStore.record_audit(:all_jobs_resumed, %{
        source: :cron_manager,
        status: :resumed,
        reason: "skipped #{skipped_jobs} missed slot(s) and #{skipped_retries} retry(ies)"
      })

      Logger.info(
        "[CronManager] All cron jobs resumed; skipped #{skipped_jobs} missed slot(s) " <>
          "and #{skipped_retries} retry(ies)"
      )

      {:reply,
       {:ok,
        %{
          resumed: true,
          skipped_job_count: skipped_jobs,
          skipped_retry_count: skipped_retries
        }}, state |> Retries.schedule_retry_tick() |> Support.schedule_next_run()}
    else
      {:error, _} ->
        {:reply, {:error, :store_unavailable}, state}
    end
  end

  # Persist invalidation before acknowledging pause, even for claims whose
  # jitter timer has not fired. A later resume must never revive these claims.
  defp invalidate_paused_claims(state) do
    case CronStore.active_runs_result() do
      {:ok, runs} ->
        Enum.reduce_while(runs, {:ok, state}, fn run, {:ok, state} ->
          if run.triggered_by in [:schedule, :retry] and
               Support.meta_value(run.meta, :submission_started) != true do
            run = %{run | meta: Map.put(run.meta || %{}, :abort_requested, true)}

            case CronStore.put_run(run) do
              :ok ->
                {_run, state} =
                  RunLifecycle.terminalize_run(
                    state,
                    run,
                    {:aborted, "Cron paused before submission"},
                    []
                  )

                {:cont, {:ok, state}}

              {:error, _} ->
                {:halt, {:error, state}}
            end
          else
            {:cont, {:ok, state}}
          end
        end)

      {:error, _} ->
        {:error, state}
    end
  end
end
