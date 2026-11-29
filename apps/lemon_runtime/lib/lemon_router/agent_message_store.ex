defmodule LemonRouter.AgentMessageStore do
  @moduledoc false

  alias LemonCore.Sqlite
  alias LemonRuntime.CoreDB

  def fetch(message_id) do
    with {:ok, row} <-
           CoreDB.query_one(
             "SELECT row_json FROM agent_message_receipts WHERE message_id = ?1",
             [message_id]
           ),
         :ok <- CoreDB.confirm_durable() do
      case row do
        nil -> {:ok, nil}
        [json] -> decode_row(json)
      end
    end
  end

  def all do
    with {:ok, rows} <- CoreDB.query_all("SELECT row_json FROM agent_message_receipts"),
         :ok <- CoreDB.confirm_durable() do
      decode_rows(rows, [])
    end
  end

  def reserve(row) do
    now = System.system_time(:millisecond)
    json = CoreDB.encode_json!(row)

    case CoreDB.write_durable(fn conn ->
           case Sqlite.exec_changes(
                  conn,
                  """
                  INSERT OR IGNORE INTO agent_message_receipts (message_id, row_json, version, updated_at_ms)
                  VALUES (?1, ?2, 1, ?3)
                  """,
                  [row.message_id, json, now]
                ) do
             {:ok, 1} -> :ok
             {:ok, 0} -> {:error, :exists}
             {:error, reason} -> {:error, reason}
           end
         end) do
      :ok -> {:ok, row}
      {:error, :exists} -> {:error, :exists}
      {:error, _} -> {:error, :outcome_unknown}
    end
  end

  def replace(current, replacement) do
    now = System.system_time(:millisecond)
    json = CoreDB.encode_json!(replacement)

    case CoreDB.write_durable(fn conn ->
           case Sqlite.query_one(
                  conn,
                  "SELECT row_json, version FROM agent_message_receipts WHERE message_id = ?1",
                  [current.message_id]
                ) do
             {:ok, [stored_json, version]} ->
               with {:ok, stored} <- CoreDB.decode_json(stored_json),
                    true <- stored == current do
                 case Sqlite.exec_changes(
                        conn,
                        """
                        UPDATE agent_message_receipts
                        SET row_json = ?1, version = version + 1, updated_at_ms = ?2
                        WHERE message_id = ?3 AND version = ?4
                        """,
                        [json, now, current.message_id, version]
                      ) do
                   {:ok, 1} -> :ok
                   {:ok, 0} -> {:error, :mismatch}
                   {:error, reason} -> {:error, reason}
                 end
               else
                 false -> {:error, :mismatch}
                 {:error, _} -> {:error, :outcome_unknown}
               end

             {:ok, nil} ->
               {:error, :mismatch}

             {:error, reason} ->
               {:error, reason}
           end
         end) do
      :ok -> {:ok, replacement}
      {:error, :mismatch} -> {:error, :receipt_conflict}
      {:error, _} -> {:error, :outcome_unknown}
    end
  end

  def public(row) do
    Map.take(row, [:message_id, :source_id, :target_id, :status, :run_id, :response, :error])
  end

  defp decode_row(json) do
    case CoreDB.decode_json(json) do
      {:ok, row} -> {:ok, row}
      _ -> {:error, :store_unavailable}
    end
  end

  defp decode_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_rows([[json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, row} -> decode_rows(rest, [row | acc])
      _ -> {:error, :store_unavailable}
    end
  end
end
