defmodule LemonRouter.TestHelper do
  @moduledoc false

  def snapshot do
    %{
      router: Application.fetch_env(:lemon_router, :router),
      run_orchestrator: Application.fetch_env(:lemon_router, :run_orchestrator)
    }
  end

  def configure(opts, _config_opts \\ []) when is_list(opts) do
    if Keyword.has_key?(opts, :router),
      do: Application.put_env(:lemon_router, :router, Keyword.get(opts, :router))

    if Keyword.has_key?(opts, :run_orchestrator),
      do:
        Application.put_env(
          :lemon_router,
          :run_orchestrator,
          Keyword.get(opts, :run_orchestrator)
        )

    :ok
  end

  def clear do
    Application.put_env(:lemon_router, :router, nil)
    Application.put_env(:lemon_router, :run_orchestrator, nil)
    :ok
  end

  def restore(%{router: router, run_orchestrator: orchestrator}) do
    restore_key(:router, router)
    restore_key(:run_orchestrator, orchestrator)
    :ok
  end

  defp restore_key(key, {:ok, value}), do: Application.put_env(:lemon_router, key, value)
  defp restore_key(key, :error), do: Application.delete_env(:lemon_router, key)
end
