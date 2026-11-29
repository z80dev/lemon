defmodule LemonChannels.Adapters.Email.Webhook do
  @moduledoc """
  Receives inbound email webhooks on `LemonChannels.InboundHttp`.

  Thin by design: authenticate, normalize, hand off. Provider-specific payload
  shapes are `LemonChannels.Adapters.Email`'s business and routing is the
  router's, so this only decides *whether* to accept a request and what status
  the provider sees.

  ## Authentication

  A shared token in the `x-webhook-token` header, compared in constant time:

      config :lemon_channels, LemonChannels.Adapters.Email, webhook_token: "..."

  With no token configured the endpoint **rejects everything** with 401 rather
  than running open. An inbound mail endpoint that accepts unauthenticated
  POSTs is a spam relay into someone's agent.

  ## Sender authorization

  The token authenticates the provider, not the person who wrote the mail.
  After parsing, `LemonChannels.Adapters.Email.SenderAuth` checks the `From`
  mailbox against `gateway.email.inbound.allowed_senders` (empty refuses
  everyone) and requires the provider's pinned `Authentication-Results`
  verdict (no `authserv_id` refuses everyone unless the documented unsafe
  opt-out is set). A refused sender gets 403 before
  `Email.normalize_inbound/1` or the idempotency reservation run, so it writes
  no `:email_*` row, schedules no attachment write and submits no run. The
  policy is re-read for every request, so a provider retry of a refused message
  is judged against the configuration current at that moment.

  ## Delivery receipts

  A normalized provider Message-ID is required, hashed before it is persisted,
  and also supplies a stable run reference. A request is rejected before router
  submission when its Message-ID is absent or the idempotency store is
  unavailable; an untracked provider retry must never create a second run.
  Router acceptance returns 202. A definite rejection marks that reservation
  eligible for the next attempt and returns 503 so redelivery is safe.
  An ambiguous mutation retains the reservation and returns 200 with
  `outcome unknown`: this is a successful provider receipt, not a claim that
  the router accepted the run, and prevents an automatic retry from creating a
  duplicate.

  The token is in a header rather than the body on purpose: that lets the check
  run as `c:LemonChannels.InboundHttp.Handler.authorized?/1`, which
  `LemonChannels.InboundHttp.Router` calls *before* parsing, so an
  unauthenticated caller cannot make the server decode a body — with
  attachments, the most expensive thing this endpoint does.

  `LemonChannels.Adapters.Email.Config` resolves the token, so the TOML
  `[gateway]` config's `email.webhook_token` (or `email.inbound.token`) is
  honoured too — an existing deployment does not have to re-issue its token to
  cut over. A malformed config yields no token, and therefore a 401: unreadable
  configuration must not fail open.
  """

  @behaviour LemonChannels.InboundHttp.Handler

  require Logger

  alias LemonChannels.Adapters.Email
  alias LemonChannels.Adapters.Email.SenderAuth
  alias LemonChannels.Runtime
  alias LemonChannels.SubmissionOutcome
  alias LemonCore.{RuntimeCache, Sqlite}
  alias LemonRuntime.DB

  @idempotency_table :email_inbound_idempotency
  @sql_table "email_inbound_idempotency"
  @sweep_id :email_inbound_idempotency_ttl
  @retention_ms 24 * 60 * 60 * 1000
  @reservation_lease_ms 60_000

  @doc "Registers the periodic SQL TTL sweep for `email_inbound_idempotency`."
  @spec register_sweeps(DB.server()) :: :ok
  def register_sweeps(db \\ DB), do: ensure_sweep(db)

  @doc false
  def get_idempotency(key) when is_binary(key), do: store_get(DB, key)

  @doc false
  def put_idempotency(key, entry) when is_binary(key) and is_map(entry) do
    ensure_sweep(DB)
    expires_at_ms = System.system_time(:millisecond) + @retention_ms

    DB.exec(
      """
      INSERT INTO #{@sql_table} (event_key, record_json, version, expires_at_ms)
      VALUES (?1, ?2, 1, ?3)
      ON CONFLICT(event_key) DO UPDATE SET
        record_json = excluded.record_json,
        version = #{@sql_table}.version + 1,
        expires_at_ms = excluded.expires_at_ms
      """,
      [key, DB.encode_json!(entry), expires_at_ms]
    )
  end

  @impl true
  def authorized?(conn) do
    case configured_token() do
      nil ->
        false

      token ->
        conn
        |> Plug.Conn.get_req_header("x-webhook-token")
        |> List.first()
        |> secure_equal?(token)
    end
  end

  @impl true
  def handle_inbound(conn) do
    # Re-checked rather than assumed. The router has already run `authorized?/1`
    # for anything arriving through it, but this stays correct for a handler
    # invoked directly, and the cost of the second check is one comparison.
    if authorized?(conn) do
      accept(conn)
    else
      Plug.Conn.send_resp(conn, 401, "unauthorized")
    end
  end

  defp accept(conn) do
    raw = conn.body_params

    with :ok <- authorize_sender(raw),
         {:ok, message} <- Email.normalize_inbound(raw) do
      replay_content_identity = replay_content_identity(raw)

      case reserve(message) do
        {:duplicate, receipt} -> duplicate_receipt(conn, receipt)
        {:new, reservation} -> handoff(conn, message, reservation, replay_content_identity)
        {:error, :missing_message_id} -> Plug.Conn.send_resp(conn, 400, "missing message id")
        {:error, :idempotency_unavailable} -> Plug.Conn.send_resp(conn, 503, "unavailable")
      end
    else
      {:error, {:sender_rejected, reason, sender}} ->
        Logger.warning(
          "email webhook rejected sender: reason=#{reason} sender=#{inspect(String.slice(sender, 0, 254))}"
        )

        Plug.Conn.send_resp(conn, 403, "forbidden")

      {:error, reason} ->
        Logger.warning("email webhook rejected payload: #{inspect(reason)}")
        Plug.Conn.send_resp(conn, 400, "bad request")
    end
  end

  # Runs before `Email.normalize_inbound/1`, which records thread state and
  # schedules attachment writes, and before the idempotency reservation: an
  # unauthorized sender leaves no row, no file and no run behind. A payload
  # without a sender is left for `normalize_inbound/1` to reject as malformed;
  # it writes nothing before doing so.
  defp authorize_sender(raw) when is_map(raw) do
    case Email.parse(raw) do
      %{from: from} when is_binary(from) ->
        case SenderAuth.authorize(from, raw, Email.Config.get()) do
          :ok -> :ok
          {:error, reason} -> {:error, {:sender_rejected, reason, from}}
        end

      _ ->
        :ok
    end
  end

  defp authorize_sender(_raw), do: {:error, :invalid_payload}

  defp handoff(conn, message, reservation, replay_content_identity) do
    case deliver_to_router(message, reservation, replay_content_identity) do
      :ok ->
        case remember(reservation, "accepted") do
          :ok ->
            # The provider's job is done only after both the router and the
            # durable replay receipt take responsibility for the message.
            Plug.Conn.send_resp(conn, 202, "accepted")

          {:error, :idempotency_unavailable} ->
            Plug.Conn.send_resp(conn, 503, "unavailable")
        end

      {:error, _} = error ->
        if SubmissionOutcome.uncertain?(error) do
          case remember(reservation, "outcome_unknown") do
            :ok ->
              Logger.error(
                "email webhook handoff outcome unknown; suppressing redelivery: reason=#{SubmissionOutcome.log_label(error)}"
              )

              Plug.Conn.send_resp(conn, 200, "outcome unknown")

            {:error, :idempotency_unavailable} ->
              Plug.Conn.send_resp(conn, 503, "unavailable")
          end
        else
          case release(reservation) do
            :ok ->
              Logger.error(
                "email webhook handoff rejected; asking for redelivery: reason=#{SubmissionOutcome.log_label(error)}"
              )

              Plug.Conn.send_resp(conn, 503, "unavailable")

            {:error, :idempotency_unavailable} ->
              Logger.error(
                "email webhook handoff rejected but reservation update failed; retry remains lease-gated"
              )

              Plug.Conn.send_resp(conn, 503, "unavailable")
          end
        end
    end
  end

  defp reserve(%{message: %{id: message_id}}) when is_binary(message_id) and message_id != "" do
    store = store_module()
    digest = Base.encode16(:crypto.hash(:sha256, message_id), case: :lower)

    reservation = %{
      key: digest,
      run_id: "run_email_#{digest}",
      reservation_id: LemonCore.Id.uuid7()
    }

    entry = %{
      "run_id" => reservation.run_id,
      "reservation_id" => reservation.reservation_id,
      "state" => "pending",
      "updated_at_ms" => System.system_time(:millisecond),
      "lease_expires_at_ms" => System.system_time(:millisecond) + @reservation_lease_ms
    }

    case store_put_new(store, reservation.key, entry) do
      :ok ->
        {:new, reservation}

      {:error, :exists} ->
        reclaim_or_duplicate(reservation, entry)

      {:error, _reason} ->
        Logger.warning("email webhook idempotency unavailable failure_class=store_error")
        {:error, :idempotency_unavailable}

      _unexpected ->
        Logger.warning("email webhook idempotency unavailable failure_class=unexpected_result")
        {:error, :idempotency_unavailable}
    end
  rescue
    _error ->
      Logger.warning("email webhook idempotency unavailable failure_class=exception")
      {:error, :idempotency_unavailable}
  end

  defp reserve(_message), do: {:error, :missing_message_id}

  defp duplicate_receipt(conn, %{"state" => "accepted"}),
    do: Plug.Conn.send_resp(conn, 202, "accepted")

  defp duplicate_receipt(conn, %{"state" => "pending"}),
    do: Plug.Conn.send_resp(conn, 503, "delivery pending")

  defp duplicate_receipt(conn, _receipt),
    do: Plug.Conn.send_resp(conn, 200, "outcome unknown")

  defp remember(reservation, state),
    do: update_owned_reservation(reservation, %{"state" => state})

  defp release(reservation),
    do:
      update_owned_reservation(reservation, %{
        "state" => "rejected",
        "lease_expires_at_ms" => 0
      })

  defp update_owned_reservation(reservation, updates),
    do: update_owned_reservation(reservation, updates, 3)

  defp update_owned_reservation(_reservation, _updates, attempts_left)
       when attempts_left < 1,
       do: {:error, :idempotency_unavailable}

  defp update_owned_reservation(
         %{key: key, reservation_id: reservation_id} = reservation,
         updates,
         attempts_left
       ) do
    store = store_module()

    case store_get(store, key) do
      %{} = existing ->
        if (existing["reservation_id"] || existing[:reservation_id]) == reservation_id do
          replacement =
            existing
            |> Map.merge(updates)
            |> Map.put("updated_at_ms", System.system_time(:millisecond))

          case store_compare_and_swap(store, key, existing, replacement) do
            :ok ->
              :ok

            {:error, :mismatch} ->
              update_owned_reservation(reservation, updates, attempts_left - 1)

            _ ->
              {:error, :idempotency_unavailable}
          end
        else
          {:error, :idempotency_unavailable}
        end

      _ ->
        {:error, :idempotency_unavailable}
    end
  rescue
    _ -> {:error, :idempotency_unavailable}
  catch
    _, _ -> {:error, :idempotency_unavailable}
  end

  defp reclaim_or_duplicate(reservation, pending_entry) do
    store = store_module()

    case store_get(store, reservation.key) do
      %{} = existing ->
        state = existing["state"] || existing[:state]

        lease_expires_at_ms =
          existing["lease_expires_at_ms"] || existing[:lease_expires_at_ms] || 0

        if state == "rejected" or
             (state == "pending" and lease_expires_at_ms <= System.system_time(:millisecond)) do
          case store_compare_and_swap(
                 store,
                 reservation.key,
                 existing,
                 pending_entry
               ) do
            :ok -> {:new, reservation}
            {:error, :mismatch} -> reclaim_or_duplicate(reservation, pending_entry)
            {:error, _reason} -> {:error, :idempotency_unavailable}
            _unexpected -> {:error, :idempotency_unavailable}
          end
        else
          {:duplicate, existing}
        end

      _ ->
        {:error, :idempotency_unavailable}
    end
  rescue
    _ -> {:error, :idempotency_unavailable}
  catch
    _, _ -> {:error, :idempotency_unavailable}
  end

  # The runtime converts the message to the canonical RunRequest and crosses
  # LemonRouter.submit_run/1. A provider Message-ID supplies a stable run
  # reference so ambiguous submissions can be reconciled without inventing a
  # second identity.
  defp deliver_to_router(message, reservation, replay_content_identity),
    do:
      Runtime.submit_inbound(message,
        run_id: reservation.run_id,
        replay_identity: "email:" <> reservation.key,
        replay_content_identity: replay_content_identity
      )

  defp replay_content_identity(body_params) do
    parsed = Email.parse(body_params)

    %{
      from: parsed.from,
      from_name: parsed.from_name,
      to: parsed.to,
      subject: parsed.subject,
      text: parsed.text,
      html: parsed.html,
      message_id: parsed.message_id,
      in_reply_to: parsed.in_reply_to,
      references: parsed.references,
      attachments: Enum.map(parsed.attachments, &canonical_attachment/1)
    }
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical_attachment(%Plug.Upload{} = upload) do
    %{
      filename: upload.filename,
      content_type: upload.content_type,
      content_sha256: file_digest(upload.path)
    }
  end

  defp canonical_attachment(value) when is_map(value) do
    upload = attachment_value(value, [:upload, :file, :attachment])

    %{
      filename:
        attachment_value(value, [:filename, :name, :file_name]) || upload_filename(upload),
      content_type:
        attachment_value(value, [:content_type, :mime_type, :type]) || upload_content_type(upload),
      url: attachment_value(value, [:url, :href]),
      content_sha256: attachment_digest(value, upload)
    }
  end

  defp canonical_attachment(url) when is_binary(url), do: %{url: url}
  defp canonical_attachment(_value), do: :ignored

  defp attachment_digest(_value, %Plug.Upload{path: path}), do: file_digest(path)

  defp attachment_digest(value, _upload) do
    case attachment_value(value, [:content, :data, :content_base64, :base64, :body]) do
      bytes when is_binary(bytes) ->
        bytes
        |> decoded_attachment_bytes()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      _ ->
        nil
    end
  end

  defp decoded_attachment_bytes(bytes) do
    trimmed = String.trim(bytes)

    if byte_size(trimmed) > 20 and Regex.match?(~r/\A[A-Za-z0-9+\/=\r\n]+\z/, trimmed) do
      case Base.decode64(trimmed, ignore: :whitespace) do
        {:ok, decoded} -> decoded
        :error -> bytes
      end
    else
      bytes
    end
  end

  defp attachment_value(map, keys) do
    Enum.find_value(keys, fn key -> Map.get(map, key) || Map.get(map, Atom.to_string(key)) end)
  end

  defp upload_filename(%Plug.Upload{filename: filename}), do: filename
  defp upload_filename(_upload), do: nil

  defp upload_content_type(%Plug.Upload{content_type: content_type}), do: content_type
  defp upload_content_type(_upload), do: nil

  defp file_digest(path) when is_binary(path) do
    case File.read(path) do
      {:ok, bytes} -> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      {:error, _reason} -> :unreadable
    end
  end

  defp file_digest(_path), do: :unreadable

  defp secure_equal?(nil, _token), do: false

  defp secure_equal?(given, token) when is_binary(given) do
    # Byte-size check first; :crypto.hash_equals/2 requires equal-length inputs.
    byte_size(given) == byte_size(token) and :crypto.hash_equals(given, token)
  end

  defp secure_equal?(_, _), do: false

  defp configured_token, do: Email.Config.webhook_token()

  defp store_module,
    do: Application.get_env(:lemon_channels, :email_webhook_store, DB)

  defp store_put_new(DB, key, entry) do
    ensure_sweep(DB)
    expires_at_ms = System.system_time(:millisecond) + @retention_ms

    case DB.exec_changes(
           """
           INSERT OR IGNORE INTO #{@sql_table} (event_key, record_json, version, expires_at_ms)
           VALUES (?1, ?2, 1, ?3)
           """,
           [key, DB.encode_json!(entry), expires_at_ms]
         ) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :exists}
      {:error, reason} -> {:error, reason}
    end
  end

  defp store_put_new(store, key, entry), do: store.put_new(@idempotency_table, key, entry)

  defp store_get(DB, key) do
    case DB.query_one("SELECT record_json FROM #{@sql_table} WHERE event_key = ?1", [key]) do
      {:ok, [json]} ->
        case DB.decode_json(json) do
          {:ok, %{} = map} -> map
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp store_get(store, key), do: store.get(@idempotency_table, key)

  defp store_compare_and_swap(DB, key, existing, replacement) do
    expires_at_ms = System.system_time(:millisecond) + @retention_ms

    DB.transaction(fn conn ->
      case Sqlite.query_one(
             conn,
             "SELECT record_json, version FROM #{@sql_table} WHERE event_key = ?1",
             [key]
           ) do
        {:ok, [json, version]} ->
          if DB.decode_json(json) == {:ok, existing} do
            case Sqlite.exec_changes(
                   conn,
                   """
                   UPDATE #{@sql_table}
                   SET record_json = ?1, version = version + 1, expires_at_ms = ?2
                   WHERE event_key = ?3 AND version = ?4
                   """,
                   [DB.encode_json!(replacement), expires_at_ms, key, version]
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
  end

  defp store_compare_and_swap(store, key, existing, replacement),
    do: store.compare_and_swap(@idempotency_table, key, existing, replacement)

  defp ensure_sweep(db) do
    with pid when is_pid(pid) <- GenServer.whereis(db) do
      cache_key = {:lemon_db_sweep, pid, @sweep_id}

      if safe_cache_get(cache_key) != true do
        _ = DB.register_sweep(db, @sweep_id, &DB.sweep_expired(&1, @sql_table, &2))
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
end
