defmodule LemonGateway.Transports.Webhook.Idempotency do
  @moduledoc """
  Idempotency-key reservation and response persistence for webhook submissions
  backed by `LemonRuntime.DB`.

  The ingress supervisor owns the volatile ETS sweep watermark through this
  module. Request processes may advance it only after successful cleanup; their
  exit cannot delete it. Owner restart resets the schedule, not durable receipts.
  """

  use GenServer

  require Logger

  alias LemonCore.{Id, RuntimeCache, Sqlite}
  alias LemonGateway.Transports.Webhook.Request
  alias LemonRuntime.DB

  @table :webhook_idempotency
  @response_table :webhook_idempotency_responses
  @sql_table "webhook_idempotency"
  @sql_response_table "webhook_idempotency_responses"
  @sweep_id :webhook_idempotency_ttl
  @reservation_lease_ms 60_000
  @response_retention_ms 86_400_000
  @never_expires_ms 9_223_372_036_854_775_807
  @sweep_interval_ms 60_000
  @sweep_table __MODULE__
  @last_sweep_key :last_response_sweep_ms

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ets.new(@sweep_table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(@sweep_table, {@last_sweep_key, 0})
    ensure_sweep(DB)
    {:ok, nil}
  end

  @doc "Registers the periodic SQL TTL sweep for webhook idempotency tables."
  @spec register_sweeps(DB.server()) :: :ok
  def register_sweeps(db \\ DB), do: ensure_sweep(db)

  @spec table() :: atom()
  def table, do: @table

  @doc false
  def response_table, do: @response_table

  @doc false
  def sweep_expired(
        now_ms \\ System.system_time(:millisecond),
        retention_ms \\ @response_retention_ms
      )
      when is_integer(now_ms) and is_integer(retention_ms) and retention_ms >= 0 do
    cutoff_ms = now_ms - retention_ms

    with :ok <- sweep_response_receipts(cutoff_ms, now_ms),
         :ok <- sweep_primary_receipts(cutoff_ms, now_ms) do
      :ok
    end
  rescue
    _ -> {:error, :idempotency_unavailable}
  catch
    _, _ -> {:error, :idempotency_unavailable}
  end

  @spec context(Plug.Conn.t(), map(), binary(), map(), map()) ::
          {:ok, map() | nil}
          | {:duplicate, integer(), map()}
          | {:error, :idempotency_unavailable | :invalid_idempotency_key}
  def context(conn, _payload, integration_id, integration, webhook_config)
      when is_binary(integration_id) and is_map(integration) and is_map(webhook_config) do
    ensure_sweep(DB)
    _ = maybe_sweep_expired()

    case resolve_idempotency_key(conn, integration, webhook_config) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, idempotency_key} ->
        idempotency_digest = idempotency_digest(integration_id, idempotency_key)
        store_key = store_key(idempotency_digest)
        legacy_key = legacy_store_key(integration_id, idempotency_key)

        case :global.trans(
               {{__MODULE__, store_key}, self()},
               fn ->
                 reserve(store_key, legacy_key, integration_id, idempotency_digest)
               end,
               [node()],
               3
             ) do
          :aborted -> {:error, :idempotency_unavailable}
          {:aborted, _reason} -> {:error, :idempotency_unavailable}
          result -> result
        end

      {:error, :invalid_idempotency_key} = error ->
        error
    end
  end

  @spec store_submission(map() | nil, binary(), binary(), atom() | binary()) ::
          :ok | {:error, :idempotency_unavailable}
  def store_submission(nil, _run_id, _session_key, _mode), do: :ok

  def store_submission(%{} = idempotency_ctx, run_id, session_key, mode) do
    merge_store_entry(idempotency_ctx, %{
      run_id: run_id,
      session_key: session_key,
      mode: normalize_mode(mode),
      idempotency_digest: idempotency_ctx.idempotency_digest,
      integration_id: idempotency_ctx.integration_id,
      state: "submitted",
      updated_at_ms: System.system_time(:millisecond)
    })
  end

  def store_submission(_ctx, _run_id, _session_key, _mode), do: :ok

  @doc "Persist an ambiguous submission without treating it as accepted."
  @spec store_outcome_unknown(map() | nil, binary(), binary(), atom() | binary()) ::
          :ok | {:error, :idempotency_unavailable}
  def store_outcome_unknown(nil, _run_id, _session_key, _mode), do: :ok

  def store_outcome_unknown(%{} = idempotency_ctx, run_id, session_key, mode) do
    merge_store_entry(idempotency_ctx, %{
      run_id: run_id,
      session_key: session_key,
      mode: normalize_mode(mode),
      idempotency_digest: idempotency_ctx.idempotency_digest,
      integration_id: idempotency_ctx.integration_id,
      state: "outcome_unknown",
      updated_at_ms: System.system_time(:millisecond)
    })
  end

  def store_outcome_unknown(_ctx, _run_id, _session_key, _mode), do: :ok

  @spec store_response(map() | nil, integer(), map()) ::
          :ok | {:error, :idempotency_unavailable}
  def store_response(nil, _status, _payload), do: :ok

  def store_response(%{} = idempotency_ctx, status, payload)
      when is_integer(status) and is_map(payload) do
    with :ok <- persist_response_receipt(idempotency_ctx, status, payload) do
      merge_store_entry(idempotency_ctx, %{
        response_status: status,
        response_payload: payload,
        state: "completed",
        updated_at_ms: System.system_time(:millisecond)
      })
    end
  end

  def store_response(_ctx, _status, _payload), do: :ok

  # Test helpers for direct table inspection without exposing SQL internals
  @doc false
  def fetch_entry(store_key), do: db_fetch_primary(store_key)

  @doc false
  def put_entry(store_key, entry), do: db_put_primary(store_key, entry)

  @doc false
  def delete_entry(store_key) do
    safe_db(fn ->
      DB.exec("DELETE FROM #{@sql_table} WHERE idempotency_key = ?1", [
        encode_store_key(store_key)
      ])
    end)
  end

  @doc false
  def clear_all do
    DB.truncate_tables!([@sql_table, @sql_response_table])
  end

  @doc false
  def list_entries do
    case db_fetch_all_primary() do
      {:ok, entries} -> entries
      _ -> []
    end
  end

  @doc false
  def fetch_response(receipt_key), do: db_fetch_response(receipt_key)

  @doc false
  def put_response(receipt_key, receipt), do: db_put_response(receipt_key, receipt)

  @doc false
  def list_responses do
    case db_fetch_all_responses() do
      {:ok, entries} -> entries
      _ -> []
    end
  end

  defp resolve_idempotency_key(conn, integration, webhook_config) do
    values = [idempotency_header_value(conn)]

    values =
      if allow_payload_idempotency_key?(integration, webhook_config) do
        values ++ [payload_idempotency_key_value(conn)]
      else
        values
      end

    first_idempotency_key(values)
  end

  defp idempotency_header_value(conn) do
    case Plug.Conn.get_req_header(conn, "idempotency-key") do
      [] -> :absent
      [value | _] -> {:present, value}
    end
  end

  defp payload_idempotency_key_value(conn) do
    fetch_any_present(body_params(conn), [
      ["idempotency_key"],
      ["idempotencyKey"],
      ["idempotency", "key"]
    ])
  end

  defp body_params(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}}), do: %{}
  defp body_params(%Plug.Conn{body_params: params}) when is_map(params), do: params
  defp body_params(_), do: %{}

  defp response(%{} = entry, store_key) do
    response_status = Request.int_value(Request.fetch(entry, :response_status), nil)
    response_payload = Request.fetch(entry, :response_payload)
    state = Request.normalize_blank(Request.fetch(entry, :state))

    cond do
      is_integer(response_status) and is_map(response_payload) ->
        {:duplicate, response_status, response_payload}

      true ->
        response_without_inline_receipt(entry, store_key, state)
    end
  end

  defp response_without_inline_receipt(entry, store_key, state) do
    mode = Request.normalize_blank(Request.fetch(entry, :mode))

    case fetch_response_receipt(entry, store_key) do
      {:ok, %{status: status, payload: payload}} ->
        {:duplicate, status, payload}

      {:error, :idempotency_unavailable} ->
        {:error, :idempotency_unavailable}

      {:ok, nil} when state == "legacy_pending_unknown" ->
        {:duplicate, 200,
         %{
           status: "legacy_outcome_unknown",
           duplicate: true,
           retry_safe: false
         }}

      {:ok, nil} when state == "pending" ->
        {:duplicate, 503,
         (fallback_payload(entry) || %{})
         |> Map.put(:status, "reservation_pending")
         |> Map.put(:retry_safe, true)}

      {:ok, nil} when state == "submitted" and mode == "sync" ->
        {:duplicate, 503,
         (fallback_payload(entry) || %{})
         |> Map.put(:status, "response_persistence_unknown")
         |> Map.put(:retry_safe, false)}

      {:ok, nil} ->
        case fallback_payload(entry) do
          %{} = payload -> {:duplicate, 202, payload}
          _ -> nil
        end
    end
  end

  defp persist_response_receipt(
         %{store_key: store_key, reservation_id: reservation_id},
         status,
         payload
       )
       when is_tuple(store_key) and is_binary(reservation_id) do
    with {:ok, %{} = existing} <- db_fetch_primary(store_key),
         true <- Request.fetch(existing, :reservation_id) == reservation_id do
      now_ms = System.system_time(:millisecond)

      receipt = %{
        status: status,
        payload: payload,
        stored_at_ms: now_ms
      }

      receipt_key = {store_key, reservation_id}

      case db_put_new_response(receipt_key, receipt, now_ms + @response_retention_ms) do
        :ok ->
          :ok

        {:error, :exists} ->
          case db_fetch_response(receipt_key) do
            {:ok, %{status: ^status, payload: ^payload}} -> :ok
            {:ok, _different} -> {:error, :idempotency_unavailable}
            {:error, _reason} -> {:error, :idempotency_unavailable}
          end

        {:error, _reason} ->
          {:error, :idempotency_unavailable}
      end
    else
      _ -> {:error, :idempotency_unavailable}
    end
  rescue
    _error -> {:error, :idempotency_unavailable}
  catch
    _kind, _reason -> {:error, :idempotency_unavailable}
  end

  defp persist_response_receipt(_ctx, _status, _payload),
    do: {:error, :idempotency_unavailable}

  defp fetch_response_receipt(entry, store_key) do
    case Request.normalize_blank(Request.fetch(entry, :reservation_id)) do
      reservation_id when is_binary(reservation_id) ->
        case db_fetch_response({store_key, reservation_id}) do
          {:ok, %{status: status, payload: payload}}
          when is_integer(status) and is_map(payload) ->
            {:ok, %{status: status, payload: payload}}

          {:ok, nil} ->
            {:ok, nil}

          _ ->
            {:error, :idempotency_unavailable}
        end

      _ ->
        {:ok, nil}
    end
  rescue
    _error -> {:error, :idempotency_unavailable}
  catch
    _kind, _reason -> {:error, :idempotency_unavailable}
  end

  defp sweep_response_receipt(store_key, reservation_id, receipt_key, receipt) do
    case safe_db(fn ->
           DB.transaction(fn conn ->
             sweep_response_receipt_conn(conn, store_key, reservation_id, receipt_key, receipt)
           end)
         end) do
      :ok -> :ok
      {:error, _} -> {:error, :idempotency_unavailable}
    end
  end

  defp sweep_response_receipt_conn(conn, store_key, reservation_id, receipt_key, receipt) do
    r_key = encode_receipt_key(receipt_key)
    p_key = encode_store_key(store_key)

    with {:ok, current_r} <- query_response_conn(conn, r_key) do
      if current_r == receipt do
        case query_primary_conn(conn, p_key) do
          {:ok, %{} = primary} ->
            if Request.fetch(primary, :reservation_id) == reservation_id do
              with :ok <-
                     Sqlite.exec(
                       conn,
                       "DELETE FROM #{@sql_response_table} WHERE idempotency_key = ?1",
                       [r_key]
                     ),
                   :ok <-
                     Sqlite.exec(
                       conn,
                       "DELETE FROM #{@sql_table} WHERE idempotency_key = ?1",
                       [p_key]
                     ) do
                :ok
              end
            else
              Sqlite.exec(
                conn,
                "DELETE FROM #{@sql_response_table} WHERE idempotency_key = ?1",
                [r_key]
              )
            end

          {:ok, nil} ->
            Sqlite.exec(
              conn,
              "DELETE FROM #{@sql_response_table} WHERE idempotency_key = ?1",
              [r_key]
            )

          {:error, reason} ->
            {:error, reason}
        end
      else
        :ok
      end
    end
  end

  defp sweep_response_receipts(cutoff_ms, now_ms) do
    case db_fetch_all_responses() do
      {:ok, entries} ->
        Enum.reduce_while(entries, :ok, fn
          {{store_key, reservation_id} = receipt_key, receipt}, :ok when is_map(receipt) ->
            if Request.int_value(Request.fetch(receipt, :stored_at_ms), now_ms) <= cutoff_ms do
              case sweep_response_receipt(store_key, reservation_id, receipt_key, receipt) do
                :ok -> {:cont, :ok}
                {:error, _reason} = error -> {:halt, error}
              end
            else
              {:cont, :ok}
            end

          _, :ok ->
            {:cont, :ok}
        end)

      {:error, _reason} ->
        {:error, :idempotency_unavailable}
    end
  end

  defp sweep_primary_receipts(cutoff_ms, now_ms) do
    case db_fetch_all_primary() do
      {:ok, entries} ->
        Enum.reduce_while(entries, :ok, fn
          {{integration_id, idempotency_key} = legacy_key, entry}, :ok
          when is_binary(integration_id) and is_binary(idempotency_key) and is_map(entry) ->
            digest = idempotency_digest(integration_id, idempotency_key)
            hashed_key = store_key(digest)

            result =
              :global.trans(
                {{__MODULE__, hashed_key}, self()},
                fn ->
                  migrate_legacy_key(hashed_key, legacy_key, integration_id, digest)
                end,
                [node()],
                3
              )

            case result do
              :ok -> {:cont, :ok}
              :none -> {:cont, :ok}
              {:error, _reason} = error -> {:halt, error}
              _ -> {:halt, {:error, :idempotency_unavailable}}
            end

          {store_key, entry}, :ok when is_map(entry) ->
            if Request.normalize_blank(Request.fetch(entry, :state)) == "completed" and
                 Request.int_value(Request.fetch(entry, :updated_at_ms), now_ms) <= cutoff_ms do
              case sweep_unpaired_primary(store_key, entry) do
                :ok -> {:cont, :ok}
                {:error, _reason} = error -> {:halt, error}
              end
            else
              {:cont, :ok}
            end

          _, :ok ->
            {:cont, :ok}
        end)

      {:error, _reason} ->
        {:error, :idempotency_unavailable}
    end
  end

  # Periodic SQL sweep callback registered on `LemonRuntime.DB`.
  defp sweep_expired_conn(conn, now_ms) do
    cutoff_ms = now_ms - @response_retention_ms

    with {:ok, resp_rows} <-
           Sqlite.query_all(
             conn,
             "SELECT idempotency_key, response_json FROM #{@sql_response_table} WHERE expires_at_ms < ?1",
             [now_ms]
           ) do
      Enum.each(resp_rows, fn [r_key, r_json] ->
        with {:ok, {store_key, reservation_id} = receipt_key} <- decode_receipt_key(r_key),
             {:ok, receipt} when is_map(receipt) <- decode_term_json(r_json) do
          if Request.int_value(Request.fetch(receipt, :stored_at_ms), now_ms) <= cutoff_ms do
            _ = sweep_response_receipt_conn(conn, store_key, reservation_id, receipt_key, receipt)
          end
        end
      end)
    end

    with {:ok, prim_rows} <-
           Sqlite.query_all(
             conn,
             "SELECT idempotency_key, record_json FROM #{@sql_table} WHERE expires_at_ms < ?1",
             [now_ms]
           ) do
      Enum.each(prim_rows, fn [p_key, p_json] ->
        with {:ok, store_key} <- decode_store_key(p_key),
             {:ok, entry} when is_map(entry) <- decode_term_json(p_json) do
          if Request.normalize_blank(Request.fetch(entry, :state)) == "completed" and
               Request.int_value(Request.fetch(entry, :updated_at_ms), now_ms) <= cutoff_ms do
            _ = sweep_unpaired_primary_conn(conn, store_key, p_key, entry)
          end
        end
      end)
    end

    :ok
  end

  defp migrate_legacy_key(hashed_key, legacy_key, integration_id, digest) do
    case db_fetch_primary(legacy_key) do
      {:ok, %{} = legacy_entry} ->
        migrate_legacy_entry(hashed_key, legacy_key, integration_id, digest, legacy_entry)

      {:ok, nil} ->
        :none

      {:error, _reason} ->
        {:error, :idempotency_unavailable}
    end
  end

  defp migrate_legacy_entry(hashed_key, legacy_key, integration_id, digest, legacy_entry) do
    migrated = sanitize_legacy_entry(legacy_entry, integration_id, digest)

    with :ok <- ensure_hashed_primary(hashed_key, migrated, legacy_entry, integration_id, digest),
         :ok <- migrate_legacy_response(hashed_key, legacy_key, migrated, legacy_entry),
         :ok <-
           normalize_migration_delete(db_compare_and_delete_primary(legacy_key, legacy_entry)) do
      :ok
    end
  end

  defp ensure_hashed_primary(hashed_key, migrated, legacy_entry, integration_id, digest) do
    case db_put_new_primary(hashed_key, migrated) do
      :ok ->
        :ok

      {:error, :exists} ->
        case db_fetch_primary(hashed_key) do
          {:ok, %{} = existing} ->
            if compatible_migration?(existing, legacy_entry, integration_id, digest),
              do: :ok,
              else: {:error, :idempotency_unavailable}

          _ ->
            {:error, :idempotency_unavailable}
        end

      {:error, _reason} ->
        {:error, :idempotency_unavailable}
    end
  end

  defp migrate_legacy_response(hashed_key, legacy_key, migrated, legacy_entry) do
    case Request.normalize_blank(Request.fetch(legacy_entry, :reservation_id)) do
      reservation_id when is_binary(reservation_id) ->
        legacy_receipt_key = {legacy_key, reservation_id}
        hashed_receipt_key = {hashed_key, Request.fetch(migrated, :reservation_id)}

        case db_fetch_response(legacy_receipt_key) do
          {:ok, %{} = receipt} ->
            expires_at_ms =
              (Request.int_value(Request.fetch(receipt, :stored_at_ms), nil) ||
                 System.system_time(:millisecond)) + @response_retention_ms

            with :ok <- ensure_hashed_response(hashed_receipt_key, receipt, expires_at_ms),
                 :ok <-
                   normalize_migration_delete(
                     db_compare_and_delete_response(legacy_receipt_key, receipt)
                   ) do
              :ok
            end

          {:ok, nil} ->
            :ok

          {:error, _reason} ->
            {:error, :idempotency_unavailable}
        end

      _no_reservation ->
        :ok
    end
  end

  defp ensure_hashed_response(hashed_receipt_key, receipt, expires_at_ms) do
    case db_put_new_response(hashed_receipt_key, receipt, expires_at_ms) do
      :ok ->
        :ok

      {:error, :exists} ->
        case db_fetch_response(hashed_receipt_key) do
          {:ok, ^receipt} -> :ok
          _ -> {:error, :idempotency_unavailable}
        end

      _ ->
        {:error, :idempotency_unavailable}
    end
  end

  defp normalize_migration_delete(:ok), do: :ok
  defp normalize_migration_delete(_), do: {:error, :idempotency_unavailable}

  defp sanitize_legacy_entry(legacy_entry, integration_id, digest) do
    state = Request.normalize_blank(Request.fetch(legacy_entry, :state)) || "pending"

    sanitized =
      legacy_entry
      |> Map.delete(:idempotency_key)
      |> Map.delete("idempotency_key")
      |> Map.put(:idempotency_digest, digest)
      |> Map.put(:integration_id, integration_id)

    if unsafe_legacy_pending?(legacy_entry, state) do
      sanitized
      |> Map.delete(:state)
      |> Map.delete("state")
      |> Map.put(:state, "legacy_pending_unknown")
    else
      sanitized
      |> Map.put_new(:state, state)
      |> maybe_put_generated(:run_id, fn -> Id.run_id() end)
      |> maybe_put_generated(:reservation_id, fn -> Id.uuid7() end)
      |> maybe_put_legacy_lease(state)
    end
  end

  defp unsafe_legacy_pending?(entry, "pending") do
    is_nil(Request.normalize_blank(Request.fetch(entry, :run_id)))
  end

  defp unsafe_legacy_pending?(_entry, _state), do: false

  defp maybe_put_generated(entry, key, generator) do
    if Request.normalize_blank(Request.fetch(entry, key)),
      do: entry,
      else: Map.put(entry, key, generator.())
  end

  defp maybe_put_legacy_lease(entry, state) when state in ["pending", "rejected"] do
    if is_integer(Request.fetch(entry, :lease_expires_at_ms)),
      do: entry,
      else: Map.put(entry, :lease_expires_at_ms, 0)
  end

  defp maybe_put_legacy_lease(entry, _state), do: entry

  defp compatible_migration?(existing, legacy, integration_id, digest) do
    Request.fetch(existing, :idempotency_digest) == digest and
      Request.fetch(existing, :integration_id) == integration_id and
      compatible_legacy_state?(existing, legacy) and
      compatible_legacy_field?(existing, legacy, :run_id) and
      compatible_legacy_field?(existing, legacy, :reservation_id) and
      compatible_legacy_field?(existing, legacy, :session_key) and
      compatible_legacy_field?(existing, legacy, :mode) and
      compatible_legacy_field?(existing, legacy, :response_status) and
      compatible_legacy_field?(existing, legacy, :response_payload)
  end

  defp compatible_legacy_state?(existing, legacy) do
    legacy_state = Request.normalize_blank(Request.fetch(legacy, :state)) || "pending"
    existing_state = Request.normalize_blank(Request.fetch(existing, :state))

    if unsafe_legacy_pending?(legacy, legacy_state),
      do: existing_state == "legacy_pending_unknown",
      else: existing_state == legacy_state
  end

  defp compatible_legacy_field?(existing, legacy, key) do
    case Request.fetch(legacy, key) do
      nil -> true
      legacy_value -> Request.fetch(existing, key) == legacy_value
    end
  end

  defp sweep_unpaired_primary(store_key, entry) do
    p_key = encode_store_key(store_key)

    case safe_db(fn ->
           DB.transaction(fn conn ->
             sweep_unpaired_primary_conn(conn, store_key, p_key, entry)
           end)
         end) do
      :ok -> :ok
      {:error, _} -> {:error, :idempotency_unavailable}
    end
  end

  defp sweep_unpaired_primary_conn(conn, store_key, p_key, entry) do
    case Request.normalize_blank(Request.fetch(entry, :reservation_id)) do
      reservation_id when is_binary(reservation_id) ->
        r_key = encode_receipt_key({store_key, reservation_id})

        case query_response_conn(conn, r_key) do
          {:ok, %{} = _response_owned_pair} ->
            :ok

          {:ok, nil} ->
            delete_exact_primary_conn(conn, p_key, entry)

          {:error, reason} ->
            {:error, reason}
        end

      _no_reservation ->
        delete_exact_primary_conn(conn, p_key, entry)
    end
  end

  defp delete_exact_primary_conn(conn, p_key, expected) do
    case query_primary_conn(conn, p_key) do
      {:ok, ^expected} ->
        Sqlite.exec(conn, "DELETE FROM #{@sql_table} WHERE idempotency_key = ?1", [p_key])

      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_sweep_expired do
    now_ms = System.system_time(:millisecond)
    table = :ets.whereis(@sweep_table)
    last_ms = :ets.lookup_element(table, @last_sweep_key, 2)

    if now_ms - last_ms >= @sweep_interval_ms do
      case :global.trans(
             {{__MODULE__, :response_sweep}, self()},
             fn ->
               current = :ets.lookup_element(table, @last_sweep_key, 2)

               if now_ms - current >= @sweep_interval_ms do
                 result = sweep_expired(now_ms, @response_retention_ms)
                 if result == :ok, do: :ets.insert(table, {@last_sweep_key, now_ms})
                 result
               else
                 :ok
               end
             end,
             [node()],
             0
           ) do
        :aborted -> :ok
        {:aborted, _} -> :ok
        result -> result
      end
    else
      :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp fallback_payload(entry) when is_map(entry) do
    run_id = Request.normalize_blank(Request.fetch(entry, :run_id))
    session_key = Request.normalize_blank(Request.fetch(entry, :session_key))
    state = Request.normalize_blank(Request.fetch(entry, :state))

    if is_binary(run_id) do
      %{run_id: run_id}
      |> maybe_put(:session_key, session_key)
      |> maybe_put(:mode, normalize_mode(Request.fetch(entry, :mode)))
      |> Map.merge(fallback_status(state))
    end
  end

  defp fallback_payload(_), do: nil

  defp merge_store_entry(%{store_key: store_key} = idempotency_ctx, entry)
       when is_tuple(store_key) and is_map(entry) do
    merge_store_entry(idempotency_ctx, entry, 3)
  rescue
    _error ->
      Logger.warning("webhook idempotency store write failed failure_class=exception")
      {:error, :idempotency_unavailable}
  end

  defp merge_store_entry(_ctx, _entry), do: :ok

  defp merge_store_entry(%{store_key: store_key} = idempotency_ctx, entry, attempts_left) do
    case db_fetch_primary(store_key) do
      {:ok, %{} = existing} ->
        expected_reservation = Map.get(idempotency_ctx, :reservation_id)
        current_reservation = Request.fetch(existing, :reservation_id)

        if is_binary(expected_reservation) and current_reservation != expected_reservation do
          Logger.warning("webhook idempotency store write failed failure_class=stale_lease")
          {:error, :idempotency_unavailable}
        else
          replacement = Map.merge(existing, entry)

          case db_compare_and_swap_primary(store_key, existing, replacement) do
            :ok ->
              :ok

            {:error, :mismatch} when attempts_left > 0 ->
              merge_store_entry(idempotency_ctx, entry, attempts_left - 1)

            {:error, _reason} ->
              Logger.warning("webhook idempotency store write failed failure_class=write_error")
              {:error, :idempotency_unavailable}

            _other ->
              Logger.warning(
                "webhook idempotency store write failed failure_class=unexpected_result"
              )

              {:error, :idempotency_unavailable}
          end
        end

      _ ->
        Logger.warning("webhook idempotency store write failed failure_class=missing_reservation")
        {:error, :idempotency_unavailable}
    end
  end

  defp reserve(store_key, legacy_key, integration_id, idempotency_digest) do
    case migrate_legacy_key(store_key, legacy_key, integration_id, idempotency_digest) do
      :ok ->
        resolve_existing_reservation(
          store_key,
          integration_id,
          idempotency_digest,
          System.system_time(:millisecond)
        )

      :none ->
        reserve_hashed(store_key, integration_id, idempotency_digest)

      {:error, _reason} ->
        {:error, :idempotency_unavailable}
    end
  end

  defp reserve_hashed(store_key, integration_id, idempotency_digest) do
    now_ms = System.system_time(:millisecond)
    reservation_id = Id.uuid7()

    entry = %{
      idempotency_digest: idempotency_digest,
      integration_id: integration_id,
      run_id: Id.run_id(),
      reservation_id: reservation_id,
      lease_expires_at_ms: now_ms + @reservation_lease_ms,
      state: "pending",
      updated_at_ms: now_ms
    }

    case db_put_new_primary(store_key, entry) do
      :ok ->
        {:ok, reservation_context(entry, store_key)}

      {:error, :exists} ->
        resolve_existing_reservation(store_key, integration_id, idempotency_digest, now_ms)

      {:error, _reason} ->
        Logger.warning("webhook idempotency reservation failed failure_class=write_error")
        {:error, :idempotency_unavailable}
    end
  rescue
    _error ->
      Logger.warning("webhook idempotency reservation failed failure_class=exception")
      {:error, :idempotency_unavailable}
  end

  defp resolve_existing_reservation(store_key, integration_id, idempotency_digest, now_ms) do
    case db_fetch_primary(store_key) do
      {:ok, %{} = existing} ->
        if reclaimable_pending?(existing, now_ms) do
          reclaim_pending(store_key, existing, integration_id, idempotency_digest, now_ms)
        else
          case response(existing, store_key) do
            {:duplicate, _status, _payload} = duplicate -> duplicate
            _ -> {:error, :idempotency_unavailable}
          end
        end

      {:ok, nil} ->
        {:error, :idempotency_unavailable}

      {:error, _reason} ->
        {:error, :idempotency_unavailable}
    end
  end

  defp reclaim_pending(store_key, existing, integration_id, idempotency_digest, now_ms) do
    reservation_id = Id.uuid7()

    replacement =
      existing
      |> Map.delete(:response_status)
      |> Map.delete("response_status")
      |> Map.delete(:response_payload)
      |> Map.delete("response_payload")
      |> Map.put(
        :run_id,
        Request.normalize_blank(Request.fetch(existing, :run_id)) || Id.run_id()
      )
      |> Map.put(:state, "pending")
      |> Map.put(:reservation_id, reservation_id)
      |> Map.put(:lease_expires_at_ms, now_ms + @reservation_lease_ms)
      |> Map.put(:updated_at_ms, now_ms)

    case db_compare_and_swap_primary(store_key, existing, replacement) do
      :ok ->
        {:ok,
         reservation_context(
           replacement,
           store_key,
           integration_id: integration_id,
           idempotency_digest: idempotency_digest
         )}

      {:error, :mismatch} ->
        resolve_existing_reservation(store_key, integration_id, idempotency_digest, now_ms)

      {:error, _reason} ->
        {:error, :idempotency_unavailable}
    end
  end

  # SQLite persistence helpers

  defp db_fetch_primary(store_key) do
    key = encode_store_key(store_key)

    case safe_db(fn ->
           DB.query_one("SELECT record_json FROM #{@sql_table} WHERE idempotency_key = ?1", [key])
         end) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_term_json(json)
      {:error, reason} -> {:error, reason}
    end
  end

  defp db_fetch_all_primary do
    case safe_db(fn ->
           DB.query_all("SELECT idempotency_key, record_json FROM #{@sql_table}")
         end) do
      {:ok, rows} ->
        entries =
          Enum.flat_map(rows, fn [k, json] ->
            with {:ok, sk} <- decode_store_key(k),
                 {:ok, entry} <- decode_term_json(json) do
              [{sk, entry}]
            else
              _ -> []
            end
          end)

        {:ok, entries}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp db_put_new_primary(store_key, entry) do
    key = encode_store_key(store_key)
    expires_at_ms = primary_expires_at_ms(entry)

    case safe_db(fn ->
           DB.exec_changes(
             """
             INSERT OR IGNORE INTO #{@sql_table} (idempotency_key, record_json, version, expires_at_ms)
             VALUES (?1, ?2, 1, ?3)
             """,
             [key, encode_term_json(entry), expires_at_ms]
           )
         end) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :exists}
      {:error, reason} -> {:error, reason}
    end
  end

  defp db_put_primary(store_key, entry) do
    key = encode_store_key(store_key)
    expires_at_ms = primary_expires_at_ms(entry)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO #{@sql_table} (idempotency_key, record_json, version, expires_at_ms)
        VALUES (?1, ?2, 1, ?3)
        ON CONFLICT(idempotency_key) DO UPDATE SET
          record_json = excluded.record_json,
          version = #{@sql_table}.version + 1,
          expires_at_ms = excluded.expires_at_ms
        """,
        [key, encode_term_json(entry), expires_at_ms]
      )
    end)
  end

  defp db_compare_and_swap_primary(store_key, expected, replacement) do
    key = encode_store_key(store_key)
    expires_at_ms = primary_expires_at_ms(replacement)

    safe_db(fn ->
      DB.transaction(fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT record_json, version FROM #{@sql_table} WHERE idempotency_key = ?1",
               [key]
             ) do
          {:ok, [json, version]} ->
            if decode_term_json(json) == {:ok, expected} do
              case Sqlite.exec_changes(
                     conn,
                     """
                     UPDATE #{@sql_table}
                     SET record_json = ?1, version = version + 1, expires_at_ms = ?2
                     WHERE idempotency_key = ?3 AND version = ?4
                     """,
                     [encode_term_json(replacement), expires_at_ms, key, version]
                   ) do
                {:ok, 1} -> :ok
                {:ok, 0} -> {:error, :mismatch}
                {:error, reason} -> {:error, reason}
              end
            else
              {:error, :mismatch}
            end

          {:ok, nil} ->
            {:error, :mismatch}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  defp db_compare_and_delete_primary(store_key, expected) do
    key = encode_store_key(store_key)

    safe_db(fn ->
      DB.transaction(fn conn ->
        case query_primary_conn(conn, key) do
          {:ok, ^expected} ->
            case Sqlite.exec_changes(
                   conn,
                   "DELETE FROM #{@sql_table} WHERE idempotency_key = ?1",
                   [key]
                 ) do
              {:ok, 1} -> :ok
              {:ok, 0} -> {:error, :mismatch}
              {:error, reason} -> {:error, reason}
            end

          {:ok, _} ->
            {:error, :mismatch}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  defp db_fetch_response(receipt_key) do
    key = encode_receipt_key(receipt_key)

    case safe_db(fn ->
           DB.query_one(
             "SELECT response_json FROM #{@sql_response_table} WHERE idempotency_key = ?1",
             [key]
           )
         end) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_term_json(json)
      {:error, reason} -> {:error, reason}
    end
  end

  defp db_fetch_all_responses do
    case safe_db(fn ->
           DB.query_all("SELECT idempotency_key, response_json FROM #{@sql_response_table}")
         end) do
      {:ok, rows} ->
        entries =
          Enum.flat_map(rows, fn [k, json] ->
            with {:ok, rk} <- decode_receipt_key(k),
                 {:ok, receipt} <- decode_term_json(json) do
              [{rk, receipt}]
            else
              _ -> []
            end
          end)

        {:ok, entries}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp db_put_new_response(receipt_key, receipt, expires_at_ms) do
    key = encode_receipt_key(receipt_key)

    case safe_db(fn ->
           DB.exec_changes(
             """
             INSERT OR IGNORE INTO #{@sql_response_table} (idempotency_key, response_json, expires_at_ms)
             VALUES (?1, ?2, ?3)
             """,
             [key, encode_term_json(receipt), expires_at_ms]
           )
         end) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :exists}
      {:error, reason} -> {:error, reason}
    end
  end

  defp db_put_response(receipt_key, receipt) do
    key = encode_receipt_key(receipt_key)

    expires_at_ms =
      (Request.int_value(Request.fetch(receipt, :stored_at_ms), nil) ||
         System.system_time(:millisecond)) + @response_retention_ms

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO #{@sql_response_table} (idempotency_key, response_json, expires_at_ms)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(idempotency_key) DO UPDATE SET
          response_json = excluded.response_json,
          expires_at_ms = excluded.expires_at_ms
        """,
        [key, encode_term_json(receipt), expires_at_ms]
      )
    end)
  end

  defp db_compare_and_delete_response(receipt_key, expected) do
    key = encode_receipt_key(receipt_key)

    safe_db(fn ->
      DB.transaction(fn conn ->
        case query_response_conn(conn, key) do
          {:ok, ^expected} ->
            case Sqlite.exec_changes(
                   conn,
                   "DELETE FROM #{@sql_response_table} WHERE idempotency_key = ?1",
                   [key]
                 ) do
              {:ok, 1} -> :ok
              {:ok, 0} -> {:error, :mismatch}
              {:error, reason} -> {:error, reason}
            end

          {:ok, _} ->
            {:error, :mismatch}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  defp query_primary_conn(conn, key) do
    case Sqlite.query_one(
           conn,
           "SELECT record_json FROM #{@sql_table} WHERE idempotency_key = ?1",
           [key]
         ) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_term_json(json)
      {:error, reason} -> {:error, reason}
    end
  end

  defp query_response_conn(conn, key) do
    case Sqlite.query_one(
           conn,
           "SELECT response_json FROM #{@sql_response_table} WHERE idempotency_key = ?1",
           [key]
         ) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_term_json(json)
      {:error, reason} -> {:error, reason}
    end
  end

  defp primary_expires_at_ms(entry) do
    if Request.normalize_blank(Request.fetch(entry, :state)) == "completed" do
      updated =
        Request.int_value(Request.fetch(entry, :updated_at_ms), nil) ||
          System.system_time(:millisecond)

      updated + @response_retention_ms
    else
      @never_expires_ms
    end
  end

  defp encode_store_key({:v1, digest}) when is_binary(digest), do: "v1:" <> digest

  defp encode_store_key({integration_id, idempotency_key})
       when is_binary(integration_id) and is_binary(idempotency_key) do
    DB.encode_json!(["legacy", integration_id, idempotency_key])
  end

  defp encode_store_key(other), do: DB.encode_json!(encode_term(other))

  defp decode_store_key("v1:" <> digest), do: {:ok, {:v1, digest}}

  defp decode_store_key(raw) when is_binary(raw) do
    case DB.decode_json(raw) do
      {:ok, ["legacy", integration_id, idempotency_key]} ->
        {:ok, {integration_id, idempotency_key}}

      {:ok, decoded} ->
        {:ok, decode_term(decoded)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encode_receipt_key({store_key, reservation_id}) do
    DB.encode_json!([encode_store_key(store_key), reservation_id])
  end

  defp decode_receipt_key(raw) when is_binary(raw) do
    with {:ok, [sk_str, reservation_id]} <- DB.decode_json(raw),
         {:ok, store_key} <- decode_store_key(sk_str) do
      {:ok, {store_key, reservation_id}}
    else
      _ -> {:error, :invalid_receipt_key}
    end
  end

  defp encode_term_json(term), do: DB.encode_json!(encode_term(term))

  defp decode_term_json(json) when is_binary(json) do
    with {:ok, raw} <- DB.decode_json(json) do
      {:ok, decode_term(raw)}
    end
  end

  defp encode_term(tuple) when is_tuple(tuple),
    do: %{"__tuple__" => tuple |> Tuple.to_list() |> Enum.map(&encode_term/1)}

  defp encode_term(map) when is_map(map) do
    atom_keys = for {k, _} <- map, is_atom(k), do: Atom.to_string(k)

    base =
      Map.new(map, fn {k, v} ->
        {if(is_atom(k), do: Atom.to_string(k), else: to_string(k)), encode_term(v)}
      end)

    if atom_keys == [], do: base, else: Map.put(base, "__ak__", atom_keys)
  end

  defp encode_term(list) when is_list(list), do: Enum.map(list, &encode_term/1)
  defp encode_term(v) when is_boolean(v) or is_nil(v), do: v
  defp encode_term(v) when is_atom(v), do: %{"__atom__" => Atom.to_string(v)}
  defp encode_term(v), do: v

  defp decode_term(%{"__tuple__" => elems} = map) when map_size(map) == 1 and is_list(elems),
    do: elems |> Enum.map(&decode_term/1) |> List.to_tuple()

  defp decode_term(%{"__atom__" => name} = map) when map_size(map) == 1 and is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> name
  end

  defp decode_term(map) when is_map(map) do
    {atom_keys, rest} = Map.pop(map, "__ak__")
    atom_set = if is_list(atom_keys), do: MapSet.new(atom_keys), else: MapSet.new()

    Map.new(rest, fn {k, v} ->
      key =
        if MapSet.member?(atom_set, k) do
          try do
            String.to_existing_atom(k)
          rescue
            ArgumentError -> k
          end
        else
          k
        end

      {key, decode_term(v)}
    end)
  end

  defp decode_term(list) when is_list(list), do: Enum.map(list, &decode_term/1)
  defp decode_term(v), do: v

  defp reclaimable_pending?(entry, now_ms) do
    state = Request.normalize_blank(Request.fetch(entry, :state))

    state == "rejected" or
      (state == "pending" and
         Request.int_value(Request.fetch(entry, :lease_expires_at_ms), 0) <= now_ms)
  end

  defp reservation_context(entry, store_key, overrides \\ []) do
    %{
      integration_id:
        Keyword.get(overrides, :integration_id, Request.fetch(entry, :integration_id)),
      idempotency_digest:
        Keyword.get(
          overrides,
          :idempotency_digest,
          Request.fetch(entry, :idempotency_digest)
        ),
      store_key: store_key,
      run_id: Request.fetch(entry, :run_id),
      reservation_id: Request.fetch(entry, :reservation_id)
    }
  end

  defp idempotency_digest(integration_id, idempotency_key) do
    :crypto.hash(
      :sha256,
      ["lemon:webhook-idempotency:v1", <<0>>, to_string(integration_id), <<0>>, idempotency_key]
    )
    |> Base.encode16(case: :lower)
  end

  defp store_key(idempotency_digest), do: {:v1, idempotency_digest}
  defp legacy_store_key(integration_id, idempotency_key), do: {integration_id, idempotency_key}

  defp allow_payload_idempotency_key?(integration, webhook_config),
    do: Request.resolve_flag(integration, webhook_config, :allow_payload_idempotency_key)

  defp normalize_mode(mode) when mode in [:sync, :async], do: Atom.to_string(mode)
  defp normalize_mode(mode) when mode in ["sync", "async"], do: mode
  defp normalize_mode(_), do: nil

  defp fallback_status("outcome_unknown"),
    do: %{status: "outcome_unknown", retry_safe: false}

  defp fallback_status(_state), do: %{status: "accepted"}

  defp fetch_any_present(map, paths) when is_map(map) and is_list(paths) do
    Enum.find_value(paths, :absent, fn path ->
      case fetch_path_present(map, path) do
        :absent -> nil
        {:present, _value} = present -> present
      end
    end)
  end

  defp fetch_any_present(_, _), do: :absent

  defp fetch_path_present(value, []), do: {:present, value}

  defp fetch_path_present(value, [segment | rest]) when is_map(value) do
    case fetch_map_key(value, segment) do
      {:ok, next} -> fetch_path_present(next, rest)
      :error -> :absent
    end
  end

  defp fetch_path_present(_value, _path), do: :absent

  defp fetch_map_key(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(map, to_string(key))
    end
  end

  defp first_idempotency_key(values) do
    Enum.reduce_while(values, {:ok, nil}, fn
      :absent, result ->
        {:cont, result}

      {:present, value}, _result when is_binary(value) ->
        case Request.normalize_blank(value) do
          nil -> {:halt, {:error, :invalid_idempotency_key}}
          normalized -> {:halt, {:ok, normalized}}
        end

      {:present, _invalid}, _result ->
        {:halt, {:error, :invalid_idempotency_key}}
    end)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp ensure_sweep(db) do
    with pid when is_pid(pid) <- GenServer.whereis(db) do
      cache_key = {:lemon_db_sweep, pid, @sweep_id}

      if safe_cache_get(cache_key) != true do
        _ = DB.register_sweep(db, @sweep_id, &sweep_expired_conn/2)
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
    _ -> {:error, :idempotency_unavailable}
  catch
    :exit, _ -> {:error, :idempotency_unavailable}
  end
end
