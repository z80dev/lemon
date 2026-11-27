defmodule LemonControlPlane.Doctor.Checks.ListenersTest do
  use ExUnit.Case, async: false

  alias LemonControlPlane.Doctor.Checks.Listeners

  # Every listener is supplied explicitly so the suite never inspects a real
  # socket, a real epmd or this VM's distribution settings.
  @loopback [
    observed_binds: %{},
    operator_ip: {127, 0, 0, 1},
    operator_port: 4040,
    ingress_enabled: false,
    epmd_status: :loopback,
    distribution_status: :not_active
  ]

  defp check(overrides, name) do
    @loopback
    |> Keyword.merge(overrides)
    |> Listeners.run()
    |> Enum.find(&(&1.name == name))
  end

  describe "configured HTTP listeners" do
    test "a loopback release default passes operator and skips disabled ingress" do
      checks = Listeners.run(@loopback)

      assert Enum.map(checks, & &1.name) == [
               "listeners.operator",
               "listeners.ingress",
               "listeners.epmd",
               "listeners.distribution"
             ]

      assert check([], "listeners.operator").status == :pass

      assert check([], "listeners.operator").message ==
               "Operator is configured to bind loopback (127.0.0.1:4040)."

      assert check([], "listeners.ingress").status == :skip
      assert check([], "listeners.ingress").message =~ "disabled"
      assert check([], "listeners.epmd").status == :pass
      assert check([], "listeners.distribution").status == :skip
    end

    test "an exposed running listener overrides new loopback configuration" do
      exposed = check([observed_binds: %{4040 => :wildcard}], "listeners.operator")
      assert exposed.status == :warn
      assert exposed.message =~ "listener is bound to *:4040"
      assert exposed.remediation =~ "restart Lemon"

      lan =
        check(
          [
            ingress_enabled: true,
            ingress_ip: {127, 0, 0, 1},
            ingress_port: 4090,
            observed_binds: %{4090 => {:non_loopback, "192.168.1.9"}}
          ],
          "listeners.ingress"
        )

      assert lan.status == :warn
      assert lan.message =~ "192.168.1.9:4090"
    end

    test "a non-loopback bind is reported as configured, never as proven exposure" do
      operator = check([operator_ip: {0, 0, 0, 0}], "listeners.operator")

      assert operator.status == :warn

      assert operator.message ==
               "Operator is configured to bind 0.0.0.0:4040; ensure TLS or an encrypted overlay protects this bind."

      assert operator.remediation =~ "Bind to loopback (127.0.0.1)"
    end

    test "an enabled External Ingress listener is checked like the operator listener" do
      passing =
        check(
          [ingress_enabled: true, ingress_ip: {127, 0, 0, 1}, ingress_port: 4090],
          "listeners.ingress"
        )

      assert passing.status == :pass

      assert passing.message =~
               "External ingress is configured to bind loopback (127.0.0.1:4090)."

      warning =
        check(
          [ingress_enabled: true, ingress_ip: {0, 0, 0, 0}, ingress_port: 4090],
          "listeners.ingress"
        )

      assert warning.status == :warn
      assert warning.message =~ "ensure TLS or an encrypted overlay protects this bind"
    end
  end

  describe "epmd" do
    test "a wildcard bind names the stale instance and the recovery steps" do
      stale = check([epmd_status: :wildcard], "listeners.epmd")

      assert stale.status == :warn
      assert stale.message =~ "epmd listener is bound to all interfaces (*:4369)"
      assert stale.message =~ "stale instance from before the upgrade"
      assert stale.remediation =~ "Stop Lemon with `lemon stop`"
      assert stale.remediation =~ "epmd -kill"
      assert stale.remediation =~ "restart your computer"
    end

    test "a specific non-loopback bind warns with the observed address" do
      exposed = check([epmd_status: {:non_loopback, "192.168.1.10"}], "listeners.epmd")

      assert exposed.status == :warn
      assert exposed.message =~ "epmd listener is bound to 192.168.1.10:4369"
      assert exposed.remediation =~ "epmd -kill"
    end

    test "loopback and absent epmd pass" do
      assert check([epmd_status: :loopback], "listeners.epmd").message =~
               "epmd listener is bound to loopback (127.0.0.1:4369)."

      absent = check([epmd_status: :not_running], "listeners.epmd")
      assert absent.status == :pass
      assert absent.message =~ "epmd is not running"
    end

    test "an unclassifiable socket warns instead of passing as safe" do
      unknown = check([epmd_status: :unknown], "listeners.epmd")

      assert unknown.status == :warn
      assert unknown.message =~ "bind address could not be determined"
      assert unknown.remediation =~ "epmd -kill"
    end
  end

  describe "distribution" do
    test "a configured loopback interface passes" do
      configured =
        check([distribution_status: {:configured, {127, 0, 0, 1}}], "listeners.distribution")

      assert configured.status == :pass

      assert configured.message ==
               "Erlang distribution is configured to bind 127.0.0.1 (inet_dist_use_interface)."
    end

    test "a configured non-loopback interface warns as configured" do
      configured =
        check([distribution_status: {:configured, {0, 0, 0, 0}}], "listeners.distribution")

      assert configured.status == :warn

      assert configured.message ==
               "Erlang distribution is configured to bind 0.0.0.0; ensure TLS or an encrypted overlay protects this bind."

      assert configured.remediation =~ "inet_dist_use_interface {127,0,0,1}"
    end

    test "an inactive node is skipped" do
      inactive = check([distribution_status: :not_active], "listeners.distribution")

      assert inactive.status == :skip
      assert inactive.message =~ "not active"
    end

    test "an active node without a configured interface reports unknown, never loopback" do
      unknown = check([distribution_status: :unknown], "listeners.distribution")

      assert unknown.status == :warn
      assert unknown.message =~ "listener address is unknown"
      refute unknown.message =~ "loopback"
      assert unknown.remediation =~ "inet_dist_use_interface {127,0,0,1}"
    end
  end
end
