defmodule LemonSkills.BuiltinSeeder do
  @moduledoc """
  Seeds repository-bundled skills into the user's global skills directory.

  Source of truth (in-repo):
  - `apps/lemon_skills/priv/builtin_skills/<skill-name>/SKILL.md`

  Destination (user config):
  - `~/.lemon/agent/skill/<skill-name>/SKILL.md` (or `LEMON_AGENT_DIR` override)

  This is intentionally conservative:
  - Only copies skills that are missing at the destination.
  - Never overwrites an existing skill directory (treat it as user-owned).
  """

  alias LemonSkills.{Bundle, Config, Entry, Installer, Lockfile, Manifest, SkillRoot}

  require Logger

  @priv_subdir "builtin_skills"

  @doc """
  Copies every bundled skill that is missing from the global skills directory.

  Called once at boot by `LemonSkills.Application`, and again by `mix lemon.update`
  after an upgrade so a new release's built-in skills reach an existing install.

  ## Options

  - `:enabled` — run the seed (default: the `:seed_builtin_skills` application
    environment of `:lemon_skills`, itself defaulting to `true`; the test
    environment sets it to `false`)

  Always returns `:ok`. Despite the bang, this function does not raise: a missing
  `priv/builtin_skills` directory is a silent no-op, and an unreadable or
  unwritable path is logged as a warning and skipped, because failing to seed an
  optional skill must never stop the application from starting. Existing skill
  directories are left untouched — the user owns anything already on disk.
  """
  @spec seed!(keyword()) :: :ok
  def seed!(opts \\ []) do
    enabled? =
      Keyword.get(
        opts,
        :enabled,
        Application.get_env(:lemon_skills, :seed_builtin_skills, true)
      )

    if enabled?, do: do_seed(), else: :ok
  end

  defp do_seed do
    source_root = builtin_source_root()

    cond do
      is_nil(source_root) ->
        :ok

      not File.dir?(source_root) ->
        :ok

      true ->
        # The global root is anchored at the validated agent dir; a symlinked
        # agent dir or skill root is never seeded through.
        with {:ok, dest_root, anchor} <-
               SkillRoot.resolve_root(Config.global_skills_dir(), :global),
             :ok <- SkillRoot.ensure_dir(anchor, dest_root) do
          source_root
          |> File.ls!()
          |> Enum.map(&Path.join(source_root, &1))
          |> Enum.filter(&File.dir?/1)
          |> Enum.each(&seed_one(&1, dest_root))
        else
          {:error, reason} ->
            Logger.warning("[BuiltinSeeder] unsafe global skill root: #{inspect(reason)}")
        end

        :ok
    end
  rescue
    e ->
      Logger.warning("[BuiltinSeeder] failed to seed builtin skills: #{Exception.message(e)}")
      :ok
  end

  defp seed_one(source_skill_dir, dest_root) do
    skill_name = Path.basename(source_skill_dir)
    source_skill_file = Path.join(source_skill_dir, "SKILL.md")
    dest_skill_dir = Path.join(dest_root, skill_name)

    cond do
      not File.regular?(source_skill_file) ->
        Logger.warning(
          "[BuiltinSeeder] skipping builtin skill '#{skill_name}': missing SKILL.md at #{source_skill_file}"
        )

        :ok

      match?({:ok, _}, File.lstat(dest_skill_dir)) ->
        :ok

      true ->
        # Copies exactly the scanned bundle files through the installer's
        # contained activation (root chain re-checked, live set verified).
        with {:ok, scan} <- Bundle.scan(source_skill_dir),
             :ok <- Bundle.require_clean(scan),
             :ok <- Installer.activate_audited(scan, dest_skill_dir, :global, false) do
          seed_lockfile_record(skill_name, dest_skill_dir)
        else
          {:error, reason} ->
            Logger.warning(
              "[BuiltinSeeder] failed to seed builtin skill '#{skill_name}' to #{dest_skill_dir}: #{inspect(reason)}"
            )
        end

        :ok
    end
  end

  defp seed_lockfile_record(skill_name, dest_skill_dir) do
    entry =
      Entry.new(dest_skill_dir,
        source: :global,
        source_kind: :builtin,
        trust_level: :builtin,
        installed_at: DateTime.utc_now()
      )

    entry =
      case File.read(Entry.skill_file(entry)) do
        {:ok, content} ->
          case Manifest.parse_and_validate(content) do
            {:ok, manifest, _body} ->
              entry
              |> Entry.with_manifest(manifest)
              |> Map.put(:content_hash, Entry.compute_content_hash(entry))
              |> Map.put(:bundle_hash, Entry.compute_bundle_hash(entry))

            {:error, _reason} ->
              entry
          end

        _ ->
          entry
      end

    record = Entry.to_lockfile_record(entry)

    case Lockfile.put(:global, record) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.debug(
          "[BuiltinSeeder] could not write lockfile record for '#{skill_name}': #{inspect(reason)}"
        )
    end
  end

  defp builtin_source_root do
    case :code.priv_dir(:lemon_runtime) do
      {:error, _} ->
        nil

      dir ->
        dir
        |> List.to_string()
        |> Path.join(@priv_subdir)
    end
  end
end
