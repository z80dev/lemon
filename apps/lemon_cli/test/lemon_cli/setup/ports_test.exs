defmodule LemonCli.Setup.PortsTest do
  use ExUnit.Case, async: false

  alias LemonCli.Setup.Ports
  alias LemonPlatformTest.Testing.HermeticEnv

  setup do
    previous = HermeticEnv.snapshot_env(~w(LEMON_CONTROL_PLANE_PORT))

    on_exit(fn -> HermeticEnv.restore_env(previous) end)
  end

  test "a listening port is not free; the same port is free once released" do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)

    refute Ports.free?(port)

    :gen_tcp.close(socket)
    assert Ports.free?(port)
  end

  test "suggestions skip busy and reserved ports and stay near the original" do
    assert Ports.suggest(4040, [4041], &(&1 != 4042)) == 4043
    assert Ports.suggest(4040, [], fn _ -> false end) == nil
    assert Ports.suggest(65_535, [], fn _ -> true end) == nil
  end

  test "requirements and labels cover only the unified operator port" do
    assert Ports.required(:runtime_full) == [:control]
    assert Ports.required(:runtime_min) == [:control]
    assert Ports.label(:control) == "control plane"
  end

  test "save persists LEMON_CONTROL_PLANE_PORT and applies it to the process env", %{test: test} do
    tmp = Path.join(System.tmp_dir!(), "ports_test_#{test}_default.env")
    on_exit(fn -> File.rm(tmp) end)

    assert {:ok, ^tmp} = Ports.save(%{control: 4042}, ports_path: tmp)
    content = File.read!(tmp)

    assert content == "LEMON_CONTROL_PLANE_PORT=4042\n"
    assert System.get_env("LEMON_CONTROL_PLANE_PORT") == "4042"
  end
end
