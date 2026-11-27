defmodule LemonAutomation.CronManagerDowntimeTest do
  use ExUnit.Case, async: false

  alias LemonAutomation.{CronJob, CronManager, CronRun, CronSchedule, CronStore}

  defmodule Clock do
    @now_ms DateTime.to_unix(~U[2026-11-18 09:30:00Z], :millisecond)
    def now_ms, do: @now_ms
  end

  setup do
    id = "downtime_#{System.unique_integer([:positive, :monotonic])}"

    on_exit(fn ->
      CronStore.delete_job(id)
      for run <- CronStore.list_runs(id, limit: 10_000), do: CronStore.delete_run(run.id)
    end)

    %{id: id}
  end

  test "boot preserves a missed daily slot and tick claims it exactly once", %{id: id} do
    # Use an actual 09:00 UTC slot, not an arbitrary wall-clock time 30 minutes ago.
    job = store_job(id, next_run_at_ms: Clock.now_ms() - 1_800_000)
    {:ok, state} = initialized_manager(clock: Clock)
    assert state.jobs[id].next_run_at_ms == job.next_run_at_ms
    state = %{state | jobs: Map.take(state.jobs, [id])}
    assert {:noreply, state} = CronManager.handle_cast(:tick, state)
    assert state.jobs[id].next_run_at_ms == job.next_run_at_ms + 86_400_000
    assert {:noreply, _state} = CronManager.handle_cast(:tick, state)
    assert [run] = CronStore.list_runs(id)
    assert run.meta.catch_up
    assert run.meta.scheduled_for_ms == job.next_run_at_ms
    assert_receive {:submit_claimed_run, ^id, _}
    refute_receive {:submit_claimed_run, ^id, _}
  end

  test "a claim never submitted before a restart is released and the next slot runs", %{id: id} do
    job = store_job(id, schedule: "* * * * *", next_run_at_ms: LemonCore.Clock.now_ms() - 1_000)
    {:ok, state} = initialized_manager()
    state = %{state | jobs: Map.take(state.jobs, [id])}
    assert {:noreply, _state} = CronManager.handle_cast(:tick, state)
    # The manager "stops" before handling its own submit message.
    assert_receive {:submit_claimed_run, ^id, claimed_id}
    assert %CronRun{status: :running} = CronStore.get_run(claimed_id)

    {:ok, state} = initialized_manager()
    released = CronStore.get_run(claimed_id)
    assert released.status == :failed
    assert released.error == "cron run was never submitted"
    refute released.meta[:outcome_unknown]
    assert CronStore.active_runs(id) == []

    assert Enum.any?(CronStore.list_audit_events(run_id: claimed_id), fn event ->
             event.action == "claim_released"
           end)

    due = %{state.jobs[id] | next_run_at_ms: job.next_run_at_ms + 1}
    state = %{state | jobs: %{id => due}}
    assert {:noreply, _state} = CronManager.handle_cast(:tick, state)
    assert_receive {:submit_claimed_run, ^id, next_id}
    assert next_id != claimed_id

    refute Enum.any?(CronStore.list_audit_events(job_id: id), fn event ->
             event.action == "scheduled_run_suppressed"
           end)
  end

  test "an unsubmitted claim without a worker is released once its jitter window passes", %{
    id: id
  } do
    job = store_job(id, schedule: "* * * * *", next_run_at_ms: LemonCore.Clock.now_ms() - 1_000)
    {:ok, state} = initialized_manager()

    {:ok, run} =
      CronStore.claim_scheduled_run(job, job.next_run_at_ms, "router_orphan_#{id}")

    state = %{state | jobs: %{id => %{job | next_run_at_ms: nil}}}
    assert {:noreply, state} = CronManager.handle_cast(:tick, state)
    assert %CronRun{status: :running} = CronStore.get_run(run.id)

    CronStore.put_run(%{run | started_at_ms: LemonCore.Clock.now_ms() - 10_000})
    assert {:noreply, _state} = CronManager.handle_cast(:tick, state)
    assert %CronRun{status: :failed} = CronStore.get_run(run.id)
  end

  test "slots outside grace re-anchor with an audit", %{id: id} do
    store_job(id, next_run_at_ms: LemonCore.Clock.now_ms() - 7_200_001)
    {:ok, state} = initialized_manager()
    assert state.jobs[id].next_run_at_ms > LemonCore.Clock.now_ms()
    assert CronStore.list_runs(id) == []

    assert Enum.any?(CronStore.list_audit_events(limit: 100), fn event ->
             event.job_id == id and event.action == "missed_slot_skipped"
           end)
  end

  test "a stored slot with no following occurrence in the search horizon uses maximum grace", %{
    id: id
  } do
    due = LemonCore.Clock.now_ms() - 1_800_000
    schedule = "0 9 29 2 1"

    assert CronSchedule.next_run_ms(schedule, "UTC", from: DateTime.from_unix!(due, :millisecond)) ==
             nil

    job = store_job(id, schedule: schedule, next_run_at_ms: due)
    {:ok, state} = initialized_manager()
    assert state.jobs[id].next_run_at_ms == job.next_run_at_ms
    assert state.catch_up_slots[id] == due
  end

  test "catch-up can be disabled in automation config", %{id: id} do
    home = Path.join(System.tmp_dir!(), "#{id}_home")
    config_dir = Path.join(home, ".lemon")
    File.mkdir_p!(config_dir)
    File.write!(Path.join(config_dir, "config.toml"), "[automation]\ncatch_up_missed = false\n")
    previous_home = System.fetch_env!("HOME")
    System.put_env("HOME", home)

    on_exit(fn ->
      System.put_env("HOME", previous_home)
      File.rm_rf!(home)
    end)

    store_job(id, next_run_at_ms: LemonCore.Clock.now_ms() - 1_000)
    {:ok, state} = initialized_manager()
    assert state.jobs[id].next_run_at_ms > LemonCore.Clock.now_ms()
    refute state.catch_up_slots[id]
    assert CronStore.list_runs(id) == []
  end

  test "missed one-shot retires outside grace instead of moving to next year", %{id: id} do
    due = LemonCore.Clock.now_ms() - 7_200_001
    date = DateTime.from_unix!(due, :millisecond)
    schedule = "#{date.minute} #{date.hour} #{date.day} #{date.month} *"
    assert CronSchedule.next_run_ms(schedule, "UTC") > due
    store_job(id, schedule: schedule, once: true, next_run_at_ms: due)
    {:ok, state} = initialized_manager()
    refute Map.has_key?(state.jobs, id)
    assert CronStore.get_job(id) == nil
    assert CronStore.list_runs(id) == []
  end

  test "missed one-shot inside grace claims once and disables immediately", %{id: id} do
    store_job(id, once: true, next_run_at_ms: LemonCore.Clock.now_ms() - 1_000)
    {:ok, state} = initialized_manager()
    state = %{state | jobs: Map.take(state.jobs, [id])}
    assert {:noreply, state} = CronManager.handle_cast(:tick, state)
    refute state.jobs[id].enabled
    assert state.jobs[id].next_run_at_ms == nil
    assert [run] = CronStore.list_runs(id)
    assert run.meta.catch_up
  end

  test "paused jobs retain their paused schedule", %{id: id} do
    job = store_job(id, enabled: false, next_run_at_ms: LemonCore.Clock.now_ms() - 1_000)
    {:ok, state} = initialized_manager()
    assert state.jobs[id] == job
    assert {:noreply, _} = CronManager.handle_cast(:tick, %{state | jobs: %{id => job}})
    assert CronStore.list_runs(id) == []
  end

  test "short periods use the two-minute minimum grace", %{id: id} do
    store_job(id, schedule: "* * * * *", next_run_at_ms: LemonCore.Clock.now_ms() - 119_000)
    {:ok, state} = initialized_manager()
    assert state.catch_up_slots[id]

    store_job(id, schedule: "* * * * *", next_run_at_ms: LemonCore.Clock.now_ms() - 121_000)
    {:ok, state} = initialized_manager()
    refute state.catch_up_slots[id]
    assert state.jobs[id].next_run_at_ms > LemonCore.Clock.now_ms()
  end

  test "tick cleans history only at the hourly cadence", %{id: id} do
    {:ok, state} = initialized_manager()
    run = id |> CronRun.new(:manual) |> CronRun.complete("ok")
    CronStore.put_run(run)
    state = %{state | jobs: %{}, run_retention_per_job: 0}
    assert {:noreply, state} = CronManager.handle_cast(:tick, state)
    assert CronStore.get_run(run.id)
    state = %{state | last_cleanup_at_ms: LemonCore.Clock.now_ms() - 3_600_001}
    assert {:noreply, _} = CronManager.handle_cast(:tick, state)
    assert CronStore.get_run(run.id) == nil
  end

  test "configured run_retention_per_job bounds terminal rows and the tick prunes audit", %{
    id: id
  } do
    {:ok, state} = initialized_manager()

    for offset <- 1..5 do
      run = id |> CronRun.new(:schedule) |> CronRun.complete("ok")
      CronStore.put_run(%{run | started_at_ms: offset})
    end

    ancient = LemonCore.Clock.now_ms() - 72 * 60 * 60 * 1000

    unknown = %{
      CronRun.new(id, :schedule)
      | started_at_ms: ancient,
        meta: %{outcome_unknown: true}
    }

    CronStore.put_run(unknown)
    for _ <- 1..3, do: CronStore.record_audit(:retention_probe, %{job_id: id})

    state = %{
      state
      | jobs: %{},
        run_retention_per_job: 2,
        audit_retention_max: 1,
        last_cleanup_at_ms: 0
    }

    assert {:noreply, _} = CronManager.handle_cast(:tick, state)
    assert {:ok, runs} = CronStore.list_runs(id, limit: 100, strict: true)
    assert length(Enum.filter(runs, &CronRun.finished?/1)) == 2
    assert CronStore.get_run(unknown.id)
    assert {:ok, audit} = LemonRuntime.DB.query_all("SELECT event_id FROM cron_audit_events")
    assert length(audit) <= 1
  end

  test "retention is per job and keeps active attempts and pending retries", %{id: id} do
    other = id <> "_other"

    on_exit(fn ->
      for run <- CronStore.list_runs(other), do: CronStore.delete_run(run.id)
    end)

    runs =
      for {job_id, offset} <- [{id, 1}, {id, 2}, {other, 3}] do
        run = job_id |> CronRun.new(:schedule) |> CronRun.complete("ok")
        run = %{run | started_at_ms: offset}
        CronStore.put_run(run)
        run
      end

    active = CronRun.new(id, :schedule)
    CronStore.put_run(active)
    retry = id |> CronRun.new(:schedule) |> CronRun.complete("retry")
    retry = %{retry | meta: %{retry_due_at_ms: 1, retry_next_attempt: 1}}
    CronStore.put_run(retry)
    assert :ok = CronStore.cleanup_old_runs(1)
    [old, recent, foreign] = runs
    assert CronStore.get_run(old.id) == nil
    assert CronStore.get_run(recent.id)
    assert CronStore.get_run(foreign.id)
    assert CronStore.get_run(active.id)
    assert CronStore.get_run(retry.id)
  end

  defp initialized_manager(opts \\ []) do
    {:ok, state, {:continue, :restore_startup}} = CronManager.init(opts)
    {:noreply, state} = CronManager.handle_continue(:restore_startup, state)
    ref = state.restoration_task.ref

    receive do
      {^ref, result} ->
        {:noreply, state} = CronManager.handle_info({ref, result}, state)
        {:ok, state}
    after
      5_000 -> flunk("startup restoration did not finish")
    end
  end

  defp store_job(id, attrs) do
    job =
      CronJob.new(
        Map.merge(
          %{
            id: id,
            name: id,
            schedule: "0 9 * * *",
            timezone: "UTC",
            agent_id: "test",
            session_key: "agent:test:main",
            prompt: "test"
          },
          Map.new(attrs)
        )
      )

    job = %{job | next_run_at_ms: Keyword.get(attrs, :next_run_at_ms)}
    CronStore.put_job(job)
    job
  end
end
