defmodule LemonCore.Runtime.EnvTest do
  # async: false — tests call System.put_env/delete_env which mutates shared process state
  use ExUnit.Case, async: false

  alias LemonCore.Runtime.Env

  describe "resolve/0" do
    test "returns default port when env var is unset" do
      clear_env(["LEMON_CONTROL_PLANE_PORT"])

      env = Env.resolve()

      assert env.control_port == 4040
    end

    test "reads port from environment variable" do
      System.put_env("LEMON_CONTROL_PLANE_PORT", "5050")

      env = Env.resolve()

      assert env.control_port == 5050
    after
      clear_env(["LEMON_CONTROL_PLANE_PORT"])
    end

    test "falls back to defaults for malformed port values" do
      System.put_env("LEMON_CONTROL_PLANE_PORT", "not_a_port")

      env = Env.resolve()

      assert env.control_port == 4040
    after
      System.delete_env("LEMON_CONTROL_PLANE_PORT")
    end
  end

  describe "debug?/0" do
    test "returns false when debug vars are absent" do
      clear_env(["LEMON_DEBUG", "LEMON_LOG_LEVEL"])
      refute Env.debug?()
    end

    test "returns true when LEMON_DEBUG=1" do
      System.put_env("LEMON_DEBUG", "1")
      assert Env.debug?()
    after
      System.delete_env("LEMON_DEBUG")
    end

    test "returns true when LEMON_LOG_LEVEL=debug" do
      System.put_env("LEMON_LOG_LEVEL", "debug")
      assert Env.debug?()
    after
      System.delete_env("LEMON_LOG_LEVEL")
    end
  end

  describe "node_name/0" do
    test "returns default when env var is unset" do
      System.delete_env("LEMON_GATEWAY_NODE_NAME")
      assert Env.node_name() == "lemon"
    end

    test "reads from LEMON_GATEWAY_NODE_NAME" do
      System.put_env("LEMON_GATEWAY_NODE_NAME", "mynode")
      assert Env.node_name() == "mynode"
    after
      System.delete_env("LEMON_GATEWAY_NODE_NAME")
    end
  end

  describe "node_cookie/0" do
    test "returns nil when env vars are unset" do
      clear_env(["LEMON_GATEWAY_NODE_COOKIE", "LEMON_GATEWAY_COOKIE"])
      assert Env.node_cookie() == nil
    end

    test "reads from LEMON_GATEWAY_NODE_COOKIE" do
      System.put_env("LEMON_GATEWAY_NODE_COOKIE", "mysecret")
      assert Env.node_cookie() == "mysecret"
    after
      System.delete_env("LEMON_GATEWAY_NODE_COOKIE")
    end
  end

  describe "require_prod_cookie!/0" do
    test "raises when no cookie env var is set" do
      clear_env(["LEMON_GATEWAY_NODE_COOKIE", "LEMON_GATEWAY_COOKIE"])

      assert_raise RuntimeError, ~r/production.*cookie/i, fn ->
        Env.require_prod_cookie!()
      end
    end

    test "raises when the hardcoded dev cookie is configured explicitly" do
      System.put_env("LEMON_GATEWAY_NODE_COOKIE", "lemon_gateway_dev_cookie")

      assert_raise RuntimeError, ~r/default dev cookie/i, fn ->
        Env.require_prod_cookie!()
      end
    after
      System.delete_env("LEMON_GATEWAY_NODE_COOKIE")
    end

    test "succeeds when a non-default cookie is configured" do
      System.put_env("LEMON_GATEWAY_NODE_COOKIE", "my-strong-secret-cookie")

      assert :ok = Env.require_prod_cookie!()
    after
      System.delete_env("LEMON_GATEWAY_NODE_COOKIE")
    end
  end

  describe "apply_ports/1" do
    test "applies control_port to :lemon_control_plane :port" do
      original = Application.fetch_env(:lemon_control_plane, :port)

      try do
        assert :ok = Env.apply_ports(%Env{control_port: 5151})
        assert Application.get_env(:lemon_control_plane, :port) == 5151
      after
        case original do
          {:ok, val} -> Application.put_env(:lemon_control_plane, :port, val)
          :error -> Application.delete_env(:lemon_control_plane, :port)
        end
      end
    end
  end

  defp clear_env(keys) do
    Enum.each(keys, &System.delete_env/1)
  end
end
