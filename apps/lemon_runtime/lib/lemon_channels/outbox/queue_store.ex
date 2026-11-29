defmodule LemonChannels.Outbox.QueueStore do
  @moduledoc """
  Channels-owned durable outbox records backed by `LemonRuntime.DB`.

  Pending records include the original payload, FIFO sequence and wall-clock
  retry/expiry times. A missing payload key stays nil; the durable record ID
  supplies its private per-chunk dedupe identity. Confirmation replaces content with a
  bounded, content-free receipt in `channels_outbox_receipts`. A successful mutation
  always crosses the `LemonRuntime.DB.write_durable/2` (`synchronous=FULL`) barrier.
  """

  alias LemonChannels.Outbox.Dedupe
  alias LemonCore.{RuntimeCache, Sqlite}
  alias LemonRuntime.DB

  @pending_table :channels_outbox_pending
  @receipts_table :channels_outbox_receipts

  def pending_table, do: @pending_table
  def receipts_table, do: @receipts_table

  @doc "Registers periodic SQL TTL sweeps for outbox pending and receipt tables."
  @spec register_sweeps(DB.server()) :: :ok
  def register_sweeps(db \\ DB) do
    ensure_sweep(db, :channels_outbox_pending_ttl, "channels_outbox_pending")
    ensure_sweep(db, :channels_outbox_receipts_ttl, "channels_outbox_receipts")
    :ok
  end

  def load(db, receipt_limit) do
    register_sweeps(db)

    with {:ok, pending_rows} <- fetch_pending_rows(db),
         {:ok, receipt_rows} <- fetch_receipt_rows(db) do
      now = System.system_time(:millisecond)

      {expired_pending, pending} =
        Enum.split_with(pending_rows, fn {_id, entry} -> entry.expires_at_ms <= now end)

      {expired_receipts, receipts} =
        Enum.split_with(receipt_rows, fn {_id, receipt} -> receipt.expires_at_ms < now end)

      receipts =
        Enum.sort_by(receipts, fn {_id, receipt} -> {receipt.expires_at_ms, receipt.sequence} end)

      {evicted_receipts, receipts} =
        Enum.split(receipts, max(length(receipts) - receipt_limit, 0))

      deletes =
        Enum.map(expired_pending, fn {id, _} -> {@pending_table, id} end) ++
          Enum.map(expired_receipts ++ evicted_receipts, fn {id, _} -> {@receipts_table, id} end)

      with :ok <- commit(db, [], deletes) do
        Enum.each(receipts, fn {_id, receipt} ->
          Dedupe.restore(receipt.channel_id, receipt.key, receipt.expires_at_ms - now)
        end)

        sequence =
          Enum.reduce(pending ++ receipts, 0, fn {_id, value}, acc -> max(value.sequence, acc) end)

        entries =
          pending
          |> Enum.map(fn {_id, entry} -> Map.put(entry, :recovered, true) end)
          |> Enum.sort_by(& &1.sequence)

        {:ok, entries, :queue.from_list(receipts), sequence}
      end
    else
      _ -> {:error, :outbox_store_unavailable}
    end
  end

  def commit(_db, [], []), do: :ok

  def commit(db, puts, deletes) do
    case safe_db(fn ->
           DB.write_durable(db, fn conn ->
             with :ok <- write_all(conn, puts),
                  :ok <- delete_all(conn, deletes) do
               :ok
             end
           end)
         end) do
      :ok -> :ok
      _ -> {:error, :outbox_persistence_failed}
    end
  end

  @doc false
  def list_pending(db \\ DB) do
    fetch_pending_rows(db)
  end

  @doc false
  def list_receipts(db \\ DB) do
    fetch_receipt_rows(db)
  end

  def pending_put(entry),
    do: {@pending_table, entry.durable_id, Map.drop(entry, [:recovered, :worker_pid])}

  def pending_delete(entry), do: {@pending_table, entry.durable_id}

  @doc false
  def delivery_key(entry), do: entry.payload.idempotency_key || "outbox:#{entry.durable_id}"

  def receipt(entry) do
    value = %{
      channel_id: entry.payload.channel_id,
      key: delivery_key(entry),
      expires_at_ms: System.system_time(:millisecond) + Dedupe.ttl_ms(),
      sequence: entry.sequence
    }

    {entry.durable_id, value}
  end

  def receipt_put({id, receipt}), do: {@receipts_table, id, receipt}
  def receipt_delete({id, _receipt}), do: {@receipts_table, id}

  defp fetch_pending_rows(db) do
    case safe_db(fn ->
           DB.query_all(
             db,
             "SELECT durable_id, entry_json FROM channels_outbox_pending ORDER BY sequence ASC",
             []
           )
         end) do
      {:ok, rows} ->
        entries =
          Enum.flat_map(rows, fn [id, json] ->
            case decode_pending(json) do
              {:ok, entry} -> [{id, entry}]
              :error -> []
            end
          end)

        {:ok, entries}

      {:error, _} ->
        {:error, :outbox_store_unavailable}
    end
  end

  defp fetch_receipt_rows(db) do
    case safe_db(fn ->
           DB.query_all(
             db,
             "SELECT receipt_id, receipt_json FROM channels_outbox_receipts ORDER BY expires_at_ms ASC, sequence ASC",
             []
           )
         end) do
      {:ok, rows} ->
        receipts =
          Enum.flat_map(rows, fn [id, json] ->
            case decode_receipt(json) do
              {:ok, receipt} -> [{id, receipt}]
              :error -> []
            end
          end)

        {:ok, receipts}

      {:error, _} ->
        {:error, :outbox_store_unavailable}
    end
  end

  defp write_all(conn, puts) do
    Enum.reduce_while(puts, :ok, fn
      {@pending_table, key, value}, :ok ->
        case Sqlite.exec(
               conn,
               """
               INSERT INTO channels_outbox_pending (durable_id, sequence, entry_json, expires_at_ms)
               VALUES (?1, ?2, ?3, ?4)
               ON CONFLICT(durable_id) DO UPDATE SET
                 sequence = excluded.sequence,
                 entry_json = excluded.entry_json,
                 expires_at_ms = excluded.expires_at_ms
               """,
               [key, value.sequence, encode_pending(value), value.expires_at_ms]
             ) do
          :ok -> {:cont, :ok}
          _ -> {:halt, {:error, :outbox_persistence_failed}}
        end

      {@receipts_table, key, value}, :ok ->
        case Sqlite.exec(
               conn,
               """
               INSERT INTO channels_outbox_receipts (receipt_id, sequence, receipt_json, expires_at_ms)
               VALUES (?1, ?2, ?3, ?4)
               ON CONFLICT(receipt_id) DO UPDATE SET
                 sequence = excluded.sequence,
                 receipt_json = excluded.receipt_json,
                 expires_at_ms = excluded.expires_at_ms
               """,
               [key, value.sequence, encode_receipt(value), value.expires_at_ms]
             ) do
          :ok -> {:cont, :ok}
          _ -> {:halt, {:error, :outbox_persistence_failed}}
        end
    end)
  end

  defp delete_all(conn, deletes) do
    Enum.reduce_while(deletes, :ok, fn
      {@pending_table, key}, :ok ->
        case Sqlite.exec(
               conn,
               "DELETE FROM channels_outbox_pending WHERE durable_id = ?1",
               [key]
             ) do
          :ok -> {:cont, :ok}
          _ -> {:halt, {:error, :outbox_persistence_failed}}
        end

      {@receipts_table, key}, :ok ->
        case Sqlite.exec(
               conn,
               "DELETE FROM channels_outbox_receipts WHERE receipt_id = ?1",
               [key]
             ) do
          :ok -> {:cont, :ok}
          _ -> {:halt, {:error, :outbox_persistence_failed}}
        end
    end)
  end

  defp encode_pending(entry) do
    DB.encode_json!(%{
      "durable_id" => entry.durable_id,
      "sequence" => entry.sequence,
      "channel_id" => entry.payload.channel_id,
      "account_id" => entry.payload.account_id,
      "attempts" => entry.attempts,
      "expires_at_ms" => entry.expires_at_ms,
      "_etf" => entry |> :erlang.term_to_binary() |> Base.encode64()
    })
  end

  defp decode_pending(json) when is_binary(json) do
    with {:ok, %{"_etf" => encoded}} when is_binary(encoded) <- DB.decode_json(json),
         {:ok, bin} <- Base.decode64(encoded),
         %{} = entry <- :erlang.binary_to_term(bin, [:safe]) do
      {:ok, entry}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp encode_receipt(receipt) do
    DB.encode_json!(%{
      "channel_id" => receipt.channel_id,
      "key" => receipt.key,
      "expires_at_ms" => receipt.expires_at_ms,
      "sequence" => receipt.sequence
    })
  end

  defp decode_receipt(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok,
       %{
         "channel_id" => channel_id,
         "key" => key,
         "expires_at_ms" => expires_at_ms,
         "sequence" => sequence
       }} ->
        {:ok,
         %{
           channel_id: channel_id,
           key: key,
           expires_at_ms: expires_at_ms,
           sequence: sequence
         }}

      _ ->
        :error
    end
  end

  defp ensure_sweep(db, id, table) do
    with pid when is_pid(pid) <- GenServer.whereis(db) do
      cache_key = {:lemon_db_sweep, pid, id}

      if safe_cache_get(cache_key) != true do
        _ = DB.register_sweep(db, id, &DB.sweep_expired(&1, table, &2))
        safe_cache_put(cache_key, true)
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_cache_get(key) do
    RuntimeCache.get(key)
  rescue
    ArgumentError -> nil
  end

  defp safe_cache_put(key, value) do
    RuntimeCache.put(key, value)
  rescue
    ArgumentError -> :ok
  end

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :outbox_store_unavailable}
  catch
    :exit, _ -> {:error, :outbox_store_unavailable}
  end
end
