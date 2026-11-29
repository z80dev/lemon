defmodule LemonCore.ExecApprovalRetentionTest do
  @moduledoc """
  Owner-indexed expiry and terminal receipt retention (#694).
  """
  use ExUnit.Case, async: false

  alias LemonCore.{ExecApprovals, ExecApprovalStore, Sqlite}
  alias LemonRuntime.{CoreDB, DB}

  setup do
    LemonCore.Bus.subscribe("exec_approvals")
    clear()

    on_exit(fn ->
      Application.delete_env(:lemon_core, :exec_approval_receipt_retention_ms)
      clear()
    end)

    :ok
  end

  test "run end reads only that run's approvals, not 10k unrelated terminal rows" do
    now = System.system_time(:millisecond)

    :ok =
      DB.transaction(fn conn ->
        Enum.each(1..10_000, fn i ->
          id = "unrelated-#{i}"

          record =
            ExecApprovalStore.terminal_record(%{
              approval_id: id,
              session_key: "agent:test:other",
              run_id: "run-other-#{i}",
              decision: :deny,
              outcome: :denied,
              resolved_at_ms: 1,
              pending_hash: "digest"
            })

          :ok =
            Sqlite.exec(
              conn,
              """
              INSERT INTO exec_approvals_pending
                (approval_id, owner_key, session_key, status, record_json, version, updated_at_ms, expires_at_ms)
              VALUES (?1, NULL, ?2, 'terminal', ?3, 1, ?4, ?5)
              """,
              [id, "agent:test:other", CoreDB.encode_json!(record), now, record.expires_at]
            )
        end)

        :ok
      end)

    {task, id} = request("owner-indexed", "run-owner-indexed", "session-owner-indexed")

    calls =
      db_calls(fn ->
        assert {:ok, 1} = ExecApprovals.expire_owner({:run, "run-owner-indexed"})
      end)

    refute Enum.any?(calls, fn
             {:query_all, sql, _params} ->
               String.contains?(sql, "exec_approvals_pending") and
                 not String.contains?(sql, "WHERE")

             _ ->
               false
           end)

    # Index read, record read, expiry CAS, index cleanup: independent of table size.
    assert length(calls) <= 10
    assert {:ok, :denied} = Task.await(task)
    assert {:error, :expired} = ExecApprovals.resolve(id, :approve_once)
    assert {:ok, []} = ExecApprovalStore.fetch_owner_index({:run, "run-owner-indexed"})

    # The session index no longer lists the expired approval either way.
    assert {:ok, 0} = ExecApprovals.expire_owner({:session, "session-owner-indexed"})
    assert {:ok, []} = ExecApprovalStore.fetch_owner_index({:session, "session-owner-indexed"})
  end

  test "terminal receipts are swept after retention and the tables stay bounded across a run loop" do
    Application.put_env(:lemon_core, :exec_approval_receipt_retention_ms, 1)
    {:ok, before_rows} = ExecApprovalStore.fetch_records()
    before = length(before_rows)

    ids =
      for i <- 1..25 do
        {task, id} = request("loop-#{i}", "run-loop", "session-loop")
        assert {:ok, %{outcome: :denied}} = ExecApprovals.resolve(id, :deny)
        assert {:ok, :denied} = Task.await(task)
        id
      end

    # Resolution already removed the IDs from both owner indexes.
    assert {:ok, []} = ExecApprovalStore.fetch_owner_index({:run, "run-loop"})
    assert {:ok, []} = ExecApprovalStore.fetch_owner_index({:session, "session-loop"})
    assert {:ok, after_rows} = ExecApprovalStore.fetch_records()
    assert length(after_rows) == before + 25

    Process.sleep(5)
    :ok = DB.run_sweeps()

    assert {:ok, swept_rows} = ExecApprovalStore.fetch_records()
    assert length(swept_rows) == before

    for id <- ids do
      assert {:ok, nil} = ExecApprovalStore.fetch_record(id)
      assert {:error, :not_found} = ExecApprovals.resolve(id, :deny)
    end
  end

  test "pending requests are never swept" do
    Application.put_env(:lemon_core, :exec_approval_receipt_retention_ms, 1)
    {task, id} = request("unswept", "run-unswept", nil)

    Process.sleep(5)
    :ok = DB.run_sweeps()

    assert %{id: ^id} = ExecApprovalStore.get_pending(id)
    assert {:ok, 1} = ExecApprovals.expire_owner({:run, "run-unswept"})
    assert {:ok, :denied} = Task.await(task)
  end

  test "recovery stamps legacy terminal records so the sweep can remove them" do
    receipt = %{approval_id: "legacy-terminal", outcome: :denied, decision: :deny}
    :ok = ExecApprovalStore.put_pending("legacy-terminal", %{resolution: receipt})

    assert {:ok, _count} = ExecApprovals.reconcile_runtime()

    assert {:ok, %{resolution: ^receipt, expires_at: stamp}} =
             ExecApprovalStore.fetch_record("legacy-terminal")

    assert is_integer(stamp)
  end

  defp request(suffix, run_id, session_id) do
    id = "approval-#{suffix}-#{System.unique_integer([:positive])}"

    task =
      Task.async(fn ->
        ExecApprovals.request(%{
          approval_id: id,
          run_id: run_id,
          session_id: session_id,
          session_key: "agent:test:#{suffix}",
          agent_id: "test",
          tool: "bash",
          action: %{command: "ls"},
          expires_in_ms: :infinity
        })
      end)

    assert_receive %LemonCore.Event{type: :approval_requested, payload: %{approval_id: ^id}},
                   2_000

    {task, id}
  end

  defp db_calls(fun) do
    db = Process.whereis(DB)
    :erlang.trace(db, true, [:receive])

    try do
      fun.()
      DB.ping()
    after
      :erlang.trace(db, false, [:receive])
    end

    collect([])
  end

  defp collect(acc) do
    receive do
      {:trace, _pid, :receive, {:"$gen_call", _from, :ping}} ->
        collect(acc)

      {:trace, _pid, :receive, {:"$gen_call", _from, request}} when is_tuple(request) ->
        collect([request | acc])

      {:trace, _pid, :receive, _other} ->
        collect(acc)
    after
      50 -> Enum.reverse(acc)
    end
  end

  defp clear do
    ExecApprovalStore.clear_for_test()
  end
end
