defmodule LemonCore.Paths do
  @moduledoc """
  Filesystem layout used by lemon_core.

  Everything the library reads or writes by convention hangs off two
  directories: a per-user state directory (`~/.lemon`) and a per-project one
  (`<project>/.lemon`). Both are configurable, and the defaults are the
  reference runtime's layout, so an application embedding lemon_core can put
  its state somewhere that is not named after Lemon:

      config :lemon_core, :paths,
        state_dir: ".myapp",
        config_file: "config.toml"

  Individual locations can also be pinned outright, which wins over the
  composed default:

      config :lemon_core, :paths,
        home_state_dir: "/var/lib/myapp",
        global_config: "/etc/myapp/config.toml"

  Every function also accepts the same keys as options, which is how callers
  (and tests) scope a lookup to a temporary home without touching app env.

  ## Not covered here

  The secrets master key file has its own `:key_file` setting — see
  `LemonCore.Secrets.KeyProvider`, which resolves `~` against a caller-supplied
  home so that a scoped `HOME` cannot leak into the real key file.
  """

  @default_state_dir ".lemon"
  @default_config_file "config.toml"
  @default_checkpoint_dir_name "lemon_checkpoints"
  @profile_id_regex ~r/^[a-z0-9][a-z0-9_-]{0,63}$/

  @type opts :: keyword()

  @doc "Name of the state directory, `.lemon` by default."
  @spec state_dir_name(opts()) :: String.t()
  def state_dir_name(opts \\ []), do: setting(opts, :state_dir, @default_state_dir)

  @doc "Name of the config file inside a state directory, `config.toml` by default."
  @spec config_file_name(opts()) :: String.t()
  def config_file_name(opts \\ []), do: setting(opts, :config_file, @default_config_file)

  @doc """
  The user's home directory: the `:home_dir` option, then `$HOME`.
  """
  @spec home_dir(opts()) :: String.t()
  def home_dir(opts \\ []) do
    case setting(opts, :home_dir, nil) || System.get_env("HOME") do
      value when is_binary(value) and value != "" -> value
      _ -> Path.expand("~")
    end
  end

  @doc "Per-user state directory, `~/.lemon` by default."
  @spec home_state_dir(opts()) :: String.t()
  def home_state_dir(opts \\ []) do
    case setting(opts, :home_state_dir, nil) do
      path when is_binary(path) and path != "" -> Path.expand(path)
      _ -> Path.join(home_dir(opts), state_dir_name(opts))
    end
  end

  @doc "Per-project state directory, `<cwd>/.lemon` by default."
  @spec project_state_dir(Path.t(), opts()) :: String.t()
  def project_state_dir(cwd, opts \\ []) do
    Path.join(Path.expand(cwd), state_dir_name(opts))
  end

  @doc """
  A path inside the per-user state directory.

      iex> LemonCore.Paths.home_path(["store"], home_dir: "/home/x")
      "/home/x/.lemon/store"
  """
  @spec home_path([String.t()] | String.t(), opts()) :: String.t()
  def home_path(segments, opts \\ []) do
    Path.join([home_state_dir(opts) | List.wrap(segments)])
  end

  @doc "Non-blank agent-directory override: `LEMON_AGENT_DIR`, then `config :lemon_core, :agent_dir`."
  @spec agent_dir_override() :: String.t() | nil
  def agent_dir_override do
    non_blank_agent_dir(System.get_env("LEMON_AGENT_DIR")) ||
      non_blank_agent_dir(Application.get_env(:lemon_core, :agent_dir))
  end

  @doc "Assistant home workspace. Project config and repository loaders never enter it."
  @spec assistant_home() :: String.t()
  def assistant_home do
    (agent_dir_override() || home_path("agent"))
    |> Path.join("workspace")
    |> Path.expand()
  end

  defp non_blank_agent_dir(value) when is_binary(value) do
    if String.trim(value) != "", do: value
  end

  defp non_blank_agent_dir(_), do: nil

  @doc """
  A path inside a project's state directory.

      iex> LemonCore.Paths.project_path("/srv/app", ["extensions"])
      "/srv/app/.lemon/extensions"
  """
  @spec project_path(Path.t(), [String.t()] | String.t(), opts()) :: String.t()
  def project_path(cwd, segments, opts \\ []) do
    Path.join([project_state_dir(cwd, opts) | List.wrap(segments)])
  end

  @doc """
  Directory holding filesystem-rollback checkpoints.

  Deliberately under the system temp directory rather than the state directory:
  checkpoints are short-lived rollback material for an in-flight session, and
  losing them on reboot is the intended behaviour. Hosts that want them to
  survive can point `:checkpoint_dir` at a durable location.

  Resolved per call — a module attribute here would freeze the build machine's
  temp directory into a release.

      iex> LemonCore.Paths.checkpoint_dir(checkpoint_dir: "/srv/checkpoints")
      "/srv/checkpoints"
  """
  @spec checkpoint_dir(opts()) :: String.t()
  def checkpoint_dir(opts \\ []) do
    case setting(opts, :checkpoint_dir, nil) do
      path when is_binary(path) and path != "" -> Path.expand(path)
      _ -> Path.join(System.tmp_dir!(), @default_checkpoint_dir_name)
    end
  end

  @doc "Global config file, `~/.lemon/config.toml` by default."
  @spec global_config(opts()) :: String.t()
  def global_config(opts \\ []) do
    case setting(opts, :global_config, nil) do
      path when is_binary(path) and path != "" -> Path.expand(path)
      _ -> home_path(config_file_name(opts), opts)
    end
  end

  @doc "Project config file for `cwd`, `<cwd>/.lemon/config.toml` by default."
  @spec project_config(Path.t(), opts()) :: String.t()
  def project_config(cwd, opts \\ []) do
    project_path(cwd, config_file_name(opts), opts)
  end

  @doc """
  Directory shared by the primary store and its companion SQLite databases.

  Store paths may identify a directory or an explicit `.db`, `.sqlite`, or
  `.sqlite3` file. Companion databases live beside an explicit file, not inside
  it. Existing directories and paths ending in `/` remain directories even
  when their names have a database extension.
  """
  @spec store_dir(Path.t()) :: Path.t()
  def store_dir(path) do
    expanded = Path.expand(path)

    cond do
      File.dir?(expanded) or String.ends_with?(path, "/") ->
        expanded

      String.downcase(Path.extname(expanded)) in [".db", ".sqlite", ".sqlite3"] ->
        Path.dirname(expanded)

      true ->
        expanded
    end
  end

  @doc "Checks a profile ID against the canonical profile ID format."
  @spec validate_profile_id(term()) :: :ok | {:error, :invalid_id}
  def validate_profile_id(id) when is_binary(id) do
    if Regex.match?(@profile_id_regex, id), do: :ok, else: {:error, :invalid_id}
  end

  def validate_profile_id(_), do: {:error, :invalid_id}

  @doc "Return derived, validated filesystem boundaries for a profile id."
  @spec profile_paths(term(), opts()) ::
          {:ok, %{String.t() => String.t()}} | {:error, :invalid_id}
  def profile_paths(id, opts \\ []) do
    with :ok <- validate_profile_id(id) do
      path_opts = Keyword.take(opts, [:home_dir, :home_state_dir, :state_dir])
      home = home_path(["profiles", id], path_opts)
      workspace = Path.join(home, "workspace")

      {:ok,
       %{
         "home" => home,
         "config" => Path.join(home, "config.toml"),
         "manifest" => Path.join(home, "profile.json"),
         "workspace" => workspace,
         "memory" => Path.join(workspace, "memory"),
         "skills" => Path.join([workspace, ".lemon", "skill"]),
         "sessions" => Path.join(home, "sessions"),
         "files" => Path.join(home, "files")
       }}
    end
  end

  defp setting(opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        value

      :error ->
        :lemon_core
        |> Application.get_env(:paths, [])
        |> Keyword.get(key, default)
    end
  end
end
