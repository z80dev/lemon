defmodule LemonAutomation.CronManager.Support do
  @moduledoc """
  Shared runtime primitives, timers, pause checks, task tracking, and state
  helpers for `LemonAutomation.CronManager`.
  """

  alias LemonAutomation.{
    CronCommandRunner,
    CronJob,
    CronPreflight,
    CronRun,
    CronSchedule,
    CronStore,
    Events,
    RunSubmitter
  }

  require Logger

  @vsn 3
  @tick_interval_ms 60_000
  @call_timeout_ms 10_000
  # Ceiling for every timer armed from job data (schedule recheck, retry tick);
  # a later timer simply re-arms, so no job value can reach send_after's limit.
  @max_job_timer_ms 300_000
  @task_supervisor LemonAutomation.TaskSupervisor

  def state_vsn, do: @vsn
  def tick_interval_ms, do: @tick_interval_ms
  def call_timeout_ms, do: @call_timeout_ms
  def max_job_timer_ms, do: @max_job_timer_ms
  def task_supervisor, do: @task_supervisor

  # A five-minute safety sweep recovers orphaned runs and wall-clock jumps;
  # normal dispatch is driven by the earliest persisted next-run instant.
  def schedule_tick do
    Process.send_after(self(), :tick, 300_000)
  end

  def schedule_next_run(state, held? \\ nil) do
    if timer = Map.get(state, :schedule_timer), do: Process.cancel_timer(elem(timer, 0))
    now = clock_now(state)
    held? = if is_nil(held?), do: dispatch_held?(state), else: held?

    next =
      if held? do
        nil
      else
        state.jobs
        |> Map.values()
        |> Enum.filter(&(&1.enabled and is_integer(&1.next_run_at_ms)))
        |> Enum.map(& &1.next_run_at_ms)
        |> Enum.min(fn -> nil end)
      end

    timer =
      if next do
        token = make_ref()
        # Bound rechecks after a failed claim; never busy-loop on an overdue slot.
        delay = min(max(next - now, 100), @max_job_timer_ms)
        {Process.send_after(self(), {:scheduled_tick, token}, delay), token}
      end

    Map.put(state, :schedule_timer, timer)
  end

  def clock_now(state) do
    clock = Map.get(state, :clock, LemonCore.Clock)
    clock.now_ms()
  end

  def next_run(job, state) do
    CronSchedule.next_run_ms(job.schedule, job.timezone,
      from: DateTime.from_unix!(clock_now(state), :millisecond)
    )
  end

  def dispatch_held?(state), do: Map.get(state, :restoration_pending, false) or paused?()

  # An unreadable marker fails closed: never launch scheduled work while the
  # switch's state is unknown.
  def paused? do
    case CronStore.global_pause() do
      {:ok, nil} -> false
      _paused_or_unknown -> true
    end
  end

  def read_pause_status(state) do
    with {:ok, marker} <- CronStore.global_pause() do
      {:ok, pause_status(marker, state)}
    end
  end

  def pause_status(marker, state) do
    %{
      paused: not is_nil(marker),
      paused_at_ms: if(marker, do: marker.paused_at_ms),
      restoration_pending: state.restoration_pending
    }
  end

  def submission_started?(%CronRun{meta: meta}),
    do: meta_value(meta || %{}, :submission_started) == true

  # Jitter is validated against `CronJob.numeric_bounds/0` on add and update; a
  # stored value outside them is clamped instead of raising in `:rand.uniform/1`
  # or `Process.send_after/3`.
  def jitter_window_ms(%CronJob{jitter_sec: sec}) when is_integer(sec) and sec > 0 do
    {_min, max} = CronJob.numeric_bounds().jitter_sec
    min(sec, max) * 1000
  end

  def jitter_window_ms(_job), do: 0

  def jitter_delay_ms(job) do
    case jitter_window_ms(job) do
      0 -> 0
      window_ms -> :rand.uniform(window_ms)
    end
  end

  # In-memory job state only follows a persisted write. On failure the old
  # state stays; the claimed slot's deterministic run id prevents a re-fire.
  def put_job_state(state, %CronJob{} = updated) do
    case CronStore.put_job(updated) do
      :ok ->
        put_in(state.jobs[updated.id], updated)

      {:error, _} ->
        Logger.warning("[CronManager] Failed to persist job state for #{updated.id}")
        state
    end
  end

  def reload_job_state(%CronJob{} = job, state) do
    case CronStore.get_job(job.id) do
      %CronJob{} = persisted -> put_in(state.jobs[job.id], persisted)
      _ -> state
    end
  end

  # The job row goes last, so a failed delete leaves the job in place to retry.
  # Nothing is announced or dropped from memory until every delete succeeded.
  def delete_job(state, %CronJob{} = job) do
    with :ok <- CronStore.delete_monitor_state(job.id),
         :ok <- CronStore.delete_preflight_notice_state(job.id),
         :ok <- CronStore.delete_job(job.id) do
      CronStore.record_audit(:job_deleted, %{
        job_id: job.id,
        source: :cron_manager,
        status: if(job.enabled, do: :enabled, else: :disabled)
      })

      Events.emit_job_deleted(job)
      {:ok, schedule_next_run(%{state | jobs: Map.delete(state.jobs, job.id)})}
    else
      {:error, _} = error -> {:error, store_error(error)}
    end
  end

  def store_error({:error, :outcome_unknown}), do: :outcome_unknown
  def store_error({:error, _}), do: :store_unavailable

  def stop_tracked_task(state, run_id) do
    case Map.get(state.tasks, run_id) do
      %Task{} = task ->
        _ = Task.shutdown(task, :brutal_kill)
        remove_tracked_task(state, run_id, task.ref)

      _ ->
        state
    end
  end

  def remove_tracked_task(state, run_id, ref) do
    state
    |> update_in([:tasks], &Map.delete(&1 || %{}, run_id))
    |> update_in([:task_refs], &Map.delete(&1 || %{}, ref))
  end

  def run_submitter do
    Application.get_env(:lemon_automation, :cron_run_submitter, RunSubmitter)
  end

  def command_runner do
    Application.get_env(:lemon_automation, :cron_command_runner, CronCommandRunner)
  end

  def preflight_mod do
    Application.get_env(:lemon_automation, :cron_preflight_mod, CronPreflight)
  end

  def router_run_id_for(%CronJob{} = job) do
    case CronJob.execution_mode(job) do
      :agent -> LemonCore.Id.run_id()
      :command -> nil
    end
  end

  def start_monitored_task(fun, state) when is_function(fun, 0) do
    supervisor = state.task_supervisor

    if state.standalone_mode and not supervisor_alive?(supervisor) do
      {:ok, Task.async(fun)}
    else
      LemonCore.TaskSupervisor.async_nolink(supervisor, fun)
    end
  rescue
    error -> {:error, {:task_start_exception, error}}
  catch
    :exit, reason -> {:error, {:task_start_exit, reason}}
  end

  defp supervisor_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp supervisor_alive?(name) when is_atom(name), do: is_pid(Process.whereis(name))
  defp supervisor_alive?(_), do: false

  def migrate_state(_old_vsn, %{jobs: jobs} = state) when is_map(jobs) do
    state
    |> Map.put_new(:jobs, %{})
    |> Map.put_new(:tasks, %{})
    |> Map.put_new(:task_refs, %{})
    |> Map.put_new(:retry_timer, nil)
    |> Map.put_new(:task_supervisor, @task_supervisor)
    |> Map.put_new(:standalone_mode, false)
    |> Map.put_new(:restoration_task, nil)
    |> Map.put_new(:restoration_token, nil)
    |> Map.put_new(:restoration_initial, false)
    |> Map.put_new(:restoration_pause, nil)
    |> Map.put_new(:restoration_deferred, :queue.new())
    |> Map.put(:state_vsn, @vsn)
  end

  def migrate_state(_old_vsn, _state) do
    %{
      jobs: %{},
      tasks: %{},
      task_refs: %{},
      retry_timer: nil,
      task_supervisor: @task_supervisor,
      standalone_mode: false,
      restoration_task: nil,
      restoration_token: nil,
      restoration_initial: false,
      restoration_pause: nil,
      restoration_deferred: :queue.new(),
      state_vsn: @vsn
    }
  end

  def meta_value(meta, key) when is_map(meta) do
    Map.get(meta, key) || Map.get(meta, Atom.to_string(key))
  rescue
    _ -> nil
  end

  def meta_value(_meta, _key), do: nil
end
