defmodule LemonControlPlane.HTTP.IngressRouter.ChannelsForwarder do
  @moduledoc false
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    if LemonChannels.InboundHttp.enabled?() do
      LemonChannels.InboundHttp.Router.call(conn, opts)
    else
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(404, Jason.encode!(%{error: "not found"}))
    end
  end
end

defmodule LemonControlPlane.HTTP.IngressRouter do
  @moduledoc """
  Unified External Ingress HTTP/WebSocket router.

  Dispatches all opt-in external webhook, channel, voice media stream, and A2A
  routes on the single External Ingress listener (`127.0.0.1:4090` by default).

  Deliberately omits global `Plug.Parsers` so each forwarded sub-router keeps
  its own pre-parse authorization and body-size caps (in particular,
  `LemonChannels.InboundHttp.Router` runs pre-parse `Handler.authorized?/1` and
  enforces `max_body_bytes/0`, and `LemonControlPlane.A2A.Router` enforces
  `require_trusted_host` and JSON-only parsing).
  """

  use Plug.Router

  alias LemonControlPlane.A2A
  alias LemonControlPlane.HTTP.IngressServer

  plug(Plug.Logger, log: :debug)
  plug(:match)
  plug(:dispatch)

  get "/healthz" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{ok: true, service: "lemon-ingress"}))
  end

  post "/webhooks/twilio/sms" do
    if IngressServer.gateway_ingress_enabled?() and LemonGateway.Sms.Config.usable?() do
      LemonGateway.Sms.WebhookRouter.call(conn, [])
    else
      not_found(conn)
    end
  end

  post "/webhooks/twilio/voice" do
    forward_voice(conn)
  end

  post "/webhooks/twilio/voice/status" do
    forward_voice(conn)
  end

  post "/webhooks/twilio/voice/recording" do
    forward_voice(conn)
  end

  get "/webhooks/twilio/voice/stream" do
    forward_voice(conn)
  end

  post "/webhooks/:integration_id" do
    _ = integration_id

    if IngressServer.gateway_ingress_enabled?() and
         LemonGateway.Transports.Webhook.Config.enabled?() do
      LemonGateway.Transports.Webhook.call(conn, [])
    else
      not_found(conn)
    end
  end

  forward("/channels", to: __MODULE__.ChannelsForwarder)

  get "/.well-known/agent-card.json" do
    forward_a2a(conn)
  end

  get "/.well-known/agent.json" do
    forward_a2a(conn)
  end

  post "/a2a" do
    forward_a2a(conn)
  end

  match _ do
    not_found(conn)
  end

  defp forward_voice(conn) do
    if IngressServer.gateway_ingress_enabled?() and LemonGateway.Voice.Config.enabled?() do
      LemonGateway.Voice.WebhookRouter.call(conn, [])
    else
      not_found(conn)
    end
  end

  defp forward_a2a(conn) do
    if A2A.Config.enabled?() do
      A2A.Router.call(conn, [])
    else
      not_found(conn)
    end
  end

  defp not_found(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{error: "not found"}))
  end
end
