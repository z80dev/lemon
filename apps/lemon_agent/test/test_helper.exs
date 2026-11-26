# By default, exclude integration tests that require external CLIs/services.
ExUnit.configure(exclude: [:integration])
ExUnit.start(capture_log: true)

Code.require_file("../../lemon_platform_test/test_support.exs", __DIR__)

# Compile and load support files
Code.require_file("support/mocks.ex", __DIR__)

# Start runtime-control helpers needed by node registry / usage ledger unit
# tests when lemon_agent's suite runs standalone (without :lemon_runtime).
for child <- [LemonCore.SessionActivity, LemonAgent.NodeRegistry, LemonAgent.UsageLedger] do
  case Supervisor.start_child(LemonAgent.Supervisor, child) do
    {:ok, _pid} -> :ok
    {:error, {:already_started, _pid}} -> :ok
    {:error, :already_present} -> :ok
  end
end
