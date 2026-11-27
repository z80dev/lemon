defmodule CodingAgent.ProcessStoreServerTest do
  @moduledoc """
  Tests for the ProcessStoreServer GenServer.

  Custom server names still share the production ETS name. These non-async
  fixtures temporarily stop only the canonical supervised store, use a fresh
  private SQLite file, then close the fixture before restoring that child.
  """
  use ExUnit.Case, async: false

  alias CodingAgent.{ProcessStoreServer, StoreCodec}
  alias LemonCore.Sqlite

  setup do
    name = :"process_store_server_test_#{System.unique_integer([:positive])}"

    tmp_dir =
      Path.join(System.tmp_dir!(), "process_store_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    db_path = Path.join(tmp_dir, "test.sqlite3")
    canonical_running? = is_pid(Process.whereis(ProcessStoreServer))

    on_exit(fn ->
      try do
        File.rm_rf!(tmp_dir)
      after
        if canonical_running? do
          assert {:ok, _pid} =
                   Supervisor.restart_child(CodingAgent.ProcessSupervisor, ProcessStoreServer)
        end
      end
    end)

    if canonical_running? do
      assert :ok = Supervisor.terminate_child(CodingAgent.ProcessSupervisor, ProcessStoreServer)
    end

    assert :ets.whereis(:coding_agent_processes) == :undefined

    {:ok, name: name, tmp_dir: tmp_dir, db_path: db_path}
  end

  test "restored unwitnessed lost rows do not consume managed admission", %{
    name: name,
    db_path: path
  } do
    now = System.system_time(:second)
    fingerprint = :crypto.hash(:sha256, "managed-reservation")
    deadline = System.system_time(:millisecond) + 60_000

    seed_processes!(path, [
      {"legacy-running", %{id: "legacy-running", status: :running, inserted_at: now}, []},
      {"unmanaged-lost",
       %{id: "unmanaged-lost", status: :lost, capacity_held: true, inserted_at: now}, []},
      {"managed-held",
       %{
         id: "managed-held",
         status: :running,
         owner: "owner",
         launch_fingerprint: fingerprint,
         capacity_held: true,
         termination_confirmed: false,
         inserted_at: now
       }, []}
    ])

    pid = start_server!(name, path, background_process_limit: 1)
    assert %{occupied: 1, unknown: 1, active: 0} = GenServer.call(pid, :background_counts)

    assert [{"legacy-running", %{status: :lost}, []}] =
             :ets.lookup(:coding_agent_processes, "legacy-running")

    assert :new =
             GenServer.call(
               pid,
               {:register_launch, "next", "owner", fingerprint, deadline, self()}
             )

    assert {:error, :capacity_full} =
             GenServer.call(pid, {:claim_launch, "next", "owner", fingerprint})

    assert :ok =
             GenServer.call(pid, {:confirm_termination, "managed-held", :external_confirmed})

    assert :ok = GenServer.call(pid, {:claim_launch, "next", "owner", fingerprint})
    assert %{occupied: 1} = GenServer.call(pid, :background_counts)
  end

  test "losing an unwitnessed legacy owner releases its charge and wakes admission", %{
    name: name,
    db_path: path
  } do
    id = "legacy-live-owner"
    test = self()

    {owner, monitor} =
      spawn_monitor(fn ->
        {:ok, _} = Registry.register(CodingAgent.ProcessRegistry, id, nil)
        send(test, :legacy_owner_registered)

        receive do
          :finish -> :ok
        end
      end)

    on_exit(fn -> Process.exit(owner, :kill) end)
    assert_receive :legacy_owner_registered

    seed_processes!(path, [
      {id, %{id: id, status: :running, inserted_at: System.system_time(:second)}, []}
    ])

    pid = start_server!(name, path, background_process_limit: 1)
    assert %{occupied: 1, active: 1} = GenServer.call(pid, :background_counts)
    assert :ok = GenServer.call(pid, {:subscribe_capacity, self()})
    send(owner, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}
    assert_receive :background_capacity_changed
    assert %{occupied: 0, active: 0} = GenServer.call(pid, :background_counts)
    assert GenServer.call(pid, :background_capacity_available)
  end

  test "restart marks a flushed running tail lost without losing capture metadata", %{
    db_path: db_path
  } do
    name = ProcessStoreServer
    id = "flushed-tail"
    path = Path.join(Path.dirname(db_path), "output.log")
    File.write!(path, "head")

    output = %{
      received_bytes: 12,
      retained_bytes: 6,
      discarded_bytes: 6,
      artifact_bytes: 4,
      artifact_discarded_bytes: 8,
      artifact_truncated: true
    }

    {:ok, first} = ProcessStoreServer.start_link(name: name, db_path: db_path)

    CodingAgent.ProcessStore.new_process(%{
      id: id,
      status: :running,
      command: "test",
      full_output_path: path
    })

    :ok =
      CodingAgent.ProcessStore.append_logs(id, ["cc", "dd"],
        keep: 2,
        total_lines: 4,
        output: output,
        partial_line: "",
        read_cursor: 0
      )

    GenServer.stop(first)

    {:ok, second} = ProcessStoreServer.start_link(name: name, db_path: db_path)

    try do
      assert [{^id, record, ["dd", "cc"]}] = :ets.lookup(:coding_agent_processes, id)
      assert record.status == :lost
      assert record.output == output
      assert record.full_output_path == path
      assert File.read!(path) == "head"
    after
      GenServer.stop(second)
    end
  end

  describe "start_link/1" do
    test "starts the server with a custom name", %{name: name, db_path: db_path} do
      assert {:ok, pid} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      assert is_pid(pid)
      assert Process.alive?(pid)
      GenServer.stop(pid)
    end

    test "returns existing pid when already started", %{name: name, db_path: db_path} do
      {:ok, pid1} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      assert {:ok, pid2} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      assert pid1 == pid2
      GenServer.stop(pid1)
    end
  end

  describe "table_name/0" do
    test "returns the ETS table name" do
      assert ProcessStoreServer.table_name() == :coding_agent_processes
    end
  end

  describe "ensure_table/1" do
    test "ensures ETS table is created", %{name: name, db_path: db_path} do
      {:ok, pid} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      assert :ok = ProcessStoreServer.ensure_table(pid)
      assert :ets.whereis(:coding_agent_processes) != :undefined
      GenServer.stop(pid)
    end
  end

  describe "cleanup/2" do
    test "removes expired processes", %{name: name, db_path: db_path} do
      {:ok, pid} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      ProcessStoreServer.ensure_table(pid)

      old_time = System.system_time(:second) - 1000
      record = %{status: :completed, completed_at: old_time, updated_at: old_time}

      :ok = GenServer.call(pid, {:insert_record, "test_proc_1", record, []})

      assert {:ok, deleted} = ProcessStoreServer.cleanup(pid, 60)
      assert deleted >= 1
      assert :ets.lookup(:coding_agent_processes, "test_proc_1") == []

      GenServer.stop(pid)
    end

    test "does not remove recent processes", %{name: name, db_path: db_path} do
      {:ok, pid} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      ProcessStoreServer.ensure_table(pid)

      recent_time = System.system_time(:second) - 10
      record = %{status: :completed, completed_at: recent_time, updated_at: recent_time}

      :ok = GenServer.call(pid, {:insert_record, "test_proc_2", record, []})

      assert {:ok, deleted} = ProcessStoreServer.cleanup(pid, 60)
      assert deleted == 0

      GenServer.stop(pid)
    end

    test "does not remove running processes", %{name: name, db_path: db_path} do
      {:ok, pid} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      ProcessStoreServer.ensure_table(pid)

      old_time = System.system_time(:second) - 1000
      record = %{status: :running, inserted_at: old_time}

      :ok = GenServer.call(pid, {:insert_record, "test_proc_3", record, []})

      assert {:ok, deleted} = ProcessStoreServer.cleanup(pid, 60)
      assert deleted == 0

      GenServer.stop(pid)
    end
  end

  describe "clear/1" do
    test "removes all processes from ETS", %{name: name, db_path: db_path} do
      {:ok, pid} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      ProcessStoreServer.ensure_table(pid)

      :ok = GenServer.call(pid, {:insert_record, "proc_1", %{status: :running}, []})
      :ok = GenServer.call(pid, {:insert_record, "proc_2", %{status: :completed}, []})

      assert :ok = ProcessStoreServer.clear(pid)
      assert :ets.info(:coding_agent_processes, :size) == 0

      GenServer.stop(pid)
    end
  end

  describe "storage_status/1" do
    test "returns status info for initialized SQLite storage", %{name: name, db_path: db_path} do
      {:ok, pid} = ProcessStoreServer.start_link(name: name, db_path: db_path)
      ProcessStoreServer.ensure_table(pid)

      status = ProcessStoreServer.storage_status(pid)
      assert is_map(status)
      assert status.info == %{backend: :sqlite, status: :open, path: db_path}

      GenServer.stop(pid)
    end
  end

  describe "late SQLite load" do
    test "late read-only storage recovery restores capacity before admission", %{
      name: name,
      db_path: db_path,
      tmp_dir: tmp_dir
    } do
      File.chmod!(tmp_dir, 0o700)
      owner = "late-open-owner"
      held = "late-open-held"
      pending = "late-open-pending"
      fingerprint = :crypto.hash(:sha256, "late-open-command")
      deadline = System.system_time(:millisecond) + 60_000
      pid = start_server!(name, db_path, background_process_limit: 1)

      assert :new =
               GenServer.call(pid, {:register_launch, held, owner, fingerprint, deadline, self()})

      assert :ok = GenServer.call(pid, {:claim_launch, held, owner, fingerprint})
      GenServer.stop(pid)

      File.chmod!(db_path, 0o400)

      recovered =
        start_server!(name, db_path, background_process_limit: 1, storage_unavailable: true)

      assert %{state: %{storage_initialized: false, loaded_from_storage: false}} =
               ProcessStoreServer.storage_status(recovered)

      File.chmod!(db_path, 0o600)

      assert :new =
               GenServer.call(
                 recovered,
                 {:register_launch, pending, owner, fingerprint, deadline, self()}
               )

      assert {:ok, %{identity: ^held, classification: :outcome_unknown, status: :lost}} =
               GenServer.call(recovered, {:launch_receipt, held, owner})

      assert {:error, :not_found} =
               GenServer.call(recovered, {:launch_receipt, held, owner <> "-foreign"})

      assert {:error, :capacity_full} =
               GenServer.call(recovered, {:claim_launch, pending, owner, fingerprint})

      refute GenServer.call(recovered, :background_capacity_available)

      assert %{occupied: 1, unknown: 1, queued: 1, limit: 1} =
               GenServer.call(recovered, :background_counts)

      # Reopening and repeated ensures must neither reset nor double charge the
      # held slot, and must retain this server's still-live pending admission.
      :sys.replace_state(recovered, fn state ->
        :ok = Sqlite.close(state.private_conn)
        %{state | private_conn: nil}
      end)

      assert :ok = ProcessStoreServer.ensure_table(recovered)
      assert :ok = ProcessStoreServer.ensure_table(recovered)

      assert {:error, :capacity_full} =
               GenServer.call(recovered, {:claim_launch, pending, owner, fingerprint})

      assert %{occupied: 1, unknown: 1, queued: 1} =
               GenServer.call(recovered, :background_counts)

      assert :ok = GenServer.call(recovered, {:confirm_termination, held, :external_confirmed})
      assert :ok = GenServer.call(recovered, {:confirm_termination, held, :external_confirmed})
      assert :ok = GenServer.call(recovered, {:claim_launch, pending, owner, fingerprint})
      refute GenServer.call(recovered, :background_capacity_available)

      GenServer.stop(recovered)
      restarted = start_server!(name, db_path, background_process_limit: 1)
      assert %{occupied: 1, unknown: 2} = GenServer.call(restarted, :background_counts)
      refute GenServer.call(restarted, :background_capacity_available)
    end

    test "late load rebinds a surviving launch owner exactly once", %{
      name: name,
      db_path: db_path
    } do
      id = "late-live-owner"
      owner = "late-live-session"
      fingerprint = :crypto.hash(:sha256, id)
      deadline = System.system_time(:millisecond) + 60_000
      parent = self()

      live =
        spawn(fn ->
          {:ok, _} = Registry.register(CodingAgent.ProcessRegistry, id, nil)
          send(parent, :owner_registered)

          receive do
            {:claim, server} ->
              send(
                parent,
                {:owner_claimed, GenServer.call(server, {:claim_launch, id, owner, fingerprint})}
              )
          end

          receive do: (:stop -> :ok)
        end)

      on_exit(fn -> Process.exit(live, :kill) end)
      assert_receive :owner_registered
      pid = start_server!(name, db_path, background_process_limit: 1)

      assert :new =
               GenServer.call(pid, {:register_launch, id, owner, fingerprint, deadline, self()})

      send(live, {:claim, pid})
      assert_receive {:owner_claimed, :ok}
      GenServer.stop(pid)
      File.chmod!(db_path, 0o400)

      recovered =
        start_server!(name, db_path, background_process_limit: 1, storage_unavailable: true)

      assert %{state: %{storage_initialized: false}} =
               ProcessStoreServer.storage_status(recovered)

      File.chmod!(db_path, 0o600)

      assert :ok = ProcessStoreServer.ensure_table(recovered)

      :sys.replace_state(recovered, fn state ->
        :ok = Sqlite.close(state.private_conn)
        %{state | private_conn: nil}
      end)

      assert :ok = ProcessStoreServer.ensure_table(recovered)
      assert :ok = ProcessStoreServer.ensure_table(recovered)

      assert :ok = GenServer.call(recovered, {:subscribe_capacity, self()})
      send(live, :stop)
      assert_receive {:background_launch_classified, ^id, :outcome_unknown}

      assert {:ok, %{identity: ^id, status: :lost, classification: :outcome_unknown}} =
               GenServer.call(recovered, {:launch_receipt, id, owner})

      refute GenServer.call(recovered, :background_capacity_available)
      state = ProcessStoreServer.storage_status(recovered).state
      assert state.live_ref_index == %{}
      assert state.live_identity_index == %{}
    end
  end

  defp seed_processes!(path, rows) do
    assert {:ok, conn} = Sqlite.open(path)

    try do
      assert :ok = Sqlite.exec(conn, "PRAGMA journal_mode=DELETE")
      assert :ok = Sqlite.exec(conn, ProcessStoreServer.private_schema_sql())
      now_ms = System.system_time(:millisecond)

      Enum.each(rows, fn {id, record, logs} ->
        assert :ok =
                 Sqlite.exec(
                   conn,
                   """
                   INSERT INTO coding_processes (
                     process_id, owner_key, status, record_json, logs_json,
                     created_at_ms, updated_at_ms, expires_at_ms
                   ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, NULL)
                   """,
                   [
                     id,
                     record[:owner],
                     StoreCodec.status_string(record[:status], "queued"),
                     StoreCodec.encode!(record),
                     StoreCodec.encode!(logs),
                     now_ms,
                     now_ms
                   ]
                 )
      end)
    after
      assert :ok = Sqlite.close(conn)
    end
  end

  defp start_server!(name, db_path, opts) do
    assert {:ok, pid} =
             ProcessStoreServer.start_link(Keyword.merge(opts, name: name, db_path: db_path))

    Process.unlink(pid)

    on_exit({:store_server, pid}, fn ->
      ref = Process.monitor(pid)

      try do
        GenServer.stop(pid)
      catch
        :exit, {:noproc, _} -> :ok
      end

      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end)

    unless Keyword.get(opts, :storage_unavailable, false) do
      assert :ok = ProcessStoreServer.ensure_table(pid)
      assert :ets.info(:coding_agent_processes, :owner) == pid
      status = ProcessStoreServer.storage_status(pid)
      assert status.info == %{backend: :sqlite, status: :open, path: db_path}
    end

    pid
  end
end
