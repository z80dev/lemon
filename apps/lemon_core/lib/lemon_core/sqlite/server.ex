defmodule LemonCore.Sqlite.Server do
  @moduledoc """
  Single-writer SQLite GenServer with concurrent caller-side WAL reads.

  Owns one serialized writer connection per SQLite database file, eliminating
  intra-VM `SQLITE_BUSY` and `sqlite_checkpoint_busy` contention, while letting
  callers execute `read/2`, `query_all/3`, and `query_one/3` concurrently on
  private `mode: :readonly` WAL connections in their own processes. For
  `:memory:` databases (where no second connection can observe the same handle),
  reads transparently serialize through the server's connection.

  ## Client ownership gates

  Supports the same cross-VM ownership modes as `LemonCore.Store`:

    * `read_only: true` — refuses every mutation with `{:error, :read_only}` and
      never writes migrations on boot.
    * `defer_to_runtime: true` — for file-backed databases, starts refusing
      mutations with `{:error, :runtime_owned}` (without writing migrations on
      boot) until `claim_writes/1` is called by the VM's ownership holder
      (`LemonCore.RuntimeOwner`). The claimer is monitored; if it exits, write
      access reverts to `:runtime_owned`. In-memory databases cannot be shared
      across VMs, so `defer_to_runtime` does not gate them.

  ## Periodic sweeps

  Callers may register named cleanup functions via `register_sweep/3`. When
  `:sweep` is `true` (default), sweeps run on the serialized writer connection
  every `:sweep_interval_ms` (default 5 minutes), skipping whenever write access
  is refused.
  """

  use GenServer

  require Logger

  alias LemonCore.RuntimeCache
  alias LemonCore.Sqlite
  alias LemonCore.Sqlite.Migrator

  @default_call_timeout_ms 15_000
  @default_busy_timeout_ms 5_000
  @default_sweep_interval_ms 5 * 60 * 1000

  @type server :: atom() | pid()
  @type sweep_fun :: (Sqlite.conn(), integer() -> term()) | (Sqlite.conn() -> term())

  @doc "Builds a supervisor child spec keyed by `:id` or `:name`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    id = Keyword.get(opts, :id, Keyword.get(opts, :name, __MODULE__))

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc """
  Starts a SQLite server.

  ## Options

    * `:path` - Required. File path or `:memory:` / `":memory:"`.
    * `:name` - Optional registered process name.
    * `:migrations` - Optional list of `LemonCore.Sqlite.Migrator` migrations.
    * `:busy_timeout_ms` - SQLite busy timeout in milliseconds (default `5000`).
    * `:sweep` - Enable periodic sweeps (default `true`).
    * `:sweep_interval_ms` - Periodic sweep interval (default `300_000`).
    * `:sweeps` - Initial list of `{id, fun}` sweep registrations.
    * `:read_only` - Refuse all writes (default `false`).
    * `:defer_to_runtime` - Defer writes on file-backed DBs until `claim_writes/1` (default `false`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    case Keyword.pop(opts, :name) do
      {nil, server_opts} ->
        GenServer.start_link(__MODULE__, server_opts)

      {name, server_opts} when is_atom(name) ->
        GenServer.start_link(__MODULE__, Keyword.put(server_opts, :name, name), name: name)

      {other, _} ->
        raise ArgumentError,
              "LemonCore.Sqlite.Server :name must be an atom, got: #{inspect(other)}"
    end
  end

  @doc """
  Runs a read function `fun.(conn)`.

  For file-backed databases, opens a private `mode: :readonly` WAL connection in
  the caller's process without blocking the writer GenServer. For `:memory:`
  databases, executes synchronously on the server's connection.
  """
  @spec read(server(), (Sqlite.conn() -> term()), keyword()) :: term()
  def read(server, fun, opts \\ []) when is_function(fun, 1) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, @default_call_timeout_ms)

    case resolve_read_handle(server, timeout) do
      {:readonly_path, path, busy_timeout_ms} ->
        Sqlite.with_readonly(path, [busy_timeout_ms: busy_timeout_ms], fun)

      {:serialized, target} ->
        GenServer.call(target, {:serialized_read, fun}, timeout)

      {:error, _} = error ->
        error
    end
  end

  @doc "Runs `fun.(conn)` serialized on the writer connection."
  @spec write(server(), (Sqlite.conn() -> term()), keyword()) :: term()
  def write(server, fun, opts \\ []) when is_function(fun, 1) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, @default_call_timeout_ms)
    GenServer.call(server, {:write, fun}, timeout)
  end

  @doc """
  Runs `fun.(conn)` inside `BEGIN IMMEDIATE` under `PRAGMA synchronous=FULL`
  (plus `PRAGMA fullfsync=ON` on Darwin) on the serialized writer connection.
  """
  @spec write_durable(server(), (Sqlite.conn() -> term()), keyword()) :: term()
  def write_durable(server, fun, opts \\ []) when is_function(fun, 1) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, @default_call_timeout_ms)
    GenServer.call(server, {:write_durable, fun}, timeout)
  end

  @doc "Runs `fun.(conn)` inside a `BEGIN IMMEDIATE` transaction on the writer connection."
  @spec transaction(server(), (Sqlite.conn() -> term()), keyword()) :: term()
  def transaction(server, fun, opts \\ []) when is_function(fun, 1) and is_list(opts) do
    timeout = Keyword.get(opts, :timeout, @default_call_timeout_ms)
    GenServer.call(server, {:transaction, fun}, timeout)
  end

  @doc "Executes a write SQL statement on the serialized writer connection."
  @spec exec(server(), String.t(), [Sqlite.param()]) :: :ok | {:error, term()}
  def exec(server, sql, params \\ []) when is_binary(sql) and is_list(params) do
    write(server, fn conn -> Sqlite.exec(conn, sql, params) end)
  end

  @doc "Executes a DML statement on the serialized writer connection and returns `{:ok, changes}`."
  @spec exec_changes(server(), String.t(), [Sqlite.param()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def exec_changes(server, sql, params \\ []) when is_binary(sql) and is_list(params) do
    write(server, fn conn -> Sqlite.exec_changes(conn, sql, params) end)
  end

  @doc "Runs a query via `read/2` and returns `{:ok, rows}`."
  @spec query_all(server(), String.t(), [Sqlite.param()]) ::
          {:ok, [Sqlite.row()]} | {:error, term()}
  def query_all(server, sql, params \\ []) when is_binary(sql) and is_list(params) do
    read(server, fn conn -> Sqlite.query_all(conn, sql, params) end)
  end

  @doc "Runs a query via `read/2` and returns `{:ok, first_row | nil}`."
  @spec query_one(server(), String.t(), [Sqlite.param()]) ::
          {:ok, Sqlite.row() | nil} | {:error, term()}
  def query_one(server, sql, params \\ []) when is_binary(sql) and is_list(params) do
    read(server, fn conn -> Sqlite.query_one(conn, sql, params) end)
  end

  @doc "Checkpoints the WAL (`TRUNCATE`) on the writer connection."
  @spec sync(server()) :: :ok | {:error, term()}
  def sync(server), do: GenServer.call(server, :sync, @default_call_timeout_ms)

  @doc "Non-mutating liveness check (`SELECT 1`)."
  @spec ping(server()) :: :ok | {:error, term()}
  def ping(server) do
    case query_one(server, "SELECT 1") do
      {:ok, [1]} -> :ok
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "Returns the database file path, or `nil` for `:memory:` databases."
  @spec location(server()) :: Path.t() | nil
  def location(server), do: GenServer.call(server, :location)

  @doc "Reports whether writes are currently permitted."
  @spec write_access(server()) :: :ok | {:error, :read_only | :runtime_owned}
  def write_access(server), do: GenServer.call(server, :write_access)

  @doc """
  Grants write access to a `defer_to_runtime: true` server once the caller holds
  the database's cross-VM ownership locks. Monitors the caller so write access
  reverts to `:runtime_owned` if the caller exits.
  """
  @spec claim_writes(server()) :: :ok | {:error, term()}
  def claim_writes(server), do: GenServer.call(server, :claim_writes, @default_call_timeout_ms)

  @doc """
  Registers (or replaces) a periodic sweep job identified by `id`.

  `fun` receives `(conn, now_ms)` or `(conn)`.
  """
  @spec register_sweep(server(), term(), sweep_fun()) :: :ok
  def register_sweep(server, id, fun) when is_function(fun, 2) or is_function(fun, 1) do
    GenServer.call(server, {:register_sweep, id, fun})
  end

  @doc "Removes a previously registered sweep job."
  @spec unregister_sweep(server(), term()) :: :ok
  def unregister_sweep(server, id), do: GenServer.call(server, {:unregister_sweep, id})

  @doc "Runs all registered sweep jobs immediately on the writer connection."
  @spec run_sweeps(server()) :: :ok | {:error, :read_only | :runtime_owned}
  def run_sweeps(server), do: GenServer.call(server, :run_sweeps, @default_call_timeout_ms)

  # GenServer callbacks

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    raw_path = Keyword.fetch!(opts, :path)
    name = Keyword.get(opts, :name)
    migrations = Keyword.get(opts, :migrations, [])
    busy_timeout_ms = Keyword.get(opts, :busy_timeout_ms, @default_busy_timeout_ms)
    sweep? = Keyword.get(opts, :sweep, true) == true
    sweep_interval_ms = positive_ms!(opts, :sweep_interval_ms, @default_sweep_interval_ms)
    read_only? = Keyword.get(opts, :read_only, false) == true
    defer_to_runtime? = Keyword.get(opts, :defer_to_runtime, false) == true
    initial_sweeps = normalize_initial_sweeps(Keyword.get(opts, :sweeps, []))

    memory? = Sqlite.memory_path?(raw_path)
    path = if memory?, do: nil, else: Sqlite.normalize_path(raw_path)

    write_refusal =
      cond do
        read_only? -> :read_only
        defer_to_runtime? and not memory? -> :runtime_owned
        true -> nil
      end

    case open_initial_connection(memory?, path, write_refusal, busy_timeout_ms, migrations) do
      {:ok, conn, migrated?} ->
        state = %{
          name: name,
          memory?: memory?,
          path: path,
          conn: conn,
          migrations: migrations,
          migrated?: migrated?,
          busy_timeout_ms: busy_timeout_ms,
          write_refusal: write_refusal,
          defer_to_runtime: defer_to_runtime?,
          claimer_monitor: nil,
          sweep?: sweep?,
          sweep_interval_ms: sweep_interval_ms,
          sweeps: initial_sweeps
        }

        publish_read_handle(state)
        _ = if sweep?, do: schedule_sweep(sweep_interval_ms)
        {:ok, state}

      {:error, reason} ->
        {:stop, {:sqlite_init_failed, path || :memory, reason}}
    end
  end

  @impl true
  def handle_call(:location, _from, state), do: {:reply, state.path, state}

  def handle_call(:write_access, _from, %{write_refusal: nil} = state),
    do: {:reply, :ok, state}

  def handle_call(:write_access, _from, %{write_refusal: refusal} = state),
    do: {:reply, {:error, refusal}, state}

  def handle_call(:read_handle, _from, state) do
    {:reply, read_handle_for_state(state), state}
  end

  def handle_call({:serialized_read, _fun}, _from, %{conn: nil} = state) do
    {:reply, {:error, :database_not_initialized}, state}
  end

  def handle_call({:serialized_read, fun}, _from, state) do
    {:reply, invoke_safely(fun, state.conn), state}
  end

  def handle_call(
        :claim_writes,
        {claimer, _tag},
        %{defer_to_runtime: true, write_refusal: :runtime_owned} = state
      ) do
    case ensure_writable_and_migrated(state) do
      {:ok, next_state} ->
        monitor = Process.monitor(claimer)

        next_state = %{
          next_state
          | write_refusal: nil,
            claimer_monitor: monitor
        }

        publish_read_handle(next_state)
        {:reply, :ok, next_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:claim_writes, _from, state), do: {:reply, :ok, state}

  def handle_call({op, _fun}, _from, %{write_refusal: refusal} = state)
      when op in [:write, :write_durable, :transaction] and not is_nil(refusal) do
    {:reply, {:error, refusal}, state}
  end

  def handle_call({:write, fun}, _from, state) do
    {:reply, invoke_safely(fun, state.conn), state}
  end

  def handle_call({:transaction, fun}, _from, state) do
    result =
      try do
        Sqlite.transaction(state.conn, fun)
      rescue
        error -> {:error, {:sqlite_callback_raised, error.__struct__, Exception.message(error)}}
      catch
        kind, reason -> {:error, {:sqlite_callback_failed, kind, reason}}
      end

    {:reply, result, state}
  end

  def handle_call({:write_durable, fun}, _from, state) do
    result =
      try do
        Sqlite.with_durability(state.conn, fn conn ->
          Sqlite.transaction(conn, fun)
        end)
      rescue
        error -> {:error, {:sqlite_callback_raised, error.__struct__, Exception.message(error)}}
      catch
        kind, reason -> {:error, {:sqlite_callback_failed, kind, reason}}
      end

    {:reply, result, state}
  end

  def handle_call(:sync, _from, %{write_refusal: refusal} = state) when not is_nil(refusal) do
    {:reply, {:error, refusal}, state}
  end

  def handle_call(:sync, _from, %{conn: nil} = state) do
    {:reply, {:error, :database_not_initialized}, state}
  end

  def handle_call(:sync, _from, state) do
    {:reply, Sqlite.checkpoint(state.conn, :truncate), state}
  end

  def handle_call({:register_sweep, id, fun}, _from, state) do
    {:reply, :ok, %{state | sweeps: Map.put(state.sweeps, id, fun)}}
  end

  def handle_call({:unregister_sweep, id}, _from, state) do
    {:reply, :ok, %{state | sweeps: Map.delete(state.sweeps, id)}}
  end

  def handle_call(:run_sweeps, _from, %{write_refusal: refusal} = state)
      when not is_nil(refusal) do
    {:reply, {:error, refusal}, state}
  end

  def handle_call(:run_sweeps, _from, state) do
    execute_sweeps(state)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(
        {:DOWN, ref, :process, _claimer, _reason},
        %{defer_to_runtime: true, claimer_monitor: ref} = state
      ) do
    next_state = downgrade_to_runtime_owned(state)
    publish_read_handle(next_state)
    {:noreply, next_state}
  end

  def handle_info(:sweep_expired, state) do
    if is_nil(state.write_refusal) and not is_nil(state.conn) do
      execute_sweeps(state)
    end

    _ = if state.sweep?, do: schedule_sweep(state.sweep_interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    unpublish_read_handle(state)

    if state.conn do
      case Sqlite.close(state.conn) do
        :ok -> :ok
        {:error, reason} -> Logger.warning("SQLite server close failed: #{inspect(reason)}")
      end
    end

    :ok
  end

  # Connection lifecycle helpers

  defp open_initial_connection(true, _path, _write_refusal, busy_timeout_ms, migrations) do
    with {:ok, conn} <- Sqlite.open(:memory, busy_timeout_ms: busy_timeout_ms),
         {:ok, _applied} <- Migrator.migrate(conn, migrations) do
      {:ok, conn, true}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_initial_connection(false, path, nil, busy_timeout_ms, migrations) do
    with {:ok, conn} <- Sqlite.open(path, busy_timeout_ms: busy_timeout_ms),
         {:ok, _applied} <- migrate_or_close(conn, migrations) do
      {:ok, conn, true}
    end
  end

  # Read-only or runtime-owned file-backed DB: never create or mutate the file on boot.
  defp open_initial_connection(false, path, _refusal, busy_timeout_ms, _migrations) do
    if File.exists?(path) do
      with {:ok, conn} <- Sqlite.open_readonly(path, busy_timeout_ms: busy_timeout_ms) do
        {:ok, conn, false}
      end
    else
      {:ok, nil, false}
    end
  end

  defp ensure_writable_and_migrated(%{memory?: true} = state), do: {:ok, state}

  defp ensure_writable_and_migrated(state) do
    _ = if state.conn, do: Sqlite.close(state.conn)

    with {:ok, conn} <- Sqlite.open(state.path, busy_timeout_ms: state.busy_timeout_ms),
         {:ok, _applied} <-
           if(state.migrated?, do: {:ok, []}, else: migrate_or_close(conn, state.migrations)) do
      {:ok, %{state | conn: conn, migrated?: true}}
    end
  end

  defp downgrade_to_runtime_owned(state) do
    _ = if state.conn, do: Sqlite.close(state.conn)

    conn =
      if is_binary(state.path) and File.exists?(state.path) do
        case Sqlite.open_readonly(state.path, busy_timeout_ms: state.busy_timeout_ms) do
          {:ok, ro_conn} -> ro_conn
          {:error, _} -> nil
        end
      else
        nil
      end

    %{state | conn: conn, write_refusal: :runtime_owned, claimer_monitor: nil}
  end

  defp migrate_or_close(conn, migrations) do
    case Migrator.migrate(conn, migrations) do
      {:ok, applied} ->
        {:ok, applied}

      {:error, reason} ->
        _ = Sqlite.close(conn)
        {:error, reason}
    end
  end

  # Concurrent read handle resolution

  defp resolve_read_handle(server, timeout) do
    case GenServer.whereis(server) do
      nil ->
        {:error, :sqlite_server_unavailable}

      pid ->
        case lookup_cached_handle(pid) do
          {:readonly_path, path, busy_timeout_ms} ->
            if File.exists?(path),
              do: {:readonly_path, path, busy_timeout_ms},
              else: {:serialized, pid}

          {:serialized, ^pid} ->
            {:serialized, pid}

          nil ->
            GenServer.call(pid, :read_handle, timeout)
        end
    end
  end

  defp read_handle_for_state(%{memory?: false, path: path, busy_timeout_ms: timeout})
       when is_binary(path) do
    if File.exists?(path),
      do: {:readonly_path, path, timeout},
      else: {:serialized, self()}
  end

  defp read_handle_for_state(_state), do: {:serialized, self()}

  defp publish_read_handle(state) do
    handle = read_handle_for_state(state)
    safe_cache_put({__MODULE__, self()}, handle)
    if state.name, do: safe_cache_put({__MODULE__, state.name}, handle)
    :ok
  end

  defp unpublish_read_handle(state) do
    safe_cache_put({__MODULE__, self()}, nil)
    if state.name, do: safe_cache_put({__MODULE__, state.name}, nil)
    :ok
  end

  defp lookup_cached_handle(pid) do
    RuntimeCache.get({__MODULE__, pid})
  rescue
    ArgumentError -> nil
  end

  defp safe_cache_put(key, value) do
    RuntimeCache.put(key, value)
  rescue
    ArgumentError -> :ok
  end

  # Sweeps and callback execution

  defp execute_sweeps(%{conn: conn, sweeps: sweeps}) when not is_nil(conn) do
    now_ms = System.system_time(:millisecond)

    Enum.each(sweeps, fn {id, fun} ->
      try do
        case fun do
          f when is_function(f, 2) -> f.(conn, now_ms)
          f when is_function(f, 1) -> f.(conn)
        end
      rescue
        error ->
          Logger.warning(
            "[LemonCore.Sqlite.Server] sweep #{inspect(id)} raised #{inspect(error.__struct__)}"
          )
      catch
        kind, reason ->
          Logger.warning(
            "[LemonCore.Sqlite.Server] sweep #{inspect(id)} failed #{inspect(kind)}: #{inspect(reason)}"
          )
      end
    end)

    :ok
  end

  defp execute_sweeps(_state), do: :ok

  defp invoke_safely(fun, conn) do
    fun.(conn)
  rescue
    error -> {:error, {:sqlite_callback_raised, error.__struct__, Exception.message(error)}}
  catch
    kind, reason -> {:error, {:sqlite_callback_failed, kind, reason}}
  end

  defp normalize_initial_sweeps(sweeps) when is_list(sweeps) do
    Map.new(sweeps, fn {id, fun} ->
      unless is_function(fun, 2) or is_function(fun, 1) do
        raise ArgumentError, "sweep #{inspect(id)} must be a 1- or 2-arity function"
      end

      {id, fun}
    end)
  end

  defp schedule_sweep(interval_ms) do
    Process.send_after(self(), :sweep_expired, interval_ms)
  end

  defp positive_ms!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      ms when is_integer(ms) and ms > 0 ->
        ms

      other ->
        raise ArgumentError,
              "LemonCore.Sqlite.Server #{inspect(key)} must be a positive integer, got: #{inspect(other)}"
    end
  end
end
