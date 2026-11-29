defmodule LemonCore.ProjectBindingStore do
  @moduledoc """
  Typed wrapper for per-scope project override bindings in `LemonRuntime.DB`.

  An override names an operator-configured project id; projects themselves
  come only from configuration. There is no runtime-created project table.
  """

  alias LemonRuntime.CoreDB

  @spec get_override(term()) :: term()
  def get_override(scope) do
    case CoreDB.query_one(
           "SELECT project_id FROM project_overrides WHERE scope_key = ?1",
           [CoreDB.encode_json!(scope)]
         ) do
      {:ok, [project_id]} -> decode_project_id(project_id)
      _ -> nil
    end
  end

  @spec put_override(term(), term()) :: :ok | {:error, term()}
  def put_override(scope, project_id) do
    now = System.system_time(:millisecond)

    CoreDB.exec(
      """
      INSERT INTO project_overrides (scope_key, project_id, updated_at_ms)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(scope_key) DO UPDATE SET
        project_id = excluded.project_id,
        updated_at_ms = excluded.updated_at_ms
      """,
      [CoreDB.encode_json!(scope), encode_project_id(project_id), now]
    )
  end

  @spec delete_override(term()) :: :ok | {:error, term()}
  def delete_override(scope) do
    CoreDB.exec(
      "DELETE FROM project_overrides WHERE scope_key = ?1",
      [CoreDB.encode_json!(scope)]
    )
  end

  @spec list_overrides() :: list()
  def list_overrides do
    case CoreDB.query_all("SELECT scope_key, project_id FROM project_overrides") do
      {:ok, rows} ->
        Enum.flat_map(rows, fn [scope_key, project_id] ->
          case CoreDB.decode_json(scope_key) do
            {:ok, scope} -> [{scope, decode_project_id(project_id)}]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  defp encode_project_id(id) when is_binary(id), do: id
  defp encode_project_id(other), do: CoreDB.encode_json!(other)

  defp decode_project_id(id) when is_binary(id), do: id
end
