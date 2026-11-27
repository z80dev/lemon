defmodule CodingAgent.TaskStoreServerTest do
  @moduledoc """
  Tests for the TaskStoreServer module.

  TaskStoreServer is a GenServer that owns the TaskStore ETS table
  and manages SQLite persistence via `LemonRuntime.DB`.
  """

  use ExUnit.Case, async: false

  alias CodingAgent.TaskStoreServer

  setup do
    TaskStoreServer.clear()
    :ok
  end

  describe "start_link/1" do
    test "handles already_started gracefully" do
      assert {:ok, pid1} = TaskStoreServer.start_link()
      assert {:ok, pid2} = TaskStoreServer.start_link()
      assert pid1 == pid2
    end
  end

  describe "cleanup/2" do
    test "removes expired tasks" do
      assert {:ok, pid} = TaskStoreServer.start_link()

      old_task = %{
        id: "old_task",
        status: :completed,
        completed_at: System.system_time(:second) - 100_000
      }

      TaskStoreServer.insert_record("old_task", old_task, [], pid)

      assert {:ok, deleted} = TaskStoreServer.cleanup(pid, 86_400)
      assert deleted == 1
    end

    test "does not remove recent tasks" do
      assert {:ok, pid} = TaskStoreServer.start_link()

      table = TaskStoreServer.table_name()

      recent_task = %{
        id: "recent_task",
        status: :completed,
        completed_at: System.system_time(:second)
      }

      TaskStoreServer.insert_record("recent_task", recent_task, [], pid)

      assert {:ok, 0} = TaskStoreServer.cleanup(pid, 86_400)
      assert :ets.lookup(table, "recent_task") != []
    end

    test "does not remove running tasks" do
      assert {:ok, pid} = TaskStoreServer.start_link()

      running_task = %{
        id: "running_task",
        status: :running,
        inserted_at: System.system_time(:second) - 100_000
      }

      TaskStoreServer.insert_record("running_task", running_task, [], pid)

      assert {:ok, 0} = TaskStoreServer.cleanup(pid, 86_400)
    end
  end

  describe "clear/1" do
    test "removes all tasks from ETS" do
      assert {:ok, pid} = TaskStoreServer.start_link()

      table = TaskStoreServer.table_name()
      TaskStoreServer.insert_record("task1", %{id: "task1"}, [], pid)
      TaskStoreServer.insert_record("task2", %{id: "task2"}, [], pid)

      assert :ok = TaskStoreServer.clear(pid)
      assert :ets.tab2list(table) == []
    end
  end
end
