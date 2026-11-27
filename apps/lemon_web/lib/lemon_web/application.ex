defmodule LemonWeb.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    :ok = LemonCore.SessionLifecycle.Participant.register(:web, LemonWeb.SessionParticipant)

    children = [
      {LemonCore.RateLimiter, profile: :login, name: LemonWeb.LoginThrottle},
      LemonWeb.Endpoint
    ]

    opts = [strategy: :one_for_one, name: LemonWeb.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        :ok = LemonControlPlane.HTTP.WebMount.register(LemonWeb.Endpoint)
        {:ok, pid}

      other ->
        other
    end
  end

  @impl true
  def stop(_state) do
    LemonControlPlane.HTTP.WebMount.unregister()
    :ok
  end

  @impl true
  def config_change(changed, _new, removed) do
    LemonWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
