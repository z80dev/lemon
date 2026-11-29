defmodule LemonGateway.Sms.InboxStore do
  @moduledoc """
  Typed wrapper for the SMS inbox table and its single reservation lease backed
  by `LemonRuntime.DB`.

  Writes that must not clobber existing state use strict reads (`fetch/1`,
  `fetch_reservation/0`, which report store failures) and atomic
  insert-if-absent (`put_new/2`), never a lenient `get` that reads a failure as
  "absent".
  """

  alias LemonRuntime.DB

  @reservation_key "lease"

  @spec get(binary()) :: map() | nil
  def get(message_sid) when is_binary(message_sid) do
    case fetch(message_sid) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  @spec put(binary(), map()) :: :ok | {:error, term()}
  def put(message_sid, value) when is_binary(message_sid) and is_map(value) do
    now = System.system_time(:millisecond)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO sms_inbox (message_sid, record_json, updated_at_ms)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(message_sid) DO UPDATE SET
          record_json = excluded.record_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [message_sid, DB.encode_json!(value), now]
      )
    end)
  end

  @doc "Strict read: `{:ok, record | nil}` or `{:error, :store_unavailable}`."
  @spec fetch(binary()) :: {:ok, map() | nil} | {:error, :store_unavailable}
  def fetch(message_sid) when is_binary(message_sid) do
    case safe_db(fn ->
           DB.query_one("SELECT record_json FROM sms_inbox WHERE message_sid = ?1", [message_sid])
         end) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, [json]} ->
        case DB.decode_json(json) do
          {:ok, %{} = map} -> {:ok, map}
          _ -> {:ok, nil}
        end

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @doc "Atomic insert-if-absent keyed by MessageSid."
  @spec put_new(binary(), map()) :: :ok | {:error, :exists | term()}
  def put_new(message_sid, value) when is_binary(message_sid) and is_map(value) do
    now = System.system_time(:millisecond)

    case safe_db(fn ->
           DB.exec_changes(
             """
             INSERT OR IGNORE INTO sms_inbox (message_sid, record_json, updated_at_ms)
             VALUES (?1, ?2, ?3)
             """,
             [message_sid, DB.encode_json!(value), now]
           )
         end) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :exists}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @spec delete(binary()) :: :ok | {:error, term()}
  def delete(message_sid) when is_binary(message_sid) do
    safe_db(fn -> DB.exec("DELETE FROM sms_inbox WHERE message_sid = ?1", [message_sid]) end)
  end

  @spec list() :: list()
  def list do
    case safe_db(fn -> DB.query_all("SELECT message_sid, record_json FROM sms_inbox") end) do
      {:ok, rows} ->
        Enum.flat_map(rows, fn [sid, json] ->
          case DB.decode_json(json) do
            {:ok, %{} = map} -> [{sid, map}]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  @doc "Strict read of the lease: `{:ok, lease | nil}` or `{:error, :store_unavailable}`."
  @spec fetch_reservation() :: {:ok, map() | nil} | {:error, :store_unavailable}
  def fetch_reservation do
    case safe_db(fn ->
           DB.query_one(
             "SELECT lease_json FROM sms_inbox_reservations WHERE lease_key = ?1",
             [@reservation_key]
           )
         end) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, [json]} ->
        case DB.decode_json(json) do
          {:ok, %{} = map} -> {:ok, map}
          _ -> {:ok, nil}
        end

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @spec put_reservation(map()) :: :ok | {:error, term()}
  def put_reservation(lease) when is_map(lease) do
    now = System.system_time(:millisecond)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO sms_inbox_reservations (lease_key, lease_json, updated_at_ms)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(lease_key) DO UPDATE SET
          lease_json = excluded.lease_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [@reservation_key, DB.encode_json!(lease), now]
      )
    end)
  end

  @spec delete_reservation() :: :ok | {:error, term()}
  def delete_reservation do
    safe_db(fn ->
      DB.exec("DELETE FROM sms_inbox_reservations WHERE lease_key = ?1", [@reservation_key])
    end)
  end

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
