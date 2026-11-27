defmodule LemonCli.Setup.Ports do
  @moduledoc """
  Runtime port selection and persistence for `lemon setup`.

  The unified Operator listener reads its port from `LEMON_CONTROL_PLANE_PORT`
  (default `4040`), serving the control plane, `/nodes/ws`, `/acp/ws`, and the
  optional LemonWeb UI on one port. Launchers load `~/.lemon/ports.env` into
  `LEMON_CONTROL_PLANE_PORT` when unset and export it, so a port chosen here
  reaches the daemon, the TUI, the Web UI and one-shot CLI commands, while an
  explicit environment value still wins.
  """

  alias LemonCore.Paths

  @type key :: :control
  @type ports :: %{optional(:control) => pos_integer()}

  @file_name "ports.env"
  @search_span 100
  @vars [control: "LEMON_CONTROL_PLANE_PORT"]

  @doc "Current runtime ports."
  @spec current_ports(map()) :: ports()
  def current_ports(env) do
    %{control: env.control_port}
  end

  @doc "Path of the persisted port file, `~/.lemon/ports.env` by default."
  @spec path(keyword()) :: String.t()
  def path(opts \\ []) do
    Keyword.get_lazy(opts, :ports_path, fn ->
      Path.join(Paths.home_state_dir(), @file_name)
    end)
  end

  @doc "Ports a profile binds by default, in prompt order."
  @spec required(atom()) :: [key()]
  def required(_profile), do: [:control]

  @doc "Human label for a port key."
  @spec label(key()) :: String.t()
  def label(:control), do: "control plane"

  @doc """
  Whether nothing listens on `port` on loopback and Lemon could bind it there.
  """
  @spec free?(pos_integer()) :: boolean()
  def free?(port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 300) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        false

      {:error, _reason} ->
        case :gen_tcp.listen(port, [:binary, ip: {127, 0, 0, 1}, active: false]) do
          {:ok, socket} ->
            :gen_tcp.close(socket)
            true

          {:error, _reason} ->
            false
        end
    end
  end

  @doc """
  The first port after `port` (within #{@search_span}) that is free and not in
  `reserved`, or `nil`.
  """
  @spec suggest(pos_integer(), [pos_integer()], (pos_integer() -> boolean())) ::
          pos_integer() | nil
  def suggest(port, reserved, free? \\ &free?/1) do
    (port + 1)..min(port + @search_span, 65_535)//1
    |> Enum.find(&(&1 not in reserved and free?.(&1)))
  end

  @doc """
  Persists `ports` and applies them to this process's environment, so a TUI or
  daemon started from it uses them too.
  """
  @spec save(ports(), keyword()) :: {:ok, String.t()} | {:error, File.posix()}
  def save(ports, opts \\ []) do
    file = path(opts)

    lines =
      Enum.flat_map(@vars, fn {key, var} ->
        case Map.fetch(ports, key) do
          {:ok, val} -> ["#{var}=#{val}\n"]
          :error -> []
        end
      end)

    content = IO.iodata_to_binary(lines)

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(file, content) do
      Enum.each(@vars, fn {key, var} ->
        if val = Map.get(ports, key) do
          System.put_env(var, Integer.to_string(val))
        end
      end)

      {:ok, file}
    end
  end
end
