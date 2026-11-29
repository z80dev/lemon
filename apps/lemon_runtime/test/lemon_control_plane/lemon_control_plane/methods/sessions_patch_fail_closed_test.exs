defmodule LemonControlPlane.Methods.SessionsPatchFailClosedTest do
  # Swaps the default Store's backend, so it cannot run beside other tests.
  use ExUnit.Case, async: false

  alias LemonControlPlane.Methods.SessionsPatch
  alias LemonCore.PolicyStore
  alias LemonRuntime.CoreDB

  setup do
    session_key = "agent:test:main:patch-#{System.unique_integer([:positive])}"
    :ok = PolicyStore.put_session(session_key, %{tool_policy: %{deny: ["bash"]}, model: "m1"})

    on_exit(fn ->
      CoreDB.clear_test_hook()
      PolicyStore.delete_session(session_key)
    end)

    %{session_key: session_key}
  end

  test "an unreadable session policy rejects the patch instead of erasing its tool policy",
       ctx do
    CoreDB.put_test_hook(fn
      op, %{sql: sql} when op in [:query_one, :query_all] ->
        if String.contains?(sql, "FROM policies"), do: {:error, :boom}, else: :passthrough

      _op, _meta ->
        :passthrough
    end)

    assert {:error, _reason} =
             SessionsPatch.handle(%{"sessionKey" => ctx.session_key, "model" => "m2"}, %{
               auth: %{role: :operator}
             })

    CoreDB.clear_test_hook()

    assert {:ok, %{tool_policy: %{deny: ["bash"]}, model: "m1"}} =
             PolicyStore.fetch_session(ctx.session_key)
  end

  test "a policy write with an unknown outcome is reported as unknown, never success", ctx do
    writes = :atomics.new(1, [])

    CoreDB.put_test_hook(fn
      :transaction, _meta ->
        :atomics.add(writes, 1, 1)
        :timeout

      :exec, %{sql: sql} ->
        if String.contains?(sql, "policies") do
          :atomics.add(writes, 1, 1)
          :timeout
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)

    result =
      SessionsPatch.handle(
        %{"sessionKey" => ctx.session_key, "model" => "restricted-model"},
        %{auth: %{role: :operator}}
      )

    CoreDB.clear_test_hook()

    assert {:error,
            {:unavailable, _message,
             %{"code" => "SESSION_PATCH_OUTCOME_UNKNOWN", "retrySafe" => false}}} = result

    # Never retried automatically: exactly one write was attempted.
    assert :atomics.get(writes, 1) == 1
  end
end
