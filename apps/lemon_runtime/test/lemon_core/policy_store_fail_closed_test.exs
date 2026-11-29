defmodule LemonCore.PolicyStoreFailClosedTest do
  # Swaps the default Store's backend, so it cannot share the store with other
  # tests running concurrently.
  use ExUnit.Case, async: false

  alias LemonCore.PolicyStore
  alias LemonRuntime.CoreDB

  defp set_policy_fault(fault) do
    CoreDB.put_test_hook(fn
      op, %{sql: sql} when op in [:query_one, :query_all] ->
        if String.contains?(sql, "FROM policies") do
          case fault do
            :error -> {:error, :boom}
            {:stall, ms} -> {:in_db, fn _conn -> Process.sleep(ms) end}
          end
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:lemon_runtime)
    id = "fail-closed-#{System.unique_integer([:positive])}"
    :ok = PolicyStore.put_session(id, %{tool_policy: %{deny: ["bash"]}})

    on_exit(fn ->
      CoreDB.clear_test_hook()
      PolicyStore.delete_session(id)
    end)

    %{id: id}
  end

  test "strict reads distinguish a confirmed absent policy from a stored one", %{id: id} do
    assert {:ok, %{tool_policy: %{deny: ["bash"]}}} = PolicyStore.fetch_session(id)
    assert {:ok, nil} = PolicyStore.fetch_session(id <> "-absent")
  end

  test "a backend error is store_unavailable, never an absent policy", %{id: id} do
    set_policy_fault(:error)

    assert PolicyStore.fetch_session(id) == {:error, :store_unavailable}
  end

  @tag timeout: 30_000
  test "a Store call timeout is store_unavailable, never an absent policy", %{id: id} do
    set_policy_fault({:stall, 5_500})

    assert PolicyStore.fetch_session(id) == {:error, :store_unavailable}
  end

  test "session deletion never discards a policy whose snapshot could not be read", %{id: id} do
    set_policy_fault(:error)

    assert {:error, _reason} =
             LemonCore.TestSupport.SessionCleanup.delete(id,
               canonical_verify_fun: fn _key -> {:error, :forced_verification_failure} end
             )

    CoreDB.clear_test_hook()
    assert {:ok, %{tool_policy: %{deny: ["bash"]}}} = PolicyStore.fetch_session(id)
  end

  test "the lenient readers are gone, so no caller can collapse a failure into nil" do
    Code.ensure_loaded!(PolicyStore)

    for fun <- [:get_session] do
      refute function_exported?(PolicyStore, fun, 1),
             "PolicyStore.#{fun} still collapses read failures into an absent policy"
    end
  end
end
