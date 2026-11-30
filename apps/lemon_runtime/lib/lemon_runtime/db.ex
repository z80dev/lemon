defmodule LemonRuntime.DB do
  @moduledoc """
  Unified relational SQLite database facade for `lemon_runtime`.

  Thin wrapper over `LemonCore.Sqlite.Server` running on
  `~/.lemon/store/lemon.sqlite3` (or `:memory:` by default in `:test`),
  applying `LemonRuntime.DB.Migrations.all/0` on boot.

  ## Path Resolution

  1. Explicit `:path` option passed to `start_link/1`
  2. `Application.get_env(:lemon_runtime, LemonRuntime.DB)[:path]`
  3. `LEMON_STORE_PATH` environment variable (resolved to `lemon.sqlite3` inside
     directories or alongside `store.sqlite3`)
  4. `:memory:` when compiled in `:test`, otherwise `LemonCore.Paths.home_path(["store", "lemon.sqlite3"])`
  """

  alias LemonCore.Paths
  alias LemonCore.RuntimeCache
  alias LemonCore.Sqlite
  alias LemonCore.Sqlite.Server
  alias LemonRuntime.DB.Migrations

  @compile_env if(Code.ensure_loaded?(Mix), do: Mix.env(), else: :prod)
  @default_filename "lemon.sqlite3"
  @table_name_regex ~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/

  @type server :: Server.server()

  @doc "Builds a supervisor child spec for `LemonRuntime.DB`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts \\ []) when is_list(opts) do
    id = Keyword.get(opts, :id, Keyword.get(opts, :name, __MODULE__))

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc "Starts the `LemonRuntime.DB` SQLite server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    env_opts = Application.get_env(:lemon_runtime, __MODULE__, [])
    merged = Keyword.merge(env_opts, opts)

    path = resolve_path(merged)
    migrations = Keyword.get(merged, :migrations, Migrations.all())

    server_opts =
      merged
      |> Keyword.put(:name, name)
      |> Keyword.put(:path, path)
      |> Keyword.put(:migrations, migrations)

    Server.start_link(server_opts)
  end

  @doc "Resolves the effective database path from options, app env, `LEMON_STORE_PATH`, or defaults."
  @spec resolve_path(keyword()) :: Sqlite.path()
  def resolve_path(opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :path) do
      path when path in [:memory, ":memory:"] ->
        :memory

      path when is_binary(path) and path != "" ->
        normalize_store_path(path)

      _ ->
        resolve_env_or_default_path()
    end
  end

  # Reads

  @doc "Runs a concurrent read function `fun.(conn)` against `LemonRuntime.DB`."
  @spec read((Sqlite.conn() -> term())) :: term()
  def read(fun) when is_function(fun, 1), do: Server.read(__MODULE__, fun)

  @doc "Runs a concurrent read function `fun.(conn)` against `server`."
  @spec read(server(), (Sqlite.conn() -> term())) :: term()
  def read(server, fun) when is_function(fun, 1), do: Server.read(server, fun)

  @doc "Executes a read query and returns `{:ok, rows}`."
  @spec query_all(String.t(), [Sqlite.param()]) :: {:ok, [Sqlite.row()]} | {:error, term()}
  def query_all(sql, params \\ []) when is_binary(sql) and is_list(params) do
    Server.query_all(__MODULE__, sql, params)
  end

  @doc "Executes a read query on `server` and returns `{:ok, rows}`."
  @spec query_all(server(), String.t(), [Sqlite.param()]) ::
          {:ok, [Sqlite.row()]} | {:error, term()}
  def query_all(server, sql, params) when is_binary(sql) and is_list(params) do
    Server.query_all(server, sql, params)
  end

  @doc "Executes a read query and returns `{:ok, first_row | nil}`."
  @spec query_one(String.t(), [Sqlite.param()]) :: {:ok, Sqlite.row() | nil} | {:error, term()}
  def query_one(sql, params \\ []) when is_binary(sql) and is_list(params) do
    Server.query_one(__MODULE__, sql, params)
  end

  @doc "Executes a read query on `server` and returns `{:ok, first_row | nil}`."
  @spec query_one(server(), String.t(), [Sqlite.param()]) ::
          {:ok, Sqlite.row() | nil} | {:error, term()}
  def query_one(server, sql, params) when is_binary(sql) and is_list(params) do
    Server.query_one(server, sql, params)
  end

  # Writes

  @doc "Runs `fun.(conn)` serialized on `LemonRuntime.DB`'s writer connection."
  @spec write((Sqlite.conn() -> term())) :: term()
  def write(fun) when is_function(fun, 1), do: Server.write(__MODULE__, fun)

  @doc "Runs `fun.(conn)` serialized on `server`'s writer connection."
  @spec write(server(), (Sqlite.conn() -> term())) :: term()
  def write(server, fun) when is_function(fun, 1), do: Server.write(server, fun)

  @doc "Runs `fun.(conn)` durably (`synchronous=FULL` + `BEGIN IMMEDIATE`) on `LemonRuntime.DB`."
  @spec write_durable((Sqlite.conn() -> term())) :: term()
  def write_durable(fun) when is_function(fun, 1), do: Server.write_durable(__MODULE__, fun)

  @doc "Runs `fun.(conn)` durably (`synchronous=FULL` + `BEGIN IMMEDIATE`) on `server`."
  @spec write_durable(server(), (Sqlite.conn() -> term())) :: term()
  def write_durable(server, fun) when is_function(fun, 1), do: Server.write_durable(server, fun)

  @doc "Runs `fun.(conn)` inside a `BEGIN IMMEDIATE` transaction on `LemonRuntime.DB`."
  @spec transaction((Sqlite.conn() -> term())) :: term()
  def transaction(fun) when is_function(fun, 1), do: Server.transaction(__MODULE__, fun)

  @doc "Runs `fun.(conn)` inside a `BEGIN IMMEDIATE` transaction on `server`."
  @spec transaction(server(), (Sqlite.conn() -> term())) :: term()
  def transaction(server, fun) when is_function(fun, 1), do: Server.transaction(server, fun)

  @doc "Executes a write SQL statement on `LemonRuntime.DB`."
  @spec exec(String.t(), [Sqlite.param()]) :: :ok | {:error, term()}
  def exec(sql, params \\ []) when is_binary(sql) and is_list(params) do
    Server.exec(__MODULE__, sql, params)
  end

  @doc "Executes a write SQL statement on `server`."
  @spec exec(server(), String.t(), [Sqlite.param()]) :: :ok | {:error, term()}
  def exec(server, sql, params) when is_binary(sql) and is_list(params) do
    Server.exec(server, sql, params)
  end

  @doc "Executes a DML statement on `LemonRuntime.DB` and returns `{:ok, changes}`."
  @spec exec_changes(String.t(), [Sqlite.param()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def exec_changes(sql, params \\ []) when is_binary(sql) and is_list(params) do
    Server.exec_changes(__MODULE__, sql, params)
  end

  @doc "Executes a DML statement on `server` and returns `{:ok, changes}`."
  @spec exec_changes(server(), String.t(), [Sqlite.param()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def exec_changes(server, sql, params) when is_binary(sql) and is_list(params) do
    Server.exec_changes(server, sql, params)
  end

  # Lifecycle & Maintenance

  @doc "Checkpoints the WAL (`TRUNCATE`) on `LemonRuntime.DB`."
  @spec sync(server()) :: :ok | {:error, term()}
  def sync(server \\ __MODULE__), do: Server.sync(server)

  @doc "Non-mutating liveness check (`SELECT 1`)."
  @spec ping(server()) :: :ok | {:error, term()}
  def ping(server \\ __MODULE__), do: Server.ping(server)

  @doc "Returns the database file path, or `nil` when running in-memory."
  @spec location(server()) :: Path.t() | nil
  def location(server \\ __MODULE__), do: Server.location(server)

  @doc "Reports whether writes are currently permitted."
  @spec write_access(server()) :: :ok | {:error, :read_only | :runtime_owned}
  def write_access(server \\ __MODULE__), do: Server.write_access(server)

  @doc "Grants write access to a deferred client database once locks are held."
  @spec claim_writes(server()) :: :ok | {:error, term()}
  def claim_writes(server \\ __MODULE__), do: Server.claim_writes(server)

  @doc "Registers a named periodic sweep job on `LemonRuntime.DB`."
  @spec register_sweep(term(), Server.sweep_fun()) :: :ok
  def register_sweep(id, fun), do: Server.register_sweep(__MODULE__, id, fun)

  @doc "Registers a named periodic sweep job on `server`."
  @spec register_sweep(server(), term(), Server.sweep_fun()) :: :ok
  def register_sweep(server, id, fun), do: Server.register_sweep(server, id, fun)

  @doc "Removes a registered periodic sweep job."
  @spec unregister_sweep(server(), term()) :: :ok
  def unregister_sweep(server \\ __MODULE__, id), do: Server.unregister_sweep(server, id)

  @doc "Runs all registered sweep jobs immediately."
  @spec run_sweeps(server()) :: :ok | {:error, :read_only | :runtime_owned}
  def run_sweeps(server \\ __MODULE__), do: Server.run_sweeps(server)

  @doc "Reports whether `server` is registered and running."
  @spec available?(server()) :: boolean()
  def available?(server \\ __MODULE__) do
    not is_nil(GenServer.whereis(server))
  rescue
    _ -> false
  end

  @doc "Reports whether `server` is running and currently accepts writes."
  @spec writable?(server()) :: boolean()
  def writable?(server \\ __MODULE__) do
    available?(server) and Server.write_access(server) == :ok
  catch
    :exit, _ -> false
  end

  @doc """
  Registers sweep `id` on `server` once per server process.

  Registration is cached in `LemonCore.RuntimeCache`, so hot paths may call this
  on every operation. Failures are ignored: a missing sweep only delays expiry.
  """
  @spec ensure_sweep(server(), term(), Server.sweep_fun()) :: :ok
  def ensure_sweep(server, id, fun) do
    with pid when is_pid(pid) <- GenServer.whereis(server) do
      cache_key = {:lemon_db_sweep, pid, id}

      if cache_get(cache_key) != true do
        _ = Server.register_sweep(server, id, fun)
        cache_put(cache_key, true)
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc "`ensure_sweep/3` for a `sweep_expired/3` job over `table`."
  @spec ensure_expiry_sweep(server(), term(), String.t()) :: :ok
  def ensure_expiry_sweep(server, id, table) when is_binary(table),
    do: ensure_sweep(server, id, &sweep_expired(&1, table, &2))

  @doc "Deletes expired rows from `table` (`expires_at_ms IS NOT NULL AND expires_at_ms < now_ms`)."
  @spec sweep_expired(Sqlite.conn(), String.t(), integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def sweep_expired(conn, table, now_ms) when is_binary(table) and is_integer(now_ms) do
    validate_table_name!(table)

    Sqlite.exec_changes(
      conn,
      "DELETE FROM #{table} WHERE expires_at_ms IS NOT NULL AND expires_at_ms < ?1",
      [now_ms]
    )
  end

  # JSON helpers

  @doc "Encodes a term as JSON, returning `{:ok, json}` or `{:error, reason}`."
  @spec encode_json(term()) :: {:ok, String.t()} | {:error, term()}
  def encode_json(term), do: Jason.encode(term)

  @doc "Encodes a term as JSON, raising on error."
  @spec encode_json!(term()) :: String.t()
  def encode_json!(term), do: Jason.encode!(term)

  @doc "Decodes a JSON string, returning `{:ok, term}` or `{:error, reason}`."
  @spec decode_json(String.t()) :: {:ok, term()} | {:error, term()}
  def decode_json(json) when is_binary(json), do: Jason.decode(json)

  @doc "Decodes a JSON string, raising on error."
  @spec decode_json!(String.t()) :: term()
  def decode_json!(json) when is_binary(json), do: Jason.decode!(json)

  # Test helpers

  @doc """
  Deletes all rows from every application table (preserving `schema_migrations`)
  inside a single transaction. Intended for test isolation.
  """
  @spec reset_for_test!(server()) :: :ok
  def reset_for_test!(server \\ __MODULE__) do
    truncate_tables!(server, Migrations.tables())
  end

  @doc """
  Deletes all rows from the given list of `tables` inside a single transaction.
  """
  @spec truncate_tables!([String.t() | atom()]) :: :ok
  def truncate_tables!(tables) when is_list(tables), do: truncate_tables!(__MODULE__, tables)

  @spec truncate_tables!(server(), [String.t() | atom()]) :: :ok
  def truncate_tables!(server, tables) when is_list(tables) do
    table_names = Enum.map(tables, &normalize_and_validate_table_name!/1)

    case Server.transaction(server, fn conn ->
           Enum.reduce_while(table_names, :ok, fn table, :ok ->
             case Sqlite.exec(conn, "DELETE FROM #{table}") do
               :ok -> {:cont, :ok}
               {:error, _} = error -> {:halt, error}
             end
           end)
         end) do
      :ok -> :ok
      {:error, reason} -> raise "LemonRuntime.DB.truncate_tables!/2 failed: #{inspect(reason)}"
    end
  end

  # RuntimeCache raises ArgumentError when its table is absent (e.g. lemon_core stopped).
  defp cache_get(key) do
    RuntimeCache.get(key)
  rescue
    ArgumentError -> nil
  end

  defp cache_put(key, value) do
    RuntimeCache.put(key, value)
  rescue
    ArgumentError -> :ok
  end

  defp resolve_env_or_default_path do
    case normalized_env("LEMON_STORE_PATH") do
      path when is_binary(path) ->
        normalize_store_path(path)

      nil ->
        if @compile_env == :test do
          :memory
        else
          Paths.home_path(["store", @default_filename])
        end
    end
  end

  defp normalize_store_path(path) do
    expanded = Path.expand(path)

    if not File.dir?(expanded) and Path.basename(expanded) == "store.sqlite3" do
      Path.join(Path.dirname(expanded), @default_filename)
    else
      Sqlite.normalize_path(path, @default_filename)
    end
  end

  defp normalized_env(name) do
    case System.get_env(name) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp normalize_and_validate_table_name!(table) when is_atom(table),
    do: table |> Atom.to_string() |> validate_table_name!()

  defp normalize_and_validate_table_name!(table) when is_binary(table),
    do: validate_table_name!(table)

  defp validate_table_name!(table) when is_binary(table) do
    if Regex.match?(@table_name_regex, table) do
      table
    else
      raise ArgumentError, "invalid SQLite table name: #{inspect(table)}"
    end
  end
end
