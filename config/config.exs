# This file is responsible for configuring your umbrella
# and **all applications** and their dependencies with the
# help of the Config module.
#
# Note that all applications in your umbrella share the
# same configuration and dependencies, which is why they
# all use the same configuration file. If you want different
# configurations or dependencies per app, it is best to
# move said applications out of the umbrella.
import Config

config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase

config :phoenix, :json_library, Jason

config :phoenix, :filter_parameters, [
  "password",
  "secret",
  "token",
  "credential_ref",
  "credentialRef",
  "params",
  # Private conversation and automation content typed into Lemon Web forms.
  "prompt",
  "objective",
  "message",
  "guidance"
]

config :logger, :default_formatter,
  metadata: [
    :action,
    :conn_id,
    :accepted_at_ms,
    :session_id,
    :original_message_count,
    :restored_message_count,
    :violations,
    :sim_id,
    :turn
  ]

# Shared native task/background-session capacity.
config :coding_agent, :task_max_concurrency, 8

# Background process launch callbacks (not live process lifetimes).
config :coding_agent, :lane_caps, background_exec: 8

config :coding_agent, :async_followups, default_queue_mode: :followup

# `lemon-bot` on this machine serves http://127.0.0.1:4100 by default. Trust that one
# literal-loopback product origin for native follow-up and cron admission callbacks so
# the same-machine Bot needs no extra configuration. Setting
# LEMON_NATIVE_FOLLOWUP_ALLOWED_ORIGINS / LEMON_CRON_ADMISSION_ALLOWED_ORIGINS replaces it.
config :lemon_router, :native_followup_allowed_origins, ["http://127.0.0.1:4100"]
config :lemon_automation, :cron_admission_allowed_origins, ["http://127.0.0.1:4100"]

# CLI-owned doctor checks register with LemonCore.Doctor (which lives in
# lemon_runtime). Runtime/agent/memory checks are built into LemonCore.Doctor.
# Modules missing from a given build are skipped.
config :lemon_runtime, :doctor_checks, [
  LemonCli.Doctor.Providers,
  LemonCli.Doctor.BotAdmission,
  LemonCli.Doctor.Toolchain
]

# Per-platform `[gateway.<id>]` config sections. Each module owns its section,
# its `enable_<id>` flag, its environment variables and its validation rules,
# so LemonCore.Config.Gateway never names a chat platform.
# See LemonCore.Config.Gateway.Channel.
config :lemon_core, :gateway_channels, [
  LemonChannels.Adapters.Telegram.Config,
  LemonChannels.Adapters.Discord.Config,
  LemonChannels.Adapters.Xmtp.Config,
  LemonControlPlane.A2A.Config
]

# Optional catalog metadata lets core validate custom LSP entries without a
# compile-time dependency on the language-server driver.
config :lemon_core, :lsp_catalog, LemonLsp.Servers

# Tables of optional drivers under `[runtime.tools.<id>]`. Each owner resolves
# and validates its own table and environment overrides, so LemonCore.Config
# never names a driver. See LemonCore.Config.Tools.Section.
config :lemon_core, :tool_sections, [LemonBrowser.Config]

# Operator-only external secret source adapters. The encrypted store and
# custom argv-only sources continue to work without a product registration.
config :lemon_core, :secret_source_types,
  onepassword: LemonAgent.Secrets.Source.OnePassword,
  bitwarden: LemonAgent.Secrets.Source.Bitwarden

config :lemon_core, :provider_auth_extension, LemonAgent.ModelRuntime.OmpAuthConfig

# Environment-variable declarations live with the app that reads them; the
# framework in LemonCore.Env aggregates whatever is loaded. Apps missing from a
# given build are skipped, so this list is a superset, not a requirement.
config :lemon_core, :env_registries, [
  LemonCore.Env.Declarations,
  LemonAi.Env,
  LemonAgent.Env,
  CodingAgent.Env,
  LemonAutomation.Env,
  LemonBrowser.Env,
  LemonChannels.Env,
  LemonComputerUse.Env,
  LemonControlPlane.Env,
  LemonEvals.Env,
  LemonGateway.Env,
  LemonHoncho.Env,
  LemonOmp.Env,
  LemonRouter.Env,
  LemonSkills.Env,
  LemonWeb.Env
]

# Every adapter listed here must be startable from canonical config: its
# platform section is registered under `:gateway_channels` above (Email reads
# the `[gateway.email]` block). WhatsApp was retired rather than kept with no
# config path that could start it (#699).
config :lemon_channels,
  adapters: [
    LemonChannels.Adapters.Telegram,
    LemonChannels.Adapters.Discord,
    LemonChannels.Adapters.Xmtp,
    LemonChannels.Adapters.Email
  ]

# Email is registered but inert: its `start_link/0` returns `:ignore`, so it
# occupies no process, and inbound mail arrives only once a host enables
# LemonChannels.InboundHttp and sets a webhook token. That mirrors the gateway
# transport it replaced, which was also off by default.

# Filesystem layout for the reference runtime. These are LemonCore.Paths'
# defaults, stated explicitly so the values live with the runtime rather than
# inside the library.
config :lemon_core, :paths,
  state_dir: ".lemon",
  config_file: "config.toml"

# SIGTERM (launcher stop/restart/update, launchd, systemd) drains active runs
# before the VM stops; see LemonCore.Drain for the phases and deadlines.
config :lemon_runtime, LemonCore.Drain, signal_trap: true

# Master key providers for encrypted secrets, tried in order. `:keychain` is
# macOS-only and skips itself elsewhere; see LemonCore.Secrets.KeyProvider.
config :lemon_core, :secrets,
  key_providers: [:keychain, :env, :file],
  key_file: "~/.lemon/secrets_master_key",
  env_var: "LEMON_SECRETS_MASTER_KEY"

# Default to an in-memory store. Dev/prod override to disk-backed persistence.
#
# The store is a storage primitive and must not name its collaborators, so the
# runtime wires them here: run history, memory ingest, the usage ledger and exec
# approval expiry attach as finalize-run hooks. History reads use RunHistoryStore
# directly rather than forwarding through Store.
# Channels register their own cached tables at boot (see LemonChannels.Application).
config :lemon_core, LemonCore.Store,
  backend: LemonCore.Store.EtsBackend,
  backend_opts: [],
  finalize_run_hooks: [
    {LemonCore.RunHistoryStore, :handle_finalize_run},
    {LemonMemory.Ingest, :handle_finalize_run},
    {LemonAgent.UsageLedger, :handle_finalize_run},
    {LemonCore.ExecApprovalExpiry, :handle_finalize_run}
  ]

config :lemon_web, LemonWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  render_errors: [
    formats: [html: LemonWeb.ErrorHTML, json: LemonWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: LemonCore.PubSub

# secret_key_base and the LiveView signing salt are per install: see
# config/runtime.exs (test values live in config/test.exs).

config :lemon_web, :uploads_dir, Path.join(System.tmp_dir!(), "lemon_web_uploads")

# Phoenix endpoints whose HTTP port LemonCore.Runtime.Env.apply_ports/1 rewrites
# at boot, as {port_field_on_the_Env_struct, otp_app, endpoint_module}. Declared
# here rather than in lemon_runtime so the runtime never names lemon_web.
config :lemon_runtime, :runtime_endpoints, [
  {:web_port, :lemon_web, LemonWeb.Endpoint}
]

# Sample configuration:
#
#     config :logger, :default_handler,
#       level: :info
#
#     config :logger, :default_formatter,
#       format: "$date $time [$level] $metadata$message\n",
#       metadata: [:user_id]
#

import_config "#{config_env()}.exs"
