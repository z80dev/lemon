defmodule LemonGateway.Application do
  @moduledoc """
  OTP application for LemonGateway, an opt-in ingress satellite.

  `LemonRouter.RunProcess` owns execution, permits and the executor. Gateway
  starts its webhook, SMS and voice ingress only when `[gateway.ingress] enabled`
  is true, along with the voice task supervisor and optional health listener.
  Otherwise it starts an empty supervisor and opens no listener. Settings are
  read live through `LemonCore.GatewayConfig`.
  """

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
      if gateway_ingress_enabled?() do
        # Bounded owner for voice-call LLM/TTS operations (#588).
        [
          {LemonCore.TaskSupervisor, name: LemonGateway.TaskSupervisor},
          LemonGateway.IngressSupervisor
        ]
      else
        []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: LemonGateway.Supervisor)
  end

  defp gateway_ingress_enabled? do
    ingress = LemonCore.GatewayConfig.get(:ingress)
    LemonCore.GatewayConfig.fetch(ingress, :enabled, false) == true
  end
end
