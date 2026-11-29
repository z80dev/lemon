defmodule LemonControlPlane.SessionMaintenanceTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias LemonControlPlane.SessionLifecycle
  alias LemonRuntime.DB

  @table "session_maintenance_previews"
  @cutoff 1_700_000_000_000

  defmodule Provider do
    def session_maintenance_plan(_cutoff), do: {:ok, Process.get(:maintenance_plan)}

    def session_maintenance_execute(plan) do
      send(self(), {:executed, plan})

      Process.get(:maintenance_execute, fn _ ->
        {:ok, %{archived_count: 1, swept_count: 0, verified: true}}
      end).(plan)
    end
  end

  setup do
    provider = Application.fetch_env(:coding_agent, :control_plane_provider)
    {:ok, retained} = fetch_all_previews()
    :ok = DB.truncate_tables!([@table])
    :ok = Application.put_env(:coding_agent, :control_plane_provider, Provider)

    Process.put(:maintenance_plan, %{
      candidates: [%{kind: :archive, id: "/private/journal", bytes: 12}],
      revision: "private revision"
    })

    on_exit(fn ->
      :ok = DB.truncate_tables!([@table])

      Enum.each(retained, fn [token, session_key, preview_json, version, expires_at_ms] ->
        :ok =
          DB.exec(
            """
            INSERT INTO #{@table} (token, session_key, preview_json, version, expires_at_ms)
            VALUES (?1, ?2, ?3, ?4, ?5)
            """,
            [token, session_key, preview_json, version, expires_at_ms]
          )
      end)

      case provider do
        {:ok, value} -> Application.put_env(:coding_agent, :control_plane_provider, value)
        :error -> Application.delete_env(:coding_agent, :control_plane_provider)
      end
    end)

    :ok
  end

  test "preview retains a private plan without executing or leaking identifiers" do
    assert {:ok, report} = SessionLifecycle.maintenance(older_than_ms: @cutoff)
    assert report.dry_run and not report.verified
    assert report.archive_count == 1
    assert report.orphan_count == 0
    assert report.archived_count == 0
    assert report.swept_count == 0
    assert [%{kind: :archive, id: id, bytes: 12}] = report.candidates
    assert id =~ ~r/\A[0-9a-f]{64}\z/
    refute inspect(report) =~ "private"
    refute_received {:executed, _}
    assert {:ok, [[_token, _owner, json, _ver, _exp]]} = fetch_all_previews()
    assert decode_preview(json).plan == Process.get(:maintenance_plan)
  end

  test "requires an issued token and its exact cutoff, then consumes it once" do
    assert {:error, :confirmation_required} =
             SessionLifecycle.maintenance(older_than_ms: @cutoff, dry_run: false)

    assert {:error, :confirmation_mismatch} = execute("invented")
    assert {:ok, report} = SessionLifecycle.maintenance(older_than_ms: @cutoff)

    assert {:error, :confirmation_mismatch} =
             SessionLifecycle.maintenance(
               older_than_ms: @cutoff + 1,
               dry_run: false,
               confirm_token: report.confirmation_token
             )

    assert {:error, :confirmation_mismatch} = execute(report.confirmation_token)
    assert {:ok, report} = SessionLifecycle.maintenance(older_than_ms: @cutoff)
    assert {:ok, executed} = execute(report.confirmation_token)
    assert executed.verified and not executed.dry_run
    assert executed.archived_count == 1
    assert_received {:executed, _}
    assert {:error, :confirmation_mismatch} = execute(report.confirmation_token)
    refute_received {:executed, _}
  end

  test "invalid cutoffs and missing runtime fail closed" do
    for cutoff <- [nil, 0, -1, "yesterday", 1.5] do
      assert {:error, :invalid_older_than_ms} =
               SessionLifecycle.maintenance(older_than_ms: cutoff)
    end

    Application.put_env(:coding_agent, :control_plane_provider, nil)

    assert {:error, :maintenance_unavailable} =
             SessionLifecycle.maintenance(older_than_ms: @cutoff)
  end

  test "a failed mutation never replays and never leaks the exception" do
    Process.put(:maintenance_execute, fn _ -> raise "private mutation failure" end)
    assert {:ok, preview} = SessionLifecycle.maintenance(older_than_ms: @cutoff)

    log =
      capture_log(fn ->
        assert {:error, :outcome_unknown} = execute(preview.confirmation_token)
      end)

    assert log =~ "SessionMaintenance execute callback failed"
    refute log =~ "private mutation failure"
    assert_received {:executed, _}
    assert {:error, :confirmation_mismatch} = execute(preview.confirmation_token)
    refute_received {:executed, _}
  end

  test "expired previews and changed DB owners are invalidated" do
    assert {:ok, report1} = SessionLifecycle.maintenance(older_than_ms: @cutoff)

    :ok =
      DB.exec("UPDATE #{@table} SET expires_at_ms = 0 WHERE token = ?1", [
        report1.confirmation_token
      ])

    assert {:error, :confirmation_mismatch} = execute(report1.confirmation_token)
    refute_received {:executed, _}

    assert {:ok, report2} = SessionLifecycle.maintenance(older_than_ms: @cutoff)

    :ok =
      DB.exec("UPDATE #{@table} SET session_key = 'other-owner' WHERE token = ?1", [
        report2.confirmation_token
      ])

    assert {:error, :confirmation_mismatch} = execute(report2.confirmation_token)
    refute_received {:executed, _}
  end

  test "retention and display are bounded without truncating the bound plan" do
    candidates = for i <- 1..101, do: %{kind: :orphan_artifact, id: "id-#{i}", bytes: i}
    Process.put(:maintenance_plan, %{candidates: candidates})
    assert {:ok, first} = SessionLifecycle.maintenance(older_than_ms: @cutoff)
    assert first.orphan_count == 101
    assert length(first.candidates) == 100

    for _ <- 1..32 do
      assert {:ok, _} = SessionLifecycle.maintenance(older_than_ms: @cutoff)
    end

    assert {:ok, retained} = fetch_all_previews()
    assert length(retained) == 32

    assert Enum.all?(retained, fn [_, _, json, _, _] ->
             length(decode_preview(json).plan.candidates) == 101
           end)

    assert {:error, :confirmation_mismatch} = execute(first.confirmation_token)
  end

  test "foreign-owner rows cannot authorize execution and are swept on retain" do
    assert {:ok, issued} = SessionLifecycle.maintenance(older_than_ms: @cutoff)

    assert {:ok, [json, version, exp]} =
             DB.query_one(
               "SELECT preview_json, version, expires_at_ms FROM #{@table} WHERE token = ?1",
               [issued.confirmation_token]
             )

    :ok =
      DB.exec(
        "INSERT INTO #{@table} (token, session_key, preview_json, version, expires_at_ms) VALUES ('foreign', 'stale-owner', ?1, ?2, ?3)",
        [json, version, exp]
      )

    assert {:error, :confirmation_mismatch} = execute("foreign")
    refute_received {:executed, _}
  end

  test "caller death after dispatch cannot replay an already claimed preview" do
    assert {:ok, preview} = SessionLifecycle.maintenance(older_than_ms: @cutoff)
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:maintenance_execute, fn _ ->
          send(parent, :mutation_entered)

          receive do
            :never -> :ok
          end
        end)

        execute(preview.confirmation_token)
      end)

    on_exit(fn ->
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000
    end)

    assert_receive :mutation_entered, 5_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert {:error, :confirmation_mismatch} = execute(preview.confirmation_token)
    refute_received {:executed, _}
  end

  test "concurrent confirmations admit exactly one mutation" do
    assert {:ok, preview} = SessionLifecycle.maintenance(older_than_ms: @cutoff)
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :execute -> execute(preview.confirmation_token)
          end
        end)
      end

    for task <- tasks do
      pid = task.pid
      assert_receive {:ready, ^pid}, 5_000
    end

    Enum.each(tasks, &send(&1.pid, :execute))
    results = Enum.map(tasks, &Task.await/1)
    assert Enum.count(results, &match?({:ok, %{verified: true}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :confirmation_mismatch})) == 1
  end

  test "changing providers invalidates an issued preview" do
    assert {:ok, preview} = SessionLifecycle.maintenance(older_than_ms: @cutoff)
    Application.put_env(:coding_agent, :control_plane_provider, nil)
    assert {:error, :confirmation_mismatch} = execute(preview.confirmation_token)
    refute_received {:executed, _}
  end

  defp fetch_all_previews do
    DB.query_all("SELECT token, session_key, preview_json, version, expires_at_ms FROM #{@table}")
  end

  defp decode_preview(json) do
    %{"_etf" => encoded} = DB.decode_json!(json)
    encoded |> Base.decode64!() |> :erlang.binary_to_term([:safe])
  end

  defp execute(token) do
    SessionLifecycle.maintenance(
      older_than_ms: @cutoff,
      dry_run: false,
      confirm_token: token
    )
  end
end
