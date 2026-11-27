import Config

level =
  case System.get_env("LEMON_LOG_LEVEL") do
    nil ->
      nil

    "" ->
      nil

    raw ->
      case raw |> String.trim() |> String.downcase() do
        "debug" -> :debug
        "info" -> :info
        "notice" -> :notice
        "warning" -> :warning
        "warn" -> :warning
        "error" -> :error
        "critical" -> :critical
        "alert" -> :alert
        "emergency" -> :emergency
        _ -> nil
      end
  end

if is_atom(level) and not is_nil(level) do
  # Keep global logger and default handler aligned so env-level overrides
  # reliably suppress lower-severity logs (e.g., debug).
  config :logger, level: level
  config :logger, :default_handler, level: level
end

# Error reporting sink (Sentry). See docs/error-reporting.md. Dormant unless
# SENTRY_DSN is set: Sentry's own documented "disabled" mode is `dsn: nil`
# (the default), so absent the env var this block is skipped entirely and
# the sentry app boots inert, sending nothing.
#
# :sentry is an optional dependency of lemon_core, so a build that leaves it
# out skips this block too rather than configuring a handler module that does
# not exist. LemonCore.Application drops such handlers defensively as well.
sentry_dsn = System.get_env("SENTRY_DSN")

# Every Sentry event passes through LemonCore.SentryScrubber, which drops
# process state, last messages, exit reasons and message/exception bodies so
# prompts and answers never leave the node. Installed whenever :sentry is
# present (not only inside the DSN block below) because Sentry also reads
# SENTRY_DSN from the environment on its own.
if Code.ensure_loaded?(Sentry) do
  config :sentry, before_send: {LemonCore.SentryScrubber, :before_send}
end

if is_binary(sentry_dsn) and String.trim(sentry_dsn) != "" and
     Code.ensure_loaded?(Sentry.LoggerHandler) do
  sentry_environment =
    [System.get_env("LEMON_ENV"), System.get_env("SENTRY_ENVIRONMENT")]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
    |> case do
      nil -> to_string(config_env())
      env -> String.trim(env)
    end

  sentry_release =
    case Application.spec(:lemon_core, :vsn) do
      nil -> nil
      vsn -> to_string(vsn)
    end

  config :sentry,
    dsn: String.trim(sentry_dsn),
    environment_name: sentry_environment,
    release: sentry_release,
    enable_source_code_context: true,
    root_source_code_paths: [File.cwd!()]

  # Sentry.LoggerHandler only reports Logger metadata that already looks like
  # a crash/exit reason by default (capture_log_messages: false), so this
  # captures unhandled exceptions and process crashes without also mirroring
  # every Logger.error/warning call as a Sentry event.
  config :lemon_core, :logger, [
    {:handler, :sentry_handler, Sentry.LoggerHandler,
     %{
       config: %{
         metadata: [:file, :line],
         capture_log_messages: false,
         level: :error
       }
     }}
  ]
end

normalized_env = fn name ->
  case System.get_env(name) do
    value when is_binary(value) ->
      case String.trim(value) do
        "" -> nil
        trimmed -> trimmed
      end

    _ ->
      nil
  end
end

bind_ip = fn var, default ->
  case :inet.parse_address(to_charlist(System.get_env(var) || default)) do
    {:ok, ip} -> ip
    {:error, _} -> raise "Invalid #{var}: expected an IPv4 or IPv6 address"
  end
end

parse_runtime_integer = fn name, value, range ->
  case Integer.parse(to_string(value)) do
    {integer, ""} ->
      if integer in range do
        integer
      else
        raise "#{name} must be an integer from #{range.first} to #{range.last}"
      end

    _ ->
      raise "#{name} must be an integer from #{range.first} to #{range.last}"
  end
end

parse_runtime_boolean = fn name, value ->
  case String.downcase(value) do
    enabled when enabled in ["1", "true"] ->
      true

    disabled when disabled in ["0", "false"] ->
      false

    _ ->
      raise "#{name} must be true/false or 1/0"
  end
end

config :lemon_control_plane, :ip, bind_ip.("LEMON_CONTROL_PLANE_BIND_IP", "127.0.0.1")

config :lemon_control_plane,
       :allowed_origins,
       (normalized_env.("LEMON_CONTROL_PLANE_ALLOWED_ORIGINS") || "")
       |> String.split(",", trim: true)
       |> Enum.map(&String.trim/1)
       |> Enum.reject(&(&1 == ""))

# Unified opt-in External Ingress listener (default off, 127.0.0.1:4090).
ingress_config =
  []
  |> then(fn cfg ->
    case normalized_env.("LEMON_INGRESS_ENABLED") do
      nil -> cfg
      value -> Keyword.put(cfg, :enabled, parse_runtime_boolean.("LEMON_INGRESS_ENABLED", value))
    end
  end)
  |> then(fn cfg ->
    case normalized_env.("LEMON_INGRESS_BIND_IP") do
      nil -> cfg
      _ -> Keyword.put(cfg, :ip, bind_ip.("LEMON_INGRESS_BIND_IP", "127.0.0.1"))
    end
  end)
  |> then(fn cfg ->
    case normalized_env.("LEMON_INGRESS_PORT") do
      nil ->
        cfg

      value ->
        Keyword.put(
          cfg,
          :port,
          parse_runtime_integer.("LEMON_INGRESS_PORT", value, 0..65_535)
        )
    end
  end)

if ingress_config != [] do
  config :lemon_control_plane, :ingress, ingress_config
end

uploads_dir = normalized_env.("LEMON_WEB_UPLOADS_DIR")

if is_binary(uploads_dir) do
  config :lemon_web, :uploads_dir, uploads_dir
end

store_path = normalized_env.("LEMON_STORE_PATH")

if is_binary(store_path) do
  config :lemon_core, :store_runtime_override, backend_opts: [path: store_path]
  config :lemon_runtime, LemonCore.RunHistoryStore, path: store_path
  config :lemon_memory, LemonMemory.Store, path: store_path
  config :lemon_router, LemonRouter.RoutingFeedbackStore, path: store_path
end

control_plane_port = normalized_env.("LEMON_CONTROL_PLANE_PORT")

if is_binary(control_plane_port) do
  config :lemon_control_plane,
         :port,
         parse_runtime_integer.("LEMON_CONTROL_PLANE_PORT", control_plane_port, 1..65_535)
end

control_plane_operator_token = normalized_env.("LEMON_CONTROL_PLANE_OPERATOR_TOKEN")

if is_binary(control_plane_operator_token) do
  config :lemon_control_plane, :operator_token, control_plane_operator_token
end

control_plane_allow_unauthenticated_loopback =
  case normalized_env.("LEMON_CONTROL_PLANE_ALLOW_UNAUTHENTICATED_LOOPBACK") do
    nil ->
      false

    value ->
      parse_runtime_boolean.("LEMON_CONTROL_PLANE_ALLOW_UNAUTHENTICATED_LOOPBACK", value)
  end

config :lemon_control_plane,
       :allow_unauthenticated_loopback_operator,
       control_plane_allow_unauthenticated_loopback

goal_judge_model = normalized_env.("LEMON_GOAL_JUDGE_MODEL")

if is_binary(goal_judge_model) do
  config :lemon_automation, :goal_judge_model, goal_judge_model
end

# Optional public web origin published for RequestOrigin (both Operator Router
# and mounted LemonWeb.Endpoint share one allowlist).
web_public_origins =
  case normalized_env.("LEMON_WEB_HOST") do
    nil ->
      []

    host ->
      scheme = normalized_env.("LEMON_WEB_URL_SCHEME") || "https"

      if scheme not in ["http", "https"] do
        raise "LEMON_WEB_URL_SCHEME must be http or https"
      end

      default_url_port = if scheme == "https", do: "443", else: "80"

      url_port =
        parse_runtime_integer.(
          "LEMON_WEB_URL_PORT",
          normalized_env.("LEMON_WEB_URL_PORT") || default_url_port,
          1..65_535
        )

      ["#{scheme}://#{host}:#{url_port}"]
  end

config :lemon_control_plane, :public_origins, web_public_origins

# Secure session cookies behind a TLS-terminating proxy; explicit, never
# inferred from forwarded headers. Off keeps direct http://127.0.0.1 sign-in working.
config :lemon_web,
       :secure_cookies,
       (case normalized_env.("LEMON_WEB_SECURE_COOKIES") do
          nil -> false
          value -> parse_runtime_boolean.("LEMON_WEB_SECURE_COOKIES", value)
        end)

# The LiveView signing salt is derived from the per-install secret_key_base, so
# no committed value signs LiveView tokens.
live_view_signing_salt = fn secret_key_base ->
  :crypto.mac(:hmac, :sha256, secret_key_base, "lemon_web live_view signing salt")
  |> Base.url_encode64(padding: false)
  |> binary_part(0, 32)
end

# The source runtime (bin/lemon, MIX_ENV=dev) uses the launcher's persisted
# per-install secret; without one (e.g. `iex -S mix`) each boot gets a fresh one.
if config_env() == :dev do
  secret_key_base =
    normalized_env.("LEMON_WEB_SECRET_KEY_BASE") ||
      Base.url_encode64(:crypto.strong_rand_bytes(64), padding: false)

  config :lemon_web, LemonWeb.Endpoint,
    server: false,
    http: false,
    secret_key_base: secret_key_base,
    live_view: [signing_salt: live_view_signing_salt.(secret_key_base)]
end

if config_env() == :prod do
  release_name = System.get_env("RELEASE_NAME")

  required? = release_name == "lemon_runtime_full"
  secret_key_base = normalized_env.("LEMON_WEB_SECRET_KEY_BASE")

  if required? or is_binary(secret_key_base) do
    host = normalized_env.("LEMON_WEB_HOST") || "localhost"
    url_scheme = normalized_env.("LEMON_WEB_URL_SCHEME") || "https"

    if url_scheme not in ["http", "https"] do
      raise "LEMON_WEB_URL_SCHEME must be http or https"
    end

    url_port =
      parse_runtime_integer.(
        "LEMON_WEB_URL_PORT",
        System.get_env("LEMON_WEB_URL_PORT") ||
          if(url_scheme == "https", do: "443", else: "80"),
        1..65_535
      )

    secret_key_base =
      secret_key_base || System.fetch_env!("LEMON_WEB_SECRET_KEY_BASE")

    config :lemon_web, LemonWeb.Endpoint,
      url: [host: host, port: url_port, scheme: url_scheme],
      server: false,
      http: false,
      secret_key_base: secret_key_base,
      live_view: [signing_salt: live_view_signing_salt.(secret_key_base)]
  end
end
