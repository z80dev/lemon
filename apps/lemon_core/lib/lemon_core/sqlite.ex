defmodule LemonCore.Sqlite do
  @moduledoc """
  Shared raw-`exqlite` SQLite primitives for `lemon_core` and consumers.

  Provides a single consistent connection configuration (WAL mode,
  `synchronous=NORMAL`, `checkpoint_fullfsync=ON`, `foreign_keys=ON`,
  `temp_store=MEMORY`, `busy_timeout=5000`), parameterized query/exec helpers,
  `BEGIN IMMEDIATE` transactions, scoped `synchronous=FULL` durability barriers,
  WAL checkpoints, and private read-only WAL connections for concurrent reads.

  `:exqlite` is an optional dependency of `lemon_core`. Callers that do not pull
  in `:exqlite` can still compile and check `available?/0` at runtime.
  """

  alias Exqlite.Error, as: ExqliteError
  alias Exqlite.Sqlite3

  @compile {:no_warn_undefined, [Exqlite.Sqlite3, Exqlite.Error]}

  @default_busy_timeout_ms 5_000
  @default_filename "lemon.sqlite3"
  @checkpoint_modes %{
    passive: "PASSIVE",
    full: "FULL",
    restart: "RESTART",
    truncate: "TRUNCATE"
  }

  @type conn :: term()
  @type path :: Path.t() | :memory
  @type param :: term()
  @type row :: [term()]
  @type checkpoint_mode :: :passive | :full | :restart | :truncate

  @doc "Returns `true` when the optional `:exqlite` driver is loaded."
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(Sqlite3)

  @doc "Returns `true` when `path` refers to an in-memory SQLite database."
  @spec memory_path?(term()) :: boolean()
  def memory_path?(path), do: path in [:memory, ":memory:"]

  @doc """
  Normalizes a database path.

  `:memory` and `":memory:"` are returned as `:memory`. Directories, paths
  ending in `/`, and paths without a `.db`, `.sqlite`, or `.sqlite3` extension
  resolve to `Path.join(expanded, default_filename)`.
  """
  @spec normalize_path(path(), String.t()) :: path()
  def normalize_path(path, default_filename \\ @default_filename)
  def normalize_path(:memory, _default_filename), do: :memory
  def normalize_path(":memory:", _default_filename), do: :memory

  def normalize_path(path, default_filename) when is_binary(path) do
    expanded = Path.expand(path)
    ext = String.downcase(Path.extname(expanded))

    cond do
      File.dir?(expanded) ->
        Path.join(expanded, default_filename)

      String.ends_with?(path, "/") ->
        Path.join(expanded, default_filename)

      ext in [".db", ".sqlite", ".sqlite3"] ->
        expanded

      true ->
        Path.join(expanded, default_filename)
    end
  end

  def normalize_path(path, default_filename),
    do: path |> to_string() |> normalize_path(default_filename)

  @doc """
  Opens a writable SQLite connection and applies the canonical Lemon PRAGMAs:

    * `PRAGMA journal_mode=WAL`
    * `PRAGMA synchronous=NORMAL`
    * `PRAGMA checkpoint_fullfsync=ON`
    * `PRAGMA foreign_keys=ON`
    * `PRAGMA temp_store=MEMORY`
    * `PRAGMA busy_timeout=<busy_timeout_ms>` (default `5000`)

  Parent directories are created automatically for file-backed paths. Any
  initialization error closes the opened handle before returning.
  """
  @spec open(path(), keyword()) :: {:ok, conn()} | {:error, term()}
  def open(path, opts \\ []) do
    with :ok <- ensure_exqlite(),
         {:ok, busy_timeout_ms} <- validate_busy_timeout(opts),
         {:ok, open_target} <- prepare_open_target(path),
         {:ok, conn} <- Sqlite3.open(open_target) do
      apply_open_pragmas(conn, busy_timeout_ms)
    end
  end

  @doc """
  Opens a private read-only SQLite connection (`mode: :readonly`) suitable for
  concurrent WAL reads.
  """
  @spec open_readonly(Path.t(), keyword()) :: {:ok, conn()} | {:error, term()}
  def open_readonly(path, opts \\ []) when is_binary(path) do
    with :ok <- ensure_exqlite(),
         {:ok, busy_timeout_ms} <- validate_busy_timeout(opts),
         {:ok, conn} <- Sqlite3.open(path, mode: :readonly) do
      apply_readonly_pragmas(conn, busy_timeout_ms)
    end
  end

  @doc "Closes an open SQLite connection."
  @spec close(conn()) :: :ok | {:error, term()}
  def close(conn) do
    with :ok <- ensure_exqlite() do
      Sqlite3.close(conn)
    end
  end

  @doc """
  Executes a SQL statement (or multi-statement DDL string when `params` is empty).

  Returns `:ok` or `{:error, reason}`.
  """
  @spec exec(conn(), String.t(), [param()]) :: :ok | {:error, term()}
  def exec(conn, sql, params \\ []) when is_binary(sql) and is_list(params) do
    with :ok <- ensure_exqlite() do
      if params == [] do
        normalize_exec_result(Sqlite3.execute(conn, sql))
      else
        with_statement(conn, sql, fn stmt ->
          with :ok <- bind_statement(stmt, params) do
            step_until_done(conn, stmt)
          end
        end)
      end
    end
  end

  @doc """
  Executes a parameterized DML statement and returns `{:ok, changes}`.
  """
  @spec exec_changes(conn(), String.t(), [param()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def exec_changes(conn, sql, params \\ []) when is_binary(sql) and is_list(params) do
    with :ok <- ensure_exqlite() do
      with_statement(conn, sql, fn stmt ->
        with :ok <- bind_statement(stmt, params),
             :ok <- step_until_done(conn, stmt),
             {:ok, changes} <- Sqlite3.changes(conn) do
          {:ok, changes}
        else
          :busy -> {:error, :sqlite_busy}
          {:error, _} = error -> error
          other -> {:error, {:sqlite_exec_failed, other}}
        end
      end)
    end
  end

  @doc """
  Executes a query and returns `{:ok, rows}` where each row is a list of values.
  """
  @spec query_all(conn(), String.t(), [param()]) :: {:ok, [row()]} | {:error, term()}
  def query_all(conn, sql, params \\ []) when is_binary(sql) and is_list(params) do
    with :ok <- ensure_exqlite() do
      with_statement(conn, sql, fn stmt ->
        with :ok <- bind_statement(stmt, params),
             {:ok, rows} <- Sqlite3.fetch_all(conn, stmt) do
          {:ok, rows}
        else
          :busy -> {:error, :sqlite_busy}
          {:error, _} = error -> error
          other -> {:error, {:sqlite_query_failed, other}}
        end
      end)
    end
  end

  @doc """
  Executes a query and returns `{:ok, first_row}` or `{:ok, nil}` when empty.

  The prepared statement is always released immediately so no WAL read snapshot
  is left pinned on the connection.
  """
  @spec query_one(conn(), String.t(), [param()]) :: {:ok, row() | nil} | {:error, term()}
  def query_one(conn, sql, params \\ []) when is_binary(sql) and is_list(params) do
    with :ok <- ensure_exqlite() do
      with_statement(conn, sql, fn stmt ->
        with :ok <- bind_statement(stmt, params) do
          case Sqlite3.step(conn, stmt) do
            {:row, row} -> {:ok, row}
            :done -> {:ok, nil}
            :busy -> {:error, :sqlite_busy}
            {:error, reason} -> {:error, reason}
            other -> {:error, {:sqlite_query_failed, other}}
          end
        end
      end)
    end
  end

  @doc """
  Runs `fun` inside a `BEGIN IMMEDIATE` transaction.

  Commits unless `fun` returns `{:error, _}`, `{:error, _, _}`, `:rollback`,
  `{:rollback, reason}`, or raises/throws/exits, in which case `ROLLBACK` is
  executed before propagating the result or exception.
  """
  @spec transaction(conn(), (conn() -> term()) | (-> term())) :: term()
  def transaction(conn, fun) when is_function(fun, 1) or is_function(fun, 0) do
    with :ok <- ensure_exqlite(),
         :ok <- normalize_exec_result(Sqlite3.execute(conn, "BEGIN IMMEDIATE")) do
      try do
        case invoke_conn(fun, conn) do
          {:error, _reason} = error ->
            rollback_quietly(conn)
            error

          {:error, _reason, _extra} = error ->
            rollback_quietly(conn)
            error

          {:rollback, reason} ->
            rollback_quietly(conn)
            {:error, reason}

          :rollback ->
            rollback_quietly(conn)
            {:error, :rollback}

          result ->
            case normalize_exec_result(Sqlite3.execute(conn, "COMMIT")) do
              :ok ->
                result

              {:error, reason} ->
                rollback_quietly(conn)
                {:error, reason}
            end
        end
      rescue
        error ->
          rollback_quietly(conn)
          reraise error, __STACKTRACE__
      catch
        kind, reason ->
          rollback_quietly(conn)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end
  end

  @doc """
  Temporarily upgrades synchronization to `PRAGMA synchronous=FULL` (and
  `PRAGMA fullfsync=ON` on Darwin) for the duration of `fun`, unconditionally
  restoring `PRAGMA synchronous=NORMAL` and `PRAGMA fullfsync=OFF` afterwards.
  """
  @spec with_durability(conn(), (conn() -> term()) | (-> term())) :: term()
  def with_durability(conn, fun) when is_function(fun, 1) or is_function(fun, 0) do
    :ok = ensure_exqlite!()
    :ok = Sqlite3.execute(conn, "PRAGMA synchronous=FULL")

    try do
      if match?({:unix, :darwin}, :os.type()) do
        :ok = Sqlite3.execute(conn, "PRAGMA fullfsync=ON")
      end

      invoke_conn(fun, conn)
    after
      :ok = Sqlite3.execute(conn, "PRAGMA synchronous=NORMAL")
      :ok = Sqlite3.execute(conn, "PRAGMA fullfsync=OFF")
    end
  end

  @doc """
  Runs `PRAGMA wal_checkpoint(<mode>)` (default `:truncate`).

  Returns `:ok` when the checkpoint completed without being blocked by another
  reader (`busy == 0`), or `{:error, :sqlite_checkpoint_busy}` when blocked.
  """
  @spec checkpoint(conn(), checkpoint_mode()) :: :ok | {:error, term()}
  def checkpoint(conn, mode \\ :truncate) when is_map_key(@checkpoint_modes, mode) do
    pragma = "PRAGMA wal_checkpoint(#{Map.fetch!(@checkpoint_modes, mode)})"

    case query_one(conn, pragma) do
      {:ok, [0, _log_frames, _checkpointed]} -> :ok
      {:ok, [_busy | _rest]} -> {:error, :sqlite_checkpoint_busy}
      {:error, :sqlite_busy} -> {:error, :sqlite_checkpoint_busy}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:sqlite_checkpoint_failed, other}}
    end
  end

  @doc """
  Opens a private read-only WAL connection to `path`, invokes `fun.(conn)`, and
  closes the connection on every exit path.
  """
  @spec with_readonly(Path.t(), (conn() -> term())) :: term()
  def with_readonly(path, fun) when is_binary(path) and is_function(fun, 1) do
    with_readonly(path, [], fun)
  end

  @spec with_readonly(Path.t(), keyword(), (conn() -> term())) :: term()
  def with_readonly(path, opts, fun)
      when is_binary(path) and is_list(opts) and is_function(fun, 1) do
    case open_readonly(path, opts) do
      {:ok, conn} ->
        try do
          fun.(conn)
        after
          _ = close(conn)
        end

      {:error, reason} ->
        {:error, {:sqlite_read_open_failed, reason}}
    end
  end

  defp prepare_open_target(path) do
    if memory_path?(path) do
      {:ok, ":memory:"}
    else
      expanded = Path.expand(path)

      case File.mkdir_p(Path.dirname(expanded)) do
        :ok -> {:ok, expanded}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp apply_open_pragmas(conn, busy_timeout_ms) do
    pragmas = [
      "PRAGMA journal_mode=WAL",
      "PRAGMA synchronous=NORMAL",
      "PRAGMA checkpoint_fullfsync=ON",
      "PRAGMA foreign_keys=ON",
      "PRAGMA temp_store=MEMORY",
      "PRAGMA busy_timeout=#{busy_timeout_ms}"
    ]

    apply_pragmas_or_close(conn, pragmas)
  end

  defp apply_readonly_pragmas(conn, busy_timeout_ms) do
    pragmas = [
      "PRAGMA busy_timeout=#{busy_timeout_ms}",
      "PRAGMA foreign_keys=ON",
      "PRAGMA temp_store=MEMORY"
    ]

    apply_pragmas_or_close(conn, pragmas)
  end

  defp apply_pragmas_or_close(conn, pragmas) do
    result =
      Enum.reduce_while(pragmas, :ok, fn sql, :ok ->
        case normalize_exec_result(Sqlite3.execute(conn, sql)) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      :ok ->
        {:ok, conn}

      {:error, _} = error ->
        _ = Sqlite3.close(conn)
        error
    end
  rescue
    error ->
      _ = Sqlite3.close(conn)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      _ = Sqlite3.close(conn)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp with_statement(conn, sql, fun) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} ->
        try do
          fun.(stmt)
        after
          _ = Sqlite3.release(conn, stmt)
        end

      :busy ->
        {:error, :sqlite_busy}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp bind_statement(_stmt, []), do: :ok

  defp bind_statement(stmt, params) do
    Sqlite3.bind(stmt, params)
  rescue
    error -> {:error, classify_bind_error(error)}
  end

  defp step_until_done(conn, stmt) do
    case Sqlite3.step(conn, stmt) do
      :done -> :ok
      {:row, _row} -> step_until_done(conn, stmt)
      :busy -> {:error, :sqlite_busy}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:sqlite_step_failed, other}}
    end
  end

  defp invoke_conn(fun, conn) when is_function(fun, 1), do: fun.(conn)
  defp invoke_conn(fun, _conn) when is_function(fun, 0), do: fun.()

  defp rollback_quietly(conn) do
    _ = Sqlite3.execute(conn, "ROLLBACK")
    :ok
  end

  defp normalize_exec_result(:ok), do: :ok
  defp normalize_exec_result(:busy), do: {:error, :sqlite_busy}
  defp normalize_exec_result({:error, reason}), do: {:error, reason}
  defp normalize_exec_result(other), do: {:error, {:sqlite_exec_failed, other}}

  defp validate_busy_timeout(opts) do
    case Keyword.get(opts, :busy_timeout_ms, @default_busy_timeout_ms) do
      ms when is_integer(ms) and ms >= 0 -> {:ok, ms}
      other -> {:error, {:invalid_busy_timeout_ms, other}}
    end
  end

  defp ensure_exqlite do
    if available?(), do: :ok, else: {:error, :exqlite_unavailable}
  end

  defp ensure_exqlite! do
    unless available?() do
      raise """
      #{inspect(__MODULE__)} requires the optional :exqlite dependency.

      Add it to your deps:

          {:exqlite, "~> 0.43"}
      """
    end

    :ok
  end

  # Guarded with `is_struct/2` rather than rescuing `%Exqlite.Error{}` directly
  # so consumers compiling without the optional :exqlite see no warnings.
  defp classify_bind_error(error) when is_struct(error, ExqliteError) do
    message = Exception.message(error)

    if String.contains?(String.downcase(message), "too big") do
      {:sqlite_bind_failed, :blob_too_big}
    else
      {:sqlite_bind_failed, message}
    end
  end

  defp classify_bind_error(error), do: {:sqlite_bind_failed, Exception.message(error)}
end
