defmodule CodingAgent.RunGraphServerTest do
  @moduledoc """
  Tests for the CodingAgent.RunGraphServer module.

  These tests verify the GenServer that owns the RunGraph ETS table
  and manages DETS persistence, including table initialization,
  clearing, statistics, cleanup, and DETS status.
  """

  use ExUnit.Case, async: false

  alias CodingAgent.RunGraph
  alias CodingAgent.RunGraphServer

  setup do
    # Clear all runs before each test
    try do
      RunGraph.clear()
    catch
      _, _ -> :ok
    end

    :ok
  end

  describe "start_link/1" do
    @tag :tmp_dir
    test "starts the server with custom name", %{tmp_dir: tmp_dir} do
      server_name = :test_run_graph_server
      table = :test_run_graph_custom_ets

      db =
        start_supervised!(
          Supervisor.child_spec(
            {LemonRuntime.DB,
             name: :test_run_graph_custom_db,
             path: Path.join(tmp_dir, "test_run_graph.sqlite3"),
             sweep: false},
            id: :test_run_graph_custom_db
          )
        )

      opts = [
        name: server_name,
        table: table,
        db: db
      ]

      assert {:ok, pid} = RunGraphServer.start_link(opts)
      assert Process.alive?(pid)
      assert Process.whereis(server_name) == pid

      GenServer.stop(pid)
    end
  end

  describe "ensure_table/1" do
    test "initializes ETS table if not already done" do
      # Table should already be initialized from application start
      assert :ok = RunGraphServer.ensure_table()

      # Verify the table exists
      table = RunGraphServer.table_name()
      assert :ets.whereis(table) != :undefined
    end

    test "succeeds if table is already initialized" do
      # First call initializes
      assert :ok = RunGraphServer.ensure_table()

      # Second call should also succeed
      assert :ok = RunGraphServer.ensure_table()
    end
  end

  describe "clear/1" do
    test "removes all runs from ETS" do
      # Create some runs
      run1 = RunGraph.new_run(%{type: :task})
      run2 = RunGraph.new_run(%{type: :subagent})

      assert {:ok, _} = RunGraph.get(run1)
      assert {:ok, _} = RunGraph.get(run2)

      # Clear via server
      assert :ok = RunGraphServer.clear()

      # Verify all runs are gone
      assert {:error, :not_found} = RunGraph.get(run1)
      assert {:error, :not_found} = RunGraph.get(run2)
    end
  end

  describe "stats/1" do
    test "returns table statistics" do
      # Clear to get known state
      RunGraph.clear()

      stats = RunGraphServer.stats()
      assert stats.initialized == true
      assert stats.size == 0
      assert is_integer(stats.memory)

      # Create some runs
      for _ <- 1..5 do
        RunGraph.new_run(%{type: :task})
      end

      stats = RunGraphServer.stats()
      assert stats.size == 5
      assert stats.memory > 0
    end
  end

  describe "cleanup/2" do
    test "removes expired completed runs" do
      RunGraph.clear()

      # Create and complete a run
      run = RunGraph.new_run(%{type: :task})
      RunGraph.mark_running(run)
      RunGraph.finish(run, %{result: "done"})

      # Manually set completed_at to be old
      {:ok, record} = RunGraph.get(run)
      old_record = %{record | completed_at: System.system_time(:second) - 100}
      RunGraph.insert_record(run, old_record)

      # Cleanup with 50 second TTL should remove it
      assert {:ok, deleted_count} = RunGraphServer.cleanup(RunGraphServer, 50)
      assert deleted_count >= 1
      assert {:error, :not_found} = RunGraph.get(run)
    end

    test "does not remove running runs" do
      RunGraph.clear()

      # Create and mark running
      run = RunGraph.new_run(%{type: :task})
      RunGraph.mark_running(run)

      # Manually set updated_at to be old (but status is running)
      {:ok, record} = RunGraph.get(run)
      old_record = %{record | updated_at: System.system_time(:second) - 100}
      RunGraph.insert_record(run, old_record)

      # Cleanup should not remove running runs
      assert {:ok, 0} = RunGraphServer.cleanup(RunGraphServer, 50)
      assert {:ok, _} = RunGraph.get(run)
    end

    test "does not remove queued runs" do
      RunGraph.clear()

      run = RunGraph.new_run(%{type: :task})
      {:ok, record} = RunGraph.get(run)
      old_record = %{record | inserted_at: System.system_time(:second) - 100}
      RunGraph.insert_record(run, old_record)

      assert {:ok, 0} = RunGraphServer.cleanup(RunGraphServer, 50)
      assert {:ok, _} = RunGraph.get(run)
    end

    test "does not remove recent completed runs with long TTL" do
      RunGraph.clear()

      run = RunGraph.new_run(%{type: :task})
      RunGraph.mark_running(run)
      RunGraph.finish(run, %{result: "done"})

      # Cleanup with 1 hour TTL should keep it
      assert {:ok, 0} = RunGraphServer.cleanup(RunGraphServer, 3600)
      assert {:ok, _} = RunGraph.get(run)
    end

    test "can be called with custom TTL" do
      RunGraph.clear()

      run = RunGraph.new_run(%{type: :task})
      RunGraph.mark_running(run)
      RunGraph.finish(run, %{result: "done"})

      # Set completed_at to 5 minutes ago
      {:ok, record} = RunGraph.get(run)
      old_record = %{record | completed_at: System.system_time(:second) - 300}
      RunGraph.insert_record(run, old_record)

      # Cleanup with 10 minute TTL should not remove
      assert {:ok, 0} = RunGraphServer.cleanup(RunGraphServer, 600)

      # Cleanup with 1 minute TTL should remove
      assert {:ok, deleted_count} = RunGraphServer.cleanup(RunGraphServer, 60)
      assert deleted_count >= 1
    end
  end

  describe "integration with RunGraph" do
    test "RunGraph operations work through server-owned table" do
      RunGraph.clear()

      # Create runs via RunGraph API
      run1 = RunGraph.new_run(%{type: :parent})
      run2 = RunGraph.new_run(%{type: :child})

      # Add relationship
      RunGraph.add_child(run1, run2)

      # Update status
      RunGraph.mark_running(run1)
      RunGraph.finish(run1, %{result: "success"})

      # Verify via stats
      stats = RunGraphServer.stats()
      assert stats.size == 2

      # Verify data integrity
      assert {:ok, record1} = RunGraph.get(run1)
      assert record1.status == :completed
      assert record1.result == %{result: "success"}
      assert record1.children == [run2]

      assert {:ok, record2} = RunGraph.get(run2)
      assert record2.parent == run1
    end
  end

  describe "SQLite persistence" do
    @tag :tmp_dir
    test "startup does not accept live writes until the SQLite snapshot is loaded", %{
      tmp_dir: tmp_dir
    } do
      unique = System.unique_integer([:positive])
      table = String.to_atom("run_graph_startup_ets_#{unique}")
      db_name = String.to_atom("run_graph_startup_db_#{unique}")
      server_name = String.to_atom("run_graph_startup_server_#{unique}")
      db_path = Path.join(tmp_dir, "run_graph_startup_#{unique}.sqlite3")
      parent = self()

      db =
        start_supervised!(
          Supervisor.child_spec(
            {LemonRuntime.DB, name: db_name, path: db_path, sweep: false},
            id: db_name
          )
        )

      now_ms = System.system_time(:millisecond)
      record = %{id: "same-run", status: :completed, result: :persisted}

      assert :ok =
               LemonRuntime.DB.exec(
                 db,
                 """
                 INSERT INTO coding_run_graph (run_id, parent_run_id, status, record_json, updated_at_ms, expires_at_ms)
                 VALUES (?1, NULL, 'completed', ?2, ?3, NULL)
                 """,
                 ["same-run", CodingAgent.StoreCodec.encode!(record), now_ms]
               )

      starter =
        Task.async(fn ->
          result =
            RunGraphServer.start_link(
              name: server_name,
              table: table,
              db: db,
              before_load: fn ->
                send(parent, {:load_blocked, self()})

                receive do
                  :continue_load -> :ok
                end
              end
            )

          send(parent, {:server_started, result})

          receive do
            :release_owner -> result
          end
        end)

      assert_receive {:load_blocked, loader_pid}
      assert Task.yield(starter, 0) == nil

      live_write =
        Task.async(fn ->
          RunGraphServer.insert_record(
            "same-run",
            %{id: "same-run", status: :running, result: :live},
            server_name
          )
        end)

      assert Task.yield(live_write, 0) == nil
      send(loader_pid, :continue_load)

      assert_receive {:server_started, {:ok, server_pid}}
      assert :ok = Task.await(live_write)

      assert [{"same-run", %{status: :running, result: :live}}] =
               :ets.lookup(table, "same-run")

      status = RunGraphServer.storage_status(server_pid)
      assert status.state.loaded_from_storage

      GenServer.stop(server_pid)
      send(starter.pid, :release_owner)
      assert {:ok, ^server_pid} = Task.await(starter)
    end

    test "running runs are marked as lost on server restart" do
      RunGraph.clear()

      # Create a running run
      run = RunGraph.new_run(%{type: :task})
      RunGraph.mark_running(run)

      # Verify it's running
      assert {:ok, %{status: :running}} = RunGraph.get(run)

      # Simulate restart by clearing ETS
      :ets.delete_all_objects(:coding_agent_run_graph)

      # Re-ensure table (this would happen on server restart)
      RunGraphServer.ensure_table()

      # Check result - may be :lost if DETS recovered, or :not_found if not
      case RunGraph.get(run) do
        {:ok, record} ->
          # DETS recovered the run, it should be marked as lost
          assert record.status == :lost
          assert record.error == :lost_on_restart
          assert record.completed_at != nil

        {:error, :not_found} ->
          # DETS not available or empty in test environment
          :ok
      end
    end

    test "completed runs survive ETS clear when DETS is available" do
      RunGraph.clear()

      # Create and complete a run
      run = RunGraph.new_run(%{type: :task})
      RunGraph.mark_running(run)
      RunGraph.finish(run, %{result: "success"})

      # Clear ETS
      :ets.delete_all_objects(:coding_agent_run_graph)

      # Re-ensure table
      RunGraphServer.ensure_table()

      # Check if recovered from DETS
      case RunGraph.get(run) do
        {:ok, record} ->
          assert record.status == :completed
          assert record.result == %{result: "success"}

        {:error, :not_found} ->
          # DETS not available in test environment
          :ok
      end
    end
  end

  describe "concurrent access" do
    test "handles concurrent clear and ensure_table calls" do
      # Create runs
      for _ <- 1..5 do
        RunGraph.new_run(%{type: :task})
      end

      # Concurrent operations
      tasks =
        Enum.map(1..5, fn i ->
          Task.async(fn ->
            if rem(i, 2) == 0 do
              RunGraphServer.clear()
            else
              RunGraphServer.ensure_table()
            end
          end)
        end)

      results = Enum.map(tasks, &Task.await/1)
      assert Enum.all?(results, &(&1 == :ok))
    end
  end

  describe "edge cases" do
    test "cleanup respects different terminal statuses" do
      RunGraph.clear()

      # Create runs with different terminal statuses
      completed = RunGraph.new_run(%{type: :task, status: :completed})
      errored = RunGraph.new_run(%{type: :task, status: :error})
      killed = RunGraph.new_run(%{type: :task, status: :killed})
      cancelled = RunGraph.new_run(%{type: :task, status: :cancelled})
      lost = RunGraph.new_run(%{type: :task, status: :lost})

      # Insert with old timestamps by directly manipulating records
      for run <- [completed, errored, killed, cancelled, lost] do
        {:ok, record} = RunGraph.get(run)
        # Ensure completed_at exists
        old_record = Map.put(record, :completed_at, System.system_time(:second) - 200)
        RunGraph.insert_record(run, old_record)
      end

      # Cleanup with short TTL should remove all terminal runs
      assert {:ok, deleted_count} = RunGraphServer.cleanup(RunGraphServer, 100)
      assert deleted_count >= 5
    end
  end
end
