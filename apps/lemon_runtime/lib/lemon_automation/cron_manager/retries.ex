defmodule LemonAutomation.CronManager.Retries do
  @moduledoc """
  Durable retry scheduling, policy evaluation, dispatch, and pause abandonment
  for `LemonAutomation.CronManager`.
  """

  alias LemonAutomation.{CronJob, CronRun, CronStore, Events}
  alias LemonAutomation.CronManager.{Execution, Support}

  require Logger

  def persist_retry_intent(%CronJob{} = job, %CronRun{} = run) do
    current_attempt = retry_attempt(run)
    policy = retry_policy(job)

    if retryable_run?(run) and LemonCore.Retry.retry_allowed?(current_attempt, policy) do
      next_attempt = current_attempt + 1
      due_at_ms = LemonCore.Clock.now_ms() + LemonCore.Retry.delay(policy, current_attempt)

      meta =
        (run.meta || %{})
        |> Map.put(:retry_due_at_ms, due_at_ms)
        |> Map.put(:retry_next_attempt, next_attempt)
        |> Map.put(:retry_root_id, retry_root_id(run))

      {%{run | meta: meta}, {:scheduled, next_attempt, due_at_ms}}
    else
      {run, :none}
    end
  end

  def persist_retry_intent(_job, run), do: {run, :none}

  def dispatch_due_retries(state) do
    if Support.dispatch_held?(state), do: state, else: dispatch_unpaused_retries(state)
  end

  def schedule_restored_retries(%{retry_timer: nil} = state, retries, paused?) do
    schedule_retry_tick(state, retries, paused?)
  end

  def schedule_restored_retries(state, _retries, _paused?), do: state

  def schedule_retry_tick(state, retries \\ nil, held? \\ nil) do
    if state.retry_timer, do: Process.cancel_timer(state.retry_timer)
    startup? = not is_nil(retries)

    case retries || CronStore.pending_retries() do
      [] ->
        %{state | retry_timer: nil}

      retries ->
        now = LemonCore.Clock.now_ms()

        due_at_ms =
          retries
          |> Enum.map(&Support.meta_value(&1.meta, :retry_due_at_ms))
          |> Enum.filter(&is_integer/1)
          |> Enum.min(fn -> now + Support.tick_interval_ms() end)

        # A past-due retry may be waiting for another active run. Poll gently;
        # the persisted due time remains the authority across restarts. Nothing
        # dispatches while paused, so only re-check at the normal tick cadence.
        held? = if is_nil(held?), do: Support.dispatch_held?(state), else: held?

        delay_ms =
          cond do
            held? -> Support.tick_interval_ms()
            due_at_ms <= now -> if(startup?, do: 0, else: 1_000)
            true -> min(due_at_ms - now, Support.max_job_timer_ms())
          end

        %{state | retry_timer: Process.send_after(self(), :retry_tick, delay_ms)}
    end
  end

  # A retry that came due while paused is a missed run like any other slot.
  # Retries of individually paused jobs keep waiting for their own resume.
  def abandon_paused_retries(state, paused_at_ms, now) do
    with {:ok, retries} <- CronStore.pending_retries_result() do
      Enum.reduce_while(retries, {:ok, 0}, fn source_run, {:ok, skipped} ->
        due_at_ms = Support.meta_value(source_run.meta, :retry_due_at_ms)
        job = Map.get(state.jobs, source_run.job_id)

        if match?(%CronJob{enabled: true}, job) and due_at_ms <= now and
             (is_nil(paused_at_ms) or due_at_ms >= paused_at_ms) do
          case CronStore.abandon_retry(source_run, :global_pause) do
            :ok ->
              CronStore.record_audit(:retry_skipped, %{
                job_id: source_run.job_id,
                run_id: source_run.id,
                source: :cron_manager,
                triggered_by: :retry,
                reason: :global_pause
              })

              {:cont, {:ok, skipped + 1}}

            {:error, _} = error ->
              {:halt, error}
          end
        else
          {:cont, {:ok, skipped}}
        end
      end)
    end
  end

  def maybe_record_retry_audit(_job, _run, :none), do: :ok

  def maybe_record_retry_audit(job, run, {:scheduled, next_attempt, due_at_ms}) do
    CronStore.record_audit(:retry_scheduled, %{
      job_id: run.job_id,
      run_id: run.id,
      router_run_id: run.run_id,
      source: :cron_manager,
      status: run.status,
      triggered_by: run.triggered_by,
      reason: "retry #{next_attempt}/#{max_retries(job)} due at #{due_at_ms}"
    })

    Logger.info(
      "[CronManager] Persisted retry #{next_attempt}/#{max_retries(job)} for job #{job.id}"
    )
  end

  def retry_meta(opts, meta) do
    meta
    |> maybe_put_retry_meta(:retry_of, Keyword.get(opts, :retry_of))
    |> maybe_put_retry_meta(:source_triggered_by, Keyword.get(opts, :source_triggered_by))
  end

  def maybe_put_retry_meta(meta, _key, nil), do: meta
  def maybe_put_retry_meta(meta, key, value), do: Map.put(meta, key, value)

  defp dispatch_unpaused_retries(state) do
    now = LemonCore.Clock.now_ms()

    Enum.reduce(CronStore.pending_retries(), state, fn source_run, state ->
      due_at_ms = Support.meta_value(source_run.meta, :retry_due_at_ms)
      job = Map.get(state.jobs, source_run.job_id)

      cond do
        not is_integer(due_at_ms) or due_at_ms > now ->
          state

        not match?(%CronJob{enabled: true}, job) ->
          state

        retry_blocked_by_other_active_run?(job, source_run) ->
          state

        true ->
          claim_and_submit_retry(job, source_run, state)
      end
    end)
  rescue
    error ->
      Logger.warning(
        "[CronManager] Failed to dispatch durable retries: #{Exception.message(error)}"
      )

      state
  end

  defp retry_blocked_by_other_active_run?(job, source_run) do
    expected_retry_id =
      CronStore.retry_run_id(
        retry_root_id(source_run),
        Support.meta_value(source_run.meta, :retry_next_attempt)
      )

    Enum.any?(CronStore.active_runs(job.id), &(&1.id != expected_retry_id))
  end

  defp claim_and_submit_retry(%CronJob{} = job, %CronRun{} = source_run, state) do
    router_run_id = Support.router_run_id_for(job)

    case CronStore.claim_retry_run(job, source_run, router_run_id) do
      {:ok, retry_run} ->
        mark_retry_dispatched(source_run, retry_run.id)

        CronStore.record_audit(:retry_started, %{
          job_id: job.id,
          run_id: retry_run.id,
          router_run_id: retry_run.run_id,
          source: :cron_manager,
          status: retry_run.status,
          triggered_by: :retry,
          reason: "retry #{retry_attempt(retry_run)}/#{max_retries(job)}"
        })

        Events.emit_run_started(retry_run, job)
        Execution.submit_claimed_run(job, retry_run, state)

      {:error, :exists} ->
        retry_run_id =
          CronStore.retry_run_id(
            retry_root_id(source_run),
            Support.meta_value(source_run.meta, :retry_next_attempt)
          )

        mark_retry_dispatched(source_run, retry_run_id)
        state

      {:error, reason} ->
        Logger.warning(
          "[CronManager] Failed to claim retry for #{source_run.id}: #{inspect(reason)}"
        )

        state
    end
  end

  defp mark_retry_dispatched(source_run, retry_run_id) do
    meta =
      (source_run.meta || %{})
      |> Map.put(:retry_dispatched_run_id, retry_run_id)

    # A failed mark is self-healing: the retry run is claimed durably, and the
    # next dispatch pass sees `:exists` and marks the source again.
    with {:error, _} <- CronStore.put_run(%{source_run | meta: meta}) do
      Logger.warning("[CronManager] Failed to mark retry dispatched for #{source_run.id}")
    end
  end

  # Preflight skips are configuration problems, not transient failures: retrying
  # within one backoff window is pure noise. The next scheduled occurrence
  # re-checks.
  defp retryable_run?(%CronRun{status: status, triggered_by: triggered_by} = run) do
    is_nil(Support.meta_value(run.meta, :preflight_failure)) and
      is_nil(Support.meta_value(run.meta, :admission_outcome)) and
      Support.meta_value(run.meta, :abort_requested) != true and
      status in [:failed, :timeout] and triggered_by in [:schedule, :retry]
  end

  defp retry_attempt(%CronRun{meta: meta}) do
    case Support.meta_value(meta, :retry_attempt) do
      value when is_integer(value) and value >= 0 -> value
      _ -> 0
    end
  end

  defp retry_root_id(%CronRun{} = run) do
    case Support.meta_value(run.meta, :retry_root_id) do
      value when is_binary(value) and value != "" -> value
      _ -> run.id
    end
  end

  defp max_retries(%CronJob{max_retries: value}) when is_integer(value) and value > 0, do: value
  defp max_retries(_job), do: 0

  defp retry_policy(job) do
    delay = retry_delay_ms(job)

    LemonCore.Retry.policy(
      max_attempts: max_retries(job) + 1,
      base_delay_ms: delay,
      max_delay_ms: delay,
      jitter: :none
    )
  end

  defp retry_delay_ms(%CronJob{retry_backoff_ms: value}) when is_integer(value) and value >= 0,
    do: value

  defp retry_delay_ms(_job), do: 30_000
end
