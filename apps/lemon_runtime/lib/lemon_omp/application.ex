defmodule LemonOmp.Application do
  @moduledoc false

  require Logger

  @tools [{:omp, LemonOmp.Tools.Omp}]

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  def start_link(_opts \\ []) do
    start(:normal, [])
  end

  def start(_type, _args) do
    # The manager starts first so it outlives the sessions on shutdown: the
    # session supervisor stops every omp process (publishing its exit) while
    # the snapshot table still exists.
    children = [
      LemonCore.TaskSupervisor.child_spec(name: LemonOmp.TaskSupervisor),
      LemonOmp.Manager,
      LemonOmp.Models,
      {DynamicSupervisor, name: LemonOmp.SessionSupervisor, strategy: :one_for_one}
    ]

    with {:ok, pid} <-
           Supervisor.start_link(children, strategy: :rest_for_one, name: LemonOmp.Supervisor) do
      register_tools()
      {:ok, pid}
    end
  end

  # The coding product must not name this app, so the `omp` tool contributes
  # itself through the platform registry. It registers even when omp is not
  # installed; the tool then answers with a normal "not installed" result.
  defp register_tools do
    if Code.ensure_loaded?(LemonAgent.ToolRegistry) do
      Enum.each(@tools, fn {name, module} ->
        # Construction is schema-only; every local launch uses NativeProcess.
        # Session still fences the independently owned work of a running delegate.
        LemonAgent.ToolRegistry.register(name, module, native_process_ownership: :managed)
      end)
    end

    :ok
  rescue
    error ->
      Logger.debug("omp: tool not registered: #{inspect(error)}")
      :ok
  end
end
