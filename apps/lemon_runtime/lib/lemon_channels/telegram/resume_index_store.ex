defmodule LemonChannels.Telegram.ResumeIndexStore do
  @moduledoc """
  Typed wrapper for Telegram message-id resume/session index rows backed by
  `LemonRuntime.DB` (`telegram_message_links`).
  """

  alias LemonChannels.Telegram.StateStore
  alias LemonCore.{ResumeToken, Sqlite}
  alias LemonRuntime.DB

  @table "telegram_message_links"
  @resume_kind "resume"
  @session_kind "session"

  @spec put_resume(
          binary(),
          integer(),
          integer() | nil,
          integer(),
          ResumeToken.t() | map(),
          keyword()
        ) ::
          :ok | {:error, term()}
  def put_resume(account_id, chat_id, thread_id, message_id, resume, opts \\ [])
      when is_binary(account_id) and is_integer(chat_id) and is_integer(message_id) do
    msg_key = encode_msg_key(resume_key(account_id, chat_id, thread_id, message_id, opts))
    value_json = encode_resume(normalize_resume(resume))
    upsert_link(@resume_kind, msg_key, value_json)
  end

  @spec get_resume(binary(), integer(), integer() | nil, integer(), keyword()) ::
          ResumeToken.t() | map() | nil
  def get_resume(account_id, chat_id, thread_id, message_id, opts \\ [])
      when is_binary(account_id) and is_integer(chat_id) and is_integer(message_id) do
    generation = normalize_generation(Keyword.get(opts, :generation))

    case fetch_link(
           @resume_kind,
           encode_msg_key({account_id, chat_id, thread_id, generation, message_id})
         ) do
      {:ok, nil} when generation == 0 ->
        case fetch_link(
               @resume_kind,
               encode_msg_key({account_id, chat_id, thread_id, message_id})
             ) do
          {:ok, json} when is_binary(json) -> decode_resume(json)
          _ -> nil
        end

      {:ok, json} when is_binary(json) ->
        decode_resume(json)

      _ ->
        nil
    end
  end

  @spec put_session(binary(), integer(), integer() | nil, integer(), binary(), keyword()) ::
          :ok | {:error, term()}
  def put_session(account_id, chat_id, thread_id, message_id, session_key, opts \\ [])
      when is_binary(account_id) and is_integer(chat_id) and is_integer(message_id) and
             is_binary(session_key) do
    msg_key = encode_msg_key(resume_key(account_id, chat_id, thread_id, message_id, opts))
    upsert_link(@session_kind, msg_key, DB.encode_json!(session_key))
  end

  @spec get_session(binary(), integer(), integer() | nil, integer(), keyword()) :: binary() | nil
  def get_session(account_id, chat_id, thread_id, message_id, opts \\ [])
      when is_binary(account_id) and is_integer(chat_id) and is_integer(message_id) do
    generation = normalize_generation(Keyword.get(opts, :generation))

    case fetch_link(
           @session_kind,
           encode_msg_key({account_id, chat_id, thread_id, generation, message_id})
         ) do
      {:ok, nil} when generation == 0 ->
        case fetch_link(
               @session_kind,
               encode_msg_key({account_id, chat_id, thread_id, message_id})
             ) do
          {:ok, json} when is_binary(json) -> decode_session(json)
          _ -> nil
        end

      {:ok, json} when is_binary(json) ->
        decode_session(json)

      _ ->
        nil
    end
  end

  @doc false
  def put_legacy_resume(account_id, chat_id, thread_id, message_id, resume) do
    msg_key = encode_msg_key({account_id, chat_id, thread_id, message_id})
    upsert_link(@resume_kind, msg_key, encode_resume(normalize_resume(resume)))
  end

  @doc false
  def put_legacy_session(account_id, chat_id, thread_id, message_id, session_key) do
    msg_key = encode_msg_key({account_id, chat_id, thread_id, message_id})
    upsert_link(@session_kind, msg_key, DB.encode_json!(session_key))
  end

  @spec delete_thread(binary(), integer(), integer() | nil, keyword()) :: :ok
  def delete_thread(account_id, chat_id, thread_id, opts \\ [])
      when is_binary(account_id) and is_integer(chat_id) do
    max_generation =
      case Keyword.get(opts, :generation, :all) do
        :all -> :all
        value -> normalize_generation(value)
      end

    _ =
      safe_db(fn ->
        DB.transaction(fn conn ->
          case Sqlite.query_all(conn, "SELECT link_kind, msg_key FROM #{@table}") do
            {:ok, rows} ->
              Enum.each(rows, fn [link_kind, msg_key] ->
                if matches_thread?(
                     decode_msg_key(msg_key),
                     account_id,
                     chat_id,
                     thread_id,
                     max_generation
                   ) do
                  _ =
                    Sqlite.exec(
                      conn,
                      "DELETE FROM #{@table} WHERE link_kind = ?1 AND msg_key = ?2",
                      [link_kind, msg_key]
                    )
                end
              end)

              :ok

            {:error, reason} ->
              {:error, reason}
          end
        end)
      end)

    :ok
  end

  @doc """
  Strictly read the message-index rows of one session: every message mapped to
  `session_key` and the resume rows of those messages.
  """
  @spec fetch_session_rows(binary()) :: {:ok, [tuple()]} | {:error, :store_unavailable}
  def fetch_session_rows(session_key) when is_binary(session_key) do
    case safe_db(fn ->
           DB.query_all("SELECT link_kind, msg_key, value_json, updated_at_ms FROM #{@table}")
         end) do
      {:ok, rows} ->
        session_rows =
          for [@session_kind, msg_key, value_json, updated_at_ms] <- rows,
              decode_session(value_json) == session_key,
              do: {@session_kind, msg_key, value_json, updated_at_ms}

        keys = for {_, msg_key, _, _} <- session_rows, into: MapSet.new(), do: msg_key

        resume_rows =
          for [@resume_kind, msg_key, value_json, updated_at_ms] <- rows,
              MapSet.member?(keys, msg_key),
              do: {@resume_kind, msg_key, value_json, updated_at_ms}

        {:ok, session_rows ++ resume_rows}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @doc false
  def delete_session_rows(rows) when is_list(rows) do
    safe_db(fn ->
      DB.transaction(fn conn ->
        Enum.reduce_while(rows, :ok, fn {link_kind, msg_key, _value_json, _updated_at_ms}, :ok ->
          case Sqlite.exec(
                 conn,
                 "DELETE FROM #{@table} WHERE link_kind = ?1 AND msg_key = ?2",
                 [link_kind, msg_key]
               ) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
      end)
    end)
  end

  @doc false
  def verify_session_rows_deleted(session_key, rows)
      when is_binary(session_key) and is_list(rows) do
    case fetch_session_rows(session_key) do
      {:ok, []} ->
        Enum.reduce_while(rows, :ok, fn {link_kind, msg_key, _value_json, _updated_at_ms}, :ok ->
          case fetch_link(link_kind, msg_key) do
            {:ok, nil} -> {:cont, :ok}
            {:ok, _remaining} -> {:halt, {:error, :rows_remain}}
            {:error, _} -> {:halt, {:error, :store_unavailable}}
          end
        end)

      {:ok, _remaining} ->
        {:error, :rows_remain}

      error ->
        error
    end
  end

  @doc false
  def restore_session_rows(rows) when is_list(rows) do
    safe_db(fn ->
      DB.transaction(fn conn ->
        Enum.reduce_while(rows, :ok, fn {link_kind, msg_key, value_json, updated_at_ms}, :ok ->
          case Sqlite.exec(
                 conn,
                 """
                 INSERT INTO #{@table} (link_kind, msg_key, value_json, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(link_kind, msg_key) DO UPDATE SET
                   value_json = excluded.value_json,
                   updated_at_ms = excluded.updated_at_ms
                 """,
                 [link_kind, msg_key, value_json, updated_at_ms]
               ) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
      end)
    end)
  end

  defp upsert_link(link_kind, msg_key, value_json) do
    now = System.system_time(:millisecond)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO #{@table} (link_kind, msg_key, value_json, updated_at_ms)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(link_kind, msg_key) DO UPDATE SET
          value_json = excluded.value_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [link_kind, msg_key, value_json, now]
      )
    end)
  end

  defp fetch_link(link_kind, msg_key) do
    case safe_db(fn ->
           DB.query_one(
             "SELECT value_json FROM #{@table} WHERE link_kind = ?1 AND msg_key = ?2",
             [link_kind, msg_key]
           )
         end) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> {:ok, json}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp matches_thread?(
         [acc, cid, tid, generation, _message_id],
         account_id,
         chat_id,
         thread_id,
         max_generation
       )
       when acc == account_id and cid == chat_id and tid == thread_id do
    generation_match?(generation, max_generation)
  end

  defp matches_thread?(
         [acc, cid, tid, _message_id],
         account_id,
         chat_id,
         thread_id,
         max_generation
       )
       when acc == account_id and cid == chat_id and tid == thread_id do
    generation_match?(0, max_generation)
  end

  defp matches_thread?(_, _, _, _, _), do: false

  defp encode_msg_key(tuple) when is_tuple(tuple), do: DB.encode_json!(Tuple.to_list(tuple))

  defp decode_msg_key(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, list} when is_list(list) -> list
      _ -> nil
    end
  end

  defp encode_resume(%ResumeToken{engine: engine, value: value}) do
    DB.encode_json!(%{"__type__" => "resume_token", "engine" => engine, "value" => value})
  end

  defp encode_resume(other), do: DB.encode_json!(other)

  defp decode_resume(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, %{"__type__" => "resume_token", "engine" => engine, "value" => value}} ->
        %ResumeToken{engine: engine, value: value}

      {:ok, other} ->
        other

      {:error, _} ->
        nil
    end
  end

  defp decode_session(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, session_key} when is_binary(session_key) -> session_key
      _ -> nil
    end
  end

  defp normalize_resume(%ResumeToken{} = resume), do: resume

  defp normalize_resume(%{engine: engine, value: value})
       when is_binary(engine) and is_binary(value) do
    %ResumeToken{engine: engine, value: value}
  end

  defp normalize_resume(%{"engine" => engine, "value" => value})
       when is_binary(engine) and is_binary(value) do
    %ResumeToken{engine: engine, value: value}
  end

  defp normalize_resume(other), do: other

  defp resume_key(account_id, chat_id, thread_id, message_id, opts) do
    generation =
      opts
      |> Keyword.get(:generation, current_generation(account_id, chat_id, thread_id))
      |> normalize_generation()

    {account_id, chat_id, thread_id, generation, message_id}
  end

  defp current_generation(account_id, chat_id, thread_id) do
    StateStore.get_thread_generation({account_id, chat_id, thread_id}) |> normalize_generation()
  end

  defp generation_match?(_generation, :all), do: true

  defp generation_match?(generation, max_generation) when is_integer(max_generation) do
    normalize_generation(generation) <= max_generation
  end

  defp generation_match?(_generation, _max_generation), do: false

  defp normalize_generation(generation) when is_integer(generation) and generation >= 0,
    do: generation

  defp normalize_generation(generation) when is_binary(generation) do
    case Integer.parse(generation) do
      {value, _} when value >= 0 -> value
      _ -> 0
    end
  end

  defp normalize_generation(%{generation: generation}), do: normalize_generation(generation)
  defp normalize_generation(%{"generation" => generation}), do: normalize_generation(generation)
  defp normalize_generation(_generation), do: 0

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
