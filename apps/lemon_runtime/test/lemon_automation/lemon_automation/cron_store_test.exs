defmodule LemonAutomation.CronStoreTest do
  use ExUnit.Case, async: false

  alias LemonAutomation.{CronJob, CronRun, CronStore}
  alias LemonRuntime.DB

  @future_ms 4_102_444_800_000

  setup do
    DB.truncate_tables!([
      "cron_jobs",
      "cron_runs",
      "cron_audit_events",
      "cron_job_states",
      "cron_failure_notices",
      "cron_settings"
    ])

    {:ok, token: System.unique_integer([:positive, :monotonic])}
  end

  describe "job operations" do
    test "put/get/delete and list/list_enabled/list_due behavior", %{token: token} do
      job_due =
        build_job(token, "due",
          created_at_ms: 1_000,
          enabled: true,
          once: true,
          deliver_to: "discord:55:66",
          next_run_at_ms: 0
        )

      job_disabled =
        build_job(token, "disabled",
          created_at_ms: 3_000,
          enabled: false,
          next_run_at_ms: 0
        )

      job_future =
        build_job(token, "future",
          created_at_ms: 2_000,
          enabled: true,
          next_run_at_ms: @future_ms
        )

      :ok = CronStore.put_job(job_due)
      :ok = CronStore.put_job(job_disabled)
      :ok = CronStore.put_job(job_future)

      assert CronStore.get_job(job_due.id) == job_due

      assert Enum.map(CronStore.list_jobs(), & &1.id) == [
               job_disabled.id,
               job_future.id,
               job_due.id
             ]

      assert Enum.map(CronStore.list_enabled_jobs(), & &1.id) == [job_future.id, job_due.id]
      assert Enum.map(CronStore.list_due_jobs(), & &1.id) == [job_due.id]

      :ok = CronStore.delete_job(job_due.id)
      assert CronStore.get_job(job_due.id) == nil

      assert Enum.map(CronStore.list_jobs(), & &1.id) == [job_disabled.id, job_future.id]
    end
  end

  describe "audit operations" do
    test "record/list/delete audit events with filters", %{token: token} do
      job_id = job_id(token, "audit")
      run_id = "cron_audit_run_#{token}"

      older =
        CronStore.record_audit(:job_paused, %{
          job_id: job_id,
          source: :test,
          status: :disabled,
          changed_fields: [:enabled]
        })

      Process.sleep(2)

      newer =
        CronStore.record_audit(:run_aborted, %{
          job_id: job_id,
          run_id: run_id,
          router_run_id: "router_audit_#{token}",
          source: :test,
          status: :aborted,
          triggered_by: :manual,
          reason: "operator requested"
        })

      assert [^newer, ^older] = CronStore.list_audit_events(limit: 10)
      assert [^older] = CronStore.list_audit_events(action: :job_paused)
      assert [^newer] = CronStore.list_audit_events(run_id: run_id)
      assert [^newer, ^older] = CronStore.list_audit_events(job_id: job_id)

      assert older.action == "job_paused"
      assert older.changed_fields == ["enabled"]
      assert newer.status == "aborted"
      assert newer.triggered_by == "manual"

      CronStore.delete_audit_event(older.id)
      assert CronStore.list_audit_events(action: :job_paused) == []
    end

    test "audit retention keeps at most N newest events and reads page by timestamp" do
      events =
        for index <- 1..12 do
          event = CronStore.record_audit(:retention_probe, %{job_id: "audit_retention"})
          event = %{event | ts_ms: index}
          :ok = CronStore.put_audit_event(event)
          event
        end

      assert :ok = CronStore.cleanup_audit_events(5)
      assert {:ok, rows} = DB.query_all("SELECT event_id FROM cron_audit_events")
      assert length(rows) == 5

      assert Enum.map(CronStore.list_audit_events(limit: 100), & &1.ts_ms) == [12, 11, 10, 9, 8]

      assert Enum.map(CronStore.list_audit_events(limit: 2, before_ts_ms: 11), & &1.ts_ms) == [
               10,
               9
             ]

      assert CronStore.audit_retention_max() >= 5
      assert length(events) == 12
    end
  end

  describe "run operations" do
    test "put/get/delete and list_runs ordering with limit/status/since filters", %{token: token} do
      job_id = job_id(token, "primary")
      other_job_id = job_id(token, "other")

      run_1 =
        build_run(token, "one", job_id,
          status: :completed,
          started_at_ms: 1_000
        )

      run_2 =
        build_run(token, "two", job_id,
          status: :failed,
          started_at_ms: 2_000
        )

      run_3 =
        build_run(token, "three", job_id,
          status: :running,
          started_at_ms: 3_000
        )

      run_4 =
        build_run(token, "four", job_id,
          status: :completed,
          started_at_ms: 4_000
        )

      run_other =
        build_run(token, "other", other_job_id,
          status: :completed,
          started_at_ms: 9_000
        )

      :ok = CronStore.put_run(run_2)
      :ok = CronStore.put_run(run_4)
      :ok = CronStore.put_run(run_1)
      :ok = CronStore.put_run(run_3)
      :ok = CronStore.put_run(run_other)

      assert CronStore.get_run(run_2.id) == run_2

      assert Enum.map(CronStore.list_runs(job_id), & &1.id) == [
               run_4.id,
               run_3.id,
               run_2.id,
               run_1.id
             ]

      assert Enum.map(CronStore.list_runs(job_id, limit: 2), & &1.id) == [run_4.id, run_3.id]

      assert Enum.map(CronStore.list_runs(job_id, status: :completed), & &1.id) == [
               run_4.id,
               run_1.id
             ]

      assert Enum.map(CronStore.list_runs(job_id, since_ms: 2_000), & &1.id) == [
               run_4.id,
               run_3.id,
               run_2.id
             ]

      assert Enum.map(CronStore.list_runs(job_id, status: :completed, since_ms: 2_000), & &1.id) ==
               [run_4.id]

      :ok = CronStore.delete_run(run_2.id)
      assert CronStore.get_run(run_2.id) == nil
      assert Enum.map(CronStore.list_runs(job_id), & &1.id) == [run_4.id, run_3.id, run_1.id]
    end

    test "list_runs_for reads several jobs at once with a per-job limit", %{token: token} do
      job_a = job_id(token, "batch-a")
      job_b = job_id(token, "batch-b")
      job_none = job_id(token, "batch-none")
      job_other = job_id(token, "batch-other")

      runs =
        for {job, name, at} <- [
              {job_a, "a1", 1_000},
              {job_a, "a2", 2_000},
              {job_a, "a3", 3_000},
              {job_b, "b1", 1_500},
              {job_other, "o1", 9_000}
            ] do
          run = build_run(token, name, job, status: :completed, started_at_ms: at)
          :ok = CronStore.put_run(run)
          run
        end

      [_a1, a2, a3, b1, _o1] = runs

      assert {:ok, by_job} = CronStore.list_runs_for([job_a, job_b, job_none], limit: 2)
      assert Map.keys(by_job) |> Enum.sort() == Enum.sort([job_a, job_b, job_none])
      assert Enum.map(by_job[job_a], & &1.id) == [a3.id, a2.id]
      assert Enum.map(by_job[job_b], & &1.id) == [b1.id]
      assert by_job[job_none] == []

      for job <- [job_a, job_b],
          do: assert(by_job[job] == CronStore.list_runs(job, limit: 2))
    end

    test "list_all_runs and active_runs respect ordering and filters", %{token: token} do
      job_a = job_id(token, "a")
      job_b = job_id(token, "b")

      run_pending =
        build_run(token, "pending", job_a,
          status: :pending,
          started_at_ms: 100
        )

      run_running_a =
        build_run(token, "running_a", job_a,
          status: :running,
          started_at_ms: 300
        )

      run_completed =
        build_run(token, "completed", job_a,
          status: :completed,
          started_at_ms: 200
        )

      run_running_b =
        build_run(token, "running_b", job_b,
          status: :running,
          started_at_ms: 400
        )

      run_timeout =
        build_run(token, "timeout", job_b,
          status: :timeout,
          started_at_ms: 50
        )

      run_aborted =
        build_run(token, "aborted", job_b,
          status: :aborted,
          started_at_ms: 500
        )

      :ok = CronStore.put_run(run_completed)
      :ok = CronStore.put_run(run_running_b)
      :ok = CronStore.put_run(run_pending)
      :ok = CronStore.put_run(run_timeout)
      :ok = CronStore.put_run(run_running_a)
      :ok = CronStore.put_run(run_aborted)

      assert Enum.map(CronStore.list_all_runs(), & &1.id) == [
               run_aborted.id,
               run_running_b.id,
               run_running_a.id,
               run_completed.id,
               run_pending.id,
               run_timeout.id
             ]

      assert Enum.map(CronStore.list_all_runs(limit: 3), & &1.id) == [
               run_aborted.id,
               run_running_b.id,
               run_running_a.id
             ]

      assert Enum.map(CronStore.list_all_runs(status: :running), & &1.id) == [
               run_running_b.id,
               run_running_a.id
             ]

      assert Enum.map(CronStore.list_all_runs(status: :aborted), & &1.id) == [run_aborted.id]

      assert Enum.map(CronStore.list_all_runs(since_ms: 200), & &1.id) == [
               run_aborted.id,
               run_running_b.id,
               run_running_a.id,
               run_completed.id
             ]

      assert Enum.map(CronStore.active_runs(job_a), & &1.id) == [run_running_a.id, run_pending.id]
    end

    test "cleanup_old_runs keeps only the most recent N runs per job", %{token: token} do
      job_one = build_job(token, "cleanup_one", created_at_ms: 10_000)
      job_two = build_job(token, "cleanup_two", created_at_ms: 20_000)

      :ok = CronStore.put_job(job_one)
      :ok = CronStore.put_job(job_two)

      one_1 = build_run(token, "one_1", job_one.id, started_at_ms: 100)
      one_2 = build_run(token, "one_2", job_one.id, started_at_ms: 200)
      one_3 = build_run(token, "one_3", job_one.id, started_at_ms: 300)
      one_4 = build_run(token, "one_4", job_one.id, started_at_ms: 400)

      two_1 = build_run(token, "two_1", job_two.id, started_at_ms: 150)
      two_2 = build_run(token, "two_2", job_two.id, started_at_ms: 250)
      two_3 = build_run(token, "two_3", job_two.id, started_at_ms: 350)

      Enum.each([one_1, one_2, one_3, one_4, two_1, two_2, two_3], fn run ->
        :ok = CronStore.put_run(run)
      end)

      assert :ok = CronStore.cleanup_old_runs(2)

      assert Enum.map(CronStore.list_runs(job_one.id, limit: 10), & &1.id) == [one_4.id, one_3.id]
      assert Enum.map(CronStore.list_runs(job_two.id, limit: 10), & &1.id) == [two_3.id, two_2.id]
    end

    test "retention never deletes an old run with unresolved router ownership", %{token: token} do
      job = build_job(token, "retained_owner", created_at_ms: 10_000)
      :ok = CronStore.put_job(job)

      active =
        build_run(token, "unresolved", job.id,
          status: :running,
          started_at_ms: 1,
          completed_at_ms: nil,
          meta: %{outcome_unknown: true}
        )

      terminal = build_run(token, "terminal", job.id, started_at_ms: 2)
      :ok = CronStore.put_run(active)
      :ok = CronStore.put_run(terminal)

      assert :ok = CronStore.cleanup_old_runs(0)
      assert CronStore.get_run(active.id).run_id == active.run_id
      assert CronStore.get_run(terminal.id) == nil
      assert Enum.map(CronStore.active_runs(), & &1.id) == [active.id]
    end

    test "claim_run preserves the first claimant", %{token: token} do
      job_id = job_id(token, "claim")
      run = build_run(token, "claim", job_id, status: :running, output: nil)
      duplicate = %{run | output: "overwritten"}

      assert :ok = CronStore.claim_run(run)
      assert {:error, :exists} = CronStore.claim_run(duplicate)
      assert CronStore.get_run(run.id).output == nil
    end

    test "claim_scheduled_run uses a deterministic slot id and allows one winner", %{token: token} do
      job = build_job(token, "scheduled_claim", created_at_ms: 30_000)
      scheduled_for_ms = 1_700_000_000_000
      expected_id = CronStore.scheduled_run_id(job.id, scheduled_for_ms)

      assert {:ok, run} = CronStore.claim_scheduled_run(job, scheduled_for_ms, "router_first")
      assert run.id == expected_id
      assert run.status == :running
      assert run.run_id == "router_first"
      assert run.meta.scheduled_for_ms == scheduled_for_ms

      assert {:error, :exists} =
               CronStore.claim_scheduled_run(job, scheduled_for_ms, "router_second")

      assert CronStore.get_run(expected_id).run_id == "router_first"
    end
  end

  describe "monitor state operations" do
    test "put/get/delete round-trip", %{token: token} do
      id = job_id(token, "monitor")

      assert CronStore.get_monitor_state(id) == nil

      :ok =
        CronStore.put_monitor_state(id, %{
          last_hash: "abc123",
          last_run_id: "run_1",
          last_changed_at_ms: 1_000,
          updated_at_ms: 1_000,
          runs_since_change: 0
        })

      assert %{
               last_hash: "abc123",
               last_run_id: "run_1",
               last_changed_at_ms: 1_000,
               updated_at_ms: 1_000,
               runs_since_change: 0
             } = CronStore.get_monitor_state(id)

      :ok =
        CronStore.put_monitor_state(id, %{
          last_hash: "abc123",
          last_run_id: "run_2",
          last_changed_at_ms: 1_000,
          updated_at_ms: 2_000,
          runs_since_change: 3
        })

      assert CronStore.get_monitor_state(id).runs_since_change == 3
      assert CronStore.get_monitor_state(id).last_run_id == "run_2"

      :ok = CronStore.delete_monitor_state(id)
      assert CronStore.get_monitor_state(id) == nil
    end

    test "reads string-keyed values back normalized to atom keys", %{token: token} do
      id = job_id(token, "monitor_strings")

      :ok =
        DB.exec(
          """
          INSERT INTO cron_job_states (job_id, kind, state_json, updated_at_ms)
          VALUES (?1, 'monitor', ?2, 43)
          ON CONFLICT(job_id, kind) DO UPDATE SET state_json = excluded.state_json
          """,
          [
            id,
            DB.encode_json!(%{
              "last_hash" => "deadbeef",
              "last_run_id" => "run_string",
              "last_changed_at_ms" => 42,
              "updated_at_ms" => 43
            })
          ]
        )

      assert %{
               last_hash: "deadbeef",
               last_run_id: "run_string",
               last_changed_at_ms: 42,
               updated_at_ms: 43,
               runs_since_change: 0
             } = CronStore.get_monitor_state(id)
    end

    test "monitor state is durable across independent reads", %{token: token} do
      id = job_id(token, "monitor_durable")

      :ok =
        CronStore.put_monitor_state(id, %{
          last_hash: "hash",
          last_run_id: "run",
          last_changed_at_ms: 1,
          updated_at_ms: 1,
          runs_since_change: 0
        })

      task = Task.async(fn -> CronStore.get_monitor_state(id) end)
      assert Task.await(task).last_hash == "hash"
    end

    test "delete of an absent job is a no-op", %{token: token} do
      assert :ok = CronStore.delete_monitor_state(job_id(token, "monitor_absent"))
    end
  end

  defp job_id(token, suffix), do: "cron_store_#{token}_#{suffix}"

  defp run_id(token, suffix), do: "run_store_#{token}_#{suffix}"

  defp build_job(token, suffix, attrs) do
    base = %CronJob{
      id: job_id(token, suffix),
      name: "Job #{suffix}",
      schedule: "* * * * *",
      enabled: true,
      agent_id: "agent_#{token}_#{suffix}",
      session_key: "agent:agent_#{token}_#{suffix}:main",
      prompt: "Prompt #{suffix}",
      timezone: "UTC",
      jitter_sec: 0,
      timeout_ms: 300_000,
      created_at_ms: 1_000,
      updated_at_ms: 1_000,
      last_run_at_ms: nil,
      next_run_at_ms: nil,
      meta: %{source: "cron_store_test"}
    }

    struct!(base, Map.new(attrs))
  end

  defp build_run(token, suffix, job_id, attrs) do
    base = %CronRun{
      id: run_id(token, suffix),
      job_id: job_id,
      run_id: "router_#{token}_#{suffix}",
      status: :completed,
      started_at_ms: 1_000,
      completed_at_ms: 1_010,
      duration_ms: 10,
      triggered_by: :schedule,
      error: nil,
      output: "ok",
      suppressed: false,
      meta: %{source: "cron_store_test"}
    }

    struct!(base, Map.new(attrs))
  end
end
