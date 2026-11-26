defmodule LemonCore.CLI do
  @moduledoc """
  Mix-free terminal IO and operational errors shared by runtime commands.

  Commands never halt the VM. The invoking CLI or Mix task owns the exit boundary.

  One-shot commands start their applications with `start/2`, which configures
  `LemonCore.Store` for client mode and sets `LemonRuntime.Application.boot_mode/0`
  so the VM never reconciles, sweeps or reloads state owned by a running daemon.
  """

  defmodule Error do
    @moduledoc false
    defexception [:message, exit_code: 1]
  end

  def info(message), do: IO.puts(IO.ANSI.format(message))
  def error(message), do: IO.puts(:stderr, IO.ANSI.format(message))

  def prompt(message) do
    case IO.gets(message) do
      answer when is_binary(answer) -> answer
      _eof -> ""
    end
  end

  @spec fail!(String.t()) :: no_return()
  @spec fail!(String.t(), non_neg_integer()) :: no_return()
  def fail!(message, exit_code \\ 1), do: raise(Error, message: message, exit_code: exit_code)

  @doc """
  Start `app` (and its dependencies) for a one-shot command.

  When `:lemon_core` is not running yet it boots in `:client` mode (with
  `LemonCore.Store` configured `sweep: false, defer_to_runtime: true` and a
  client `LemonCore.RuntimeOwner` holding the store ownership locks), or in
  `:read_only_client` mode with `store: :read_only` (`sweep: false,
  read_only: true`, no `RuntimeOwner`) for commands that only read. A VM whose
  `:lemon_core` already runs (a daemon-hosted Mix task, tests) keeps its mode.
  """
  @spec start(atom(), keyword()) :: :ok | {:error, term()}
  def start(app, opts \\ []) when is_atom(app) and is_list(opts) do
    cold? = not List.keymember?(Application.started_applications(), :lemon_core, 0)
    mode = if Keyword.get(opts, :store) == :read_only, do: :read_only_client, else: :client

    if cold? do
      Application.put_env(:lemon_runtime, :boot_mode, mode)
      configure_client_store(mode)
    end

    case Application.ensure_all_started(app) do
      {:ok, _started} ->
        if cold? and mode == :client, do: ensure_client_owner()
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc "`start/2`, raising `LemonCore.CLI.Error` when the application cannot start."
  def start!(app, opts \\ []) do
    case start(app, opts) do
      :ok -> :ok
      {:error, reason} -> fail!("Could not start #{app}: #{inspect(reason)}")
    end
  end

  defp configure_client_store(:read_only_client) do
    merge_store_env(sweep: false, read_only: true)
  end

  defp configure_client_store(:client) do
    merge_store_env(sweep: false, defer_to_runtime: true)
  end

  defp merge_store_env(extra) do
    current = Application.get_env(:lemon_core, LemonCore.Store, [])
    Application.put_env(:lemon_core, LemonCore.Store, Keyword.merge(current, extra))
  end

  defp ensure_client_owner do
    if is_nil(Process.whereis(LemonCore.RuntimeOwner)) and
         is_pid(Process.whereis(LemonCore.Supervisor)) do
      case Supervisor.start_child(LemonCore.Supervisor, {LemonCore.RuntimeOwner, client: true}) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, :already_present} -> :ok
        _ -> :ok
      end
    else
      :ok
    end
  end
end
