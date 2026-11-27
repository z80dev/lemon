defmodule LemonControlPlane.HTTP.Router do
  @moduledoc """
  Unified Operator HTTP/WebSocket router (default `127.0.0.1:4040`).

  Provides:
  - `GET /healthz` - Unified runtime liveness check (profile apps + router/gateway)
  - `GET /ws` - WebSocket endpoint for the control plane protocol
  - `GET /nodes/ws` - Node & enrollment-only WebSocket (no operator or tokenless access)
  - `GET /acp/ws` - Loopback-only operator-authenticated ACP WebSocket used by `lemon acp`
  - Fallback (`match _`) - Delegates to mounted `LemonWeb.Endpoint` when `:lemon_web`
    is running (`runtime_full`), or returns 404 in `runtime_min`.
  """

  # `call/2` options reach routes as `conn.assigns.router_opts`.
  use Plug.Router, copy_opts_to_assign: :router_opts

  alias LemonControlPlane.Auth.Authorize
  alias LemonControlPlane.HTTP.{IngressServer, RequestOrigin, WebMount}
  alias LemonControlPlane.Protocol.Errors

  plug(Plug.Logger, log: :debug)
  plug(:require_trusted_host)
  plug(:match)
  plug(:dispatch)

  # Unified runtime liveness: healthy only while every application of the
  # runtime profile is started and core subsystems report healthy.
  get "/healthz" do
    health_opts = Keyword.get(conn.assigns.router_opts, :health, [])

    check_subsystems? =
      Keyword.get(health_opts, :check_subsystems, not Keyword.has_key?(health_opts, :apps))

    case LemonCore.Runtime.Health.runtime_status(health_opts) do
      %{ok: true, profile: profile} ->
        case unhealthy_subsystems(check_subsystems?) do
          [] ->
            send_resp(conn, 200, Jason.encode!(%{ok: true}))

          missing ->
            send_resp(conn, 503, Jason.encode!(%{ok: false, profile: profile, missing: missing}))
        end

      %{error: :unknown_profile} ->
        send_resp(conn, 503, Jason.encode!(%{ok: false, error: "unknown_runtime_profile"}))

      %{profile: profile, missing: missing} ->
        send_resp(conn, 503, Jason.encode!(%{ok: false, profile: profile, missing: missing}))
    end
  end

  get "/acp/ws" do
    if Authorize.loopback_address?(conn.remote_ip) do
      with_trusted_origin(conn, &upgrade_acp/1)
    else
      http_error(conn, 404, Errors.not_found("Not found"))
    end
  end

  get "/ws" do
    with_trusted_origin(conn, fn conn ->
      conn
      |> WebSockAdapter.upgrade(
        LemonControlPlane.WS.Connection,
        [peer: conn.remote_ip],
        timeout: 60_000
      )
      |> halt()
    end)
  end

  # Node-only WebSocket edge for tunnels and TLS proxies. Never accepts
  # operator roles or tokenless connections, and does not enforce browser Origin.
  get "/nodes/ws" do
    conn
    |> WebSockAdapter.upgrade(
      LemonControlPlane.WS.Connection,
      [peer: conn.remote_ip, allowed_roles: [:node, :enrollment], tokenless: false],
      timeout: 60_000
    )
    |> halt()
  end

  defp upgrade_acp(conn) do
    local? = Authorize.tokenless_loopback_allowed?(conn.remote_ip)

    params = %{"role" => "operator", "auth" => %{"token" => bearer_token(conn)}}

    case Authorize.from_params(params, local?: local?) do
      {:ok, %{role: :operator, scopes: scopes}} ->
        if Enum.all?([:read, :write, :approvals, :content], &(&1 in scopes)) do
          conn
          |> WebSockAdapter.upgrade(
            LemonControlPlane.ACP.Connection,
            [scopes: scopes],
            timeout: :infinity
          )
          |> halt()
        else
          http_error(
            conn,
            403,
            Errors.forbidden(
              operator_auth_message(
                "ACP requires operator read, write, approval and content scopes."
              )
            )
          )
        end

      _ ->
        http_error(
          conn,
          401,
          Errors.unauthorized(operator_auth_message("Operator authentication is required."))
        )
    end
  end

  defp with_trusted_origin(conn, fun) do
    if RequestOrigin.operator_origin_allowed?(conn) do
      fun.(conn)
    else
      http_error(
        conn,
        403,
        Errors.forbidden(
          "WebSocket Origin is not allowed. Add it to LEMON_CONTROL_PLANE_ALLOWED_ORIGINS to permit a browser client."
        )
      )
    end
  end

  defp require_trusted_host(conn, _opts) do
    if RequestOrigin.operator_host_allowed?(conn) do
      conn
    else
      conn
      |> http_error(403, Errors.forbidden("Host header is not a loopback or configured host."))
      |> halt()
    end
  end

  match _ do
    case WebMount.plug() do
      nil ->
        http_error(conn, 404, Errors.not_found("Not found"))

      plug ->
        if is_pid(Process.whereis(plug)) do
          plug.call(conn, [])
        else
          http_error(conn, 503, Errors.unavailable("Web UI is restarting"))
        end
    end
  end

  defp unhealthy_subsystems(false), do: []

  defp unhealthy_subsystems(true) do
    missing = []

    missing =
      if Code.ensure_loaded?(LemonRouter.Health) and not LemonRouter.Health.healthy?() do
        missing ++ [:lemon_router]
      else
        missing
      end

    if IngressServer.gateway_ingress_enabled?() and
         Code.ensure_loaded?(LemonGateway.Health) and not LemonGateway.Health.healthy?() do
      missing ++ [:lemon_gateway]
    else
      missing
    end
  end

  defp http_error(conn, status, error) do
    json(conn, status, %{"error" => Errors.to_payload(error)})
  end

  defp operator_auth_message(reason) do
    reason <>
      " Send Authorization: Bearer <token> using LEMON_CONTROL_PLANE_OPERATOR_TOKEN or the launcher's ~/.lemon/run/control-plane-<port>.token file."
  end

  defp bearer_token(conn) do
    conn
    |> get_req_header("authorization")
    |> List.first()
    |> case do
      "Bearer " <> token when token != "" -> token
      _ -> nil
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
