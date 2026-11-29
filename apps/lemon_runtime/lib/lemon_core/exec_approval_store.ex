defmodule LemonCore.ExecApprovalStore do
  @moduledoc """
  Typed wrapper for execution approval memory and lifecycle records in
  `LemonRuntime.DB`.

  ## Approval memory, not policy

  The `exec_approval_policies` rows remember approvals an operator granted
  through `exec.approval.resolve` (`approve_global`, `approve_agent`,
  `approve_session`) so an identical tool action is not asked again. They are
  written only by `LemonCore.ExecApprovals` when it resolves a request and
  never restrict anything: tool policy lives in `LemonCore.PolicyStore` and
  agent profiles.

  Terminal records retain only identity, a snapshot digest and the verified
  decision. Pending accessors exclude them; a completed ID cannot be reused
  while its receipt is retained.

  ## Receipt retention

  A terminal record replaces its pending record under the same key in one
  atomic transition, so an approval is never both unrecorded and unresolved.
  Every terminal record built by `terminal_record/1` carries an `:expires_at`
  stamp `receipt_retention_ms/0` in the future (24 hours unless
  `config :lemon_core, :exec_approval_receipt_retention_ms` sets another
  positive value), and `LemonRuntime.DB`'s periodic sweep deletes it once that
  passes. After that, resolving the ID returns `{:error, :not_found}`, never a
  replayed receipt.

  ## Owner index

  Pending rows carry an indexed `owner_key` column (`idx_exec_approvals_owner`
  partial index `WHERE owner_key IS NOT NULL`). Terminal rows clear
  `owner_key` to `NULL`, so run and session expiry queries touch only live
  pending rows and never scan retained terminal receipts.
  """

  alias LemonCore.Sqlite
  alias LemonRuntime.CoreDB

  @default_receipt_retention_ms 24 * 60 * 60 * 1000
  @ctx_sep <<0x1F>>
  @ctx_sep_next <<0x20>>

  @doc false
  def put_session_owner(id, owner) do
    now = System.system_time(:millisecond)

    CoreDB.exec(
      """
      INSERT INTO exec_approval_session_owners (session_id, owner_json, updated_at_ms)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(session_id) DO UPDATE SET
        owner_json = excluded.owner_json,
        updated_at_ms = excluded.updated_at_ms
      """,
      [to_string(id), CoreDB.encode_json!(owner), now]
    )
  end

  @doc false
  def fetch_session_owners do
    with {:ok, rows} <-
           CoreDB.query_all("SELECT session_id, owner_json FROM exec_approval_session_owners") do
      decode_owner_rows(rows, [])
    end
  end

  @doc false
  def delete_session_owner(id) do
    CoreDB.exec(
      "DELETE FROM exec_approval_session_owners WHERE session_id = ?1",
      [to_string(id)]
    )
  end

  @spec get_global_policy(term(), term()) :: map() | nil
  def get_global_policy(tool, action_hash) do
    get_grant("global", "", tool, action_hash)
  end

  @spec put_global_policy(term(), term(), map()) :: :ok | {:error, term()}
  def put_global_policy(tool, action_hash, value) do
    put_grant("global", "", tool, action_hash, value)
  end

  @doc "Read remembered global approvals without interpreting store failure as none."
  @spec fetch_global_policies() :: {:ok, list()} | {:error, :store_unavailable}
  def fetch_global_policies do
    with {:ok, rows} <-
           CoreDB.query_all("""
           SELECT tool, action_hash, grant_json
           FROM exec_approval_policies
           WHERE scope_kind = 'global'
           """) do
      decode_global_rows(rows, [])
    end
  end

  @spec get_agent_policy(term(), term(), term()) :: map() | nil
  def get_agent_policy(agent_id, tool, action_hash) do
    get_grant("agent", encode_scope_id(agent_id), tool, action_hash)
  end

  @spec put_agent_policy(term(), term(), term(), map()) :: :ok | {:error, term()}
  def put_agent_policy(agent_id, tool, action_hash, value) do
    put_grant("agent", encode_scope_id(agent_id), tool, action_hash, value)
  end

  @spec get_session_policy(term(), term(), term()) :: map() | nil
  def get_session_policy(session_key, tool, action_hash) do
    get_grant("session", encode_scope_id(session_key), tool, action_hash)
  end

  @spec put_session_policy(term(), term(), term(), map()) :: :ok | {:error, term()}
  def put_session_policy(session_key, tool, action_hash, value) do
    put_grant("session", encode_scope_id(session_key), tool, action_hash, value)
  end

  @doc """
  Strictly read every session-scope grant of `session_key`, including grants
  isolated by an invocation context of that session.
  """
  @spec fetch_session_grants(binary()) :: {:ok, [{term(), map()}]} | {:error, :store_unavailable}
  def fetch_session_grants(session_key) when is_binary(session_key) do
    with {:ok, rows} <-
           CoreDB.query_all(
             """
             SELECT scope_id, tool, action_hash, grant_json
             FROM exec_approval_policies
             WHERE scope_kind = 'session'
               AND (scope_id = ?1 OR (scope_id >= ?2 AND scope_id < ?3))
             """,
             [session_key, session_key <> @ctx_sep, session_key <> @ctx_sep_next]
           ),
         {:ok, grants} <- decode_session_grant_rows(rows, []) do
      {:ok, Enum.sort_by(grants, &elem(&1, 0))}
    end
  end

  @doc "Delete one session-scope grant by its exact policy key."
  @spec delete_session_grant(term()) :: :ok | {:error, term()}
  def delete_session_grant({scope_identity, tool, action_hash}) do
    CoreDB.exec(
      """
      DELETE FROM exec_approval_policies
      WHERE scope_kind = 'session' AND scope_id = ?1 AND tool = ?2 AND action_hash = ?3
      """,
      [encode_scope_id(scope_identity), encode_key_part(tool), encode_key_part(action_hash)]
    )
  end

  @doc "Write back one session-scope grant read by `fetch_session_grants/1`."
  @spec restore_session_grant(term(), map()) :: :ok | {:error, term()}
  def restore_session_grant({scope_identity, tool, action_hash}, grant) do
    put_grant("session", encode_scope_id(scope_identity), tool, action_hash, grant)
  end

  @spec put_pending(binary(), map()) :: :ok | {:error, term()}
  def put_pending(approval_id, value) when is_binary(approval_id) and is_map(value) do
    {owner_key, session_key, status, expires_at_ms} = classify_record(value)
    now = System.system_time(:millisecond)

    CoreDB.exec(
      """
      INSERT INTO exec_approvals_pending
        (approval_id, owner_key, session_key, status, record_json, version, updated_at_ms, expires_at_ms)
      VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6, ?7)
      ON CONFLICT(approval_id) DO UPDATE SET
        owner_key = excluded.owner_key,
        session_key = excluded.session_key,
        status = excluded.status,
        record_json = excluded.record_json,
        version = exec_approvals_pending.version + 1,
        updated_at_ms = excluded.updated_at_ms,
        expires_at_ms = excluded.expires_at_ms
      """,
      [
        approval_id,
        owner_key,
        session_key,
        status,
        CoreDB.encode_json!(value),
        now,
        expires_at_ms
      ]
    )
  end

  @spec get_pending(binary()) :: map() | nil
  def get_pending(approval_id) when is_binary(approval_id) do
    case fetch_pending(approval_id) do
      {:ok, pending} -> pending
      {:error, _} -> nil
    end
  end

  @spec fetch_pending(binary()) :: {:ok, map() | nil} | {:error, :store_unavailable}
  def fetch_pending(approval_id) when is_binary(approval_id) do
    case fetch_record(approval_id) do
      {:ok, %{resolution: _}} -> {:ok, nil}
      result -> result
    end
  end

  @doc "Strict owner read, including retained terminal resolution records."
  @spec fetch_record(binary()) :: {:ok, map() | nil} | {:error, :store_unavailable}
  def fetch_record(approval_id) when is_binary(approval_id) do
    case CoreDB.query_one(
           "SELECT record_json FROM exec_approvals_pending WHERE approval_id = ?1",
           [approval_id]
         ) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, [json]} ->
        case CoreDB.decode_json(json) do
          {:ok, record} when is_map(record) -> {:ok, record}
          _ -> {:error, :store_unavailable}
        end

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @doc "Atomically replace the exact owner record, never an alternate invocation."
  @spec transition(binary(), map(), map()) :: :ok | {:error, term()}
  def transition(approval_id, expected, replacement)
      when is_binary(approval_id) and is_map(expected) and is_map(replacement) do
    {owner_key, session_key, status, expires_at_ms} = classify_record(replacement)
    now = System.system_time(:millisecond)
    replacement_json = CoreDB.encode_json!(replacement)

    CoreDB.transaction(
      %{
        table: :exec_approvals_pending,
        op: :cas,
        id: approval_id,
        expected: expected,
        replacement: replacement
      },
      fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT record_json, version FROM exec_approvals_pending WHERE approval_id = ?1",
               [approval_id]
             ) do
          {:ok, [json, version]} ->
            with {:ok, current} <- CoreDB.decode_json(json),
                 true <- current == expected do
              case Sqlite.exec_changes(
                     conn,
                     """
                     UPDATE exec_approvals_pending
                     SET owner_key = ?1,
                         session_key = ?2,
                         status = ?3,
                         record_json = ?4,
                         version = version + 1,
                         updated_at_ms = ?5,
                         expires_at_ms = ?6
                     WHERE approval_id = ?7 AND version = ?8
                     """,
                     [
                       owner_key,
                       session_key,
                       status,
                       replacement_json,
                       now,
                       expires_at_ms,
                       approval_id,
                       version
                     ]
                   ) do
                {:ok, 1} -> :ok
                {:ok, 0} -> {:error, :mismatch}
                {:error, reason} -> {:error, reason}
              end
            else
              false -> {:error, :mismatch}
              {:error, _} -> {:error, :store_unavailable}
            end

          {:ok, nil} ->
            {:error, :mismatch}

          {:error, reason} ->
            {:error, reason}
        end
      end
    )
  end

  @spec put_pending_new(binary(), map()) :: :ok | {:error, term()}
  def put_pending_new(approval_id, pending) when is_binary(approval_id) and is_map(pending) do
    {owner_key, session_key, status, expires_at_ms} = classify_record(pending)
    now = System.system_time(:millisecond)
    json = CoreDB.encode_json!(pending)

    CoreDB.transaction(
      %{table: :exec_approvals_pending, op: :put_new, id: approval_id},
      fn conn ->
        case Sqlite.exec_changes(
               conn,
               """
               INSERT OR IGNORE INTO exec_approvals_pending
                 (approval_id, owner_key, session_key, status, record_json, version, updated_at_ms, expires_at_ms)
               VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6, ?7)
               """,
               [approval_id, owner_key, session_key, status, json, now, expires_at_ms]
             ) do
          {:ok, 1} -> :ok
          {:ok, 0} -> {:error, :exists}
          {:error, reason} -> {:error, reason}
        end
      end
    )
  end

  @spec delete_pending(binary()) :: :ok | {:error, term()}
  def delete_pending(approval_id) when is_binary(approval_id) do
    CoreDB.exec("DELETE FROM exec_approvals_pending WHERE approval_id = ?1", [approval_id])
  end

  @doc "How long terminal approval records are retained before the sweep deletes them."
  @spec receipt_retention_ms() :: pos_integer()
  def receipt_retention_ms do
    case Application.get_env(:lemon_core, :exec_approval_receipt_retention_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_receipt_retention_ms
    end
  end

  @doc "Wrap a resolution receipt as a terminal record with its retention stamp."
  @spec terminal_record(map()) :: %{resolution: map(), expires_at: integer()}
  def terminal_record(receipt) when is_map(receipt),
    do: %{resolution: receipt, expires_at: LemonCore.Clock.now_ms() + receipt_retention_ms()}

  @doc "Record that `owner` requested `approval_id` (backed by SQL index on `exec_approvals_pending`)."
  @spec index_owner({:run | :session, binary()}, binary()) :: :ok | {:error, term()}
  def index_owner({kind, id}, approval_id)
      when kind in [:run, :session] and is_binary(id) and is_binary(approval_id) do
    CoreDB.confirm_durable()
  end

  @doc "Strict read of the pending approval IDs indexed for `owner`."
  @spec fetch_owner_index({:run | :session, binary()}) ::
          {:ok, [binary()]} | {:error, :store_unavailable}
  def fetch_owner_index({:run, run_id}) when is_binary(run_id) do
    case CoreDB.query_all(
           """
           SELECT approval_id
           FROM exec_approvals_pending
           WHERE owner_key = ?1 AND status = 'pending'
           """,
           ["run:" <> run_id]
         ) do
      {:ok, rows} -> {:ok, Enum.map(rows, fn [id] -> id end)}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  def fetch_owner_index({:session, session_id}) when is_binary(session_id) do
    # Only live pending rows have non-null owner_key, so this partial-index read
    # never scans retained terminal receipts.
    case CoreDB.query_all("""
         SELECT approval_id, owner_key, record_json
         FROM exec_approvals_pending
         WHERE owner_key IS NOT NULL AND status = 'pending'
         """) do
      {:ok, rows} ->
        filter_session_owner_rows(rows, session_id, [])

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @doc "Remove `approval_ids` from `owner`'s index."
  @spec unindex_owner({:run | :session, binary()}, [binary()]) :: :ok | {:error, term()}
  def unindex_owner(_owner, []), do: :ok

  def unindex_owner({:run, run_id}, approval_ids)
      when is_binary(run_id) and is_list(approval_ids) do
    CoreDB.transaction(fn conn ->
      Enum.reduce_while(approval_ids, :ok, fn id, :ok ->
        case Sqlite.exec(
               conn,
               """
               UPDATE exec_approvals_pending
               SET owner_key = NULL
               WHERE approval_id = ?1 AND owner_key = ?2
               """,
               [id, "run:" <> run_id]
             ) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end
      end)
    end)
  end

  def unindex_owner({:session, session_id}, approval_ids)
      when is_binary(session_id) and is_list(approval_ids) do
    CoreDB.transaction(fn conn ->
      Enum.reduce_while(approval_ids, :ok, fn id, :ok ->
        case Sqlite.exec(
               conn,
               """
               UPDATE exec_approvals_pending
               SET owner_key = NULL
               WHERE approval_id = ?1 AND owner_key = ?2
               """,
               [id, "session:" <> session_id]
             ) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end
      end)
    end)
  end

  @doc false
  def list_grants_for_test do
    case CoreDB.query_all(
           "SELECT scope_kind, scope_id, tool, action_hash, grant_json FROM exec_approval_policies"
         ) do
      {:ok, rows} ->
        Enum.flat_map(rows, fn [kind, scope_id, tool, hash, json] ->
          case CoreDB.decode_json(json) do
            {:ok, value} -> [{{kind, scope_id, tool, hash}, value}]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  @doc false
  def clear_for_test do
    _ = CoreDB.exec("DELETE FROM exec_approvals_pending")
    _ = CoreDB.exec("DELETE FROM exec_approval_policies")
    _ = CoreDB.exec("DELETE FROM exec_approval_session_owners")
    :ok
  end

  @doc "Strict read of every record, terminal ones included (startup reconciliation)."
  @spec fetch_records() :: {:ok, list()} | {:error, :store_unavailable}
  def fetch_records do
    case CoreDB.query_all("SELECT approval_id, record_json FROM exec_approvals_pending") do
      {:ok, rows} -> decode_record_rows(rows, [])
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @spec list_pending() :: list()
  def list_pending do
    case fetch_pending_list() do
      {:ok, rows} -> rows
      {:error, _} -> []
    end
  end

  @doc "Read pending requests without interpreting store failure as no approvals."
  def fetch_pending_list do
    case CoreDB.query_all(
           "SELECT approval_id, record_json FROM exec_approvals_pending WHERE status = 'pending'"
         ) do
      {:ok, rows} ->
        with {:ok, decoded} <- decode_record_rows(rows, []) do
          {:ok, Enum.reject(decoded, fn {_id, record} -> match?(%{resolution: _}, record) end)}
        end

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  # -- Private helpers ---------------------------------------------------------

  defp get_grant(scope_kind, scope_id, tool, action_hash) do
    case CoreDB.query_one(
           """
           SELECT grant_json
           FROM exec_approval_policies
           WHERE scope_kind = ?1 AND scope_id = ?2 AND tool = ?3 AND action_hash = ?4
           """,
           [scope_kind, scope_id, encode_key_part(tool), encode_key_part(action_hash)]
         ) do
      {:ok, [json]} ->
        case CoreDB.decode_json(json) do
          {:ok, value} -> value
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp put_grant(scope_kind, scope_id, tool, action_hash, value) do
    now = System.system_time(:millisecond)

    CoreDB.exec(
      """
      INSERT INTO exec_approval_policies (scope_kind, scope_id, tool, action_hash, grant_json, updated_at_ms)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT(scope_kind, scope_id, tool, action_hash) DO UPDATE SET
        grant_json = excluded.grant_json,
        updated_at_ms = excluded.updated_at_ms
      """,
      [
        scope_kind,
        scope_id,
        encode_key_part(tool),
        encode_key_part(action_hash),
        CoreDB.encode_json!(value),
        now
      ]
    )
  end

  defp classify_record(%{resolution: receipt} = record) when is_map(receipt) do
    session_key =
      case Map.get(receipt, :session_key) do
        key when is_binary(key) -> key
        _ -> nil
      end

    expires_at_ms =
      case Map.get(record, :expires_at) do
        ts when is_integer(ts) -> ts
        _ -> nil
      end

    {nil, session_key, "terminal", expires_at_ms}
  end

  defp classify_record(pending) when is_map(pending) do
    run_id = Map.get(pending, :run_id)
    session_id = Map.get(pending, :session_id)

    owner_key =
      cond do
        is_binary(run_id) and run_id != "" -> "run:" <> run_id
        is_binary(session_id) and session_id != "" -> "session:" <> session_id
        true -> nil
      end

    session_key =
      case Map.get(pending, :session_key) do
        key when is_binary(key) -> key
        _ -> nil
      end

    # Pending requests are never expired by the background TTL sweep.
    {owner_key, session_key, "pending", nil}
  end

  defp encode_scope_id({:invocation_context, id, ctx}) when is_binary(id) and is_binary(ctx) do
    id <> @ctx_sep <> ctx
  end

  defp encode_scope_id(id) when is_binary(id), do: id
  defp encode_scope_id(nil), do: ""
  defp encode_scope_id(other), do: CoreDB.encode_json!(other)

  defp decode_scope_id(scope_id) when is_binary(scope_id) do
    case String.split(scope_id, @ctx_sep, parts: 2) do
      [id, ctx] -> {:invocation_context, id, ctx}
      [id] -> id
    end
  end

  defp encode_key_part(value) when is_binary(value), do: value
  defp encode_key_part(value), do: to_string(value)

  defp decode_owner_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_owner_rows([[id, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, owner} -> decode_owner_rows(rest, [{id, owner} | acc])
      _ -> {:error, :store_unavailable}
    end
  end

  defp decode_global_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_global_rows([[tool, action_hash, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, grant} -> decode_global_rows(rest, [{{tool, action_hash}, grant} | acc])
      _ -> {:error, :store_unavailable}
    end
  end

  defp decode_session_grant_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_session_grant_rows([[scope_id, tool, action_hash, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, grant} ->
        key = {decode_scope_id(scope_id), tool, action_hash}
        decode_session_grant_rows(rest, [{key, grant} | acc])

      _ ->
        {:error, :store_unavailable}
    end
  end

  defp decode_record_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_record_rows([[id, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, record} -> decode_record_rows(rest, [{id, record} | acc])
      _ -> {:error, :store_unavailable}
    end
  end

  defp filter_session_owner_rows([], _session_id, acc), do: {:ok, Enum.reverse(acc)}

  defp filter_session_owner_rows([[id, owner_key, json] | rest], session_id, acc) do
    if owner_key == "session:" <> session_id do
      filter_session_owner_rows(rest, session_id, [id | acc])
    else
      case CoreDB.decode_json(json) do
        {:ok, %{session_id: ^session_id}} ->
          filter_session_owner_rows(rest, session_id, [id | acc])

        {:ok, _other} ->
          filter_session_owner_rows(rest, session_id, acc)

        _ ->
          {:error, :store_unavailable}
      end
    end
  end
end
