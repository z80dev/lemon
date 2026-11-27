defmodule LemonControlPlane.HTTP.ConsolidatedListenersTest do
  @moduledoc """
  End-to-end verification of the consolidated HTTP/WebSocket listener topology:

  1. Unified Operator listener (`LemonControlPlane.HTTP.Router`):
     - `runtime_min` (no `WebMount` registered): `GET /healthz` -> 200 JSON,
       `GET /` -> 404, `WS /ws`, `WS /nodes/ws`, `WS /acp/ws` upgrade cleanly.
     - `/nodes/ws` security: rejects `:operator` role and tokenless connects even
       when `allow_unauthenticated_loopback_operator: true`; `node.pair.invite`
       with `tunnelPort` fails closed when tokenless loopback is enabled.
  2. Opt-in External Ingress listener (`LemonControlPlane.HTTP.IngressServer` +
     `LemonControlPlane.HTTP.IngressRouter`):
     - Disabled by default when no ingress surface is enabled.
     - When only `LemonChannels.InboundHttp` (email) is enabled: `POST /channels/email`
       enforces pre-parse 401 and 2 MB cap, while `/a2a`, `/.well-known/*`,
       `/webhooks/*`, and `/webhooks/twilio/*` return 404.
     - When Voice is enabled: `WS /webhooks/twilio/voice/stream` rejects unsigned
       handshakes with 403 and upgrades (`101`) with a valid `X-Twilio-Signature`.
     - When A2A is enabled: `GET /.well-known/agent-card.json` returns 200 JSON
       and `POST /a2a` handles JSON-RPC requests.
  """
  use ExUnit.Case, async: false

  alias LemonChannels.Adapters.Email
  alias LemonControlPlane.HTTP.{IngressRouter, IngressServer, Router, WebMount}
  alias LemonControlPlane.Methods.NodePairInvite
  alias LemonCore.RateLimiter
  alias LemonGateway.Sms.TwilioSignature

  setup do
    prev_cp = Application.get_all_env(:lemon_control_plane)
    prev_gw = Application.get_all_env(:lemon_gateway)
    prev_ch = Application.get_all_env(:lemon_channels)
    prev_gw_test = Application.fetch_env(:lemon_core, :gateway_test_config)
    prev_mount = WebMount.plug()

    env_vars = ~w(
      LEMON_CONTROL_PLANE_OPERATOR_TOKEN
      LEMON_CONTROL_PLANE_ALLOW_UNAUTHENTICATED_LOOPBACK
      LEMON_INGRESS_ENABLED
      LEMON_INGRESS_HOST
      LEMON_INGRESS_PORT
      LEMON_A2A_ENABLED
      LEMON_A2A_AUTH_TOKEN
    )

    prev_sys_env = Map.new(env_vars, &{&1, System.get_env(&1)})
    Enum.each(env_vars, &System.delete_env/1)

    on_exit(fn ->
      restore_app_env(:lemon_control_plane, prev_cp)
      restore_app_env(:lemon_gateway, prev_gw)
      restore_app_env(:lemon_channels, prev_ch)

      case prev_gw_test do
        {:ok, v} -> Application.put_env(:lemon_core, :gateway_test_config, v)
        :error -> Application.delete_env(:lemon_core, :gateway_test_config)
      end

      if prev_mount do
        WebMount.register(prev_mount)
      else
        WebMount.unregister()
      end

      Enum.each(prev_sys_env, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    :ok
  end

  describe "Scenario 1: runtime_min unified Operator listener" do
    test "serves /healthz, /ws, /nodes/ws, /acp/ws and returns 404 on / when WebMount is unregistered" do
      WebMount.unregister()
      Application.put_env(:lemon_control_plane, :operator_token, "op-secret-token")
      Application.put_env(:lemon_control_plane, :allow_unauthenticated_loopback_operator, false)

      {port, _server} = start_bandit({Router, [health: [apps: []]]})
      Application.put_env(:lemon_control_plane, :port, port)

      # GET /healthz -> 200 JSON {"ok": true}
      health = http_request(port, "GET", "/healthz", "127.0.0.1:#{port}")
      assert health.status == 200
      assert %{"ok" => true} = Jason.decode!(health.body)

      # GET / -> 404 when WebMount is unregistered
      root = http_request(port, "GET", "/", "127.0.0.1:#{port}")
      assert root.status == 404

      # WS /ws upgrades and authenticates operator
      {:ok, 101, ws_sock} = ws_upgrade(port, "/ws", "127.0.0.1:#{port}")
      on_exit(fn -> :gen_tcp.close(ws_sock) end)

      send_ws_json(ws_sock, %{
        "type" => "req",
        "id" => "op-1",
        "method" => "connect",
        "params" => %{
          "role" => "operator",
          "auth" => %{"token" => "op-secret-token"}
        }
      })

      assert %{"type" => "hello-ok", "auth" => %{"role" => "operator"}} = recv_ws_json(ws_sock)

      # WS /nodes/ws upgrades and authenticates a valid enrollment invite
      Application.put_env(:lemon_control_plane, :public_ws_url, "ws://127.0.0.1:#{port}/nodes/ws")

      Application.put_env(
        :lemon_control_plane,
        :node_source_checkout,
        Path.expand("../../../../../..", __DIR__)
      )

      invite_ctx = %{auth: %{role: :operator, scopes: [:pairing]}, conn_id: "scenario-1"}
      node_name = "scenario1-node-#{System.unique_integer([:positive])}"

      {:ok, invite} = NodePairInvite.handle(%{"nodeName" => node_name}, invite_ctx)
      digest = :crypto.hash(:sha256, invite["inviteCode"]) |> Base.encode16(case: :lower)
      on_exit(fn -> LemonCore.Store.delete(:node_pair_invites, digest) end)

      {:ok, 101, node_sock} = ws_upgrade(port, "/nodes/ws", "127.0.0.1:#{port}")
      on_exit(fn -> :gen_tcp.close(node_sock) end)

      send_ws_json(node_sock, %{
        "type" => "req",
        "id" => "node-1",
        "method" => "connect",
        "params" => %{
          "role" => "enrollment",
          "auth" => %{"inviteCode" => invite["inviteCode"]}
        }
      })

      assert %{"type" => "hello-ok", "auth" => %{"role" => "enrollment"}} =
               recv_ws_json(node_sock)

      # WS /acp/ws upgrades from loopback with bearer auth
      {:ok, 101, acp_sock} =
        ws_upgrade(port, "/acp/ws", "127.0.0.1:#{port}", [
          "Authorization: Bearer op-secret-token"
        ])

      :gen_tcp.close(acp_sock)
    end
  end

  describe "Scenario 3: /nodes/ws security boundary" do
    test "rejects operator role and tokenless connects on /nodes/ws, and tunnelPort invite fails closed" do
      Application.put_env(:lemon_control_plane, :allow_unauthenticated_loopback_operator, true)
      Application.delete_env(:lemon_control_plane, :operator_token)

      {port, _server} = start_bandit({Router, [health: [apps: []]]})
      Application.put_env(:lemon_control_plane, :port, port)

      # 1. Operator role on /nodes/ws is rejected
      {:ok, 101, sock1} = ws_upgrade(port, "/nodes/ws", "127.0.0.1:#{port}")
      on_exit(fn -> :gen_tcp.close(sock1) end)

      send_ws_json(sock1, %{
        "type" => "req",
        "id" => "bad-op",
        "method" => "connect",
        "params" => %{"role" => "operator"}
      })

      assert %{"type" => "res", "id" => "bad-op", "ok" => false, "error" => err1} =
               recv_ws_json(sock1)

      assert err1["code"] in ["UNAUTHORIZED", "INVALID_REQUEST"]

      # 2. Tokenless node connect on /nodes/ws is rejected even when tokenless loopback is true
      {:ok, 101, sock2} = ws_upgrade(port, "/nodes/ws", "127.0.0.1:#{port}")
      on_exit(fn -> :gen_tcp.close(sock2) end)

      send_ws_json(sock2, %{
        "type" => "req",
        "id" => "no-tok",
        "method" => "connect",
        "params" => %{"role" => "node"}
      })

      assert %{"type" => "res", "id" => "no-tok", "ok" => false, "error" => err2} =
               recv_ws_json(sock2)

      assert err2["code"] == "UNAUTHORIZED"

      # 3. node.pair.invite with tunnelPort fails closed when tokenless loopback is enabled
      ctx = %{auth: %{role: :operator, scopes: [:pairing]}, conn_id: "c1"}

      assert {:error, {:unavailable, msg}} =
               NodePairInvite.handle(%{"nodeName" => "tunnel-node", "tunnelPort" => port}, ctx)

      assert msg =~ "unauthenticated loopback operator"
    end
  end

  describe "Scenario 4: opt-in External Ingress listener" do
    test "is disabled by default when no ingress surface is enabled" do
      Application.delete_env(:lemon_control_plane, :ingress)
      Application.delete_env(:lemon_control_plane, :a2a_enabled)
      Application.delete_env(:lemon_channels, LemonChannels.InboundHttp)
      Application.put_env(:lemon_core, :gateway_test_config, %{})

      refute IngressServer.enabled?()
    end

    test "mounts only enabled surfaces and preserves Email pre-parse 401 and 2 MB cap" do
      Application.delete_env(:lemon_control_plane, :ingress)
      Application.put_env(:lemon_control_plane, :a2a_enabled, false)
      Application.put_env(:lemon_core, :gateway_test_config, %{})

      Application.put_env(:lemon_channels, LemonChannels.InboundHttp, enabled: true)
      Application.put_env(:lemon_channels, Email, webhook_token: "email-secret")
      :ok = LemonChannels.InboundHttp.register("email", Email.Webhook)

      assert IngressServer.enabled?()

      {port, _server} = start_bandit(IngressRouter)

      # /healthz is 200
      health = http_request(port, "GET", "/healthz", "127.0.0.1:#{port}")
      assert health.status == 200
      assert %{"ok" => true} = Jason.decode!(health.body)

      # POST /channels/email enforces pre-parse 401 without token
      unauth =
        http_request(port, "POST", "/channels/email", "127.0.0.1:#{port}",
          headers: ["Content-Type: application/json"],
          body: ~s({"from":"a@example.com"})
        )

      assert unauth.status == 401

      # POST /channels/email enforces 2 MB cap (413) with valid token
      oversized_body = String.duplicate("a", 2_097_153)

      too_large =
        http_request(port, "POST", "/channels/email", "127.0.0.1:#{port}",
          headers: [
            "Content-Type: application/json",
            "x-webhook-token: email-secret"
          ],
          body: oversized_body
        )

      assert too_large.status == 413

      # Disabled surfaces return 404
      for {method, path} <- [
            {"POST", "/a2a"},
            {"GET", "/.well-known/agent-card.json"},
            {"GET", "/.well-known/agent.json"},
            {"POST", "/webhooks/twilio/sms"},
            {"POST", "/webhooks/twilio/voice"},
            {"POST", "/webhooks/some-integration"}
          ] do
        resp = http_request(port, method, path, "127.0.0.1:#{port}")
        assert resp.status == 404, "expected 404 for #{method} #{path}, got #{resp.status}"
      end
    end

    test "upgrades /webhooks/twilio/voice/stream only with a valid Twilio signature" do
      public_url = "https://voice.example.com"
      auth_token = "twilio-voice-secret"

      Application.put_env(:lemon_core, :gateway_test_config, %{
        ingress: %{enabled: true},
        voice: %{
          enabled: true,
          public_url: public_url,
          twilio_auth_token: auth_token
        }
      })

      assert IngressServer.enabled?()
      {port, _server} = start_bandit(IngressRouter)

      # Unsigned WS upgrade is rejected with 403
      assert {:error, 403} =
               ws_upgrade(port, "/webhooks/twilio/voice/stream", "127.0.0.1:#{port}")

      # Signed WS upgrade succeeds with 101
      sig =
        TwilioSignature.signature(
          auth_token,
          "wss://voice.example.com/webhooks/twilio/voice/stream",
          %{}
        )

      assert {:ok, 101, sock} =
               ws_upgrade(port, "/webhooks/twilio/voice/stream", "127.0.0.1:#{port}", [
                 "X-Twilio-Signature: #{sig}"
               ])

      :gen_tcp.close(sock)
    end

    test "serves A2A agent card and JSON-RPC when A2A is enabled" do
      secret_env = "LEMON_TEST_CONSOLIDATED_A2A_TOKEN_#{System.unique_integer([:positive])}"
      System.put_env(secret_env, "a2a-secret")
      on_exit(fn -> System.delete_env(secret_env) end)

      peers =
        LemonControlPlane.A2A.Config.resolve(%{
          "peers" => %{"peer-1" => %{"inbound_token_secret" => secret_env}}
        }).peers

      Application.put_env(:lemon_control_plane, :a2a_enabled, true)

      Application.put_env(:lemon_control_plane, :a2a_config, %{
        name: "Lemon",
        description: "Test",
        public_url: "http://127.0.0.1:4090/a2a",
        skills: ["general"],
        reply_timeout_ms: 1_000,
        rate_limit_per_minute: 100,
        max_context_turns: 100,
        peers: peers
      })

      if is_nil(Process.whereis(LemonControlPlane.A2A.RateLimiter)) do
        start_supervised!(
          {RateLimiter,
           profile: :a2a,
           name: LemonControlPlane.A2A.RateLimiter,
           limit: fn -> LemonControlPlane.A2A.Config.current().rate_limit_per_minute end}
        )
      end

      assert IngressServer.enabled?()
      {port, _server} = start_bandit(IngressRouter)

      card = http_request(port, "GET", "/.well-known/agent-card.json", "127.0.0.1:#{port}")
      assert card.status == 200
      assert %{"name" => "Lemon", "url" => _} = Jason.decode!(card.body)

      rpc_body =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "GetTask",
          "params" => %{"id" => "missing-task"}
        })

      rpc =
        http_request(port, "POST", "/a2a", "127.0.0.1:#{port}",
          headers: [
            "Content-Type: application/json",
            "Authorization: Bearer a2a-secret"
          ],
          body: rpc_body
        )

      assert rpc.status == 200
      assert %{"jsonrpc" => "2.0", "id" => 1, "error" => %{"code" => _}} = Jason.decode!(rpc.body)
    end
  end

  ## Helpers

  defp start_bandit(plug) do
    id = {__MODULE__, :bandit, System.unique_integer([:positive])}

    server =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
          id: id
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {port, server}
  end

  defp http_request(port, method, path, host, opts \\ []) do
    body = Keyword.get(opts, :body, "")
    extra_headers = Keyword.get(opts, :headers, [])
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    headers =
      [
        "#{method} #{path} HTTP/1.1",
        "Host: #{host}",
        "Connection: close",
        "Content-Length: #{byte_size(body)}"
      ] ++ extra_headers

    :ok = :gen_tcp.send(sock, [Enum.join(headers, "\r\n"), "\r\n\r\n", body])
    raw = recv_all(sock, "")
    :gen_tcp.close(sock)

    [head, resp_body] =
      case String.split(raw, "\r\n\r\n", parts: 2) do
        [h, b] -> [h, b]
        [h] -> [h, ""]
      end

    [status_line | _] = String.split(head, "\r\n")
    [_, status | _] = String.split(status_line, " ")
    %{status: String.to_integer(status), body: resp_body, head: head}
  end

  defp ws_upgrade(port, path, host, extra_headers \\ []) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    request =
      [
        "GET #{path} HTTP/1.1",
        "Host: #{host}",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Key: #{key}"
      ] ++ extra_headers

    :ok = :gen_tcp.send(sock, Enum.join(request, "\r\n") <> "\r\n\r\n")
    {head, _rest} = recv_head(sock, "")
    [_, status | _] = head |> String.split("\r\n") |> hd() |> String.split(" ")

    case String.to_integer(status) do
      101 ->
        {:ok, 101, sock}

      other ->
        :gen_tcp.close(sock)
        {:error, other}
    end
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} -> recv_all(sock, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp recv_head(sock, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        {head, rest}

      [_] ->
        {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
        recv_head(sock, acc <> data)
    end
  end

  defp send_ws_json(sock, map) do
    text = Jason.encode!(map)
    mask = :crypto.strong_rand_bytes(4)
    size = byte_size(text)

    len =
      cond do
        size < 126 -> <<1::1, size::7>>
        size < 65_536 -> <<1::1, 126::7, size::16>>
        true -> <<1::1, 127::7, size::64>>
      end

    :ok = :gen_tcp.send(sock, [<<1::1, 0::3, 1::4>>, len, mask, mask_payload(text, mask)])
  end

  defp mask_payload(text, <<m::binary-size(4)>>) do
    text
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.map(fn {byte, i} -> Bitwise.bxor(byte, :binary.at(m, rem(i, 4))) end)
    |> :binary.list_to_bin()
  end

  defp recv_ws_json(sock) do
    {:ok, <<_fin::1, _rsv::3, _op::4, 0::1, len7::7>>} = :gen_tcp.recv(sock, 2, 5_000)

    len =
      case len7 do
        126 -> with {:ok, <<n::16>>} <- :gen_tcp.recv(sock, 2, 5_000), do: n
        127 -> with {:ok, <<n::64>>} <- :gen_tcp.recv(sock, 8, 5_000), do: n
        n -> n
      end

    {:ok, payload} = :gen_tcp.recv(sock, len, 5_000)
    Jason.decode!(payload)
  end

  defp restore_app_env(app, previous) do
    current_keys = Application.get_all_env(app) |> Keyword.keys()
    prev_keys = Keyword.keys(previous)

    for key <- current_keys -- prev_keys do
      Application.delete_env(app, key)
    end

    for {key, val} <- previous do
      Application.put_env(app, key, val)
    end
  end
end
