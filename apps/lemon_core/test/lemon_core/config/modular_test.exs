defmodule LemonCore.Config.ModularTest do
  @moduledoc """
  Tests for the Config.Modular module.
  """
  use LemonPlatformTest.Testing.Case, async: false

  alias LemonCore.Config.Modular
  alias LemonCore.Config.ValidationError

  setup do
    # Store original env vars to restore later
    original_env = System.get_env()

    on_exit(fn ->
      # Clear test env vars
      [
        "LEMON_DEFAULT_MODEL",
        "LEMON_GATEWAY_ENABLE_WEBHOOK",
        "LEMON_LOG_LEVEL",
        "LEMON_TUI_THEME",
        "ANTHROPIC_API_KEY"
      ]
      |> Enum.each(&System.delete_env/1)

      # Restore original values
      original_env
      |> Enum.each(fn {key, value} ->
        System.put_env(key, value)
      end)
    end)

    :ok
  end

  test "malformed project TOML fails load and validation with its filename" do
    root = Path.join(System.tmp_dir!(), "config_truth_#{System.unique_integer([:positive])}")
    path = Path.join(root, ".lemon/config.toml")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "value = \n")
    on_exit(fn -> File.rm_rf!(root) end)

    error = assert_raise ValidationError, fn -> Modular.load(project_dir: root) end
    assert Exception.message(error) =~ path
    assert {:error, errors} = Modular.load_with_validation(project_dir: root)
    assert Enum.any?(errors, &String.contains?(&1, path))
    assert_raise ValidationError, fn -> LemonCore.Config.load_file(path) end
    assert LemonCore.Config.load_file(Path.join(root, "missing.toml")) == %{}
  end

  test "unknown choices fail normal loading without replacing or echoing them" do
    root = Path.join(System.tmp_dir!(), "config_choices_#{System.unique_integer([:positive])}")
    path = Path.join(root, ".lemon/config.toml")
    File.mkdir_p!(Path.dirname(path))
    on_exit(fn -> File.rm_rf!(root) end)

    File.write!(path, "[defaults]\nthinking_level = \"private-unknown-choice\"\n")
    error = assert_raise ValidationError, fn -> Modular.load(project_dir: root) end
    assert Exception.message(error) =~ path
    assert Exception.message(error) =~ "defaults.thinking_level"
    assert Exception.message(error) =~ "medium"
    refute Exception.message(error) =~ "private-unknown-choice"

    assert {:error, errors} = Modular.load_with_validation(project_dir: root)
    assert Enum.any?(errors, &String.contains?(&1, "defaults.thinking_level"))

    assert Modular.load(project_dir: root, validate: false).agent.default_thinking_level ==
             "private-unknown-choice"

    # The terminal client owns theme names (#640): an unknown one still loads.
    File.write!(path, "[tui]\ntheme = \"private-unknown-choice\"\n")
    assert Modular.load(project_dir: root).tui.theme == "private-unknown-choice"
  end

  test "removed settings and legacy warnings name the originating file" do
    root = Path.join(System.tmp_dir!(), "config_sources_#{System.unique_integer([:positive])}")
    path = Path.join(root, ".lemon/config.toml")
    File.mkdir_p!(Path.dirname(path))
    on_exit(fn -> File.rm_rf!(root) end)

    File.write!(path, "[runtime.cli]\nenabled = true\n")
    error = assert_raise ValidationError, fn -> Modular.load(project_dir: root) end
    assert Enum.any?(error.errors, &String.starts_with?(&1, path <> ": "))

    File.write!(path, "[agent]\ndefault_model = \"test-model\"\n")

    assert Enum.any?(
             Modular.deprecation_warnings(project_dir: root),
             &String.starts_with?(&1, path <> ": ")
           )
  end

  test "copyable example has no live placeholder bindings or plaintext Telegram token" do
    path = Path.expand("../../../../../examples/config.example.toml", __DIR__)
    assert {:ok, settings} = Toml.decode_file(path)
    assert {:ok, _config} = Modular.validate_settings(settings)
    refute Map.has_key?(settings["gateway"], "bindings")
    refute Map.has_key?(settings["gateway"], "projects")
    refute Map.has_key?(settings["gateway"], "telegram")
    refute Map.has_key?(settings["runtime"], "theme")
    assert settings["defaults"]["model"] == LemonCore.Config.Agent.resolve(%{}).default_model
  end

  test "provider invalid TOML types survive resolution for validation" do
    secret = "private-value-not-for-diagnostics"

    assert {:error, errors} =
             Modular.validate_settings(%{
               "providers" => %{
                 "custom" => %{"api" => [secret]},
                 "anthropic" => %{"auth_source" => 5, "api_key_secret" => [secret]}
               }
             })

    for path <-
          ~w(providers.custom.api providers.anthropic.auth_source providers.anthropic.api_key_secret) do
      assert Enum.any?(errors, &String.starts_with?(&1, path <> ":"))
    end

    refute Enum.any?(errors, &String.contains?(&1, secret))
  end

  describe "gateway.email validation from decoded TOML" do
    test "nested and flat email fields with TOML string keys are validated" do
      {:ok, settings} =
        Toml.decode("""
        [gateway.email]
        smtp_tls = "opportunistic"
        smtp_auth = "sometimes"
        smtp_port = 0
        smtp_ssl = "yes"
        smtp_timeout = -1
        smtp_tls_versions = ["sslv3"]
        webhook_token = ""

        [gateway.email.inbound]
        token = ""
        enabled = "yes"

        [gateway.email.outbound]
        relay = ""
        port = 99999
        tls = "requiered"
        auth = "maybe"
        ssl = "true"
        from = ""
        timeout = 0
        tls_versions = ["tlsv1.4"]
        """)

      assert {:error, errors} = Modular.validate_settings(settings)

      for path <- ~w(
            gateway.email.smtp_tls gateway.email.smtp_auth gateway.email.smtp_port
            gateway.email.smtp_ssl gateway.email.smtp_timeout gateway.email.smtp_tls_versions
            gateway.email.webhook_token
            gateway.email.inbound.token
            gateway.email.inbound.enabled
            gateway.email.outbound.relay gateway.email.outbound.port gateway.email.outbound.tls
            gateway.email.outbound.auth gateway.email.outbound.ssl gateway.email.outbound.from
            gateway.email.outbound.timeout gateway.email.outbound.tls_versions
          ) do
        assert Enum.any?(errors, &String.starts_with?(&1, path <> ":")),
               "expected an error for #{path}, got: #{inspect(errors)}"
      end
    end

    test "values the email adapter does not honor are rejected rather than downgraded" do
      # The SMTP adapter maps any tls/auth string other than always/never/if_available
      # to its default (opportunistic TLS), so "true" must not validate.
      for {key, value} <- [{"tls", "true"}, {"tls", true}, {"auth", "false"}] do
        settings = %{"gateway" => %{"email" => %{"outbound" => %{key => value}}}}
        assert {:error, errors} = Modular.validate_settings(settings)
        assert Enum.any?(errors, &String.starts_with?(&1, "gateway.email.outbound.#{key}:"))
      end
    end

    test "non-table email and webhook values are reported, not crashed on" do
      for section <- ["email", "webhook"] do
        assert {:error, errors} =
                 Modular.validate_settings(%{"gateway" => %{section => "x"}})

        assert "gateway.#{section}: must be a map" in errors
      end
    end

    test "gateway.sms, gateway.voice, and gateway.ingress fields from decoded TOML are validated" do
      {:ok, settings} =
        Toml.decode("""
        [gateway.sms]
        webhook_enabled = "yes"
        handoff_grace_ms = 0
        webhook_url = "not a url"

        [gateway.voice]
        enabled = "yes"
        public_url = "http://voice.example.com"
        twilio_auth_token = 123

        [gateway.ingress]
        enabled = "yes"
        bind = ""
        port = 70000
        """)

      assert {:error, errors} = Modular.validate_settings(settings)

      for path <- ~w(
            gateway.sms.webhook_enabled gateway.sms.handoff_grace_ms
            gateway.sms.webhook_url gateway.voice.enabled gateway.voice.public_url
            gateway.voice.twilio_auth_token
            gateway.ingress.enabled gateway.ingress.bind gateway.ingress.port
          ) do
        assert Enum.any?(errors, &String.starts_with?(&1, path <> ":")),
               "expected an error for #{path}, got: #{inspect(errors)}"
      end

      for section <- ["sms", "voice", "ingress"] do
        assert {:error, errors} = Modular.validate_settings(%{"gateway" => %{section => "x"}})
        assert "gateway.#{section}: must be a map" in errors
      end
    end

    test "TOML booleans are rejected for free-form string fields" do
      {:ok, settings} =
        Toml.decode("""
        [gateway.email]
        smtp_password = true
        webhook_token = false

        [gateway.email.inbound]
        token = true

        [gateway.email.outbound]
        username = true
        password = false
        relay = true
        from = false

        [gateway.sms]
        auth_token = true
        inbox_number = false

        [gateway.voice]
        twilio_auth_token = true
        llm_model = false
        """)

      assert {:error, errors} = Modular.validate_settings(settings)

      for path <- ~w(
            gateway.email.smtp_password gateway.email.webhook_token gateway.email.inbound.token
            gateway.email.outbound.username gateway.email.outbound.password
            gateway.email.outbound.relay gateway.email.outbound.from
            gateway.sms.auth_token gateway.sms.inbox_number
            gateway.voice.twilio_auth_token gateway.voice.llm_model
          ) do
        assert "#{path}: must be a string" in errors,
               "expected #{path} to be rejected, got: #{inspect(errors)}"
      end
    end

    test "a valid TOML email block passes" do
      {:ok, settings} =
        Toml.decode("""
        [gateway.email]
        smtp_tls = "always"
        attachment_max_bytes = 1000

        [gateway.email.inbound]
        token = "webhook-secret-token"
        allowed_senders = ["a@example.com"]

        [gateway.email.outbound]
        relay = "smtp.example.com"
        port = 587
        tls = "always"
        auth = "never"
        ssl = false
        from = "bot@example.com"
        tls_versions = ["tlsv1.2", "tlsv1.3"]
        """)

      assert {:ok, _config} = Modular.validate_settings(settings)
    end
  end

  describe "load/1" do
    test "returns a Modular config struct" do
      config = Modular.load()

      assert %Modular{} = config
      assert config.agent.__struct__ == LemonCore.Config.Agent
      assert config.tools.__struct__ == LemonCore.Config.Tools
      assert config.gateway.__struct__ == LemonCore.Config.Gateway
      assert config.logging.__struct__ == LemonCore.Config.Logging
      assert config.tui.__struct__ == LemonCore.Config.TUI
      assert config.providers.__struct__ == LemonCore.Config.Providers
    end

    test "uses default values when no config files exist" do
      config = Modular.load(project_dir: "/nonexistent")

      # Just verify the config struct is valid and has expected types
      # (actual values may be overridden by existing config files)
      assert is_binary(config.agent.default_provider)
      assert is_binary(config.agent.default_model)

      # Gateway defaults
      assert is_integer(config.gateway.max_concurrent_runs)
      refute Map.has_key?(config.gateway, :default_engine)
      refute Map.has_key?(config.gateway, :engines)
      assert is_map(config.gateway.enabled_channels)
      assert is_map(config.gateway.channels)

      # TUI defaults
      assert is_binary(config.tui.theme)
      assert is_boolean(config.tui.debug)

      # Logging defaults
      assert config.logging.level == nil or is_atom(config.logging.level)
    end

    test "environment variables override defaults" do
      System.put_env("LEMON_DEFAULT_MODEL", "gpt-4o")
      System.put_env("LEMON_GATEWAY_ENABLE_WEBHOOK", "true")
      System.put_env("LEMON_LOG_LEVEL", "debug")
      System.put_env("LEMON_TUI_THEME", "dark")

      config = Modular.load()

      assert config.agent.default_model == "gpt-4o"
      assert config.gateway.enable_webhook == true
      assert config.logging.level == :debug
      assert config.tui.theme == "dark"
    end
  end

  describe "global_path/0" do
    test "returns path to global config" do
      path = Modular.global_path()

      assert path =~ ".lemon/config.toml"
    end

    test "uses HOME environment variable" do
      original_home = System.get_env("HOME")
      System.put_env("HOME", "/test/home")

      on_exit(fn ->
        if original_home do
          System.put_env("HOME", original_home)
        else
          System.delete_env("HOME")
        end
      end)

      path = Modular.global_path()

      assert path == "/test/home/.lemon/config.toml"
    end
  end

  describe "project_path/1" do
    test "returns path to project config" do
      path = Modular.project_path("/my/project")

      assert path == "/my/project/.lemon/config.toml"
    end
  end

  describe "integration with modular config modules" do
    test "agent config is resolved correctly" do
      config = Modular.load()

      # Check that agent config has expected fields
      assert is_binary(config.agent.default_provider)
      assert is_binary(config.agent.default_model)
      assert is_map(config.agent.compaction)
      assert is_map(config.agent.retry)
    end

    test "tools config is resolved correctly" do
      config = Modular.load()

      assert is_boolean(config.tools.auto_resize_images)
      assert is_map(config.tools.web)
      assert is_map(config.tools.web.search)
      assert is_map(config.tools.web.fetch)
      refute Map.has_key?(config.tools, :wasm)
    end

    test "gateway config is resolved correctly" do
      config = Modular.load()

      assert is_integer(config.gateway.max_concurrent_runs)
      refute Map.has_key?(config.gateway, :default_engine)
      refute Map.has_key?(config.gateway, :engines)
      assert is_list(config.gateway.bindings)
      assert is_map(config.gateway.enabled_channels)
      assert is_map(config.gateway.channels)
    end

    test "providers config is resolved correctly" do
      config = Modular.load()

      assert is_map(config.providers.providers)
    end

    test "environment variables affect provider config" do
      System.put_env("ANTHROPIC_API_KEY", "sk-ant-test")

      config = Modular.load()

      assert config.providers.providers["anthropic"][:api_key] == "sk-ant-test"
    end
  end

  describe "config loading with mock files" do
    test "loads and merges global and project config" do
      # This test verifies the structure works
      # Actual file loading would require temp file setup
      config = Modular.load()

      # Just verify we get a valid config struct
      assert %Modular{} = config
    end
  end

  describe "removed engine routing settings" do
    test "load/1 hard rejects a legacy gateway engine selection" do
      project_dir =
        Path.join(
          System.tmp_dir!(),
          "modular_removed_engine_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(project_dir, ".lemon"))

      File.write!(Path.join(project_dir, ".lemon/config.toml"), """
      [gateway]
      default_engine = "codex"
      """)

      on_exit(fn -> File.rm_rf!(project_dir) end)

      error =
        assert_raise ValidationError, fn ->
          Modular.load(project_dir: project_dir)
        end

      assert error.message =~ "Configuration uses removed settings"
      assert Enum.any?(error.errors, &String.contains?(&1, "gateway.default_engine"))
      assert Enum.any?(error.errors, &String.contains?(&1, "Lemon runs natively"))
    end

    test "load/1 hard rejects a legacy gateway engine registry" do
      project_dir =
        Path.join(
          System.tmp_dir!(),
          "modular_removed_engine_registry_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(project_dir, ".lemon"))

      File.write!(Path.join(project_dir, ".lemon/config.toml"), """
      [gateway.engines.codex]
      module = "Legacy.CodexEngine"
      """)

      on_exit(fn -> File.rm_rf!(project_dir) end)

      error =
        assert_raise ValidationError, fn ->
          Modular.load(project_dir: project_dir)
        end

      assert error.message =~ "Configuration uses removed settings"
      assert Enum.any?(error.errors, &String.contains?(&1, "gateway.engines"))
      assert Enum.any?(error.errors, &String.contains?(&1, "Lemon runs natively"))
    end

    test "load/1 rejects removed runtime CLI settings" do
      project_dir =
        Path.join(
          System.tmp_dir!(),
          "modular_runtime_cli_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(project_dir, ".lemon"))

      File.write!(Path.join(project_dir, ".lemon/config.toml"), """
      [runtime.cli.isolated_vendor]
      engine = "vendor-internal"
      """)

      on_exit(fn -> File.rm_rf!(project_dir) end)

      error =
        assert_raise ValidationError, fn ->
          Modular.load(project_dir: project_dir)
        end

      assert Enum.any?(
               error.errors,
               &String.ends_with?(
                 &1,
                 "The [runtime.cli] section has been removed; all subagent tasks run natively."
               )
             )
    end
  end

  describe "per-call model gate layering" do
    setup do
      root = Path.join(System.tmp_dir!(), "config_gate_#{System.unique_integer([:positive])}")
      global = Path.join(root, "home/.lemon/config.toml")
      project = Path.join(root, "project")
      File.mkdir_p!(Path.dirname(global))
      File.mkdir_p!(Path.join(project, ".lemon"))
      saved_paths = Application.get_env(:lemon_core, :paths)
      Application.put_env(:lemon_core, :paths, global_config: global)

      on_exit(fn ->
        if saved_paths,
          do: Application.put_env(:lemon_core, :paths, saved_paths),
          else: Application.delete_env(:lemon_core, :paths)

        File.rm_rf!(root)
      end)

      write = fn path, body -> File.write!(path, "[runtime.task]\n" <> body) end

      load = fn ->
        task = Modular.load(project_dir: project).agent.task
        {task.per_call_model, task.per_call_model_allow}
      end

      %{
        global: global,
        project: Path.join(project, ".lemon/config.toml"),
        write: write,
        load: load
      }
    end

    test "defaults off and a project file cannot turn it on", ctx do
      assert ctx.load.() == {"off", nil}

      ctx.write.(ctx.project, ~s(per_call_model = "on"\nper_call_model_allow = ["a/b"]\n))
      assert ctx.load.() == {"off", ["a/b"]}

      ctx.write.(ctx.global, ~s(per_call_model = "off"\n))
      ctx.write.(ctx.project, ~s([agent.task]\nper_call_model = "on"\n))
      assert ctx.load.() == {"off", nil}
    end

    test "a project file can lower the mode and only intersect the allowlist", ctx do
      ctx.write.(ctx.global, ~s(per_call_model = "on"\nper_call_model_allow = ["a/b", "@smol"]\n))
      assert ctx.load.() == {"on", ["a/b", "@smol"]}

      ctx.write.(ctx.project, ~s(per_call_model_allow = ["@smol", "c/d"]\n))
      assert ctx.load.() == {"on", ["@smol"]}

      ctx.write.(ctx.project, ~s(per_call_model_allow = []\n))
      assert ctx.load.() == {"on", []}

      ctx.write.(ctx.project, ~s(per_call_model = "off"\n))
      assert ctx.load.() == {"off", ["a/b", "@smol"]}

      # Without an operator allowlist, a project list narrows "any model".
      ctx.write.(ctx.global, ~s(per_call_model = "on"\n))
      ctx.write.(ctx.project, ~s(per_call_model_allow = ["c/d"]\n))
      assert ctx.load.() == {"on", ["c/d"]}
    end

    test "invalid project values are reported, not silently widened", ctx do
      ctx.write.(ctx.global, ~s(per_call_model = "on"\n))
      ctx.write.(ctx.project, ~s(per_call_model = "always"\n))

      error =
        assert_raise ValidationError, fn ->
          Modular.load(project_dir: Path.dirname(Path.dirname(ctx.project)))
        end

      assert Exception.message(error) =~ "per_call_model"
    end
  end
end
