defmodule LemonChannels.Adapters.Email.ThreadStore do
  @moduledoc """
  Per-thread state for the email adapter: which thread a message id belongs to,
  and what a reply on that thread needs in order to thread correctly.

  ## Storage

  Two `LemonRuntime.DB` tables:

    * `email_message_threads` — scoped `{inbox, sender, message_id} => thread_id`
    * `email_thread_states` — scoped `{inbox, sender, thread_id} => %{"references" => […], "subject" => …}`

  Every operation degrades to a no-op when no database is running or no scope is
  known: reads answer `nil`/`%{}` and writes answer without raising, so an
  adapter in a runtime with no database behaves exactly like the stateless one
  rather than failing to accept mail.
  """

  alias LemonChannels.Adapters.Email.MessageId
  alias LemonRuntime.DB

  @type scope :: {inbox :: binary(), sender :: binary()}

  @doc """
  The ownership scope for an inbox and a sender address, or `nil` when either
  is missing. Both are trimmed and lowercased.
  """
  @spec scope(term(), term()) :: scope() | nil
  def scope(inbox, sender) when is_binary(inbox) and is_binary(sender) do
    case {normalize_owner(inbox), normalize_owner(sender)} do
      {"", _sender} -> nil
      {_inbox, ""} -> nil
      scope -> scope
    end
  end

  def scope(_inbox, _sender), do: nil

  @doc """
  The thread id for a parsed message within `scope`.

  Returns the thread of the first ancestor known *in this scope* — nearest
  first, since the immediate parent is the strongest evidence — and otherwise
  `fallback`, which is the caller's stateless computation.
  """
  @spec resolve(map(), binary(), scope() | nil) :: binary()
  def resolve(parsed, fallback, scope) when is_binary(fallback) do
    candidates =
      [parsed[:message_id], parsed[:in_reply_to] | Enum.reverse(parsed[:references] || [])]
      |> Enum.reject(&is_nil/1)

    Enum.find_value(candidates, fallback, &thread_of(scope, &1))
  end

  @doc """
  Records an inbound message against `thread_id` in `scope` and returns the
  thread's state.

  The returned map is authoritative for the send that follows even when the
  database is unavailable, since it is computed before being written.
  """
  @spec record_inbound(map(), binary(), scope() | nil) :: map()
  def record_inbound(parsed, thread_id, scope) when is_binary(thread_id) do
    existing = state(scope, thread_id)
    now = System.system_time(:millisecond)

    references =
      MessageId.merge([
        existing["references"],
        parsed[:references],
        [parsed[:in_reply_to]],
        [parsed[:message_id]]
      ])

    state = %{
      "thread_id" => thread_id,
      "references" => references,
      "last_message_id" => parsed[:message_id] || existing["last_message_id"],
      "subject" => parsed[:subject] || existing["subject"],
      "recipient" => List.first(parsed[:to] || []) || existing["recipient"],
      "sender" => parsed[:from] || existing["sender"],
      "updated_at_ms" => now
    }

    _ = put_message_thread(scope, parsed[:message_id], thread_id, now)
    _ = put_thread_state(scope, thread_id, state, now)

    state
  end

  @doc """
  Records a message this adapter sent in `scope`, so the reply to it resolves
  to the same thread and the chain keeps growing.
  """
  @spec record_outbound(scope() | nil, binary() | nil, binary(), [binary()]) :: :ok
  def record_outbound(scope, thread_id, message_id, references)
      when is_binary(thread_id) and is_binary(message_id) do
    existing = state(scope, thread_id)
    now = System.system_time(:millisecond)

    _ = put_message_thread(scope, message_id, thread_id, now)

    _ =
      put_thread_state(
        scope,
        thread_id,
        %{
          "thread_id" => thread_id,
          "references" => MessageId.merge([existing["references"], references, [message_id]]),
          "last_message_id" => message_id,
          "subject" => existing["subject"],
          "recipient" => existing["recipient"],
          "sender" => existing["sender"],
          "updated_at_ms" => now
        },
        now
      )

    :ok
  end

  def record_outbound(_scope, _thread_id, _message_id, _references), do: :ok

  @doc """
  The stored state for a thread in `scope`, string-keyed, or `%{}` when there
  is none (including when `scope` is `nil`).
  """
  @spec state(scope() | nil, binary() | nil) :: map()
  def state({inbox, sender}, thread_id) when is_binary(thread_id) do
    case safe_query_one(
           "SELECT state_json FROM email_thread_states WHERE thread_id = ?1",
           [scoped_key(inbox, sender, thread_id)]
         ) do
      {:ok, [json]} ->
        case DB.decode_json(json) do
          {:ok, %{} = stored} -> normalize_keys(stored)
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  def state(_scope, _thread_id), do: %{}

  defp thread_of({inbox, sender}, message_id) when is_binary(message_id) do
    case safe_query_one(
           "SELECT thread_id FROM email_message_threads WHERE message_id = ?1",
           [scoped_key(inbox, sender, message_id)]
         ) do
      {:ok, [thread_id]} when is_binary(thread_id) and thread_id != "" -> thread_id
      _ -> nil
    end
  end

  defp thread_of(_scope, _message_id), do: nil

  defp put_message_thread({inbox, sender}, message_id, thread_id, now)
       when is_binary(message_id) and is_binary(thread_id) do
    safe_exec(
      """
      INSERT INTO email_message_threads (message_id, thread_id, updated_at_ms)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(message_id) DO UPDATE SET
        thread_id = excluded.thread_id,
        updated_at_ms = excluded.updated_at_ms
      """,
      [scoped_key(inbox, sender, message_id), thread_id, now]
    )
  end

  defp put_message_thread(_scope, _message_id, _thread_id, _now), do: :ok

  defp put_thread_state({inbox, sender}, thread_id, state, now) do
    safe_exec(
      """
      INSERT INTO email_thread_states (thread_id, state_json, updated_at_ms)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(thread_id) DO UPDATE SET
        state_json = excluded.state_json,
        updated_at_ms = excluded.updated_at_ms
      """,
      [scoped_key(inbox, sender, thread_id), DB.encode_json!(state), now]
    )
  end

  defp put_thread_state(_scope, _thread_id, _state, _now), do: :ok

  defp scoped_key(inbox, sender, id), do: DB.encode_json!([inbox, sender, id])

  defp normalize_owner(value), do: value |> String.trim() |> String.downcase()

  defp normalize_keys(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      pair -> pair
    end)
  end

  defp safe_query_one(sql, params) do
    DB.query_one(sql, params)
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp safe_exec(sql, params) do
    DB.exec(sql, params)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
