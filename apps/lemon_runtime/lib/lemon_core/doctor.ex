defmodule LemonCore.Doctor do
  @moduledoc """
  Runs the Lemon doctor check suite and builds the aggregate diagnostic report used by CLI and support tooling.

  ## Registering checks

  The built-in checks cover the core runtime, agent, memory, skills, channels,
  browser, automation and control-plane subsystems. External apps such as
  `lemon_cli` register additional check modules, which run after the built-ins:

      config :lemon_runtime, :doctor_checks, [MyApp.Doctor.Checks.Widgets]

  A check module may export `run/1` returning a list of
  `LemonCore.Doctor.Check` structs, `live_checks/1`, or both. Modules that cannot
  be loaded are skipped, so a registration left behind by a removed dependency
  is not fatal.

  `live_checks/1` returns `{name, zero_arity_fun}` jobs, which run only with
  `live: true`, concurrently under a shared deadline.
  Jobs must return a Check and must never generate completions or send messages.

  ## Runtime scope

  Callers pass `runtime:` to say where the checks run. `:local` (the default)
  means this VM is the runtime, so absent runtime processes are real failures.
  A standalone CLI passes `:external` when it found a separate healthy runtime
  and `:absent` when none answered; checks of runtime-owned processes then
  return `LemonCore.Doctor.Check.outside_runtime/3` instead of a warning.
  """
  alias LemonCore.Doctor.Checks.{
    Config,
    NodeTools,
    Providers,
    Runtime,
    Secrets
  }

  alias LemonCore.Doctor.{Check, LiveChecks, Report}

  @builtin_checks [
    Config,
    Secrets,
    Runtime,
    Providers,
    NodeTools,
    LemonAgent.Doctor.Checks.Usage,
    LemonBrowser.Doctor.Checks.Browser,
    LemonControlPlane.Doctor.Checks.Listeners,
    LemonMemory.Doctor.Checks.Memory,
    LemonSkills.Doctor.Checks.Skills,
    LemonSkills.Doctor.Checks.McpProjectTrust,
    LemonAutomation.Doctor.Checks.Synthesis,
    LemonAutomation.Doctor.Checks.Cron,
    LemonChannels.Doctor.Checks.Channels
  ]

  @spec builtin_checks() :: [module()]
  def builtin_checks, do: @builtin_checks

  @doc """
  Check modules registered by other apps under `:lemon_runtime, :doctor_checks`.
  """
  @spec registered_checks() :: [module()]
  def registered_checks do
    :lemon_runtime
    |> Application.get_env(:doctor_checks, [])
    |> List.wrap()
    |> Enum.filter(
      &(Code.ensure_loaded?(&1) and
          (function_exported?(&1, :run, 1) or function_exported?(&1, :live_checks, 1)))
    )
  end

  @spec checks(keyword()) :: [Check.t()]
  def checks(opts \\ []) do
    modules = @builtin_checks ++ registered_checks()

    offline =
      Enum.reduce(modules, [], fn module, acc -> append_checks(acc, run_checks(module, opts)) end)

    if Keyword.get(opts, :live, false) do
      jobs =
        Enum.flat_map(modules, fn module ->
          if function_exported?(module, :live_checks, 1), do: module.live_checks(opts), else: []
        end)

      offline ++ LiveChecks.run(jobs, opts)
    else
      offline
    end
  end

  @spec report(keyword()) :: Report.t()
  def report(opts \\ []) do
    opts
    |> checks()
    |> Report.from_checks()
  end

  defp run_checks(module, opts) do
    if Code.ensure_loaded?(module) and function_exported?(module, :run, 1),
      do: module.run(opts),
      else: []
  rescue
    error ->
      [
        Check.fail(
          "doctor.check_failed",
          "A diagnostic check could not complete (#{inspect(error.__struct__)}).",
          "Run `lemon config validate --verbose`; for removed settings run `lemon config migrate`."
        )
      ]
  catch
    kind, _reason ->
      [
        Check.fail(
          "doctor.check_failed",
          "A diagnostic check stopped unexpectedly (#{kind}).",
          "Run `lemon doctor --verbose` after checking the configuration."
        )
      ]
  end

  defp append_checks(acc, checks), do: acc ++ checks
end
