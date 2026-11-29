defmodule LemonAutomation.CronManager.Execution do
  @moduledoc """
  Tick dispatch, manual and wake execution, scheduled slot claiming, admission
  and preflight checks, and supervised worker submission for
  `LemonAutomation.CronManager`.
  """

  alias LemonAutomation.{
    CronAuthority,
    CronJob,
    CronPreflight,
    CronRun,
    CronStore,
    Events
  }

  alias LemonAutomation.CronManager.{Jobs, Retries, RunLifecycle, Support}

  require Logger

  def do_tick(state) do
    now = Support.clock_now(state)
    Events.emit_tick(now)

    all_jobs = Map.values(state.jobs)
    LemonCore.Telemetry.cron_tick(length(all_jobs))
    state = RunLifecycle.recover_stale_active_runs(state, now, nil)

    state =
      if now - Map.get(state, :last_cleanup_at_ms, 0) >= 3_600_000 do
        CronStore.cleanup_old_runs(Map.get(state, :run_retention_per_job, 100))

        CronStore.cleanup_audit_events(
          Map.get(state, :audit_retention_max, CronStore.audit_retention_max())
        )

        Map.put(state, :last_cleanup_at_ms, now)
      else
        state
      end

    # Find due jobs. A global pause claims nothing and leaves slots untouched
    # for `resume_all/0` to skip.
    state =
      if Support.dispatch_held?(state) do
        state
      else
        all_jobs
        |> Enum.filter(
          &(&1.enabled and is_integer(&1.next_run_at_ms) and &1.next_run_at_ms <= now)
        )
        |> Enum.reduce(state, fn job, acc -> run_scheduled_job(job, acc, now) end)
      end

    state
    |> Retries.dispatch_due_retries()
    |> Retries.schedule_retry_tick()
    |> Support.schedule_next_run()
  end

  def run_now(job_id, opts, state) do
    case Map.fetch(state.jobs, job_id) do
      {:ok, job} -> run_now_job(job, opts, state)
      :error -> {:reply, {:error, :not_found}, state}
    end
  end

  def run_now_from_session(job_id, session_opts, state) do
    with {:ok, job} <- Map.fetch(state.jobs, job_id),
         true <- CronAuthority.owned_by?(job.authority, Keyword.get(session_opts, :session_key)) do
      run_now_job(job, [trigger_policy: CronAuthority.trigger_policy(session_opts)], state)
    else
      _ -> {:reply, {:error, :not_found}, state}
    end
  end

  def wake(job_id, opts, state) do
    case CronStore.get_job(job_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %CronJob{enabled: false} ->
        {:reply, {:error, :job_disabled}, state}

      job ->
        cond do
          Support.dispatch_held?(state) ->
            {:reply, {:error, :cron_paused}, state}

          unknown_run_locked?(job) or
              (Keyword.get(opts, :skip_if_running, false) and job_active_run_locked?(job)) ->
            {:reply, {:error, :already_running}, state}

          true ->
            state = put_in(state.jobs[job.id], job)
            reply_execute(execute_job(job, :wake, opts, state))
        end
    end
  end

  def claim_submission(cron_id, router_id, session_key, state) do
    case CronStore.get_run(cron_id) do
      %CronRun{status: :running, run_id: ^router_id} = run ->
        cond do
          Support.meta_value(run.meta, :abort_requested) ->
            {:reply, {:error, :aborted}, state}

          run.triggered_by in [:schedule, :retry] and
            Support.meta_value(run.meta, :submission_started) != true and
              Support.dispatch_held?(state) ->
            {:reply, {:error, :aborted}, state}

          true ->
            meta =
              (run.meta || %{})
              |> Map.put(:submission_started, true)
              |> Map.put(:router_session_key, session_key)

            result = CronStore.put_run(%{run | meta: meta})
            {:reply, result, state}
        end

      _ ->
        {:reply, {:error, :not_active}, state}
    end
  end

  def handle_execute_job(job_id, triggered_by, state) do
    case Map.get(state.jobs, job_id) do
      %CronJob{enabled: true} = job ->
        if triggered_by == :schedule do
          run_scheduled_job(job, state, LemonCore.Clock.now_ms())
        else
          job |> execute_job(triggered_by, [], state) |> elem(2)
        end

      _ ->
        Logger.debug(
          "[CronManager] Skipping jittered execute_job for #{inspect(job_id)}: not found or disabled"
        )

        state
    end
  end

  def handle_submit_claimed_run(job_id, run_id, state) do
    with %CronJob{} = job <- Map.get(state.jobs, job_id),
         %CronRun{status: :running} = run <- CronStore.get_run(run_id) do
      cond do
        run.triggered_by in [:schedule, :retry] and Support.dispatch_held?(state) ->
          {_run, state} =
            RunLifecycle.terminalize_run(
              state,
              run,
              {:aborted, "Cron paused before submission"},
              []
            )

          state

        job.enabled or (job.once and run.triggered_by == :schedule) ->
          submit_claimed_run(job, run, state)

        true ->
          {_run, state} =
            RunLifecycle.terminalize_run(
              state,
              run,
              {:aborted, "Job paused before submission"},
              []
            )

          state
      end
    else
      %CronRun{} = run ->
        Logger.debug(
          "[CronManager] Skipping claimed cron run submit for #{run.id}: status=#{inspect(run.status)}"
        )

        state

      _ ->
        Logger.debug(
          "[CronManager] Skipping claimed cron run submit for #{inspect(run_id)}: job or run unavailable"
        )

        state
    end
  end

  # The started run is written once; it is neither announced nor submitted
  # unless that write is confirmed. A write whose outcome is unknown may leave
  # an unsubmitted claim, which recovery releases like any orphaned claim. A
  # caller-fixed `:run_id` is claimed, never overwritten.
  def execute_job(job, triggered_by, opts, state) do
    run = fixed_run_id(CronRun.new(job.id, triggered_by), Keyword.get(opts, :run_id))
    router_run_id = Support.router_run_id_for(job)
    retry_attempt = Keyword.get(opts, :retry_attempt, 0)
    retry_root_id = Keyword.get(opts, :retry_root_id, run.id)

    run = %{
      run
      | meta:
          Retries.retry_meta(opts, %{
            mode: CronJob.execution_mode(job),
            agent_id: job.agent_id,
            session_key: job.session_key,
            job_name: job.name,
            cwd: job.cwd,
            wake_context: Keyword.get(opts, :context),
            retry_attempt: retry_attempt,
            retry_root_id: retry_root_id
          })
          |> Retries.maybe_put_retry_meta(:trigger_policy, Keyword.get(opts, :trigger_policy))
    }

    run = CronRun.start(run, router_run_id)

    case persist_started_run(run, Keyword.has_key?(opts, :run_id)) do
      :ok ->
        CronStore.record_audit(:run_started, %{
          job_id: job.id,
          run_id: run.id,
          router_run_id: run.run_id,
          source: :cron_manager,
          status: run.status,
          triggered_by: run.triggered_by
        })

        Events.emit_run_started(run, job)
        {:ok, run, submit_claimed_run(job, run, state)}

      {:error, :exists} ->
        {:error, :exists, state}

      {:error, _} = error ->
        Logger.warning("[CronManager] Failed to persist run start for job #{job.id}")
        {:error, Support.store_error(error), state}
    end
  end

  def run_scheduled_job(_job, %{restoration_pending: true} = state, _now), do: state

  def run_scheduled_job(%CronJob{} = job, state, now) do
    if job_active_run_locked?(job) do
      Logger.info("[CronManager] Skipping scheduled job #{job.id}: active run already exists")
      Jobs.update_suppressed_scheduled_job(job, state)
    else
      jitter_ms = Support.jitter_delay_ms(job)
      scheduled_for_ms = job.next_run_at_ms || now || LemonCore.Clock.now_ms()

      catch_up = get_in(state, [:catch_up_slots, job.id]) == scheduled_for_ms

      case execute_scheduled_job(job, scheduled_for_ms,
             submit_delay_ms: jitter_ms,
             catch_up: catch_up
           ) do
        {:ok, _run} ->
          Jobs.mark_claimed_scheduled_job(job, state, now || LemonCore.Clock.now_ms())

        {:error, :exists} ->
          Logger.info(
            "[CronManager] Skipping scheduled job #{job.id}: scheduled slot already claimed"
          )

          Support.reload_job_state(job, state)

        {:error, reason} ->
          Logger.warning(
            "[CronManager] Failed to claim scheduled job #{job.id}: #{inspect(reason)}"
          )

          state
      end
    end
  end

  def submit_claimed_run(%CronJob{} = job, %CronRun{} = run, state) do
    manager = self()

    fun = fn ->
      case check_admission(job, run) do
        :ok ->
          submit_preflighted_run(job, run, manager)

        {:ok, invocation} ->
          submit_preflighted_run(job, run, manager, admission_invocation: invocation)

        {:error, outcome} ->
          CronStore.record_audit(:admission_failed, %{
            job_id: job.id,
            run_id: run.id,
            router_run_id: run.run_id,
            source: :cron_manager,
            triggered_by: run.triggered_by,
            reason: outcome
          })

          {:admission_failed, outcome}
      end
    end

    case Support.start_monitored_task(fun, state) do
      {:ok, task} ->
        state
        |> put_in([:tasks, run.id], task)
        |> put_in([:task_refs, task.ref], run.id)

      {:error, reason} ->
        {_failed, state} =
          RunLifecycle.terminalize_run(
            state,
            run,
            {:error, "failed to start cron worker: #{inspect(reason, limit: 120)}"},
            audit_action: :worker_start_failed
          )

        state
    end
  end

  def unknown_run_locked?(job), do: unknown_run_lock(job) != :none

  # An active run of the job whose outcome is unknown blocks new triggers.
  # Returns the blocking run, or `:unreadable` when the runs cannot be read.
  def unknown_run_lock(job) do
    case Enum.find(CronStore.active_runs(job.id), &Support.meta_value(&1.meta, :outcome_unknown)) do
      %CronRun{} = run -> {:run, run.id}
      nil -> :none
    end
  rescue
    _ -> :unreadable
  catch
    _, _ -> :unreadable
  end

  def job_active_run_locked?(%CronJob{} = job) do
    CronStore.active_runs(job.id) != []
  rescue
    error ->
      Logger.warning(
        "[CronManager] Failed to check active cron runs for #{job.id}: #{Exception.message(error)}"
      )

      true
  end

  defp run_now_job(job, opts, state) do
    CronStore.record_audit(:manual_run_requested, %{
      job_id: job.id,
      source: :cron_manager,
      triggered_by: :manual
    })

    case {unknown_run_lock(job), Keyword.has_key?(opts, :run_id)} do
      {:none, _fixed?} ->
        reply_execute(execute_job(job, :manual, opts, state))

      # A caller-fixed ID was definitely never claimed: name the blocker, not it.
      {{:run, prior_id}, true} ->
        {:reply, {:error, {:prior_run_unresolved, prior_id}}, state}

      {:unreadable, true} ->
        {:reply, {:error, {:prior_run_unresolved, nil}}, state}

      {_lock, false} ->
        {:reply, {:error, :outcome_unknown}, state}
    end
  end

  defp reply_execute({:ok, run, state}), do: {:reply, {:ok, run}, state}
  defp reply_execute({:error, reason, state}), do: {:reply, {:error, reason}, state}

  defp fixed_run_id(run, nil), do: run
  defp fixed_run_id(run, run_id), do: %{run | id: run_id}

  defp persist_started_run(run, true = _fixed_id?), do: CronStore.claim_run(run)
  defp persist_started_run(run, false), do: CronStore.put_run(run)

  defp execute_scheduled_job(%CronJob{} = job, scheduled_for_ms, opts) do
    router_run_id = Support.router_run_id_for(job)

    case CronStore.claim_scheduled_run(job, scheduled_for_ms, router_run_id) do
      {:ok, run} ->
        run =
          if Keyword.get(opts, :catch_up, false) do
            marked = %{run | meta: Map.put(run.meta || %{}, :catch_up, true)}

            # The catch-up marker is informational; the claim itself is durable.
            if CronStore.put_run(marked) == :ok, do: marked, else: run
          else
            run
          end

        CronStore.record_audit(:scheduled_run_claimed, %{
          job_id: job.id,
          run_id: run.id,
          router_run_id: run.run_id,
          source: :cron_manager,
          status: run.status,
          triggered_by: run.triggered_by
        })

        Events.emit_run_started(run, job)

        case Keyword.get(opts, :submit_delay_ms, 0) do
          delay when is_integer(delay) and delay > 0 ->
            Process.send_after(self(), {:submit_claimed_run, job.id, run.id}, delay)

          _ ->
            send(self(), {:submit_claimed_run, job.id, run.id})
        end

        {:ok, run}

      {:error, :exists} ->
        CronStore.record_audit(:scheduled_run_suppressed, %{
          job_id: job.id,
          source: :cron_manager,
          triggered_by: :schedule,
          reason: :slot_already_claimed
        })

        {:error, :exists}

      {:error, _} = error ->
        error
    end
  end

  defp check_admission(%CronJob{admission: nil}, _run), do: :ok

  defp check_admission(job, run) do
    admission =
      Application.get_env(:lemon_automation, :cron_admission_mod, LemonAutomation.CronAdmission)

    case admission.check(job, run) do
      :ok -> :ok
      {:ok, invocation} when is_map(invocation) -> {:ok, invocation}
      {:error, :denied} -> {:error, :denied}
      _ -> {:error, :admission_unavailable}
    end
  rescue
    _ -> {:error, :admission_unavailable}
  catch
    _, _ -> {:error, :admission_unavailable}
  end

  defp submit_preflighted_run(job, run, manager, invocation_opts \\ []) do
    case Support.preflight_mod().check(job) do
      :ok ->
        case CronJob.execution_mode(job) do
          :command ->
            with :ok <-
                   GenServer.call(
                     manager,
                     {:claim_submission, run.id, run.run_id, job.session_key},
                     Support.call_timeout_ms()
                   ) do
              Support.command_runner().submit(job, run)
            end

          :agent ->
            opts =
              Keyword.merge(invocation_opts,
                run_id: run.run_id,
                append_memory: false,
                on_submitting: fn router_id, session_key ->
                  GenServer.call(
                    manager,
                    {:claim_submission, run.id, router_id, session_key},
                    Support.call_timeout_ms()
                  )
                end
              )

            Support.run_submitter().submit(job, run, opts)
        end

      {:skip, failure} ->
        CronStore.record_audit(:preflight_failed, %{
          job_id: job.id,
          run_id: run.id,
          router_run_id: run.run_id,
          source: :cron_manager,
          triggered_by: run.triggered_by,
          reason: CronPreflight.format_failure(failure)
        })

        {:preflight_skip, failure}
    end
  end
end
