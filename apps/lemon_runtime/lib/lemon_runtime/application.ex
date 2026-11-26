defmodule LemonRuntime.Application do
  @moduledoc """
  OTP application for `lemon_runtime`.

  Starts all consolidated product runtime subsystems in their canonical boot
  order:

      LemonBrowser -> LemonMedia -> LemonLsp -> LemonOmp -> LemonSkills ->
      CodingAgent -> LemonGateway -> LemonRouter -> LemonChannels ->
      LemonAutomation -> LemonControlPlane

  When `LemonCore.Application.boot_mode/0` is `:client` or `:read_only_client`
  (one-shot CLI commands), only the non-daemon client subsystems (`LemonBrowser`,
  `LemonMedia`, `LemonSkills`) are started so one-shot clients never start a
  second router, scheduler, or control-plane HTTP listener.
  """

  use Application

  @runtime_subsystems [
    LemonBrowser.Application,
    LemonMedia.Application,
    LemonLsp.Application,
    LemonOmp.Application,
    LemonSkills.Application,
    CodingAgent.Application,
    LemonGateway.Application,
    LemonRouter.Application,
    LemonChannels.Application,
    LemonAutomation.Application,
    LemonControlPlane.Application
  ]

  @client_subsystems [
    LemonBrowser.Application,
    LemonMedia.Application,
    LemonSkills.Application
  ]

  @impl true
  def start(_type, _args) do
    children =
      case LemonCore.Application.boot_mode() do
        :runtime -> @runtime_subsystems
        mode when mode in [:client, :read_only_client] -> @client_subsystems
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: LemonRuntime.Supervisor)
  end
end
