defmodule LemonWeb.RequestGuard do
  @moduledoc """
  Browser-origin guards for `LemonWeb.Endpoint`.

  Loopback peers are trusted by `LemonWeb.Auth` when tokenless loopback
  compatibility is enabled, and a browser on the operator's machine is a
  loopback peer too. Two checks keep other web pages out:

  - `host_allowed?/1` runs before every request, including the `/live` socket
    upgrade: a loopback peer must name a loopback `Host`, the configured
    operator bind IP, or a configured public/allowed host. A foreign `Host`
    (DNS rebinding) is refused.
  - `origin_allowed?/1` is the `/live` socket's `check_origin`: a browser
    `Origin` must exactly equal (scheme, host, port) one of
    `LemonControlPlane.HTTP.RequestOrigin.operator_origins/0`.

  Both delegate directly to `LemonControlPlane.HTTP.RequestOrigin` because
  `LemonWeb.Endpoint` is mounted on the unified Operator listener (`:4040`).
  """

  alias LemonControlPlane.HTTP.RequestOrigin

  @spec host_allowed?(Plug.Conn.t()) :: boolean()
  def host_allowed?(%Plug.Conn{} = conn) do
    url_host = LemonWeb.Endpoint.config(:url)[:host]
    extra = if is_binary(url_host), do: [url_host], else: []
    RequestOrigin.operator_host_allowed?(conn, extra)
  end

  @doc "`check_origin` callback for the `/live` socket; receives the parsed `Origin`."
  @spec origin_allowed?(URI.t()) :: boolean()
  def origin_allowed?(%URI{} = origin) do
    case RequestOrigin.normalize_origin(URI.to_string(origin)) do
      nil ->
        false

      normalized ->
        normalized in Enum.map(
          RequestOrigin.operator_origins(),
          &RequestOrigin.normalize_origin/1
        )
    end
  end

  @spec reject(Plug.Conn.t()) :: Plug.Conn.t()
  def reject(conn) do
    conn
    |> Plug.Conn.put_resp_content_type("text/plain")
    |> Plug.Conn.send_resp(421, "Misdirected Request")
    |> Plug.Conn.halt()
  end
end
