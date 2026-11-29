defmodule LemonChannels.Pairing do
  @moduledoc """
  Owner-approved, single-use channel pairing requests.

  Only SHA-256 code digests are persisted in `channel_pairing_requests`.
  Plaintext codes live in memory until expiry so a sender can receive the same
  request again after ten minutes. After a runtime restart an existing request
  remains approvable, but cannot be re-displayed; it expires after one hour.
  Approval is deliberately absent here: the local operator CLI consumes a code,
  persists the chat in the canonical gateway allowlist, and then calls
  `allow/2` so the running transport authorizes the sender on its next inbound
  update without a restart. `revoke/2` is the live counterpart for removal.
  Transports read the persisted gateway policy whenever they (re)start, so a
  supervised restart after approval or revocation keeps the change; `allow/2`
  and `revoke/2` only make the running process agree with that persisted policy
  immediately, and never widen it beyond the one chat named.
  """
  use GenServer

  alias LemonCore.{Redact, RuntimeCache, Sqlite}
  alias LemonRuntime.DB

  @table "channel_pairing_requests"
  @sweep_id :channel_pairing_requests_ttl
  @alphabet "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
  @ttl_ms :timer.hours(1)
  @live_timeout_ms 15_000
  @reply_interval_ms :timer.minutes(10)
  @sweep_ms :timer.minutes(5)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Registers the periodic SQL TTL sweep for `channel_pairing_requests`."
  @spec register_sweeps(DB.server()) :: :ok
  def register_sweeps(db \\ DB), do: ensure_sweep(db)

  @doc "Mint or reuse a sender's request; `:pending` means no reply is due."
  def request(platform, chat_id, user_id, display_name, opts \\ []) do
    GenServer.call(
      server(opts),
      {:request, platform, to_string(chat_id), to_string(user_id), display_name}
    )
  end

  @doc "List redacted pending requests, never codes or code digests."
  def list(opts \\ []), do: GenServer.call(server(opts), :list)

  @doc "Atomically consume a code for its platform; expired codes fail closed."
  def consume(platform, code, opts \\ []) do
    GenServer.call(server(opts), {:consume, platform, code})
  end

  @doc """
  Add `chat_id` to the running transport's allowlist for `platform`.

  Returns `:ok` once the transport state is updated, `:not_running` when the
  platform transport is not started (its configured allowlist applies when it
  does), or `{:error, :unavailable}` when the live update could not be applied.
  """
  @spec allow(String.t(), integer()) :: :ok | :not_running | {:error, :unavailable}
  def allow(platform, chat_id) when is_integer(chat_id), do: update_live(platform, chat_id, :add)

  @doc """
  Remove `chat_id` from the running transport's allowlist for `platform`.

  Same return values as `allow/2`. A transport left with no allowed chats is
  unpaired and rejects every sender unless `allow_all_chats` was explicitly set.
  """
  @spec revoke(String.t(), integer()) :: :ok | :not_running | {:error, :unavailable}
  def revoke(platform, chat_id) when is_integer(chat_id),
    do: update_live(platform, chat_id, :remove)

  @doc "Return a pairing reply only for a human DM, never a group or bot."
  def reply(platform, %{peer: %{kind: :dm}, sender: %{id: id} = sender} = inbound)
      when is_binary(id) and id != "" do
    if sender[:bot] == true do
      :ignore
    else
      case request(platform, inbound.peer.id, id, sender[:display_name] || sender[:username]) do
        {:ok, code} ->
          {:ok,
           "Pairing code: #{code}\nAsk the owner to run `lemon pairing approve #{platform} #{code}`. This code expires in one hour."}

        _ ->
          :ignore
      end
    end
  catch
    :exit, _ -> :ignore
  end

  def reply(_platform, _inbound), do: :ignore

  @impl true
  def init(opts) do
    db = Keyword.get(opts, :db, Keyword.get(opts, :store, DB))
    ensure_sweep(db)
    schedule_sweep()

    {:ok,
     %{
       store: db,
       clock: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end),
       pairing_codes: %{}
     }}
  end

  @impl true
  def handle_call({:request, platform, chat_id, user_id, name}, _from, state) do
    now = state.clock.()

    with :ok <- validate_platform(platform),
         true <- chat_id != "" and user_id != "",
         {:ok, rows, state} <- pending(state, now) do
      existing =
        Enum.find(rows, fn {_key, row} ->
          row.platform == platform and row.chat_id == chat_id and row.user_id == user_id
        end)

      {result, state} =
        request_reply(existing, rows, platform, chat_id, user_id, name, now, state)

      {:reply, result, state}
    else
      false -> {:reply, {:error, :invalid_sender}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call(:list, _from, state) do
    now = state.clock.()

    case pending(state, now) do
      {:ok, rows, state} ->
        requests =
          Enum.map(rows, fn {_key, row} ->
            %{
              platform: row.platform,
              masked_chat_id: mask(row.chat_id),
              display_name: row.display_name,
              created_at: row.created_at,
              age_ms: max(now - row.created_at, 0)
            }
          end)

        {:reply, {:ok, Enum.sort_by(requests, & &1.created_at)}, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:consume, platform, code}, _from, state) do
    with :ok <- validate_platform(platform),
         true <- is_binary(code) and Regex.match?(~r/^[A-HJ-NP-Z2-9]{8}$/, code) do
      key = digest(platform, code)

      result =
        case take_row(state.store, key) do
          {:ok, %{expires_at: expires_at} = row} ->
            if expires_at > state.clock.(),
              do: {:ok, Map.drop(row, [:code_hash, :last_reply_at])},
              else: {:error, :not_found}

          {:ok, nil} ->
            {:error, :not_found}

          {:error, _} ->
            {:error, :store_unavailable}
        end

      {:reply, result, %{state | pairing_codes: Map.delete(state.pairing_codes, key)}}
    else
      _ -> {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    schedule_sweep()

    case pending(state, state.clock.()) do
      {:ok, _rows, state} -> {:noreply, state}
      {:error, _} -> {:noreply, state}
    end
  end

  @impl true
  def format_status(status),
    do: Map.merge(status, %{state: Redact.map(status.state), message: :redacted, log: []})

  defp request_reply({key, row}, _rows, _platform, _chat, _user, _name, now, state) do
    updated = %{row | last_reply_at: now}

    with true <- now - row.last_reply_at >= @reply_interval_ms,
         code when is_binary(code) <- state.pairing_codes[key],
         :ok <- put_row(state.store, key, updated) do
      {{:ok, code}, state}
    else
      _ -> {:pending, state}
    end
  end

  defp request_reply(nil, rows, platform, chat, user, name, now, state) do
    if Enum.count(rows, fn {_key, row} -> row.platform == platform end) >= 3 do
      {{:error, :too_many_pending}, state}
    else
      code =
        for <<byte <- :crypto.strong_rand_bytes(8)>>,
          into: "",
          do: <<:binary.at(@alphabet, rem(byte, 32))>>

      key = digest(platform, code)

      row = %{
        platform: platform,
        chat_id: chat,
        user_id: user,
        display_name: safe_name(name),
        created_at: now,
        expires_at: now + @ttl_ms,
        last_reply_at: now,
        code_hash: key
      }

      case put_new_row(state.store, key, row) do
        :ok -> {{:ok, code}, %{state | pairing_codes: Map.put(state.pairing_codes, key, code)}}
        {:error, _} -> {{:error, :store_unavailable}, state}
      end
    end
  end

  defp pending(state, now) do
    case safe_db(fn ->
           DB.transaction(state.store, fn conn ->
             with :ok <-
                    Sqlite.exec(
                      conn,
                      "DELETE FROM #{@table} WHERE expires_at_ms <= ?1",
                      [now]
                    ),
                  {:ok, rows} <-
                    Sqlite.query_all(
                      conn,
                      "SELECT request_key, request_json FROM #{@table} WHERE expires_at_ms > ?1",
                      [now]
                    ) do
               decoded =
                 Enum.flat_map(rows, fn [key, json] ->
                   case decode_row(json) do
                     {:ok, row} when row.expires_at > now -> [{key, row}]
                     _ -> []
                   end
                 end)

               {:ok, decoded}
             end
           end)
         end) do
      {:ok, rows} ->
        {:ok, rows,
         %{state | pairing_codes: Map.take(state.pairing_codes, Enum.map(rows, &elem(&1, 0)))}}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  defp take_row(db, key) do
    safe_db(fn ->
      DB.transaction(db, fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT request_json FROM #{@table} WHERE request_key = ?1",
               [key]
             ) do
          {:ok, nil} ->
            {:ok, nil}

          {:ok, [json]} ->
            with :ok <- Sqlite.exec(conn, "DELETE FROM #{@table} WHERE request_key = ?1", [key]) do
              case decode_row(json) do
                {:ok, row} -> {:ok, row}
                :error -> {:ok, nil}
              end
            end

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  defp put_new_row(db, key, row) do
    case safe_db(fn ->
           DB.exec_changes(
             db,
             """
             INSERT OR IGNORE INTO #{@table} (request_key, request_json, version, expires_at_ms)
             VALUES (?1, ?2, 1, ?3)
             """,
             [key, encode_row(row), row.expires_at]
           )
         end) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :exists}
      {:error, reason} -> {:error, reason}
    end
  end

  defp put_row(db, key, row) do
    safe_db(fn ->
      DB.exec(
        db,
        """
        INSERT INTO #{@table} (request_key, request_json, version, expires_at_ms)
        VALUES (?1, ?2, 1, ?3)
        ON CONFLICT(request_key) DO UPDATE SET
          request_json = excluded.request_json,
          version = #{@table}.version + 1,
          expires_at_ms = excluded.expires_at_ms
        """,
        [key, encode_row(row), row.expires_at]
      )
    end)
  end

  @doc false
  def list_rows(db \\ DB) do
    case safe_db(fn ->
           DB.query_all(db, "SELECT request_key, request_json FROM #{@table}", [])
         end) do
      {:ok, rows} ->
        Enum.flat_map(rows, fn [key, json] ->
          case decode_row(json) do
            {:ok, row} -> [{key, row}]
            :error -> []
          end
        end)

      _ ->
        []
    end
  end

  @doc false
  def put_row_for_test(db \\ DB, key, row), do: put_row(db, key, row)

  defp encode_row(row) do
    DB.encode_json!(%{
      "platform" => row.platform,
      "chat_id" => row.chat_id,
      "user_id" => row.user_id,
      "display_name" => row.display_name,
      "created_at" => row.created_at,
      "expires_at" => row.expires_at,
      "last_reply_at" => row.last_reply_at,
      "code_hash" => row.code_hash
    })
  end

  defp decode_row(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok,
       %{
         "platform" => platform,
         "chat_id" => chat_id,
         "user_id" => user_id,
         "display_name" => display_name,
         "created_at" => created_at,
         "expires_at" => expires_at,
         "last_reply_at" => last_reply_at,
         "code_hash" => code_hash
       }} ->
        {:ok,
         %{
           platform: platform,
           chat_id: chat_id,
           user_id: user_id,
           display_name: display_name,
           created_at: created_at,
           expires_at: expires_at,
           last_reply_at: last_reply_at,
           code_hash: code_hash
         }}

      _ ->
        :error
    end
  end

  defp update_live(platform, chat_id, op) do
    with :ok <- validate_platform(platform),
         name = transport(platform),
         pid when is_pid(pid) <- Process.whereis(name) do
      GenServer.call(pid, {:update_allowlist, op, chat_id}, @live_timeout_ms)
    else
      nil -> :not_running
      {:error, _} -> {:error, :unavailable}
    end
  catch
    :exit, {:noproc, _} -> :not_running
    :exit, _ -> {:error, :unavailable}
  end

  defp transport("telegram"), do: LemonChannels.Adapters.Telegram.Transport
  defp transport("discord"), do: LemonChannels.Adapters.Discord.Transport

  @doc false
  # Transport-side allowlist update. Telegram keeps a list and Discord a MapSet;
  # both treat an emptied allowlist as deny-all (nil means "not configured").
  def put_allowlist("telegram", state, chat_id, :add),
    do: Map.update(state, :allowed_chat_ids, [chat_id], &Enum.uniq((&1 || []) ++ [chat_id]))

  def put_allowlist("telegram", state, chat_id, :remove),
    do: Map.update(state, :allowed_chat_ids, nil, &(&1 && List.delete(&1, chat_id)))

  def put_allowlist("discord", state, chat_id, :add),
    do:
      Map.update(
        state,
        :allowed_channel_ids,
        MapSet.new([chat_id]),
        &MapSet.put(&1 || MapSet.new(), chat_id)
      )

  def put_allowlist("discord", state, chat_id, :remove),
    do: Map.update(state, :allowed_channel_ids, nil, &(&1 && MapSet.delete(&1, chat_id)))

  defp digest(platform, code),
    do: :crypto.hash(:sha256, platform <> ":" <> code) |> Base.encode16(case: :lower)

  defp validate_platform(platform) when platform in ["telegram", "discord"], do: :ok
  defp validate_platform(_platform), do: {:error, :invalid_platform}
  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)
  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
  defp mask(id), do: "***" <> String.slice(id, -4, 4)

  defp safe_name(name) when is_binary(name),
    do: name |> Redact.text() |> String.replace(~r/[[:cntrl:]]/u, " ") |> String.slice(0, 80)

  defp safe_name(_name), do: "Unknown"

  defp ensure_sweep(db) do
    with pid when is_pid(pid) <- GenServer.whereis(db) do
      cache_key = {:lemon_db_sweep, pid, @sweep_id}

      if safe_cache_get(cache_key) != true do
        _ = DB.register_sweep(db, @sweep_id, &DB.sweep_expired(&1, @table, &2))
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
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
