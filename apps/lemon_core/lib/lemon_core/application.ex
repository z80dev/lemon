defmodule LemonCore.Application do
  @moduledoc """
  Application supervisor for the `lemon_core` OTP application.

  Starts the foundational `:core` services shared by published packages and the
  Lemon runtime:

  - `LemonCore.RuntimeCache` - Supervised runtime metadata and hook registrations
  - `LemonCore.RuntimeLatch` - Supervised runtime latch state
  - `LemonCore.Dedupe.Supervisor` - Supervises each named deduplication table owner
  - `LemonCore.Bus` backend - `Phoenix.PubSub`, or a local `Registry` when
    `phoenix_pubsub` is not available
  - `LemonCore.ConfigCache` - Configuration caching service
  - `LemonCore.Store` - Key-value storage backend
  - `LemonCore.Secrets.Usage` - Batched asynchronous secret usage metadata
  - `LemonCore.Secrets.SourceTaskSupervisor` - Bounded external-source tasks
  - `LemonCore.Secrets.SourceCache` - Bounded optional process-local source cache

  ## Configuration

  - `:lemon_core, LemonCore.ConfigCache` - Options passed to `ConfigCache`
  - `:lemon_core, LemonCore.Store` - Backend and lifecycle options passed to `Store`
  - `:lemon_core, :logging` - File logging configuration (optional)
  - `:lemon_core, :logger` - `:logger` handlers to attach at boot (optional)
  """

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    # Strip conversation content from OTP crash reports before any handler
    # (console, file, Sentry) formats them. See docs/error-reporting.md.
    :ok = LemonCore.CrashLogRedaction.install()

    # Attach any :logger handlers configured under :lemon_core, :logger (see
    # config/runtime.exs). A no-op when nothing is configured there.
    drop_unloadable_handlers()
    _ = Logger.add_handlers(:lemon_core)

    # If configured, install a log-to-file handler early so dropped/errored
    # messages can be diagnosed even when stdout/stderr isn't persisted.
    _ = LemonCore.Logging.maybe_add_file_handler()

    # Captures this OS process's identity once for every lock acquisition and
    # logs an error when `ps` (needed to verify other holders) is missing.
    _ = LemonCore.ProcessIdentity.boot_check()

    config_cache_opts =
      :lemon_core
      |> Application.get_env(LemonCore.ConfigCache, [])
      |> Keyword.put(:load_base, &LemonCore.Config.load_base_from_disk/1)

    children = [
      LemonCore.RuntimeCache,
      LemonCore.RuntimeLatch,
      {DynamicSupervisor, strategy: :one_for_one, name: LemonCore.Dedupe.Supervisor},
      LemonCore.Bus.child_spec_for_backend(),
      {LemonCore.ConfigCache, config_cache_opts},
      LemonCore.Store,
      LemonCore.Secrets.Usage,
      LemonCore.TaskSupervisor.child_spec(name: LemonCore.Secrets.SourceTaskSupervisor),
      LemonCore.Secrets.SourceCache
    ]

    opts = [strategy: :one_for_one, name: LemonCore.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # `:logger` handlers are configured by name (the Sentry handler is only
  # configured when SENTRY_DSN is set). Skip any whose module is missing —
  # sentry is optional, and an unloadable handler module takes the boot down.
  defp drop_unloadable_handlers do
    configured = Application.get_env(:lemon_core, :logger, [])

    {loadable, missing} =
      Enum.split_with(configured, fn
        {:handler, _id, module, _config} -> Code.ensure_loaded?(module)
        _other -> true
      end)

    for {:handler, id, module, _config} <- missing do
      Logger.warning(
        "Skipping :logger handler #{inspect(id)}: #{inspect(module)} is not available. " <>
          "Add the dependency that provides it to enable this handler."
      )
    end

    if missing != [] do
      Application.put_env(:lemon_core, :logger, loadable)
    end

    :ok
  end
end
