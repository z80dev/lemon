defmodule LemonControlPlane.ListenerSecurityTest do
  use ExUnit.Case, async: false
  import Plug.Conn

  alias LemonControlPlane.ListenerPolicy
  alias LemonControlPlane.HTTP.Router
  alias LemonControlPlane.WS.Connection

  defmodule RemoteRouter do
    def init(opts), do: opts

    def call(conn, opts),
      do: LemonControlPlane.HTTP.Router.call(%{conn | remote_ip: {192, 168, 1, 9}}, opts)
  end

  @keys [
    :ip,
    :operator_token,
    :allow_unauthenticated_loopback_operator,
    :model_catalog,
    :public_ws_url,
    :node_source_checkout
  ]
  @env ["LEMON_CONTROL_PLANE_OPERATOR_TOKEN"]

  setup do
    old = Map.new(@keys, &{&1, Application.fetch_env(:lemon_control_plane, &1)})
    old_env = Map.new(@env, &{&1, System.get_env(&1)})
    previous_mount = LemonControlPlane.HTTP.WebMount.plug()
    LemonControlPlane.HTTP.WebMount.unregister()
    Enum.each(@keys, &Application.delete_env(:lemon_control_plane, &1))
    Enum.each(@env, &System.delete_env/1)
    Application.put_env(:lemon_control_plane, :model_catalog, fn _ -> [] end)

    on_exit(fn ->
      for {key, previous} <- old do
        case previous do
          {:ok, value} -> Application.put_env(:lemon_control_plane, key, value)
          :error -> Application.delete_env(:lemon_control_plane, key)
        end
      end

      for {key, value} <- old_env do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end

      if previous_mount do
        LemonControlPlane.HTTP.WebMount.register(previous_mount)
      else
        LemonControlPlane.HTTP.WebMount.unregister()
      end
    end)

    :ok
  end

  test "off-loopback main listener only exposes websocket and health by default" do
    for {method, path} <- [
          {:get, "/v1/models"},
          {:post, "/acp"},
          {:get, "/acp/ws"},
          {:get, "/missing"}
        ] do
      response = remote(method, path) |> Router.call([])
      assert response.status == 404
      assert Jason.decode!(response.resp_body)["error"]["code"] == "NOT_FOUND"
    end

    assert (remote(:get, "/healthz") |> Router.call([])).status == 200
    assert_websocket_upgrade(RemoteRouter)
  end

  test "off-loopback peers never reach /acp/ws or the retired HTTP surfaces" do
    Application.put_env(:lemon_control_plane, :operator_token, "operator-secret")

    for {method, path} <- [{:get, "/acp/ws"}, {:get, "/v1/models"}, {:post, "/acp"}] do
      assert (remote(method, path)
              |> put_req_header("authorization", "Bearer operator-secret")
              |> Router.call([])).status == 404
    end

    # Caller-supplied proxy headers do not turn a remote peer into loopback.
    assert (remote(:get, "/acp/ws")
            |> put_req_header("x-forwarded-for", "127.0.0.1")
            |> Router.call([])).status == 404
  end

  test "public operator bind requires an operator credential and rejects compatibility" do
    Application.put_env(:lemon_control_plane, :ip, {0, 0, 0, 0})
    assert {:error, message} = LemonControlPlane.Application.start(:normal, [])
    assert message =~ "LEMON_CONTROL_PLANE_OPERATOR_TOKEN"
    Application.put_env(:lemon_control_plane, :operator_token, "operator-secret")
    assert :ok = ListenerPolicy.validate()
    Application.put_env(:lemon_control_plane, :allow_unauthenticated_loopback_operator, true)
    assert {:error, message} = ListenerPolicy.validate()
    assert message =~ "ALLOW_UNAUTHENTICATED_LOOPBACK"
  end

  test "non-loopback ingress bind with A2A enabled requires an inbound peer token secret" do
    prev_ingress = Application.fetch_env(:lemon_control_plane, :ingress)
    prev_a2a_enabled = Application.fetch_env(:lemon_control_plane, :a2a_enabled)
    prev_a2a_config = Application.fetch_env(:lemon_control_plane, :a2a_config)

    on_exit(fn ->
      restore_cp(:ingress, prev_ingress)
      restore_cp(:a2a_enabled, prev_a2a_enabled)
      restore_cp(:a2a_config, prev_a2a_config)
    end)

    Application.put_env(:lemon_control_plane, :ingress, ip: {0, 0, 0, 0}, port: 0)
    Application.put_env(:lemon_control_plane, :a2a_enabled, true)
    Application.put_env(:lemon_control_plane, :a2a_config, %{peers: %{}})

    assert {:error, msg} = ListenerPolicy.validate_ingress_bind()
    assert msg =~ "A2A inbound peer token secret"

    Application.put_env(:lemon_control_plane, :a2a_config, %{
      peers: %{"peer1" => %{inbound_token_secret: "secret_name", token_secret: nil}}
    })

    assert :ok = ListenerPolicy.validate_ingress_bind()
  end

  test "/nodes/ws upgrades without Origin restriction and rejects operators and tokenless clients" do
    assert_websocket_upgrade(Router, "/nodes/ws", "https://foreign.example")
    assert_websocket_upgrade(RemoteRouter, "/nodes/ws")

    Application.put_env(:lemon_control_plane, :operator_token, "operator-secret")
    assert {:ok, state} = gateway_connection()

    assert {:push, {:text, response}, denied} =
             connect(state, %{"auth" => %{"token" => "operator-secret"}})

    assert Jason.decode!(response)["error"]["code"] == "UNAUTHORIZED"
    refute denied.connected
    Application.delete_env(:lemon_control_plane, :operator_token)
    Application.put_env(:lemon_control_plane, :allow_unauthenticated_loopback_operator, true)
    assert {:ok, state} = gateway_connection()
    refute state.local?
    assert {:push, {:text, response}, denied} = connect(state, %{})
    assert Jason.decode!(response)["error"]["code"] == "UNAUTHORIZED"
    refute denied.connected
  end

  test "/nodes/ws accepts a valid enrollment invite" do
    Application.put_env(:lemon_control_plane, :public_ws_url, "ws://127.0.0.1:4040/nodes/ws")

    Application.put_env(
      :lemon_control_plane,
      :node_source_checkout,
      Path.expand("../../../..", __DIR__)
    )

    ctx = %{auth: %{role: :operator, scopes: [:pairing]}, conn_id: "gateway-test"}
    name = "gateway-enrollment-#{System.unique_integer([:positive])}"

    assert {:ok, invite} =
             LemonControlPlane.Methods.NodePairInvite.handle(%{"nodeName" => name}, ctx)

    digest = :crypto.hash(:sha256, invite["inviteCode"]) |> Base.encode16(case: :lower)
    on_exit(fn -> LemonControlPlane.NodeStore.delete_invite_by_digest(digest) end)
    assert {:ok, state} = gateway_connection()

    assert {:push, {:text, hello}, connected} =
             connect(state, %{
               "role" => "enrollment",
               "auth" => %{"inviteCode" => invite["inviteCode"]}
             })

    assert Jason.decode!(hello)["type"] == "hello-ok"
    assert connected.auth.role == :enrollment
    Connection.terminate(:normal, connected)
  end

  test "runtime rejects invalid bind addresses" do
    path = Path.expand("../../../../../config/runtime.exs", __DIR__)

    for name <- [
          "LEMON_CONTROL_PLANE_BIND_IP",
          "LEMON_INGRESS_BIND_IP"
        ] do
      previous = System.get_env(name)
      System.put_env(name, "invalid-address")

      try do
        assert_raise RuntimeError, ~r/Invalid #{name}/, fn ->
          Config.Reader.read!(path, env: :test)
        end
      after
        if previous, do: System.put_env(name, previous), else: System.delete_env(name)
      end
    end
  end

  defp restore_cp(key, {:ok, value}), do: Application.put_env(:lemon_control_plane, key, value)
  defp restore_cp(key, :error), do: Application.delete_env(:lemon_control_plane, key)

  defp assert_websocket_upgrade(plug, path \\ "/ws", origin \\ nil) do
    child =
      Supervisor.child_spec(
        {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: {__MODULE__, plug, path}
      )

    server = start_supervised!(child)

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)

    try do
      origin_header = if origin, do: "Origin: #{origin}\r\n", else: ""

      :ok =
        :gen_tcp.send(
          socket,
          "GET #{path} HTTP/1.1\r\nHost: localhost\r\n#{origin_header}Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
        )

      assert {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
      assert response =~ "HTTP/1.1 101"
    after
      :gen_tcp.close(socket)
      stop_supervised!(child.id)
    end
  end

  defp remote(method, path), do: %{conn(method, path) | remote_ip: {192, 168, 1, 9}}

  # The router refuses non-loopback Host headers from loopback peers.
  defp conn(method, path, body \\ nil),
    do: %{Plug.Test.conn(method, path, body) | host: "localhost"}

  defp gateway_connection,
    do:
      Connection.init(peer: {127, 0, 0, 1}, allowed_roles: [:node, :enrollment], tokenless: false)

  defp connect(state, params) do
    frame = Jason.encode!(%{type: "req", id: "connect", method: "connect", params: params})
    Connection.handle_in({frame, [opcode: :text]}, state)
  end
end
