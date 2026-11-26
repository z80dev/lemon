defmodule LemonGateway.Test.AppIsolation do
  @moduledoc false

  @compile {:no_warn_undefined, LemonPlatformTest.AppRestart}

  import ExUnit.Assertions
  import ExUnit.Callbacks

  def isolate_gateway(keys, opts \\ []) do
    # ExUnit runs these in reverse registration order: verify after restoration.
    on_exit(fn ->
      assert List.keymember?(Application.started_applications(), :lemon_runtime, 0)
    end)

    env = [
      app_env: [{:lemon_core, :gateway_test_config} | Enum.map(keys, &{:lemon_gateway, &1})],
      system_env: Keyword.get(opts, :system_env, [])
    ]

    LemonPlatformTest.AppRestart.setup_app_restart([:lemon_runtime], env)
  end
end
