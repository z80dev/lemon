defmodule LemonSkills.A2AStore do
  @moduledoc """
  Typed persistent storage for A2A peer contexts, tasks, and messages backed by
  `LemonRuntime.DB`.

  Remote context identifiers are never used as Lemon session keys. Callers
  store an independently-derived private session key in the context record.

  Outbound contexts, their default pointers and outbound task records belong to
  one `{agent_id, session_key}` owner. Owned reads return `nil` for any record
  created for another owner, and for legacy records that predate ownership.
  """

  alias LemonCore.{Id, Sqlite}
  alias LemonRuntime.DB

  @max_list 1_000

  @type direction :: :inbound | :outbound
  @type owner :: {agent_id :: binary(), session_key :: binary()}

  defguardp owner?(agent_id, session_key)
            when is_binary(agent_id) and agent_id != "" and is_binary(session_key) and
                   session_key != ""

  @spec create_context(direction(), binary(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_context(direction, peer_id, attrs \\ %{}, opts \\ [])
      when direction in [:inbound, :outbound] and is_binary(peer_id) and is_map(attrs) do
    context_id = Map.get(attrs, :context_id) || Map.get(attrs, "context_id") || Id.uuid7()
    now = now_ms()
    agent_id = Map.get(attrs, :agent_id) || Map.get(attrs, "agent_id") || "default"
    session_key = Map.get(attrs, :session_key) || Map.get(attrs, "session_key")
    turn_count = Map.get(attrs, :turn_count) || Map.get(attrs, "turn_count") || 0

    context = %{
      id: context_id,
      direction: direction,
      peer_id: peer_id,
      session_key: session_key,
      agent_id: agent_id,
      turn_count: turn_count,
      created_at_ms: now,
      updated_at_ms: now
    }

    db = db(opts)
    dir_str = direction_to_string(direction)

    case safe_db(fn ->
           DB.exec_changes(
             db,
             """
             INSERT OR IGNORE INTO a2a_contexts
               (direction, peer_id, context_id, agent_id, session_key, turn_count, context_json, version, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1, ?8)
             """,
             [
               dir_str,
               peer_id,
               context_id,
               agent_id,
               session_key,
               turn_count,
               encode_context(context),
               now
             ]
           )
         end) do
      {:ok, 1} -> {:ok, context}
      {:ok, 0} -> {:ok, get_context(direction, peer_id, context_id, opts)}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec get_context(direction(), binary(), binary(), keyword()) :: map() | nil
  def get_context(direction, peer_id, context_id, opts \\ []) do
    case safe_db(fn ->
           DB.query_one(
             db(opts),
             """
             SELECT context_json FROM a2a_contexts
             WHERE direction = ?1 AND peer_id = ?2 AND context_id = ?3
             """,
             [direction_to_string(direction), peer_id, context_id]
           )
         end) do
      {:ok, [json]} -> decode_context(json)
      _ -> nil
    end
  end

  @spec ensure_context(direction(), binary(), binary(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def ensure_context(direction, peer_id, context_id, attrs \\ %{}, opts \\ []) do
    case get_context(direction, peer_id, context_id, opts) do
      nil -> create_context(direction, peer_id, Map.put(attrs, :context_id, context_id), opts)
      context -> {:ok, context}
    end
  end

  @doc """
  Creates a fresh outbound context owned by `owner` and selects it as that
  owner's default conversation with `peer_id`.
  """
  @spec new_owned_context(binary(), owner(), keyword()) :: {:ok, map()} | {:error, term()}
  def new_owned_context(peer_id, {agent_id, session_key}, opts \\ [])
      when is_binary(peer_id) and owner?(agent_id, session_key) do
    attrs = %{agent_id: agent_id, session_key: session_key}
    now = now_ms()

    with {:ok, %{agent_id: ^agent_id, session_key: ^session_key} = context} <-
           create_context(:outbound, peer_id, attrs, opts),
         :ok <-
           safe_db(fn ->
             DB.exec(
               db(opts),
               """
               INSERT INTO a2a_session_default_contexts (peer_id, agent_id, session_key, context_id, updated_at_ms)
               VALUES (?1, ?2, ?3, ?4, ?5)
               ON CONFLICT(peer_id, agent_id, session_key) DO UPDATE SET
                 context_id = excluded.context_id,
                 updated_at_ms = excluded.updated_at_ms
               """,
               [peer_id, agent_id, session_key, context.id, now]
             )
           end) do
      {:ok, context}
    else
      {:ok, _foreign} -> {:error, :foreign_context}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns an outbound context only when it was created for `owner`."
  @spec owned_context(binary(), owner(), binary(), keyword()) :: map() | nil
  def owned_context(peer_id, {agent_id, session_key}, context_id, opts \\ [])
      when is_binary(peer_id) and owner?(agent_id, session_key) and is_binary(context_id) do
    case get_context(:outbound, peer_id, context_id, opts) do
      %{agent_id: ^agent_id, session_key: ^session_key} = context -> context
      _ -> nil
    end
  end

  @doc "Returns `owner`'s default outbound context with `peer_id`, if any."
  @spec default_context(binary(), owner(), keyword()) :: map() | nil
  def default_context(peer_id, {agent_id, session_key} = owner, opts \\ [])
      when is_binary(peer_id) and owner?(agent_id, session_key) do
    case safe_db(fn ->
           DB.query_one(
             db(opts),
             """
             SELECT context_id FROM a2a_session_default_contexts
             WHERE peer_id = ?1 AND agent_id = ?2 AND session_key = ?3
             """,
             [peer_id, agent_id, session_key]
           )
         end) do
      {:ok, [context_id]} when is_binary(context_id) ->
        owned_context(peer_id, owner, context_id, opts)

      _ ->
        nil
    end
  end

  @spec increment_turn(direction(), binary(), binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def increment_turn(direction, peer_id, context_id, opts \\ []) do
    dir_str = direction_to_string(direction)

    safe_db(fn ->
      DB.transaction(db(opts), fn conn ->
        case Sqlite.query_one(
               conn,
               """
               SELECT context_json FROM a2a_contexts
               WHERE direction = ?1 AND peer_id = ?2 AND context_id = ?3
               """,
               [dir_str, peer_id, context_id]
             ) do
          {:ok, nil} ->
            {:error, :not_found}

          {:ok, [json]} ->
            current = decode_context(json)
            now = now_ms()
            replacement = %{current | turn_count: current.turn_count + 1, updated_at_ms: now}

            case Sqlite.exec(
                   conn,
                   """
                   UPDATE a2a_contexts
                   SET turn_count = ?1, context_json = ?2, version = version + 1, updated_at_ms = ?3
                   WHERE direction = ?4 AND peer_id = ?5 AND context_id = ?6
                   """,
                   [
                     replacement.turn_count,
                     encode_context(replacement),
                     now,
                     dir_str,
                     peer_id,
                     context_id
                   ]
                 ) do
              :ok -> {:ok, replacement}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  @doc """
  Stores an inbound task. The inbound task surface never returns outbound
  tasks (`put_owned_task/3`).
  """
  @spec put_task(map(), keyword()) :: :ok | {:error, term()}
  def put_task(task, opts \\ []) when is_map(task) do
    case normalize_task(task) do
      %{direction: :inbound, id: id} = record when is_binary(id) ->
        safe_db(fn ->
          DB.exec(
            db(opts),
            """
            INSERT INTO a2a_tasks
              (task_id, direction, peer_id, owner_agent_id, owner_session_key, task_json, version, updated_at_ms)
            VALUES (?1, 'inbound', ?2, NULL, NULL, ?3, 1, ?4)
            ON CONFLICT(task_id) DO UPDATE SET
              direction = 'inbound',
              peer_id = excluded.peer_id,
              owner_agent_id = NULL,
              owner_session_key = NULL,
              task_json = excluded.task_json,
              version = a2a_tasks.version + 1,
              updated_at_ms = excluded.updated_at_ms
            """,
            [id, record.peer_id || "", encode_task(record), record.updated_at_ms]
          )
        end)

      _ ->
        {:error, :invalid_task}
    end
  end

  @doc """
  Returns an inbound task. Outbound records are never returned, so no inbound
  lookup, list, subscription or cancel sees them.
  """
  @spec get_task(binary(), keyword()) :: map() | nil
  def get_task(task_id, opts \\ []) do
    case fetch_task(task_id, opts) do
      {:ok, task} -> task
      {:error, _reason} -> nil
    end
  end

  @doc """
  Like `get_task/2`, but an unreadable store is `{:error, :store_unavailable}`
  rather than an unknown task. Peer-facing reads use this.
  """
  @spec fetch_task(binary(), keyword()) :: {:ok, map() | nil} | {:error, :store_unavailable}
  def fetch_task(task_id, opts \\ []), do: inbound_task(db(opts), task_id)

  @spec update_task(binary(), (map() -> map()), keyword()) :: {:ok, map()} | {:error, term()}
  def update_task(task_id, fun, opts \\ []) when is_function(fun, 1) do
    safe_db(fn ->
      DB.transaction(db(opts), fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT task_json FROM a2a_tasks WHERE task_id = ?1 AND direction = 'inbound'",
               [task_id]
             ) do
          {:ok, nil} ->
            {:error, :not_found}

          {:ok, [json]} ->
            current = decode_task(json)

            if current && current.direction == :inbound do
              now = now_ms()

              replacement =
                current
                |> fun.()
                |> Map.merge(%{direction: :inbound, updated_at_ms: now})

              case Sqlite.exec(
                     conn,
                     """
                     UPDATE a2a_tasks
                     SET peer_id = ?1, task_json = ?2, version = version + 1, updated_at_ms = ?3
                     WHERE task_id = ?4 AND direction = 'inbound'
                     """,
                     [replacement.peer_id || "", encode_task(replacement), now, task_id]
                   ) do
                :ok -> {:ok, replacement}
                {:error, reason} -> {:error, reason}
              end
            else
              {:error, :not_found}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  @doc "A peer's newest inbound tasks, or `{:error, :store_unavailable}` when unreadable."
  @spec list_tasks(binary(), keyword()) :: {:ok, [map()]} | {:error, :store_unavailable}
  def list_tasks(peer_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 100) |> min(@max_list) |> max(1)

    case safe_db(fn ->
           DB.query_all(
             db(opts),
             """
             SELECT task_json FROM a2a_tasks
             WHERE direction = 'inbound' AND peer_id = ?1
             ORDER BY updated_at_ms DESC, task_id DESC
             LIMIT ?2
             """,
             [peer_id, limit]
           )
         end) do
      {:ok, rows} ->
        tasks =
          rows
          |> Enum.map(fn [json] -> decode_task(json) end)
          |> Enum.filter(&(is_map(&1) and &1.direction == :inbound and &1.peer_id == peer_id))

        {:ok, tasks}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  defp inbound_task(server, task_id) do
    case safe_db(fn ->
           DB.query_one(
             server,
             "SELECT task_json FROM a2a_tasks WHERE task_id = ?1 AND direction = 'inbound'",
             [task_id]
           )
         end) do
      {:ok, [json]} ->
        case decode_task(json) do
          %{direction: :inbound} = task -> {:ok, task}
          _ -> {:ok, nil}
        end

      {:ok, nil} ->
        {:ok, nil}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @doc """
  Records an outbound remote task for `owner`, keyed by peer and remote task id.

  A remote task id already recorded for another owner is never reassigned.
  """
  @spec put_owned_task(owner(), map(), keyword()) ::
          :ok | {:error, :foreign_task | :invalid_task | term()}
  def put_owned_task({agent_id, session_key}, task, opts \\ [])
      when owner?(agent_id, session_key) and is_map(task) do
    record =
      task
      |> normalize_task()
      |> Map.merge(%{direction: :outbound, agent_id: agent_id, session_key: session_key})

    if is_binary(record.peer_id) and is_binary(record.id) do
      put_owned_task_record(record, db(opts))
    else
      {:error, :invalid_task}
    end
  end

  @doc "Returns an outbound task only when it was recorded for `owner`."
  @spec owned_task(binary(), owner(), binary(), keyword()) :: map() | nil
  def owned_task(peer_id, {agent_id, session_key}, task_id, opts \\ [])
      when is_binary(peer_id) and owner?(agent_id, session_key) and is_binary(task_id) do
    key = outbound_task_key(peer_id, task_id)

    case safe_db(fn ->
           DB.query_one(
             db(opts),
             """
             SELECT task_json FROM a2a_tasks
             WHERE task_id = ?1 AND direction = 'outbound'
               AND peer_id = ?2 AND owner_agent_id = ?3 AND owner_session_key = ?4
             """,
             [key, peer_id, agent_id, session_key]
           )
         end) do
      {:ok, [json]} ->
        case decode_task(json) do
          %{agent_id: ^agent_id, session_key: ^session_key} = task -> task
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp put_owned_task_record(%{agent_id: agent_id, session_key: session_key} = record, server) do
    key = outbound_task_key(record.peer_id, record.id)

    safe_db(fn ->
      DB.transaction(server, fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT owner_agent_id, owner_session_key, task_json FROM a2a_tasks WHERE task_id = ?1",
               [key]
             ) do
          {:ok, nil} ->
            Sqlite.exec(
              conn,
              """
              INSERT INTO a2a_tasks
                (task_id, direction, peer_id, owner_agent_id, owner_session_key, task_json, version, updated_at_ms)
              VALUES (?1, 'outbound', ?2, ?3, ?4, ?5, 1, ?6)
              """,
              [
                key,
                record.peer_id,
                agent_id,
                session_key,
                encode_task(record),
                record.updated_at_ms
              ]
            )

          {:ok, [^agent_id, ^session_key, json]} ->
            current = decode_task(json)

            replacement =
              if is_map(current),
                do: %{record | created_at_ms: current.created_at_ms},
                else: record

            Sqlite.exec(
              conn,
              """
              UPDATE a2a_tasks
              SET task_json = ?1, version = version + 1, updated_at_ms = ?2
              WHERE task_id = ?3
              """,
              [encode_task(replacement), replacement.updated_at_ms, key]
            )

          {:ok, _other_owner} ->
            {:error, :foreign_task}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  @spec append_message(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def append_message(attrs, opts \\ []) when is_map(attrs) do
    id = Map.get(attrs, :id) || Map.get(attrs, "id") || Id.uuid7()

    message = %{
      id: id,
      direction: normalize_direction(Map.get(attrs, :direction) || Map.get(attrs, "direction")),
      peer_id: Map.get(attrs, :peer_id) || Map.get(attrs, "peer_id"),
      context_id: Map.get(attrs, :context_id) || Map.get(attrs, "context_id"),
      task_id: Map.get(attrs, :task_id) || Map.get(attrs, "task_id"),
      role: Map.get(attrs, :role) || Map.get(attrs, "role"),
      text: Map.get(attrs, :text) || Map.get(attrs, "text") || "",
      created_at_ms: Map.get(attrs, :created_at_ms) || now_ms()
    }

    safe_db(fn ->
      DB.transaction(db(opts), fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT message_json FROM a2a_messages WHERE message_id = ?1 LIMIT 1",
               [id]
             ) do
          {:ok, [json]} ->
            case decode_message(json) do
              %{} = existing -> {:ok, existing}
              _ -> {:error, :message_unavailable}
            end

          {:ok, nil} ->
            case Sqlite.exec(
                   conn,
                   """
                   INSERT INTO a2a_messages (peer_id, message_id, task_id, message_json, created_at_ms)
                   VALUES (?1, ?2, ?3, ?4, ?5)
                   """,
                   [
                     message.peer_id || "",
                     id,
                     message.task_id || "",
                     encode_message(message),
                     message.created_at_ms
                   ]
                 ) do
              :ok -> {:ok, message}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  @spec get_message(binary(), keyword()) :: map() | nil
  def get_message(message_id, opts \\ []) when is_binary(message_id) do
    case safe_db(fn ->
           DB.query_one(
             db(opts),
             "SELECT message_json FROM a2a_messages WHERE message_id = ?1 LIMIT 1",
             [message_id]
           )
         end) do
      {:ok, [json]} -> decode_message(json)
      _ -> nil
    end
  end

  @doc """
  Returns a context's messages in order. `direction: :inbound | :outbound`
  restricts the transcript to one direction of the exchange. An unreadable
  store is `{:error, :store_unavailable}`, never an empty transcript.
  """
  @spec history(binary(), binary(), keyword()) ::
          {:ok, [map()]} | {:error, :store_unavailable}
  def history(peer_id, context_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 100) |> min(@max_list) |> max(1)
    direction = Keyword.get(opts, :direction)

    case safe_db(fn ->
           DB.query_all(
             db(opts),
             """
             SELECT message_json FROM a2a_messages
             WHERE peer_id = ?1
             ORDER BY created_at_ms ASC, message_id ASC
             """,
             [peer_id]
           )
         end) do
      {:ok, rows} ->
        messages =
          rows
          |> Enum.map(fn [json] -> decode_message(json) end)
          |> Enum.filter(fn msg ->
            is_map(msg) and msg.peer_id == peer_id and msg.context_id == context_id and
              (is_nil(direction) or msg.direction == direction)
          end)
          |> Enum.take(-limit)

        {:ok, messages}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  defp normalize_task(task) do
    now = now_ms()

    %{
      id: Map.get(task, :id) || Map.get(task, "id"),
      direction: normalize_direction(Map.get(task, :direction) || Map.get(task, "direction")),
      peer_id: Map.get(task, :peer_id) || Map.get(task, "peer_id"),
      context_id: Map.get(task, :context_id) || Map.get(task, "context_id"),
      run_id: Map.get(task, :run_id) || Map.get(task, "run_id"),
      state: Map.get(task, :state) || Map.get(task, "state") || "TASK_STATE_SUBMITTED",
      answer: Map.get(task, :answer) || Map.get(task, "answer"),
      error: Map.get(task, :error) || Map.get(task, "error"),
      runner_lease_id: Map.get(task, :runner_lease_id) || Map.get(task, "runner_lease_id"),
      runner_lease_expires_at_ms:
        Map.get(task, :runner_lease_expires_at_ms) ||
          Map.get(task, "runner_lease_expires_at_ms"),
      created_at_ms: Map.get(task, :created_at_ms) || Map.get(task, "created_at_ms") || now,
      updated_at_ms: Map.get(task, :updated_at_ms) || Map.get(task, "updated_at_ms") || now
    }
  end

  defp encode_context(context) do
    DB.encode_json!(%{
      "id" => context.id,
      "direction" => direction_to_string(context.direction),
      "peer_id" => context.peer_id,
      "session_key" => context.session_key,
      "agent_id" => context.agent_id,
      "turn_count" => context.turn_count,
      "created_at_ms" => context.created_at_ms,
      "updated_at_ms" => context.updated_at_ms
    })
  end

  defp decode_context(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, %{} = raw} ->
        %{
          id: raw["id"],
          direction: normalize_direction(raw["direction"]),
          peer_id: raw["peer_id"],
          session_key: raw["session_key"],
          agent_id: raw["agent_id"],
          turn_count: raw["turn_count"] || 0,
          created_at_ms: raw["created_at_ms"],
          updated_at_ms: raw["updated_at_ms"]
        }

      _ ->
        nil
    end
  end

  defp encode_task(task) do
    base = %{
      "id" => task.id,
      "direction" => direction_to_string(task.direction),
      "peer_id" => task.peer_id,
      "context_id" => task.context_id,
      "run_id" => task.run_id,
      "state" => task.state,
      "answer" => task.answer,
      "error" => task.error,
      "runner_lease_id" => task.runner_lease_id,
      "runner_lease_expires_at_ms" => task.runner_lease_expires_at_ms,
      "created_at_ms" => task.created_at_ms,
      "updated_at_ms" => task.updated_at_ms
    }

    base =
      if Map.has_key?(task, :agent_id),
        do: Map.put(base, "agent_id", task.agent_id),
        else: base

    base =
      if Map.has_key?(task, :session_key),
        do: Map.put(base, "session_key", task.session_key),
        else: base

    DB.encode_json!(base)
  end

  defp decode_task(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, %{} = raw} ->
        base = %{
          id: raw["id"],
          direction: normalize_direction(raw["direction"]),
          peer_id: raw["peer_id"],
          context_id: raw["context_id"],
          run_id: raw["run_id"],
          state: raw["state"],
          answer: raw["answer"],
          error: raw["error"],
          runner_lease_id: raw["runner_lease_id"],
          runner_lease_expires_at_ms: raw["runner_lease_expires_at_ms"],
          created_at_ms: raw["created_at_ms"],
          updated_at_ms: raw["updated_at_ms"]
        }

        base =
          if Map.has_key?(raw, "agent_id"),
            do: Map.put(base, :agent_id, raw["agent_id"]),
            else: base

        if Map.has_key?(raw, "session_key"),
          do: Map.put(base, :session_key, raw["session_key"]),
          else: base

      _ ->
        nil
    end
  end

  defp encode_message(message) do
    DB.encode_json!(%{
      "id" => message.id,
      "direction" => direction_to_string(message.direction),
      "peer_id" => message.peer_id,
      "context_id" => message.context_id,
      "task_id" => message.task_id,
      "role" => message.role,
      "text" => message.text,
      "created_at_ms" => message.created_at_ms
    })
  end

  defp decode_message(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, %{} = raw} ->
        %{
          id: raw["id"],
          direction: normalize_direction(raw["direction"]),
          peer_id: raw["peer_id"],
          context_id: raw["context_id"],
          task_id: raw["task_id"],
          role: raw["role"],
          text: raw["text"] || "",
          created_at_ms: raw["created_at_ms"]
        }

      _ ->
        nil
    end
  end

  defp direction_to_string(:inbound), do: "inbound"
  defp direction_to_string(:outbound), do: "outbound"
  defp direction_to_string(dir) when is_binary(dir), do: dir
  defp direction_to_string(nil), do: nil

  defp normalize_direction(:inbound), do: :inbound
  defp normalize_direction("inbound"), do: :inbound
  defp normalize_direction(:outbound), do: :outbound
  defp normalize_direction("outbound"), do: :outbound
  defp normalize_direction(other), do: other

  defp outbound_task_key(peer_id, task_id), do: "outbound:#{peer_id}:#{task_id}"
  defp db(opts), do: Keyword.get(opts, :db, Keyword.get(opts, :store, DB))
  defp now_ms, do: System.system_time(:millisecond)

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
