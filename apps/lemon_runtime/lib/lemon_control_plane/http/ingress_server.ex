defmodule LemonControlPlane.HTTP.IngressServer do
  @moduledoc """
  Single opt-in Bandit HTTP/WebSocket listener for external ingress surfaces.

  Strictly off by default (binds no port) unless at least one of the following
  is enabled:

  1. `LEMON_INGRESS_ENABLED=true` / `config :lemon_control_plane, :ingress, enabled: true`
  2. `LemonControlPlane.A2A.Config.enabled?()`
  3. `LemonChannels.InboundHttp.enabled?()`
  4. `[gateway.ingress] enabled = true` AND at least one gateway HTTP surface
     (`Webhook`, `Sms`, or `Voice`) is enabled/usable.
  """

  use GenServer

  require Logger

  @default_ip {127, 0, 0, 1}
  @default_port 4090

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Whether the unified External Ingress listener should bind a port."
  @spec enabled?() :: boolean()
  def enabled? do
    explicit_enabled?() or
      a2a_enabled?() or
      channels_inbound_http_enabled?() or
      gateway_http_surface_enabled?()
  end

  @doc "Whether the unified External Ingress listener is currently running."
  @spec running?() :: boolean()
  def running? do
    is_pid(Process.whereis(__MODULE__))
  end

  @doc "Whether gateway-owned ingress (`[gateway.ingress] enabled`) is enabled."
  @spec gateway_ingress_enabled?() :: boolean()
  def gateway_ingress_enabled? do
    ingress = LemonCore.GatewayConfig.get(:ingress)
    LemonCore.GatewayConfig.fetch(ingress, :enabled, false) == true
  end

  @doc "Resolved ingress listener configuration map."
  @spec config() :: %{enabled: boolean(), ip: :inet.ip_address(), port: non_neg_integer()}
  def config do
    %{
      enabled: enabled?(),
      ip: ip(),
      port: port()
    }
  end

  @doc "Configured bind IP address for the External Ingress listener."
  @spec ip() :: :inet.ip_address()
  def ip do
    case Keyword.fetch(app_config(), :ip) do
      {:ok, ip} when is_tuple(ip) ->
        ip

      _ ->
        gateway_ingress_ip() || @default_ip
    end
  end

  @doc "Configured bind host as a string (IPv6 bracketed when needed)."
  @spec host_string() :: String.t()
  def host_string do
    case ip() do
      {_, _, _, _} = v4 -> v4 |> :inet.ntoa() |> to_string()
      {_, _, _, _, _, _, _, _} = v6 -> "[#{v6 |> :inet.ntoa() |> to_string()}]"
      _ -> "127.0.0.1"
    end
  end

  @doc "Configured TCP port for the External Ingress listener (`0` in `:test` by default)."
  @spec port() :: non_neg_integer()
  def port do
    case Keyword.fetch(app_config(), :port) do
      {:ok, port} when is_integer(port) and port >= 0 and port <= 65_535 ->
        port

      _ ->
        gateway_ingress_port() || default_port()
    end
  end

  @doc "Actual bound `{ip, port}` when running, or `:not_running`."
  @spec listener_info() :: {:ok, {:inet.ip_address(), :inet.port_number()}} | :not_running
  def listener_info do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        GenServer.call(pid, :listener_info)

      _ ->
        :not_running
    end
  catch
    :exit, _ -> :not_running
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    should_start? =
      case Keyword.fetch(opts, :enabled) do
        {:ok, flag} when is_boolean(flag) -> flag
        _ -> enabled?()
      end

    if not should_start? do
      :ignore
    else
      bind_ip = Keyword.get(opts, :ip, ip())
      bind_port = Keyword.get(opts, :port, port())

      bandit_opts =
        [
          plug: LemonControlPlane.HTTP.IngressRouter,
          ip: bind_ip,
          port: bind_port,
          scheme: :http
        ]
        |> maybe_put_startup_log(opts)

      case Bandit.start_link(bandit_opts) do
        {:ok, pid} ->
          {:ok, {actual_ip, actual_port}} = ThousandIsland.listener_info(pid)

          Logger.info(
            "Started unified external ingress listener on #{format_ip(actual_ip)}:#{actual_port}"
          )

          {:ok, %{bandit: pid, ip: actual_ip, port: actual_port}}

        {:error, reason} ->
          {:stop, reason}
      end
    end
  end

  @impl true
  def handle_call(:listener_info, _from, %{ip: ip, port: port} = state) do
    {:reply, {:ok, {ip, port}}, state}
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, %{bandit: pid} = state) do
    {:stop, reason, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{bandit: pid}) when is_pid(pid) do
    if Process.alive?(pid), do: Supervisor.stop(pid)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp explicit_enabled? do
    Keyword.get(app_config(), :enabled, false) == true
  end

  defp a2a_enabled? do
    Code.ensure_loaded?(LemonControlPlane.A2A.Config) and
      LemonControlPlane.A2A.Config.enabled?()
  end

  defp channels_inbound_http_enabled? do
    Code.ensure_loaded?(LemonChannels.InboundHttp) and
      LemonChannels.InboundHttp.enabled?()
  end

  defp gateway_http_surface_enabled? do
    gateway_ingress_enabled?() and
      (webhook_enabled?() or sms_usable?() or voice_enabled?())
  end

  defp webhook_enabled? do
    Code.ensure_loaded?(LemonGateway.Transports.Webhook.Config) and
      LemonGateway.Transports.Webhook.Config.enabled?()
  end

  defp sms_usable? do
    Code.ensure_loaded?(LemonGateway.Sms.Config) and
      LemonGateway.Sms.Config.usable?()
  end

  defp voice_enabled? do
    Code.ensure_loaded?(LemonGateway.Voice.Config) and
      LemonGateway.Voice.Config.enabled?()
  end

  defp app_config do
    Application.get_env(:lemon_control_plane, :ingress, [])
  end

  defp gateway_ingress_ip do
    ingress = LemonCore.GatewayConfig.get(:ingress)

    case LemonCore.GatewayConfig.fetch(ingress, :bind, nil) do
      bind when is_binary(bind) ->
        case :inet.parse_address(String.to_charlist(String.trim(bind))) do
          {:ok, ip} -> ip
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp gateway_ingress_port do
    ingress = LemonCore.GatewayConfig.get(:ingress)

    case LemonCore.GatewayConfig.fetch(ingress, :port, nil) do
      port when is_integer(port) and port >= 0 and port <= 65_535 -> port
      _ -> nil
    end
  end

  defp default_port do
    if Code.ensure_loaded?(Mix) and Mix.env() == :test, do: 0, else: @default_port
  end

  defp maybe_put_startup_log(bandit_opts, opts) do
    case Keyword.fetch(opts, :startup_log) do
      {:ok, val} -> Keyword.put(bandit_opts, :startup_log, val)
      :error -> bandit_opts
    end
  end

  defp format_ip(ip) when is_tuple(ip) do
    case :inet.ntoa(ip) do
      {:error, _} -> inspect(ip)
      chars -> List.to_string(chars)
    end
  end

  defp format_ip(other), do: inspect(other)
end
