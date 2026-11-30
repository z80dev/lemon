defmodule LemonRuntime.DB.Safe do
  @moduledoc """
  Failure-tolerant calls into `LemonRuntime.DB` for stores that must degrade,
  not crash, when the database server is down or times out.

  `guard/2` converts any exception or exit from a store operation into
  `{:error, reason}`. The query functions mirror `LemonRuntime.DB` and convert
  only exits (server down, call timeout) into `{:error, {:db_exit, reason}}`;
  SQL errors keep their normal `{:error, reason}` shape.
  """

  alias LemonCore.Sqlite
  alias LemonRuntime.DB

  @doc "Runs `fun`; any exception or exit becomes `{:error, unavailable_reason}`."
  @spec guard(term(), (-> result)) :: result | {:error, term()} when result: term()
  def guard(unavailable_reason \\ :store_unavailable, fun) when is_function(fun, 0) do
    fun.()
  rescue
    _ -> {:error, unavailable_reason}
  catch
    :exit, _ -> {:error, unavailable_reason}
  end

  @spec exec(String.t(), [Sqlite.param()]) :: :ok | {:error, term()}
  def exec(sql, params \\ []), do: catch_exit(fn -> DB.exec(sql, params) end)

  @spec exec(DB.server(), String.t(), [Sqlite.param()]) :: :ok | {:error, term()}
  def exec(server, sql, params), do: catch_exit(fn -> DB.exec(server, sql, params) end)

  @spec exec_changes(String.t(), [Sqlite.param()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def exec_changes(sql, params \\ []), do: catch_exit(fn -> DB.exec_changes(sql, params) end)

  @spec query_one(String.t(), [Sqlite.param()]) :: {:ok, Sqlite.row() | nil} | {:error, term()}
  def query_one(sql, params \\ []), do: catch_exit(fn -> DB.query_one(sql, params) end)

  @spec query_one(DB.server(), String.t(), [Sqlite.param()]) ::
          {:ok, Sqlite.row() | nil} | {:error, term()}
  def query_one(server, sql, params), do: catch_exit(fn -> DB.query_one(server, sql, params) end)

  @spec query_all(String.t(), [Sqlite.param()]) :: {:ok, [Sqlite.row()]} | {:error, term()}
  def query_all(sql, params \\ []), do: catch_exit(fn -> DB.query_all(sql, params) end)

  @spec query_all(DB.server(), String.t(), [Sqlite.param()]) ::
          {:ok, [Sqlite.row()]} | {:error, term()}
  def query_all(server, sql, params), do: catch_exit(fn -> DB.query_all(server, sql, params) end)

  @spec transaction((Sqlite.conn() -> term())) :: term()
  def transaction(fun) when is_function(fun, 1), do: catch_exit(fn -> DB.transaction(fun) end)

  @spec transaction(DB.server(), (Sqlite.conn() -> term())) :: term()
  def transaction(server, fun) when is_function(fun, 1),
    do: catch_exit(fn -> DB.transaction(server, fun) end)

  defp catch_exit(fun) do
    fun.()
  catch
    :exit, reason -> {:error, {:db_exit, reason}}
  end
end
