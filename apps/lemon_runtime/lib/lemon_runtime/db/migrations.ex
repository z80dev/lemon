defmodule LemonRuntime.DB.Migrations do
  @moduledoc """
  Ordered list of SQLite schema migrations applied by `LemonRuntime.DB`.
  """

  alias LemonRuntime.DB.Migrations.V001InitialSchema

  @doc "Returns every migration in version order."
  @spec all() :: [module()]
  def all do
    [
      V001InitialSchema
    ]
  end

  @doc "Returns all managed application table names (excluding `schema_migrations`)."
  @spec tables() :: [String.t()]
  def tables do
    V001InitialSchema.tables()
  end
end
