defmodule LemonRuntime.MixProject do
  use Mix.Project

  def project do
    [
      app: :lemon_runtime,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      test_pattern: "*_test.exs",
      elixirc_paths: elixirc_paths(Mix.env()),
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      test_coverage: [summary: [threshold: 60]],
      deps: deps()
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  def application do
    [
      # Nostrum is an *included* application: its supervision tree runs under
      # LemonChannels.Adapters.Discord.Supervisor, so OTP only loads (never
      # starts) Nostrum's own dependencies. Nostrum opens its gateway and REST
      # connections with `:gun.open/3`, which needs gun's supervisor running,
      # so lemon_runtime starts :gun itself (#670).
      extra_applications: [:logger, :gun, :inets, :ssl, :crypto, :public_key],
      included_applications: [:nostrum],
      mod: {LemonRuntime.Application, []}
    ]
  end

  defp deps do
    [
      # Umbrella dependencies (published packages)
      {:lemon_core, in_umbrella: true},
      {:lemon_ai, in_umbrella: true},
      {:lemon_agent, in_umbrella: true},
      {:lemon_memory, in_umbrella: true},
      # External dependencies
      {:bandit, "~> 1.5"},
      {:earmark_parser, "~> 1.4"},
      {:exqlite, "~> 0.43.0"},
      {:file_system, "~> 1.0"},
      {:floki, "~> 0.38"},
      {:gen_smtp, "~> 1.2"},
      {:httpoison, "~> 3.0", override: true},
      {:idna, "~> 7.1"},
      {:jason, "~> 1.4"},
      {:mail, "~> 0.4"},
      {:mime, "~> 2.0"},
      {:mint, "~> 1.8"},
      {:nostrum, "~> 0.9"},
      {:phoenix_pubsub, "~> 2.1"},
      {:plug, "~> 1.16"},
      {:readability, "~> 0.12"},
      {:req, "~> 0.6.0"},
      {:toml, "~> 0.7"},
      {:tzdata, "~> 1.2"},
      {:websock_adapter, "~> 0.5"},
      {:websockex, "~> 0.5"},
      {:yaml_elixir, "~> 2.9"},
      {:stream_data, "~> 1.1", only: :test}
    ]
  end
end
