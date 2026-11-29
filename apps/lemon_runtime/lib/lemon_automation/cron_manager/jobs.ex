defmodule LemonAutomation.CronManager.Jobs do
  @moduledoc """
  Job inventory CRUD, model-pin capture, scheduled state updates, and one-shot
  retirement for `LemonAutomation.CronManager`.
  """

  alias LemonAutomation.{CronJob, CronRun, CronStore, Events}
  alias LemonAutomation.CronManager.{Support, Validation}

  require Logger

  def list(state) do
    Map.values(state.jobs) |> Enum.sort_by(& &1.created_at_ms, :desc)
  end

  def add(params, state) do
    case Validation.validate_params(params) do
      {:ok, params} ->
        job = params |> CronJob.new() |> capture_default_model()
        next_run = Support.next_run(job, state)
        job = CronJob.set_next_run(job, next_run)

        case CronStore.put_job(job) do
          :ok ->
            CronStore.record_audit(:job_created, %{
              job_id: job.id,
              source: :cron_manager,
              status: if(job.enabled, do: :enabled, else: :disabled)
            })

            Events.emit_job_created(job)

            # Names may originate in untrusted portable manifests. Keep routine
            # lifecycle logs identifier-only; operators can inspect authorized
            # structured job state when they need the display name.
            Logger.info("[CronManager] Added job: #{job.id}")
            {:reply, {:ok, job}, Support.schedule_next_run(put_in(state.jobs[job.id], job))}

          {:error, _} = error ->
            {:reply, {:error, Support.store_error(error)}, state}
        end

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def add_new(params, state) do
    id = params[:id] || params["id"]

    cond do
      not is_binary(id) or String.trim(id) == "" ->
        {:reply, {:error, {:missing_keys, [:id]}}, state}

      Map.has_key?(state.jobs, id) ->
        {:reply, {:error, :already_exists}, state}

      true ->
        case Validation.validate_params(params) do
          {:ok, params} ->
            job = params |> CronJob.new() |> capture_default_model()
            next_run = Support.next_run(job, state)
            job = CronJob.set_next_run(job, next_run)

            case CronStore.claim_job(job) do
              :ok ->
                CronStore.record_audit(:job_created, %{
                  job_id: job.id,
                  source: :automation_blueprint,
                  status: if(job.enabled, do: :enabled, else: :disabled)
                })

                Events.emit_job_created(job)
                Logger.info("[CronManager] Added claimed job: #{job.id}")
                {:reply, {:ok, job}, Support.schedule_next_run(put_in(state.jobs[job.id], job))}

              {:error, :exists} ->
                {:reply, {:error, :already_exists}, state}

              {:error, _} = error ->
                {:reply, error, state}
            end

          {:error, _} = error ->
            {:reply, error, state}
        end
    end
  end

  # `session_opts` is nil for operator updates (authority unchanged) or the
  # updating agent session's principal and tool options (owned jobs only;
  # authority narrowed atomically). A job the session does not own is
  # `:not_found` before any other validation, so nothing about it leaks.
  def update(job_id, params, session_opts, state) do
    case Map.fetch(state.jobs, job_id) do
      {:ok, job} ->
        case {Validation.immutable_patch_fields(params),
              Validation.session_authority(job, session_opts)} do
          {[], {:ok, authority}} ->
            case Validation.prepare_update_patch(job, params) do
              {:ok, params} ->
                updated =
                  %{CronJob.update(job, params) | authority: authority}
                  |> recapture_on_unpin(job)

                # Both schedule and timezone determine the next wall-clock slot.
                updated =
                  if Validation.has_any_key?(params, [
                       :schedule,
                       "schedule",
                       :timezone,
                       "timezone"
                     ]) do
                    next_run = Support.next_run(updated, state)
                    CronJob.set_next_run(updated, next_run)
                  else
                    updated
                  end

                case CronStore.put_job(updated) do
                  :ok ->
                    CronStore.record_audit(Validation.cron_update_action(job, updated, params), %{
                      job_id: updated.id,
                      source: :cron_manager,
                      status: if(updated.enabled, do: :enabled, else: :disabled),
                      changed_fields:
                        Validation.changed_fields(params, job.authority != authority)
                    })

                    Events.emit_job_updated(updated)

                    Logger.info("[CronManager] Updated job: #{job_id}")

                    {:reply, {:ok, updated},
                     Support.schedule_next_run(put_in(state.jobs[job_id], updated))}

                  {:error, _} = error ->
                    {:reply, {:error, Support.store_error(error)}, state}
                end

              {:error, reason} ->
                {:reply, {:error, {:invalid_schedule, reason}}, state}

              {:invalid_target, reason} ->
                {:reply, {:error, {:invalid_target, reason}}, state}
            end

          {_fields, {:error, reason}} ->
            {:reply, {:error, reason}, state}

          {fields, {:ok, _authority}} ->
            {:reply, {:error, {:immutable_fields, fields}}, state}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def refresh_captured_model(job_id, state) do
    case Map.fetch(state.jobs, job_id) do
      {:ok, job} ->
        updated = capture_default_model(job)

        case CronStore.put_job(updated) do
          :ok ->
            CronStore.record_audit(:model_recaptured, %{
              job_id: updated.id,
              source: :cron_manager,
              reason:
                "captured_default_model refreshed to #{updated.captured_default_model || "(unset)"}"
            })

            Events.emit_job_updated(updated)

            Logger.info("[CronManager] Refreshed captured default model for job: #{job_id}")
            {:reply, {:ok, updated}, put_in(state.jobs[job_id], updated)}

          {:error, _} = error ->
            {:reply, {:error, Support.store_error(error)}, state}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def remove(job_id, state) do
    case Map.fetch(state.jobs, job_id) do
      {:ok, job} ->
        case Support.delete_job(state, job) do
          {:ok, state} ->
            Logger.info("[CronManager] Removed job: #{job_id}")
            {:reply, :ok, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  # Record the global default model at creation time so the drift guard has a
  # baseline. Only unpinned agent jobs need one.
  def capture_default_model(%CronJob{} = job) do
    if CronJob.execution_mode(job) == :agent and is_nil(job.model) do
      case Support.preflight_mod().current_default_model() do
        {:ok, model} when is_binary(model) -> %{job | captured_default_model: model}
        _ -> job
      end
    else
      job
    end
  end

  # Clearing a model pin returns the job to the global default, so it needs a
  # drift baseline from that moment on. Without this, a job created pinned (and
  # therefore never captured) would silently follow every future default change
  # after being unpinned — `captured_default_model` is immutable via `update/2`,
  # so the manager is the only place this transition can be observed.
  def recapture_on_unpin(%CronJob{model: nil} = updated, %CronJob{model: previous})
      when is_binary(previous) do
    capture_default_model(updated)
  end

  def recapture_on_unpin(%CronJob{} = updated, %CronJob{}), do: updated

  def update_suppressed_scheduled_job(%CronJob{} = job, state) do
    CronStore.record_audit(:scheduled_run_suppressed, %{
      job_id: job.id,
      source: :cron_manager,
      triggered_by: :schedule,
      reason: :active_run_exists
    })

    next_run = Support.next_run(job, state)
    updated = CronJob.set_next_run(job, next_run)
    Support.put_job_state(state, updated)
  end

  # A one-shot job stops being due the moment its scheduled run is claimed, so
  # a restart or a slow run can never fire it twice.
  def mark_claimed_scheduled_job(%CronJob{once: true} = job, state, now) do
    updated = %{CronJob.mark_run(job, now) | enabled: false, next_run_at_ms: nil}
    Support.put_job_state(state, updated)
  end

  def mark_claimed_scheduled_job(%CronJob{} = job, state, now) do
    next_run = Support.next_run(job, state)
    updated = job |> CronJob.mark_run(now) |> CronJob.set_next_run(next_run)
    Support.put_job_state(state, updated)
  end

  # Once its scheduled run has finished and been delivered, with no retry
  # pending, a one-shot job has nothing left to do and is deleted.
  def maybe_retire_one_shot(state, %CronJob{once: true} = job, %CronRun{triggered_by: by}, :none)
      when by in [:schedule, :retry] do
    with {:ok, current} <- Map.fetch(state.jobs, job.id),
         {:ok, state} <- Support.delete_job(state, current) do
      Logger.info("[CronManager] Retired one-shot job: #{job.id}")
      state
    else
      :error ->
        state

      {:error, _} ->
        Logger.warning("[CronManager] Failed to retire one-shot job: #{job.id}")
        state
    end
  end

  def maybe_retire_one_shot(state, _job, _run, _retry_intent), do: state

  def update_job_outcome(nil, _run, state), do: {nil, state}

  def update_job_outcome(job, run, state) do
    updated = CronJob.terminalize(job, run.status)

    case CronStore.put_job(updated) do
      :ok ->
        {updated, %{state | jobs: Map.put(state.jobs, updated.id, updated)}}

      {:error, _} ->
        Logger.warning("[CronManager] Failed to persist outcome for job #{job.id}")
        {job, state}
    end
  end
end
