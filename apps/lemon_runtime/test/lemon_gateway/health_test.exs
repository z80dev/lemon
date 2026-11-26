defmodule LemonGateway.HealthTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import LemonGateway.Test.AppIsolation

  defmodule XmtpMissingStatusStub do
  end

  defmodule XmtpDisconnectedStub do
    def status do
      {:ok, %{mode: :mock, require_live: true, connected?: false, healthy?: true}}
    end
  end

  defmodule XmtpUnhealthyStub do
    def status do
      {:ok, %{mode: :mock, require_live: true, connected?: true, healthy?: false}}
    end
  end

  defmodule XmtpCrashingStub do
    def status, do: raise("xmtp status crashed")
  end

  setup do
    isolate_gateway([
      :transports,
      :commands,
      :health_checks
    ])

    Application.put_env(:lemon_core, :gateway_test_config, %{
      max_concurrent_runs: 1,
      enable_telegram: false,
      ingress: %{enabled: true}
    })

    Application.put_env(:lemon_gateway, :transports, [])
    Application.put_env(:lemon_gateway, :commands, [])

    {:ok, _} = Application.ensure_all_started(:lemon_runtime)

    :ok
  end

  test "health endpoint returns 200 when built-in checks pass" do
    conn = conn(:get, "/healthz") |> LemonGateway.Health.Router.call([])

    assert conn.status == 200

    body = Jason.decode!(conn.resp_body)
    assert body["ok"] == true

    assert Enum.map(body["checks"], &{&1["name"], &1["ok"]}) ==
             [{"supervisor", true}, {"ingress", true}]
  end

  test "health reports missing ingress when the satellite is disabled" do
    Application.stop(:lemon_runtime)
    Application.put_env(:lemon_core, :gateway_test_config, %{ingress: %{enabled: false}})
    assert {:ok, _} = Application.ensure_all_started(:lemon_runtime)

    conn = conn(:get, "/healthz") |> LemonGateway.Health.Router.call([])
    assert conn.status == 503
    body = Jason.decode!(conn.resp_body)

    assert Enum.map(body["checks"], &{&1["name"], &1["ok"]}) ==
             [{"supervisor", true}, {"ingress", false}]
  end

  test "custom health checks are supported and can fail readiness" do
    Application.put_env(:lemon_gateway, :health_checks, [
      {"forced_failure", fn -> {:error, :forced} end}
    ])

    conn = conn(:get, "/healthz") |> LemonGateway.Health.Router.call([])

    assert conn.status == 503

    body = Jason.decode!(conn.resp_body)
    assert body["ok"] == false

    assert Enum.any?(body["checks"], fn check ->
             check["name"] == "forced_failure" and check["ok"] == false
           end)
  end

  test "xmtp readiness check fails health when xmtp is enabled but not live" do
    Application.stop(:lemon_runtime)

    Application.put_env(:lemon_core, :gateway_test_config, %{
      max_concurrent_runs: 1,
      enable_telegram: false,
      enable_xmtp: true,
      ingress: %{enabled: true},
      xmtp: %{
        require_live: true,
        mock_mode: true,
        connect_timeout_ms: 200
      }
    })

    {:ok, _} = Application.ensure_all_started(:lemon_runtime)

    conn = conn(:get, "/healthz") |> LemonGateway.Health.Router.call([])
    assert conn.status == 503

    body = Jason.decode!(conn.resp_body)

    assert Enum.any?(body["checks"], fn check ->
             check["name"] == "xmtp_transport" and check["ok"] == false
           end)
  end

  test "xmtp readiness check distinguishes missing channel module" do
    enable_xmtp()

    check = xmtp_health_check(:"Elixir.LemonGateway.HealthTest.MissingXmtpModule")

    assert check.ok == false
    assert check.error =~ ":xmtp_module_not_loaded"
  end

  test "xmtp readiness check distinguishes missing status callback" do
    enable_xmtp()

    check = xmtp_health_check(XmtpMissingStatusStub)

    assert check.ok == false
    assert check.error =~ ":xmtp_status_unavailable"
  end

  test "xmtp readiness check distinguishes disconnected and unhealthy transport" do
    enable_xmtp()

    check = xmtp_health_check(XmtpDisconnectedStub)
    assert check.ok == false
    assert check.error =~ ":xmtp_not_connected"

    check = xmtp_health_check(XmtpUnhealthyStub)
    assert check.ok == false
    assert check.error =~ ":xmtp_unhealthy"
  end

  test "xmtp readiness check reports status callback crashes without raising" do
    enable_xmtp()

    check = xmtp_health_check(XmtpCrashingStub)

    assert check.ok == false
    assert check.error =~ "xmtp status crashed"
  end

  defp enable_xmtp do
    Application.put_env(:lemon_core, :gateway_test_config, %{
      max_concurrent_runs: 1,
      enable_telegram: false,
      ingress: %{enabled: true},
      enable_xmtp: true
    })
  end

  defp xmtp_health_check(transport_module) do
    LemonGateway.Health.status(xmtp_transport_module: transport_module)
    |> Map.fetch!(:checks)
    |> Enum.find(&(&1.name == "xmtp_transport"))
  end
end
