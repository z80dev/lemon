defmodule LemonRouter.Application do
  @moduledoc false

  require Logger

  @default_run_process_limit 500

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
    children =
      [
        # Owns drain admission before any queues or runs can start.
        LemonRouter.RestartCarryover,
        # Agent profiles configuration
        LemonRouter.AgentProfiles,
        LemonCore.Supervision.subtree(LemonRouter.CoalescingSupervisor, [
          {Registry, keys: :unique, name: LemonRouter.CoalescerRegistry},
          {DynamicSupervisor, strategy: :one_for_one, name: LemonRouter.CoalescerSupervisor}
        ]),
        LemonCore.Supervision.subtree(LemonRouter.ToolStatusTree, [
          {Registry, keys: :unique, name: LemonRouter.ToolStatusRegistry},
          {DynamicSupervisor, strategy: :one_for_one, name: LemonRouter.ToolStatusSupervisor}
        ]),
        LemonCore.Supervision.subtree(LemonRouter.AsyncTaskSurfaceTree, [
          {Registry, keys: :unique, name: LemonRouter.AsyncTaskSurfaceRegistry},
          {DynamicSupervisor,
           strategy: :one_for_one, name: LemonRouter.AsyncTaskSurfaceSupervisor}
        ]),
        # Router-owned adaptive routing feedback store; opens SQLite lazily.
        LemonRouter.RoutingFeedbackStore,
        # Owners of session lifecycle operations and their fence reconcile checks.
        LemonCore.TaskSupervisor.child_spec(name: LemonRouter.LifecycleTaskSupervisor),
        # Admission work kept off the orchestrator mailbox: native follow-up
        # issuer callbacks and durable receipt compaction.
        LemonCore.TaskSupervisor.child_spec(name: LemonRouter.AdmissionTaskSupervisor),
        LemonCore.Supervision.subtree(LemonRouter.ConversationSupervisor, [
          {Registry, keys: :unique, name: LemonRouter.RunRegistry},
          {Registry, keys: :unique, name: LemonRouter.SessionRegistry},
          {Registry,
           keys: :unique,
           name: LemonRouter.ConversationRegistry,
           meta: [admission_epoch: :crypto.strong_rand_bytes(16)]},
          # A lost permit authority or claim registry restarts every later
          # child, so runs holding permits stop before new work is admitted.
          {Registry, keys: :unique, name: LemonRouter.EngineSessionRegistry},
          LemonRouter.Slots,
          {DynamicSupervisor,
           strategy: :one_for_one,
           name: LemonRouter.RunSupervisor,
           max_children: run_process_limit()},
          {DynamicSupervisor,
           strategy: :one_for_one, name: LemonRouter.SessionCoordinatorSupervisor},
          LemonRouter.RunCountTracker,
          LemonRouter.RunOrchestrator,
          LemonRouter.AgentMessaging,
          # Replay only after registries, run/coordinator supervisors and admission.
          LemonRouter.RestartCarryover.Replayer
        ])
      ] ++ maybe_health_server_child()

    opts = [strategy: :one_for_one, name: LemonRouter.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        configure_router_bridge()
        :ok = LemonCore.AgentMessaging.configure(LemonRouter.AgentMessaging)
        :ok = LemonCore.Drain.register(:router, LemonRouter.RestartCarryover, order: 50)

        :ok =
          LemonCore.SessionLifecycle.Participant.register(:router, LemonRouter.SessionParticipant,
            operations: [:delete, :reset]
          )

        {:ok, pid}

      other ->
        other
    end
  end

  defp maybe_health_server_child do
    if health_enabled?() do
      [health_server_child_spec()]
    else
      []
    end
  end

  defp health_server_child_spec do
    port = Application.get_env(:lemon_router, :health_port, default_health_port())
    ip = Application.get_env(:lemon_router, :health_ip, :loopback)

    %{
      id: LemonRouter.Health.Server,
      start:
        {Bandit, :start_link,
         [[plug: LemonRouter.Health.Router, ip: ip, port: port, scheme: :http]]},
      type: :supervisor
    }
  end

  defp health_enabled? do
    Application.get_env(:lemon_router, :health_enabled, true)
  end

  defp configure_router_bridge do
    # Configure only after router processes are started to avoid startup-order races.
    case LemonCore.RouterBridge.configure_guarded(
           run_orchestrator: LemonRouter.RunOrchestrator,
           router: LemonRouter.Router
         ) do
      :ok ->
        :ok

      {:error, {:already_configured, key, existing, incoming}} ->
        Logger.warning(
          "RouterBridge already configured for #{inspect(key)} with #{inspect(existing)}; keeping existing value and ignoring #{inspect(incoming)}"
        )

      {:error, reason} ->
        Logger.warning("RouterBridge guarded configure failed: #{inspect(reason)}")
    end
  end

  defp run_process_limit do
    case Application.get_env(:lemon_router, :run_process_limit, @default_run_process_limit) do
      :infinity ->
        :infinity

      value when is_integer(value) and value > 0 ->
        value

      _ ->
        @default_run_process_limit
    end
  end

  defp default_health_port do
    if Code.ensure_loaded?(Mix) and Mix.env() == :test do
      0
    else
      4043
    end
  end
end
