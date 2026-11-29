defmodule LemonRouter.PendingCompactionStore do
  @moduledoc """
  Router-owned typed wrapper for pending-compaction markers in `LemonRuntime.DB`.

  Marker lifecycle policy, prompt preparation, and post-submit consumption live
  in `LemonRouter.PendingCompaction`; this module remains the storage boundary.
  """

  alias LemonRuntime.CoreDB

  @spec get(binary()) :: map() | nil
  def get(session_key) when is_binary(session_key) do
    case CoreDB.query_one(
           "SELECT marker_json FROM pending_compactions WHERE session_key = ?1",
           [session_key]
         ) do
      {:ok, [json]} ->
        case CoreDB.decode_json(json) do
          {:ok, marker} when is_map(marker) -> marker
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @spec put(binary(), map()) :: :ok | {:error, term()}
  def put(session_key, marker) when is_binary(session_key) and is_map(marker) do
    now = System.system_time(:millisecond)

    CoreDB.exec(
      """
      INSERT INTO pending_compactions (session_key, marker_json, updated_at_ms)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(session_key) DO UPDATE SET
        marker_json = excluded.marker_json,
        updated_at_ms = excluded.updated_at_ms
      """,
      [session_key, CoreDB.encode_json!(marker), now]
    )
  end

  @spec delete(binary()) :: :ok | {:error, term()}
  def delete(session_key) when is_binary(session_key) do
    CoreDB.exec("DELETE FROM pending_compactions WHERE session_key = ?1", [session_key])
  end

  @spec list() :: list()
  def list do
    case CoreDB.query_all("SELECT session_key, marker_json FROM pending_compactions") do
      {:ok, rows} ->
        Enum.flat_map(rows, fn [key, json] ->
          case CoreDB.decode_json(json) do
            {:ok, marker} -> [{key, marker}]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end
end
