defmodule LemonControlPlane.ListenerPolicy do
  @moduledoc false

  alias LemonControlPlane.A2A.Config, as: A2AConfig
  alias LemonControlPlane.Auth.Authorize
  alias LemonControlPlane.HTTP.IngressServer

  def validate do
    ip = Application.get_env(:lemon_control_plane, :ip, {127, 0, 0, 1})

    with :ok <- validate_operator_bind(ip, "control plane") do
      validate_ingress_bind()
    end
  end

  def validate_operator_bind(ip, listener) do
    cond do
      Authorize.loopback_address?(ip) ->
        :ok

      is_nil(Authorize.configured_operator_token()) ->
        {:error, "Non-loopback #{listener} bind requires LEMON_CONTROL_PLANE_OPERATOR_TOKEN"}

      Application.get_env(:lemon_control_plane, :allow_unauthenticated_loopback_operator, false) ->
        {:error,
         "Non-loopback #{listener} bind is incompatible with LEMON_CONTROL_PLANE_ALLOW_UNAUTHENTICATED_LOOPBACK"}

      true ->
        :ok
    end
  end

  def validate_ingress_bind do
    if IngressServer.enabled?() and A2AConfig.enabled?() do
      ip = IngressServer.ip()
      peers = A2AConfig.current().peers

      protected? =
        Enum.any?(peers, fn {_id, peer} ->
          is_binary(peer.inbound_token_secret || peer.token_secret)
        end)

      if Authorize.loopback_address?(ip) or protected? do
        :ok
      else
        {:error,
         "Non-loopback ingress bind with A2A enabled requires at least one A2A inbound peer token secret"}
      end
    else
      :ok
    end
  end
end
