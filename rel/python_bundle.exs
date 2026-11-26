defmodule Lemon.PythonBundle do
  @moduledoc false

  def bundle(release) do
    if :os.type() == {:unix, :darwin} do
      do_bundle_python(release)
    else
      release
    end
  end

  defp do_bundle_python(release) do
    lock = Jason.decode!(File.read!(Path.expand("python.lock.json", __DIR__)))
    entry = Map.fetch!(lock, "darwin-arm64")
    url = Map.fetch!(entry, "url")
    expected_sha = entry |> Map.fetch!("sha256") |> String.downcase()
    series = python_series(Map.fetch!(entry, "version"))

    cache_dir = Path.join(System.tmp_dir!(), "lemon-python-build-cache")
    File.mkdir_p!(cache_dir)
    archive = Path.join(cache_dir, "cpython-darwin-arm64-#{expected_sha}.tar.gz")

    unless File.regular?(archive) and sha256_file(archive) == expected_sha do
      download = "#{archive}.download-#{System.unique_integer([:positive])}"
      File.rm_rf!(download)
      download_file!(url, download)
      actual_sha = sha256_file(download)

      if actual_sha != expected_sha do
        File.rm_rf!(download)

        Mix.raise(
          "pinned python artifact sha256 mismatch: expected #{expected_sha}, got #{actual_sha}"
        )
      end

      File.rename!(download, archive)
    end

    tar = System.find_executable("tar") || Mix.raise("tar is required to bundle python")
    staging = Path.join(cache_dir, "extract-#{System.unique_integer([:positive])}")
    File.rm_rf!(staging)
    File.mkdir_p!(staging)

    case System.cmd(tar, ["-xzf", archive, "-C", staging], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {output, status} ->
        File.rm_rf!(staging)
        Mix.raise("extracting the pinned python failed (exit #{status}): #{output}")
    end

    # python-build-standalone's install_only layout is a single `python/` root.
    source = Path.join(staging, "python")
    source = if File.dir?(source), do: source, else: staging

    target = Path.join(release.path, "python")
    File.rm_rf!(target)
    File.cp_r!(source, target)
    File.rm_rf!(staging)

    # Development headers, pkg-config, docs, Tk/Tcl and the stdlib test suite
    # are dead weight for the worker helpers.
    for pruned <- [
          Path.join(target, "include"),
          Path.join(target, "share"),
          Path.join([target, "lib", "pkgconfig"])
        ] do
      File.rm_rf!(pruned)
    end

    for pruned <- ~w(test idlelib tkinter turtledemo ensurepip) do
      File.rm_rf!(Path.join([target, "lib", series, pruned]))
    end

    for pattern <- ~w(lib/tcl* lib/tk* lib/itcl* bin/idle* bin/pydoc* bin/*-config) do
      target |> Path.join(pattern) |> Path.wildcard() |> Enum.each(&File.rm_rf!/1)
    end

    # `bin/python3` ships as a symlink; releases must contain no links at all
    # (LemonCli.Update.Archive rejects them), so it becomes a real copy.
    versioned = Path.join([target, "bin", series])
    python3 = Path.join([target, "bin", "python3"])

    unless File.regular?(versioned) do
      Mix.raise("pinned python is missing a regular bin/#{series}")
    end

    File.rm_rf!(python3)
    File.cp!(versioned, python3)
    File.chmod!(python3, 0o755)

    retain_python_licenses(target, series)
    for link <- symlinks(target), do: File.rm!(link)

    case symlinks(target) do
      # Mix's :tar step only packages standard release paths and registered overlays.
      [] -> %{release | overlays: Enum.uniq(["python" | release.overlays])}
      links -> Mix.raise("bundled python still contains symlinks:\n#{Enum.join(links, "\n")}")
    end
  end

  # Redistributing CPython requires the PSF license text, and the pinned build
  # comes from astral-sh/python-build-standalone (MPL-2.0). Both notices are
  # collected under python/licenses/ so they survive any future pruning.
  defp retain_python_licenses(target, series) do
    cpython = Path.join([target, "lib", series, "LICENSE.txt"])

    unless File.regular?(cpython) do
      Mix.raise("pinned python is missing lib/#{series}/LICENSE.txt")
    end

    builder =
      Path.expand("python_licenses/python-build-standalone-LICENSE.txt", __DIR__)

    notices = Path.join(target, "licenses")
    File.mkdir_p!(notices)
    File.cp!(cpython, Path.join(notices, "CPYTHON-LICENSE.txt"))
    File.cp!(builder, Path.join(notices, "PYTHON-BUILD-STANDALONE-LICENSE.txt"))
  end

  defp symlinks(dir) do
    find = System.find_executable("find") || Mix.raise("find is required to bundle python")

    case System.cmd(find, [dir, "-type", "l"], stderr_to_stdout: true) do
      {output, 0} -> String.split(output, "\n", trim: true)
      {output, status} -> Mix.raise("listing symlinks failed (exit #{status}): #{output}")
    end
  end

  defp python_series(version) do
    case Regex.run(~r/^(\d+)\.(\d+)\./, version) do
      [_, major, minor] -> "python#{major}.#{minor}"
      _ -> Mix.raise("rel/python.lock.json version is not major.minor.patch: #{version}")
    end
  end

  defp sha256_file(path) do
    File.stream!(path, 65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp download_file!(url, target_path) do
    if curl = System.find_executable("curl") do
      case System.cmd(curl, ["-fsSL", url, "-o", target_path], stderr_to_stdout: true) do
        {_, 0} ->
          :ok

        {output, status} ->
          Mix.raise("curl failed to download #{url} (exit #{status}): #{output}")
      end
    else
      {:ok, _} = Application.ensure_all_started(:inets)
      {:ok, _} = Application.ensure_all_started(:ssl)

      request = {String.to_charlist(url), []}

      case :httpc.request(:get, request, [autoredirect: true], body_format: :binary) do
        {:ok, {{_, 200, _}, _headers, body}} ->
          File.write!(target_path, body)

        other ->
          Mix.raise("downloading #{url} failed: #{inspect(other)}")
      end
    end
  end
end
