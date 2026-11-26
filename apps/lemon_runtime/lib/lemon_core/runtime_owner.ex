defmodule LemonCore.RuntimeOwner do
  @moduledoc """
  Cross-VM ownership of the runtime state in a file-backed `LemonCore.Store`.

  Several VMs can open the same SQLite store: the daemon, a node worker that
  shares the credential store, an `iex` session. Only the first runtime VM to
  start holds a `LemonCore.FileLock` on `<database>.runtime.lock` for its
  lifetime; that VM alone may run recovery that assumes every other runtime is
  gone, such as `LemonCore.ExecApprovalExpiry` expiring approvals owned by an
  earlier incarnation. A VM that finds the lock held by a live runtime is a
  follower and must leave other runtimes' records alone. An in-memory store
  cannot be shared, so its VM always owns it.

  A writable one-shot client (`client: true`, see `LemonCore.Application`)
  runs this process too. Its store starts refusing writes
  (`defer_to_runtime: true`); this process takes `<database>.client.lock` and
  then the runtime lock without waiting, holds both for the VM's lifetime and
  only then lets the store write (`LemonCore.Store.claim_writes/1`). When a
  runtime holds the lock the store keeps refusing (`:runtime_owned`). A runtime
  booting while a client holds the lock waits up to `@contention_timeout_ms`,
  then refuses to start (`{:stop, :store_held_by_client}`) rather than run a
  second writer; it starts before every other store writer in its tree.
  """

  use GenServer

  require Logger

  alias LemonCore.FileLock, as: Lock

  @acquire_timeout_ms 5_000
  @contention_timeout_ms 3_000

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Whether this VM owns its store's runtime state. `false` when this process is
  not running or ownership could not be established (fail closed). A client
  VM is never the runtime owner.
  """
  @spec owner?() :: boolean()
  def owner? do
    GenServer.call(__MODULE__, :owner?)
  catch
    :exit, _ -> false
  end

  @doc "The ownership lock path for a store database file."
  @spec lock_path(Path.t()) :: Path.t()
  def lock_path(database) when is_binary(database), do: database <> ".runtime.lock"

  @doc "The lock a writable one-shot client holds beside the runtime lock."
  @spec client_lock_path(Path.t()) :: Path.t()
  def client_lock_path(database) when is_binary(database), do: database <> ".client.lock"

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    client? = Keyword.get(opts, :client, false)

    case resolve_databases(opts) do
      [] when client? -> claim(opts, %{owner?: false, holder: nil})
      [] -> {:ok, %{owner?: true, holder: nil}}
      {:error, _} -> {:ok, %{owner?: false, holder: nil}}
      databases when client? -> client_init(databases, opts)
      databases -> runtime_init(databases)
    end
  end

  @impl true
  def handle_call(:owner?, _from, state), do: {:reply, state.owner?, state}

  @impl true
  # A client that lost its locks stops, and its store stops writing with it.
  def handle_info({:EXIT, holder, _reason}, %{holder: {holder, _ref}, client?: true} = state),
    do: {:stop, :ownership_lock_lost, %{state | holder: nil}}

  def handle_info({:EXIT, holder, _reason}, %{holder: {holder, _ref}} = state) do
    Logger.warning("store ownership lock holder exited; this VM no longer holds the store")
    {:noreply, %{state | owner?: false, holder: nil}}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{holder: {holder, ref}}) do
    monitor = Process.monitor(holder)
    send(holder, {ref, :release})

    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      1_000 -> :ok
    end
  end

  def terminate(_reason, _state), do: :ok

  defp runtime_init(databases) when is_list(databases) do
    case hold(Enum.map(databases, &lock_path/1), @contention_timeout_ms) do
      {:ok, holder} ->
        {:ok, %{owner?: true, holder: holder}}

      {:error, :lock_timeout} ->
        if Enum.any?(databases, &held?(client_lock_path(&1))),
          do: {:stop, :store_held_by_client},
          else: {:ok, %{owner?: false, holder: nil}}

      {:error, reason} ->
        Logger.warning("runtime ownership lock unavailable: #{inspect(reason)}")
        {:ok, %{owner?: false, holder: nil}}
    end
  end

  # Client locks first, so a runtime that times out on a runtime lock always
  # sees which kind of VM holds it.
  defp client_init(databases, opts) when is_list(databases) do
    paths = Enum.map(databases, &client_lock_path/1) ++ Enum.map(databases, &lock_path/1)

    case hold(paths, 0) do
      {:ok, holder} -> claim(opts, %{owner?: false, holder: holder, client?: true})
      {:error, _held} -> {:ok, %{owner?: false, holder: nil}}
    end
  end

  defp claim(opts, state) do
    store = Keyword.get(opts, :store, LemonCore.Store)
    db = Keyword.get(opts, :db, LemonRuntime.DB)

    if alive_server?(store) do
      :ok = LemonCore.Store.claim_writes(store)
    end

    if alive_server?(db) do
      :ok = LemonRuntime.DB.claim_writes(db)
    end

    {:ok, state}
  end

  defp held?(path), do: Lock.with_lock_path(path, [], fn -> :free end) != :free

  defp resolve_databases(opts) do
    case Keyword.fetch(opts, :database) do
      {:ok, nil} ->
        []

      {:ok, path} when is_binary(path) ->
        [path]

      {:ok, paths} when is_list(paths) ->
        paths |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort()

      {:ok, {:error, _} = error} ->
        error

      :error ->
        discover_databases(opts)
    end
  end

  defp discover_databases(opts) do
    store = Keyword.get(opts, :store, LemonCore.Store)
    db = Keyword.get(opts, :db, LemonRuntime.DB)

    store_result = fetch_store_database(store)
    db_result = fetch_runtime_db(db)

    case {store_result, db_result} do
      {{:error, _}, {:error, _}} ->
        {:error, :store_unavailable}

      _ ->
        [extract_path(db_result), extract_path(store_result)]
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
        |> Enum.sort()
    end
  end

  defp fetch_store_database(store) do
    case LemonCore.Store.location(store) do
      {_backend, path} when is_binary(path) -> {:ok, path}
      {_backend, nil} -> {:ok, nil}
    end
  catch
    :exit, _ -> {:error, :store_unavailable}
  end

  defp fetch_runtime_db(db) do
    case LemonRuntime.DB.location(db) do
      path when is_binary(path) -> {:ok, path}
      nil -> {:ok, nil}
    end
  catch
    :exit, _ -> {:error, :db_unavailable}
  end

  defp extract_path({:ok, path}) when is_binary(path), do: path
  defp extract_path(_), do: nil

  defp alive_server?(pid) when is_pid(pid), do: Process.alive?(pid)

  defp alive_server?(name) when is_atom(name) and not is_nil(name),
    do: not is_nil(Process.whereis(name))

  defp alive_server?(_), do: false

  # The locks are held by a linked task for as long as this process lives; a
  # killed holder leaves records the next local acquisition can reclaim.
  defp hold(paths, timeout) do
    parent = self()
    ref = make_ref()

    {:ok, holder} =
      Task.start_link(fn ->
        result =
          nest(paths, timeout, fn ->
            send(parent, {ref, :locked})
            receive do: ({^ref, :release} -> :ok)
          end)

        send(parent, {ref, result})
      end)

    receive do
      {^ref, :locked} ->
        {:ok, {holder, ref}}

      {^ref, {:error, _} = error} ->
        error
    after
      @acquire_timeout_ms ->
        Process.unlink(holder)
        Process.exit(holder, :kill)
        {:error, :lock_timeout}
    end
  end

  defp nest([], _timeout, fun), do: fun.()

  defp nest([path | rest], timeout, fun),
    do: Lock.with_lock_path(path, [timeout: timeout], fn -> nest(rest, timeout, fun) end)
end
