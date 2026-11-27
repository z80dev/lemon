defmodule LemonControlPlane.Methods.NodePairPreview do
  @moduledoc """
  Projects invite controller reachability and node gateway availability without
  issuing an enrollment credential. Gateway addresses are not exposed.
  """
  @behaviour LemonControlPlane.Method

  alias LemonControlPlane.Auth.Authorize
  alias LemonControlPlane.Methods.NodePairInvite

  @impl true
  def name, do: "node.pair.preview"
  @impl true
  def scopes, do: NodePairInvite.scopes()

  @impl true
  def handle(_params, ctx) do
    with :ok <- Authorize.authorize(ctx[:auth] || %{}, name(), scopes()),
         {:ok, controller} <- NodePairInvite.controller_url() do
      reachability =
        if URI.parse(controller).host in ["localhost", "127.0.0.1", "::1"],
          do: "loopback_only",
          else: "routable"

      tokenless? =
        Application.get_env(:lemon_control_plane, :allow_unauthenticated_loopback_operator, false) ==
          true

      operator_port = Application.get_env(:lemon_control_plane, :port, 4040)

      {:ok,
       %{
         "reachability" => reachability,
         "nodeGateway" => %{
           "available" => not tokenless?,
           "port" => if(tokenless?, do: nil, else: operator_port),
           "path" => "/nodes/ws"
         }
       }}
    end
  end
end
