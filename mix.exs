Code.require_file("rel/distribution.exs", __DIR__)
Code.require_file("rel/python_bundle.exs", __DIR__)

defmodule Lemon.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "2026.11.11",
      start_permanent: Mix.env() == :prod,
      # Coverage thresholds are enforced per app; see each app's mix.exs.
      deps: deps(),
      releases: releases(),
      dialyzer: dialyzer()
    ]
  end

  # Dependencies listed here are available only for this
  # project and cannot be accessed from applications inside
  # the apps folder.
  defp deps do
    [
      {:benchee, "~> 1.3", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  # Dialyzer lane: the `dialyzer` job in .github/workflows/ci.yml runs the
  # whole umbrella and scripts/dialyzer_gate.sh gates the clean apps. PLTs are
  # written under _build/ so they're picked up by the existing gitignore rule
  # and can be cached in CI keyed on mix.lock.
  defp dialyzer do
    [
      plt_core_path: "_build/dialyzer",
      plt_local_path: "_build/dialyzer",
      # :nostrum is runtime: false in lemon_runtime, so dialyxir's automatic
      # per-app PLT discovery never pulls it in on its own; add it explicitly
      # so Discord adapter calls into Nostrum.Api.* type-check.
      plt_add_apps: [:mix, :ex_unit, :public_key, :nostrum],
      # Umbrella apps are analysed from their own beams on every run. Keeping
      # them out of the dependency PLT means a code change no longer makes the
      # cached PLT stale (dialyxir otherwise adds every in_umbrella dependency).
      plt_ignore_apps: umbrella_apps(),
      flags: [:error_handling, :unmatched_returns],
      ignore_warnings: ".dialyzer_ignore.exs",
      list_unused_filters: true
    ]
  end

  defp umbrella_apps do
    for mix_file <- Path.wildcard(Path.join(__DIR__, "apps/*/mix.exs")) do
      mix_file |> Path.dirname() |> Path.basename() |> String.to_atom()
    end
  end

  # Runtime release configuration
  #
  # Each release `lemon_<profile>` ships exactly the applications of one
  # runtime profile in apps/lemon_runtime/priv/runtime_profiles.exs, the single
  # source LemonCore.Runtime.Profile also compiles: the source launcher, the
  # releases, /healthz and `lemon doctor` all start or expect the same list.
  # That file documents why each application is named.
  defp releases do
    for {profile, spec} <- runtime_profiles() do
      {:"lemon_#{profile}",
       [
         applications: Keyword.fetch!(spec, :applications),
         include_executables_for: [:unix],
         steps: [
           :assemble,
           &Lemon.DistributionRelease.secure/1,
           &Lemon.PythonBundle.bundle/1,
           &bundle_browser_driver/1,
           &stamp_build/1,
           :tar
         ]
       ]}
    end
  end

  defp runtime_profiles do
    {profiles, _binding} =
      Code.eval_file("apps/lemon_runtime/priv/runtime_profiles.exs", __DIR__)

    profiles
  end

  defp stamp_build(release) do
    commit =
      System.get_env("LEMON_GIT_SHA") ||
        case System.cmd("git", ["rev-parse", "HEAD"], stderr_to_stdout: true) do
          {sha, 0} -> String.trim(sha)
          _ -> "unknown"
        end

    metadata = %{
      version: release.version,
      commit: commit,
      channel: System.get_env("LEMON_CHANNEL") || "stable"
    }

    File.write!(Path.join(release.version_path, "lemon-build.json"), Jason.encode!(metadata))
    release
  end

  # Runtime releases ship the local browser driver so a packaged install needs
  # only Node.js and Chrome, never a source checkout. The driver is rebuilt from
  # the lockfile on every release (a stale dist/ must not ship), and only its
  # production dependencies are staged under lemon_runtime's priv/driver, where
  # LemonBrowser.LocalServer resolves it.
  defp bundle_browser_driver(release) do
    client = Path.expand("clients/lemon-browser-node", __DIR__)
    vsn = release.applications |> Map.fetch!(:lemon_runtime) |> Keyword.fetch!(:vsn)
    target = Path.join([release.path, "lib", "lemon_runtime-#{vsn}", "priv", "driver"])

    npm!(client, ["ci", "--no-audit", "--no-fund"])
    npm!(client, ["run", "build"])

    File.rm_rf!(target)
    File.mkdir_p!(target)
    File.cp_r!(Path.join(client, "dist"), target)

    for file <- ~w(package.json package-lock.json) do
      File.cp!(Path.join(client, file), Path.join(target, file))
    end

    npm!(target, ["ci", "--omit=dev", "--ignore-scripts", "--no-audit", "--no-fund"])
    release
  end

  defp npm!(dir, args) do
    npm =
      System.find_executable("npm") || Mix.raise("npm is required to bundle the browser driver")

    case System.cmd(npm, args, cd: dir, into: IO.stream(), stderr_to_stdout: true) do
      {_, 0} -> :ok
      {_, status} -> Mix.raise("npm #{Enum.join(args, " ")} failed in #{dir} (exit #{status})")
    end
  end
end
