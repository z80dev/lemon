defmodule LemonControlPlane.Auth.AuthorizeExpirationTest do
  @moduledoc """
  Tests for Authorize.from_params handling of expired tokens.

  Per parity requirements, expired tokens should be treated as auth errors,
  not fall through to unauthenticated path.
  """
  use ExUnit.Case, async: false

  alias LemonControlPlane.Auth.{Authorize, TokenStore}
  alias LemonRuntime.DB

  setup do
    on_exit(fn ->
      try do
        DB.truncate_tables!(["session_tokens", "session_token_heads"])
      rescue
        _ -> :ok
      end
    end)

    :ok
  end

  describe "from_params/2 with expired token" do
    test "returns unauthorized error for expired token" do
      token = "expired-auth-token-#{System.unique_integer([:positive])}"

      :ok =
        TokenStore.put_record(token, %{
          token: token,
          identity: %{"type" => "node", "nodeId" => "node-123"},
          issued_at_ms: System.system_time(:millisecond) - 60_000,
          expires_at_ms: System.system_time(:millisecond) - 1000
        })

      result =
        Authorize.from_params(
          %{
            "auth" => %{"token" => token}
          },
          local?: false
        )

      assert {:error, {:unauthorized, message, details}} = result
      assert message =~ "expired"
      assert details == %{"reason" => "session_expired"}
    end

    test "returns unauthorized error for invalid token" do
      result =
        Authorize.from_params(
          %{
            "auth" => %{"token" => "nonexistent-token-123"}
          },
          local?: false
        )

      assert {:error, {:unauthorized, message, details}} = result
      assert message =~ "Invalid"
      assert details == %{"reason" => "session_invalid"}
    end

    test "returns unavailable error when store is down" do
      pid = Process.whereis(DB)

      if is_pid(pid) do
        Process.unregister(DB)

        on_exit(fn ->
          if Process.alive?(pid) and not is_pid(Process.whereis(DB)) do
            Process.register(pid, DB)
          end
        end)

        result =
          Authorize.from_params(
            %{
              "auth" => %{"token" => "some-token-during-outage"}
            },
            local?: false
          )

        assert {:error, {:unavailable, message}} = result
        assert message == "Session store is unavailable"

        Process.register(pid, DB)
      end
    end

    test "valid token returns auth context successfully" do
      token = "valid-auth-token-#{System.unique_integer([:positive])}"

      {:ok, _} =
        TokenStore.store(token, %{
          "type" => "node",
          "nodeId" => "node-456"
        })

      {:ok, auth_ctx} =
        Authorize.from_params(
          %{
            "auth" => %{"token" => token}
          },
          local?: false
        )

      assert auth_ctx.role == :node
      assert :invoke in auth_ctx.scopes
      assert :event in auth_ctx.scopes
    end

    test "empty token falls through to params-based auth" do
      {:ok, auth_ctx} =
        Authorize.from_params(
          %{
            "auth" => %{"token" => ""},
            "role" => "operator"
          },
          local?: true
        )

      assert auth_ctx.role == :operator
    end

    test "nil token cannot establish a node role" do
      assert {:error, {:unauthorized, message}} =
               Authorize.from_params(
                 %{
                   "auth" => %{"token" => nil},
                   "role" => "node"
                 },
                 local?: false
               )

      assert message =~ "node session token is required"
    end

    test "no token provided uses params-based auth" do
      {:ok, auth_ctx} =
        Authorize.from_params(
          %{
            "role" => "operator",
            "scopes" => ["operator.admin", "operator.read"]
          },
          local?: true
        )

      assert auth_ctx.role == :operator
      assert :admin in auth_ctx.scopes
      assert :read in auth_ctx.scopes
    end
  end

  describe "from_params/2 with string keys (JSON reload)" do
    test "handles expired token with string keys in store" do
      token = "expired-string-auth-#{System.unique_integer([:positive])}"

      :ok =
        TokenStore.put_record(token, %{
          "token" => token,
          "identity" => %{"type" => "node"},
          "issued_at_ms" => System.system_time(:millisecond) - 60_000,
          "expires_at_ms" => System.system_time(:millisecond) - 1000
        })

      result =
        Authorize.from_params(
          %{
            "auth" => %{"token" => token}
          },
          local?: false
        )

      assert {:error, {:unauthorized, message, details}} = result
      assert message =~ "expired"
      assert details == %{"reason" => "session_expired"}
    end

    test "handles valid token with string keys in store" do
      token = "valid-string-auth-#{System.unique_integer([:positive])}"

      :ok =
        TokenStore.put_record(token, %{
          "token" => token,
          "identity" => %{"type" => "node", "nodeId" => "node-789"},
          "issued_at_ms" => System.system_time(:millisecond),
          "expires_at_ms" => System.system_time(:millisecond) + 60_000
        })

      {:ok, auth_ctx} =
        Authorize.from_params(
          %{
            "auth" => %{"token" => token}
          },
          local?: false
        )

      assert auth_ctx.role == :node
      assert :invoke in auth_ctx.scopes
      assert :event in auth_ctx.scopes
    end
  end
end
