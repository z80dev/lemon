defmodule LemonRouter.ReceiptDurabilityTest do
  use ExUnit.Case, async: false

  alias LemonRouter.{RunOrchestrator, RunReceiptStore}
  alias LemonRuntime.DB

  test "receipt writes use durable commits; receipt and presence reads never checkpoint" do
    owner = self()
    db_pid = Process.whereis(DB)
    assert is_pid(db_pid)
    on_exit(fn -> RunReceiptStore.delete("run_receipt_durable") end)

    :erlang.trace(db_pid, true, [:receive])

    try do
      receipt = %{
        run_id: "run_receipt_durable",
        session_key: "agent:receipt:durable",
        state: :accepted,
        effective_mode: :new_run,
        target_run_id: "run_receipt_durable"
      }

      assert :ok = RunReceiptStore.put(receipt)
      events = drain_db_ops()
      assert :write_durable in events
      refute :sync in events

      for _ <- 1..10 do
        assert {:ok, %{run_id: "run_receipt_durable"}} = RunReceiptStore.fetch(receipt.run_id)

        assert {:ok, %{admissions: _, receipts: %{"run_receipt_durable" => _}}} =
                 RunOrchestrator.presence_snapshot()

        read_events = drain_db_ops()
        refute :sync in read_events
        refute :write_durable in read_events
      end

      assert :ok = DB.sync()
      assert :sync in drain_db_ops()
      _ = owner
    after
      :erlang.trace(db_pid, false, [:receive])
    end
  end

  defp drain_db_ops(acc \\ []) do
    receive do
      {:trace, _pid, :receive, {:"$gen_call", _from, {:write_durable, _fun}}} ->
        drain_db_ops([:write_durable | acc])

      {:trace, _pid, :receive, {:"$gen_call", _from, :sync}} ->
        drain_db_ops([:sync | acc])

      {:trace, _pid, :receive, _other} ->
        drain_db_ops(acc)
    after
      20 -> Enum.reverse(acc)
    end
  end
end
