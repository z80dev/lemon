defmodule LemonGateway.IngressBootTest do
  use ExUnit.Case, async: false

  alias LemonControlPlane.HTTP.IngressServer
  alias LemonCore.Config.Modular
  alias LemonGateway.IngressSupervisor
  alias LemonGateway.Sms.{InboxStore, TwilioSignature}

  @example Path.expand("../../../../examples/config.example.toml", __DIR__)
  @ingress_off "[gateway.ingress]\nenabled = false"
  @ingress_on "[gateway.ingress]\nenabled = true"
  @ingress_env "LEMON_GATEWAY_INGRESS_ENABLED"
  @env_vars ~w(HOME LEMON_GATEWAY_INGRESS_ENABLED LEMON_GATEWAY_ENABLE_WEBHOOK
               LEMON_SMS_WEBHOOK_ENABLED TWILIO_AUTH_TOKEN TWILIO_WEBHOOK_URL)
  @token "local-ingress-test-token"

  setup do
    running? = List.keymember?(Application.started_applications(), :lemon_runtime, 0)
    saved_env = Enum.map(@env_vars, &{&1, System.get_env(&1)})

    saved_app_env =
      [
        {:lemon_core, :gateway_test_config},
        {:lemon_gateway, :transports},
        {:lemon_control_plane, :ingress}
      ]
      |> Enum.map(fn {app, key} -> {app, key, Application.fetch_env(app, key)} end)

    home = Path.join(System.tmp_dir!(), "lemon_ingress_#{System.unique_integer([:positive])}")
    path = Path.join(home, ".lemon/config.toml")
    File.mkdir_p!(Path.dirname(path))

    on_exit(fn ->
      _ = Application.stop(:lemon_runtime)

      Enum.each(saved_app_env, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)

      Enum.each(saved_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)

      LemonCore.ConfigCache.clear()
      File.rm_rf!(home)
      if running?, do: assert({:ok, _} = Application.ensure_all_started(:lemon_runtime))
    end)

    _ = Application.stop(:lemon_runtime)
    Enum.each(@env_vars, &System.delete_env/1)
    Enum.each(saved_app_env, fn {app, key, _} -> Application.delete_env(app, key) end)
    Application.put_env(:lemon_control_plane, :ingress, port: 0)
    System.put_env("HOME", home)
    LemonCore.ConfigCache.clear()

    example = File.read!(@example)
    assert example =~ @ingress_off

    %{
      path: path,
      example: example,
      enabled_example: String.replace(example, @ingress_off, @ingress_on)
    }
  end

  test "shipped config defaults to execution-only and binds no External Ingress listener", %{
    path: path,
    example: example
  } do
    boot_gateway(path, example)
    refute Process.whereis(IngressSupervisor)
    refute IngressServer.running?()
  end

  test "environment can enable gateway ingress without opening External Ingress when no surface is enabled",
       %{path: path, example: example} do
    System.put_env(@ingress_env, "true")
    boot_gateway(path, example)
    assert is_pid(Process.whereis(IngressSupervisor))
    refute IngressServer.running?()
  end

  test "environment can disable TOML-enabled ingress", %{path: path, enabled_example: config} do
    System.put_env(@ingress_env, "false")
    boot_gateway(path, config)
    refute Process.whereis(IngressSupervisor)
    refute IngressServer.running?()
  end

  test "gateway ingress validates enabled, bind, port and rejects unknown keys" do
    for {ingress, error} <- [
          {true, "gateway.ingress: must be a map"},
          {%{"enabled" => "true"}, "gateway.ingress.enabled: must be a boolean"},
          {%{"bind" => ""}, "gateway.ingress.bind: cannot be empty"},
          {%{"port" => 70_000}, "gateway.ingress.port: must be between 1 and 65535"},
          {%{"enable" => true}, "gateway.ingress: only enabled, bind and port keys are supported"}
        ] do
      assert {:error, errors} = Modular.validate_settings(%{"gateway" => %{"ingress" => ingress}})
      assert error in errors
    end

    assert {:ok, _} =
             Modular.validate_settings(%{
               "gateway" => %{
                 "ingress" => %{"enabled" => true, "bind" => "127.0.0.1", "port" => 4090}
               }
             })
  end

  test "TOML-only generic webhook accepts a bearer-authenticated run via unified External Ingress",
       %{
         path: path,
         enabled_example: config
       } do
    config = String.replace(config, "enable_webhook = false", "enable_webhook = true")

    boot_gateway(
      path,
      config <>
        """

        [gateway.webhook.integrations.ingress-smoke]
        token = "#{@token}"
        mode = "async"
        agent_id = "default"
        """
    )

    assert IngressServer.running?()
    {:ok, {{127, 0, 0, 1}, port}} = IngressServer.listener_info()
    body = Jason.encode!(%{prompt: "Ingress smoke test"})
    assert {401, _} = post(port, "/webhooks/ingress-smoke", "application/json", body, [])

    assert {202, response} =
             post(port, "/webhooks/ingress-smoke", "application/json", body,
               authorization: "Bearer #{@token}"
             )

    assert %{"status" => "accepted", "run_id" => run_id} = Jason.decode!(response)
    assert is_binary(run_id) and run_id != ""
    _ = LemonRouter.abort_run(run_id)

    # Disabled surfaces return 404 on the shared ingress listener
    assert {404, _} = post_form(port, "/webhooks/twilio/sms", %{"MessageSid" => "SM1"}, [])
    assert {404, _} = post_form(port, "/webhooks/twilio/voice", %{"CallSid" => "CA1"}, [])
  end

  test "TOML-only SMS accepts and stores a signed message via unified External Ingress", %{
    path: path,
    enabled_example: config
  } do
    url = "https://sms.example.com/webhooks/twilio/sms"

    boot_gateway(
      path,
      config <>
        """

        [gateway.sms]
        webhook_enabled = true
        webhook_url = "#{url}"
        auth_token = "#{@token}"
        """
    )

    assert IngressServer.running?()
    {:ok, {{127, 0, 0, 1}, port}} = IngressServer.listener_info()
    sid = "SM-ingress-#{System.unique_integer([:positive])}"
    on_exit(fn -> InboxStore.delete(sid) end)
    params = %{"MessageSid" => sid, "Body" => "Your code is 123456"}

    assert {403, _} = post_form(port, "/webhooks/twilio/sms", params, [])
    assert InboxStore.get(sid) == nil

    assert {200, "<Response></Response>"} =
             post_form(port, "/webhooks/twilio/sms", params, twilio_headers(url, params))

    assert %{"message_sid" => ^sid, "body" => "Your code is 123456"} = InboxStore.get(sid)
  end

  test "TOML-only voice accepts a signed call and returns streaming TwiML via unified External Ingress",
       %{
         path: path,
         enabled_example: config
       } do
    origin = "https://voice.example.com"

    boot_gateway(
      path,
      config <>
        """

        [gateway.voice]
        enabled = true
        public_url = "#{origin}"
        twilio_auth_token = "#{@token}"
        """
    )

    assert IngressServer.running?()
    {:ok, {{127, 0, 0, 1}, port}} = IngressServer.listener_info()
    route = "/webhooks/twilio/voice"
    params = %{"CallSid" => "CA-smoke"}
    assert {403, _} = post_form(port, route, params, [])
    assert {200, twiml} = post_form(port, route, params, twilio_headers(origin <> route, params))
    assert twiml =~ ~s(<Stream url="wss://voice.example.com/webhooks/twilio/voice/stream">)
    assert twiml =~ ~s(name="token" value=")
  end

  defp boot_gateway(path, config) do
    File.write!(path, config)
    assert {:ok, _} = Application.ensure_all_started(:lemon_runtime)
  end

  defp twilio_headers(url, params),
    do: [{:"x-twilio-signature", TwilioSignature.signature(@token, url, params)}]

  defp post_form(port, route, params, headers) do
    post(port, route, "application/x-www-form-urlencoded", URI.encode_query(params), headers)
  end

  defp post(port, route, type, body, headers) do
    headers = Enum.map(headers, fn {key, value} -> {to_charlist(key), to_charlist(value)} end)
    request = {~c"http://127.0.0.1:#{port}#{route}", headers, to_charlist(type), body}

    assert {:ok, {{_, status, _}, _, response}} =
             :httpc.request(:post, request, [timeout: 5_000], body_format: :binary)

    {status, response}
  end
end
