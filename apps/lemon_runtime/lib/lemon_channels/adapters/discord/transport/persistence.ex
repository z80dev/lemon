defmodule LemonChannels.Adapters.Discord.Transport.Persistence do
  @moduledoc """
  Persistence helpers for `LemonChannels.Adapters.Discord.Transport`:
  ETS + SQLite inbound dedupe receipts, SQLite selected-resume tokens,
  and known-target indexing.
  """

  require Logger

  alias LemonChannels.Adapters.Discord.ThreadResolver
  alias LemonChannels.Adapters.Discord.Transport.Helpers
  alias LemonChannels.Discord.KnownTargetStore
  alias LemonChannels.Telegram.TransportShared
  alias LemonCore.Dedupe.Ets
  alias LemonCore.{Event, InboundMessage, ResumeToken, RuntimeCache, Sqlite}
  alias LemonRuntime.DB

  @dedupe_table :lemon_channels_discord_dedupe
  @persistent_dedupe_scope "discord_inbound"
  @known_target_refresh_ms 30_000

  def init_dedupe_table do
    :ok = Ets.init(@dedupe_table)
    _ = :ets.delete_all_objects(@dedupe_table)
    :ok
  end

  def check_dedupe(inbound, state) do
    key = TransportShared.inbound_message_dedupe_key(inbound)

    case Ets.check_and_mark(@dedupe_table, key, state.dedupe_ttl_ms) do
      :seen ->
        :seen

      :new ->
        case check_and_mark_persistent_dedupe(inbound, key, state) do
          :unavailable ->
            # Not admitted and not claimed: a later redelivery is checked again.
            Logger.warning("discord: dropping message; ingress dedupe receipt unavailable")
            _ = Ets.forget(@dedupe_table, key)
            :unavailable

          seen_or_new ->
            seen_or_new
        end
    end
  end

  def put_submission_dedupe_ref(inbound, dedupe_ref) do
    meta = inbound.meta || %{}
    refs = [dedupe_ref | List.wrap(meta[:transport_dedupe_refs])]
    %{inbound | meta: Map.put(meta, :transport_dedupe_refs, refs)}
  end

  def merge_submission_dedupe_refs(inbound, previous_inbound) do
    previous_refs = List.wrap((previous_inbound.meta || %{})[:transport_dedupe_refs])

    Enum.reduce(previous_refs, inbound, fn dedupe_ref, acc ->
      put_submission_dedupe_ref(acc, dedupe_ref)
    end)
  end

  def pop_submission_dedupe_refs(inbound) do
    meta = inbound.meta || %{}

    {List.wrap(meta[:transport_dedupe_refs]),
     %{inbound | meta: Map.delete(meta, :transport_dedupe_refs)}}
  end

  def forget_submission_dedupe(refs) do
    Enum.each(refs, fn
      %{memory_key: memory_key, persistent_key: persistent_key, receipt_json: receipt_json} ->
        _ = Ets.forget(@dedupe_table, memory_key)
        _ = delete_exact_discord_dedupe(persistent_key, receipt_json)

      %{memory_key: memory_key, persistent_key: persistent_key, receipt: receipt} ->
        _ = Ets.forget(@dedupe_table, memory_key)
        _ = delete_exact_discord_dedupe(persistent_key, DB.encode_json!(receipt))

      _ ->
        :ok
    end)

    :ok
  end

  def fetch_selected_resume(session_key) do
    case safe_discord_db(fn ->
           DB.query_one(
             "SELECT resume_json FROM channel_selected_resumes WHERE channel = 'discord' AND scope_key = ?1",
             [session_key]
           )
         end) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, [json]} ->
        case DB.decode_json(json) do
          {:ok, %{"__type__" => "resume_token", "engine" => engine, "value" => value}} ->
            {:ok, %ResumeToken{engine: engine, value: value}}

          {:ok, other} ->
            {:ok, other}

          {:error, _} ->
            {:ok, nil}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def put_selected_resume(session_key, %ResumeToken{engine: engine, value: value}) do
    now = System.system_time(:millisecond)
    json = DB.encode_json!(%{"__type__" => "resume_token", "engine" => engine, "value" => value})

    safe_discord_db(fn ->
      DB.exec(
        """
        INSERT INTO channel_selected_resumes (channel, scope_key, resume_json, updated_at_ms)
        VALUES ('discord', ?1, ?2, ?3)
        ON CONFLICT(channel, scope_key) DO UPDATE SET
          resume_json = excluded.resume_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [session_key, json, now]
      )
    end)
  end

  def delete_selected_resume(session_key) do
    safe_discord_db(fn ->
      DB.exec(
        "DELETE FROM channel_selected_resumes WHERE channel = 'discord' AND scope_key = ?1",
        [session_key]
      )
    end)
  end

  def maybe_index_known_target(state, %InboundMessage{} = inbound) do
    account_id = state.account_id || inbound.account_id || "default"
    channel_id = inbound.meta[:channel_id] |> Helpers.parse_id()
    thread_id = inbound.meta[:thread_id] |> Helpers.parse_id()

    with true <- is_binary(account_id) and account_id != "",
         true <- is_integer(channel_id) do
      key = {account_id, channel_id, thread_id}
      existing = KnownTargetStore.get(key) || %{}
      now = System.system_time(:millisecond)

      entry =
        %{
          channel_id: "discord",
          account_id: account_id,
          peer_kind: inbound.peer.kind |> to_string(),
          peer_id: Integer.to_string(channel_id),
          thread_id: Helpers.maybe_to_string(thread_id),
          discord_channel_id: channel_id,
          discord_thread_id: thread_id,
          guild_id: inbound.meta[:guild_id] |> Helpers.parse_id(),
          channel_name: coalesce_text(ThreadResolver.name(channel_id), existing, :channel_name),
          thread_name: coalesce_text(ThreadResolver.name(thread_id), existing, :thread_name),
          updated_at_ms: now,
          first_seen_at_ms: field(existing, :first_seen_at_ms) || now
        }
        |> Helpers.maybe_put(:last_message_id, inbound.meta[:user_msg_id] |> Helpers.parse_id())

      if should_persist_known_target?(existing, entry, now) do
        _ = KnownTargetStore.put(key, entry)
      end
    end

    :ok
  end

  # The receipt is claimed with an atomic insert and read strictly. An
  # unreadable receipt, or a claim whose write outcome is unknown, never
  # admits the message: replaying a delivered message would submit it twice.
  defp check_and_mark_persistent_dedupe(inbound, key, state) do
    ensure_discord_dedupe_sweep()
    store_key = persistent_dedupe_key(inbound, key)
    now_ms = Event.now_ms()
    receipt = %{"inserted_at_ms" => now_ms}
    receipt_json = DB.encode_json!(receipt)
    expires_at_ms = now_ms + state.dedupe_ttl_ms

    ref = %{
      memory_key: key,
      persistent_key: store_key,
      receipt: receipt,
      receipt_json: receipt_json
    }

    case safe_discord_db(fn ->
           DB.exec_changes(
             """
             INSERT OR IGNORE INTO discord_dedupe (dedupe_key, value_json, expires_at_ms)
             VALUES (?1, ?2, ?3)
             """,
             [store_key, receipt_json, expires_at_ms]
           )
         end) do
      {:ok, 1} ->
        {:new, ref}

      {:ok, 0} ->
        renew_expired_dedupe(store_key, ref, state)

      {:error, _reason} ->
        # The insert may have landed; nothing was submitted, so drop only our
        # own exact receipt.
        _ = delete_exact_discord_dedupe(store_key, receipt_json)
        :unavailable
    end
  end

  defp renew_expired_dedupe(
         store_key,
         %{receipt: receipt, receipt_json: receipt_json} = ref,
         state
       ) do
    expires_at_ms = receipt["inserted_at_ms"] + state.dedupe_ttl_ms

    case safe_discord_db(fn ->
           DB.transaction(fn conn ->
             case Sqlite.query_one(
                    conn,
                    "SELECT value_json FROM discord_dedupe WHERE dedupe_key = ?1",
                    [store_key]
                  ) do
               {:ok, [existing_json]} ->
                 case DB.decode_json(existing_json) do
                   {:ok, %{"inserted_at_ms" => inserted_at_ms}}
                   when is_integer(inserted_at_ms) ->
                     cond do
                       receipt["inserted_at_ms"] - inserted_at_ms <= state.dedupe_ttl_ms ->
                         :seen

                       true ->
                         case Sqlite.exec_changes(
                                conn,
                                """
                                UPDATE discord_dedupe
                                SET value_json = ?1, expires_at_ms = ?2
                                WHERE dedupe_key = ?3 AND value_json = ?4
                                """,
                                [receipt_json, expires_at_ms, store_key, existing_json]
                              ) do
                           {:ok, 1} -> {:new, ref}
                           _ -> :seen
                         end
                     end

                   _ ->
                     :seen
                 end

               {:ok, nil} ->
                 # Released after a retry-safe failure; claim again on redelivery.
                 :unavailable

               {:error, _reason} ->
                 :unavailable
             end
           end)
         end) do
      {:new, _} = claimed -> claimed
      :seen -> :seen
      _ -> :unavailable
    end
  end

  defp persistent_dedupe_key(inbound, key) do
    account_id = inbound.account_id || "default"
    encoded = key |> :erlang.term_to_binary() |> Base.url_encode64(padding: false)
    "#{@persistent_dedupe_scope}:#{account_id}:#{encoded}"
  end

  defp delete_exact_discord_dedupe(dedupe_key, receipt_json) do
    safe_discord_db(fn ->
      DB.exec(
        "DELETE FROM discord_dedupe WHERE dedupe_key = ?1 AND value_json = ?2",
        [dedupe_key, receipt_json]
      )
    end)
  end

  defp ensure_discord_dedupe_sweep do
    with pid when is_pid(pid) <- GenServer.whereis(DB) do
      cache_key = {:lemon_db_sweep, pid, :discord_dedupe_ttl}

      if safe_discord_cache_get(cache_key) != true do
        _ =
          DB.register_sweep(DB, :discord_dedupe_ttl, &DB.sweep_expired(&1, "discord_dedupe", &2))

        safe_discord_cache_put(cache_key, true)
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_discord_cache_get(key) do
    RuntimeCache.get(key)
  rescue
    ArgumentError -> nil
  end

  defp safe_discord_cache_put(key, value) do
    RuntimeCache.put(key, value)
  rescue
    ArgumentError -> :ok
  end

  defp safe_discord_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end

  defp coalesce_text(value, _existing, _key) when is_binary(value) and value != "", do: value
  defp coalesce_text(_value, existing, key), do: field(existing, key)

  defp field(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp field(_map, _key), do: nil

  defp should_persist_known_target?(existing, entry, now) do
    field_changed?(existing, entry, :channel_name) or
      field_changed?(existing, entry, :thread_name) or
      field_changed?(existing, entry, :peer_kind) or
      now - (field(existing, :updated_at_ms) || 0) >= @known_target_refresh_ms
  end

  defp field_changed?(existing, entry, key), do: field(existing, key) != Map.get(entry, key)
end
