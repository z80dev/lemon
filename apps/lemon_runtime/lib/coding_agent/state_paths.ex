defmodule CodingAgent.StatePaths do
  @moduledoc "Role-local state directory resolution and redacted worker status files."

  def state_dir,
    do: Application.get_env(:coding_agent, :state_dir) || CodingAgent.Config.agent_dir()

  def worker_root(name), do: LemonCore.WorkerStatus.root(name)

  def configure_worker(name) do
    root = worker_root(name)
    started? = Enum.any?(Application.started_applications(), &(elem(&1, 0) == :lemon_runtime))

    if started? and state_dir() != root do
      {:error, "worker state isolation requires a fresh runtime"}
    else
      case private_dir(root) do
        :ok ->
          Application.put_env(:coding_agent, :state_dir, root)
          :ok

        _ ->
          {:error, "could not prepare worker state directory"}
      end
    end
  end

  def status_path(name), do: LemonCore.WorkerStatus.path(name)

  def write_status(name, map) do
    status = Map.new(map, fn {key, value} -> {to_string(key), value} end)

    status =
      Map.merge(status, %{
        "version" => 1,
        "localName" => String.trim(name),
        "osPid" => String.to_integer(System.pid())
      })

    if LemonCore.WorkerStatus.valid?(status) do
      with :ok <- private_dir(worker_root(name)),
           do: atomic_write(status_path(name), Jason.encode!(status))
    else
      {:error, :invalid}
    end
  end

  def read_status(name), do: LemonCore.WorkerStatus.read(name)

  defp private_dir(dir) do
    with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
  end

  defp atomic_write(path, bytes) do
    temp = path <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      with :ok <- File.write(temp, bytes, [:exclusive]),
           :ok <- File.chmod(temp, 0o600),
           do: File.rename(temp, path)
    after
      File.rm(temp)
    end
  end
end
