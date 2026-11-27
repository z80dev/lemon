defmodule LemonRouter.HealthTest do
  use ExUnit.Case, async: false

  setup do
    {:ok, _} = Application.ensure_all_started(:lemon_runtime)

    on_exit(fn ->
      Application.delete_env(:lemon_router, :health_checks)
    end)

    :ok
  end

  test "healthy?/0 and status/0 report ok when built-in checks pass" do
    assert LemonRouter.Health.healthy?() == true

    status = LemonRouter.Health.status()
    assert status.ok == true
    assert status.app == "lemon_router"
    assert is_list(status.checks)
  end

  test "custom health check can mark router status unhealthy" do
    Application.put_env(:lemon_router, :health_checks, [
      {"forced_failure", fn -> {:error, :forced} end}
    ])

    status = LemonRouter.Health.status()
    assert status.ok == false

    assert Enum.any?(status.checks, fn check ->
             check.name == "forced_failure" and check.ok == false
           end)
  end
end
