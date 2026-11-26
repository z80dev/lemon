defmodule LemonCore.Sqlite.Migrator do
  @moduledoc """
  Idempotent, versioned SQLite schema migrator built on `LemonCore.Sqlite`.

  Tracks applied versions in `schema_migrations(version, name, applied_at_ms)`
  and runs each pending migration inside its own `BEGIN IMMEDIATE` transaction.
  """

  alias LemonCore.Sqlite

  @schema_migrations_sql """
  CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    applied_at_ms INTEGER NOT NULL
  );
  """

  @type migration_action :: String.t() | (Sqlite.conn() -> :ok | {:ok, term()} | {:error, term()})
  @type migration :: {pos_integer(), String.t(), migration_action()} | module()

  @doc """
  Applies every unapplied migration in ascending version order.

  Accepts `{version, name, sql_or_fun}` tuples or modules exporting `version/0`,
  `name/0`, and either `up/1` or `sql/0`.

  Returns `{:ok, newly_applied_versions}` or
  `{:error, {:migration_failed, version, name, reason}}`.
  """
  @spec migrate(Sqlite.conn(), [migration()]) ::
          {:ok, [pos_integer()]} | {:error, term()}
  def migrate(conn, migrations) when is_list(migrations) do
    normalized = normalize_migrations!(migrations)

    with :ok <- Sqlite.exec(conn, @schema_migrations_sql),
         {:ok, applied} <- applied_versions(conn) do
      applied_set = MapSet.new(applied)

      pending =
        Enum.reject(normalized, fn {version, _name, _action} ->
          MapSet.member?(applied_set, version)
        end)

      apply_pending(conn, pending, [])
    end
  end

  @doc "Returns applied migration versions sorted ascending."
  @spec applied_versions(Sqlite.conn()) :: {:ok, [pos_integer()]} | {:error, term()}
  def applied_versions(conn) do
    with :ok <- Sqlite.exec(conn, @schema_migrations_sql),
         {:ok, rows} <-
           Sqlite.query_all(conn, "SELECT version FROM schema_migrations ORDER BY version ASC") do
      {:ok, Enum.map(rows, fn [version] -> version end)}
    end
  end

  defp apply_pending(_conn, [], applied_acc), do: {:ok, Enum.reverse(applied_acc)}

  defp apply_pending(conn, [{version, name, action} | rest], applied_acc) do
    result =
      Sqlite.transaction(conn, fn tx_conn ->
        with :ok <- run_action(tx_conn, action),
             :ok <-
               Sqlite.exec(
                 tx_conn,
                 "INSERT INTO schema_migrations (version, name, applied_at_ms) VALUES (?1, ?2, ?3)",
                 [version, name, System.system_time(:millisecond)]
               ) do
          :ok
        end
      end)

    case result do
      :ok ->
        apply_pending(conn, rest, [version | applied_acc])

      {:error, reason} ->
        {:error, {:migration_failed, version, name, reason}}

      other ->
        {:error, {:migration_failed, version, name, other}}
    end
  end

  defp run_action(conn, sql) when is_binary(sql), do: Sqlite.exec(conn, sql)

  defp run_action(conn, fun) when is_function(fun, 1) do
    case fun.(conn) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, _} = error -> error
      other -> {:error, {:invalid_migration_return, other}}
    end
  end

  defp normalize_migrations!(migrations) do
    normalized = Enum.map(migrations, &normalize_migration!/1)
    versions = Enum.map(normalized, &elem(&1, 0))

    if length(versions) != length(Enum.uniq(versions)) do
      raise ArgumentError,
            "duplicate SQLite migration versions: #{inspect(versions -- Enum.uniq(versions))}"
    end

    Enum.sort_by(normalized, &elem(&1, 0))
  end

  defp normalize_migration!({version, name, action})
       when is_integer(version) and version > 0 and is_binary(name) and name != "" and
              (is_binary(action) or is_function(action, 1)) do
    {version, name, action}
  end

  defp normalize_migration!(module) when is_atom(module) do
    Code.ensure_loaded!(module)
    version = module.version()
    name = module.name()

    action =
      cond do
        function_exported?(module, :up, 1) ->
          &module.up/1

        function_exported?(module, :sql, 0) ->
          module.sql()

        true ->
          raise ArgumentError, "migration module #{inspect(module)} must export up/1 or sql/0"
      end

    normalize_migration!({version, name, action})
  end

  defp normalize_migration!(other) do
    raise ArgumentError, "invalid SQLite migration spec: #{inspect(other)}"
  end
end
