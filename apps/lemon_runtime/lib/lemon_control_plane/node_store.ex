defmodule LemonControlPlane.NodeStore do
  @moduledoc """
  Typed wrapper for node pairing, durable metadata, name reservations and
  challenges backed by `LemonRuntime.DB`. Invocation state is live-only
  (`LemonAgent.NodeRegistry`).
  """

  alias LemonCore.{RuntimeCache, Sqlite}
  alias LemonRuntime.DB

  @reserved_sentinel "__reserved__"
  @code_only_sentinel "__code_only__"
  @default_challenge_ttl_ms 60_000

  @doc "Registers periodic SQL TTL sweeps for expiring node tables."
  @spec register_sweeps(DB.server()) :: :ok
  def register_sweeps(db \\ DB) do
    ensure_sweep(db, :nodes_pairing_ttl, "nodes_pairing")
    ensure_sweep(db, :node_challenges_ttl, "node_challenges")
    ensure_sweep(db, :node_pair_invites_ttl, "node_pair_invites")
    :ok
  end

  @doc "Stores an enrollment invite keyed by its credential digest, never its plaintext code."
  def put_invite(code, invite) when is_binary(code) and is_map(invite) do
    ensure_sweep(DB, :node_pair_invites_ttl, "node_pair_invites")
    digest = invite_digest(code)
    expires_at_ms = invite_field(invite, :expires_at_ms) || System.system_time(:millisecond)

    case safe_db(fn ->
           DB.exec_changes(
             """
             INSERT OR IGNORE INTO node_pair_invites (invite_id, invite_json, expires_at_ms)
             VALUES (?1, ?2, ?3)
             """,
             [digest, encode_map(invite), expires_at_ms]
           )
         end) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :exists}
      {:error, reason} -> {:error, reason}
    end
  end

  def fetch_invite(code) when is_binary(code) and byte_size(code) in 32..128 do
    case safe_db(fn ->
           DB.query_one(
             "SELECT invite_json FROM node_pair_invites WHERE invite_id = ?1",
             [invite_digest(code)]
           )
         end) do
      {:ok, [json]} ->
        case decode_map(json) do
          {:ok, invite} when is_map(invite) ->
            if live_invite?(invite) do
              with {:ok, _node} <- validate_repair_binding(invite), do: {:ok, invite}
            else
              {:error, :invalid_invite}
            end

          _ ->
            {:error, :invalid_invite}
        end

      {:ok, nil} ->
        {:error, :invalid_invite}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  def fetch_invite(_code), do: {:error, :invalid_invite}

  @doc "Atomically consumes a live invite, bound to its exact trimmed node name."
  def consume_invite(code, name, invite_id) do
    with {:ok, invite} <- fetch_invite(code),
         true <- invite_field(invite, :node_name) == name,
         true <- invite_field(invite, :id) == invite_id do
      digest = invite_digest(code)

      case safe_db(fn ->
             DB.transaction(fn conn ->
               case Sqlite.query_one(
                      conn,
                      "SELECT invite_json FROM node_pair_invites WHERE invite_id = ?1",
                      [digest]
                    ) do
                 {:ok, [json]} ->
                   if decode_map(json) == {:ok, invite} do
                     case Sqlite.exec_changes(
                            conn,
                            "DELETE FROM node_pair_invites WHERE invite_id = ?1",
                            [digest]
                          ) do
                       {:ok, 1} -> {:ok, invite}
                       {:ok, 0} -> {:error, :invalid_invite}
                       {:error, _} -> {:error, :store_unavailable}
                     end
                   else
                     {:error, :invalid_invite}
                   end

                 {:ok, nil} ->
                   {:error, :invalid_invite}

                 {:error, _} ->
                   {:error, :store_unavailable}
               end
             end)
           end) do
        {:ok, consumed} -> {:ok, consumed}
        {:error, :store_unavailable} -> {:error, :store_unavailable}
        _ -> {:error, :invalid_invite}
      end
    else
      {:error, :store_unavailable} -> {:error, :store_unavailable}
      _ -> {:error, :invalid_invite}
    end
  end

  @doc "Revokes only a live, unused invite; consumption and revocation race atomically."
  def revoke_invite(invite_id) do
    case safe_db(fn ->
           DB.transaction(fn conn ->
             case Sqlite.query_all(conn, "SELECT invite_id, invite_json FROM node_pair_invites") do
               {:ok, rows} ->
                 case Enum.find_value(rows, fn [digest, json] ->
                        case decode_map(json) do
                          {:ok, invite} when is_map(invite) ->
                            if invite_field(invite, :id) == invite_id, do: {digest, invite}

                          _ ->
                            nil
                        end
                      end) do
                   {digest, invite} ->
                     if live_invite?(invite) do
                       case Sqlite.exec_changes(
                              conn,
                              "DELETE FROM node_pair_invites WHERE invite_id = ?1",
                              [digest]
                            ) do
                         {:ok, 1} -> :ok
                         {:ok, 0} -> {:error, :not_found}
                         {:error, _} -> {:error, :store_unavailable}
                       end
                     else
                       {:error, :not_found}
                     end

                   nil ->
                     {:error, :not_found}
                 end

               {:error, _} ->
                 {:error, :store_unavailable}
             end
           end)
         end) do
      :ok -> :ok
      {:error, :not_found} -> {:error, :not_found}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc false
  def list_invites do
    case safe_db(fn ->
           DB.query_all("SELECT invite_id, invite_json FROM node_pair_invites")
         end) do
      {:ok, rows} ->
        Enum.flat_map(rows, fn [digest, json] ->
          case decode_map(json) do
            {:ok, invite} when is_map(invite) -> [{digest, invite}]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  @doc false
  def put_invite_record(digest, invite) when is_binary(digest) and is_map(invite) do
    expires_at_ms = invite_field(invite, :expires_at_ms) || System.system_time(:millisecond)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO node_pair_invites (invite_id, invite_json, expires_at_ms)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(invite_id) DO UPDATE SET
          invite_json = excluded.invite_json,
          expires_at_ms = excluded.expires_at_ms
        """,
        [digest, encode_map(invite), expires_at_ms]
      )
    end)
  end

  @doc false
  def delete_invite_by_digest(digest) when is_binary(digest) do
    safe_db(fn -> DB.exec("DELETE FROM node_pair_invites WHERE invite_id = ?1", [digest]) end)
  end

  @doc "Captures the durable recovery credential and current session generation."
  def repair_binding(node_id, node_name) do
    with {:ok, node} when is_map(node) <- fetch_node(node_id),
         true <- invite_field(node, :name) == node_name,
         hash when is_binary(hash) <- invite_field(node, :token_hash),
         {:ok, generation} <- LemonControlPlane.Auth.TokenStore.fetch_node_generation(node_id) do
      {:ok, %{node_id: node_id, recovery_token_hash: hash, session_generation: generation}, node}
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, _} -> {:error, :store_unavailable}
      _ -> {:error, :invalid_binding}
    end
  end

  @doc "Fails closed when a repair invite's durable identity or generation has changed."
  def validate_repair_binding(binding) do
    case invite_field(binding, :node_id) do
      nil ->
        {:ok, nil}

      node_id when is_binary(node_id) ->
        with {:ok, current, node} <- repair_binding(node_id, invite_field(binding, :node_name)),
             true <- current.recovery_token_hash == invite_field(binding, :recovery_token_hash),
             true <- current.session_generation == invite_field(binding, :session_generation) do
          {:ok, node}
        else
          {:error, :store_unavailable} -> {:error, :store_unavailable}
          _ -> {:error, :invalid_invite}
        end

      _ ->
        {:error, :invalid_invite}
    end
  end

  defp live_invite?(invite) do
    expires_at = invite_field(invite, :expires_at_ms)
    is_integer(expires_at) and expires_at > System.system_time(:millisecond)
  end

  def invite_field(invite, key),
    do: Map.get(invite, key, Map.get(invite, Atom.to_string(key)))

  defp invite_digest(code), do: :crypto.hash(:sha256, code) |> Base.encode16(case: :lower)

  @spec put_pairing(binary(), map()) :: :ok | {:error, term()}
  def put_pairing(pairing_id, value) when is_binary(pairing_id) and is_map(value) do
    ensure_sweep(DB, :nodes_pairing_ttl, "nodes_pairing")
    now = System.system_time(:millisecond)
    code = non_empty_string(invite_field(value, :code))
    status = invite_field(value, :status)

    expires_at_ms =
      if status in [:approved, "approved"], do: nil, else: invite_field(value, :expires_at_ms)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO nodes_pairing (pairing_id, code, pairing_json, expires_at_ms, updated_at_ms)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(pairing_id) DO UPDATE SET
          code = COALESCE(excluded.code, nodes_pairing.code),
          pairing_json = excluded.pairing_json,
          expires_at_ms = excluded.expires_at_ms,
          updated_at_ms = excluded.updated_at_ms
        """,
        [pairing_id, code, encode_map(value), expires_at_ms, now]
      )
    end)
  end

  @spec get_pairing(binary() | nil) :: map() | nil
  def get_pairing(pairing_id) when is_binary(pairing_id) do
    case safe_db(fn ->
           DB.query_one(
             "SELECT pairing_json FROM nodes_pairing WHERE pairing_id = ?1 AND pairing_json != ?2",
             [pairing_id, @code_only_sentinel]
           )
         end) do
      {:ok, [json]} ->
        case decode_map(json) do
          {:ok, map} when is_map(map) -> map
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def get_pairing(_), do: nil

  @spec list_pairings() :: list()
  def list_pairings do
    case fetch_pairings() do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  @spec fetch_pairings() :: {:ok, list()} | {:error, :store_unavailable}
  def fetch_pairings do
    case safe_db(fn ->
           DB.query_all(
             "SELECT pairing_id, pairing_json FROM nodes_pairing WHERE pairing_json != ?1",
             [@code_only_sentinel]
           )
         end) do
      {:ok, rows} ->
        decoded =
          Enum.flat_map(rows, fn [pairing_id, json] ->
            case decode_map(json) do
              {:ok, map} when is_map(map) -> [{pairing_id, map}]
              _ -> []
            end
          end)

        {:ok, decoded}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @spec put_pairing_code(binary(), binary()) :: :ok | {:error, term()}
  def put_pairing_code(code, pairing_id) when is_binary(code) and is_binary(pairing_id) do
    ensure_sweep(DB, :nodes_pairing_ttl, "nodes_pairing")
    now = System.system_time(:millisecond)

    safe_db(fn ->
      DB.transaction(fn conn ->
        case Sqlite.exec_changes(
               conn,
               "UPDATE nodes_pairing SET code = ?1, updated_at_ms = ?2 WHERE pairing_id = ?3",
               [code, now, pairing_id]
             ) do
          {:ok, 1} ->
            :ok

          {:ok, 0} ->
            Sqlite.exec(
              conn,
              """
              INSERT INTO nodes_pairing (pairing_id, code, pairing_json, expires_at_ms, updated_at_ms)
              VALUES (?1, ?2, ?3, NULL, ?4)
              ON CONFLICT(pairing_id) DO UPDATE SET
                code = excluded.code,
                updated_at_ms = excluded.updated_at_ms
              """,
              [pairing_id, code, @code_only_sentinel, now]
            )

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end)
  end

  @spec get_pairing_id_by_code(binary()) :: binary() | nil
  def get_pairing_id_by_code(code) when is_binary(code) do
    case safe_db(fn ->
           DB.query_one("SELECT pairing_id FROM nodes_pairing WHERE code = ?1", [code])
         end) do
      {:ok, [pairing_id]} when is_binary(pairing_id) -> pairing_id
      _ -> nil
    end
  end

  @doc false
  def delete_pairing(pairing_id) when is_binary(pairing_id) do
    safe_db(fn -> DB.exec("DELETE FROM nodes_pairing WHERE pairing_id = ?1", [pairing_id]) end)
  end

  @spec put_node(binary(), map()) :: :ok | {:error, term()}
  def put_node(node_id, node) when is_binary(node_id) and is_map(node) do
    now = System.system_time(:millisecond)
    name = non_empty_trimmed(node_name(node))

    safe_db(fn ->
      DB.transaction(fn conn ->
        effective_name = resolve_effective_node_name(conn, node_id, name)

        Sqlite.exec(
          conn,
          """
          INSERT INTO nodes_registry (node_id, node_name, node_json, version, updated_at_ms)
          VALUES (?1, ?2, ?3, 1, ?4)
          ON CONFLICT(node_id) DO UPDATE SET
            node_name = COALESCE(excluded.node_name, nodes_registry.node_name),
            node_json = excluded.node_json,
            version = nodes_registry.version + 1,
            updated_at_ms = excluded.updated_at_ms
          """,
          [node_id, effective_name, encode_map(node), now]
        )
      end)
    end)
  end

  @doc "Atomically updates a durable node only when its stored record matches `expected`."
  @spec compare_and_swap_node(binary(), map(), map()) ::
          :ok | {:error, :mismatch | :store_unavailable | term()}
  def compare_and_swap_node(node_id, expected, updated)
      when is_binary(node_id) and is_map(expected) and is_map(updated) do
    now = System.system_time(:millisecond)
    name = non_empty_trimmed(node_name(updated))

    case safe_db(fn ->
           DB.transaction(fn conn ->
             case Sqlite.query_one(
                    conn,
                    "SELECT node_json, version FROM nodes_registry WHERE node_id = ?1 AND node_json != ?2",
                    [node_id, @reserved_sentinel]
                  ) do
               {:ok, [json, version]} ->
                 if decode_map(json) == {:ok, expected} do
                   effective_name = resolve_effective_node_name(conn, node_id, name)

                   case Sqlite.exec_changes(
                          conn,
                          """
                          UPDATE nodes_registry
                          SET node_name = COALESCE(?1, node_name),
                              node_json = ?2,
                              version = version + 1,
                              updated_at_ms = ?3
                          WHERE node_id = ?4 AND version = ?5
                          """,
                          [effective_name, encode_map(updated), now, node_id, version]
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
         end) do
      :ok -> :ok
      {:error, :mismatch} -> {:error, :mismatch}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @spec get_node(binary()) :: map() | nil
  def get_node(node_id) when is_binary(node_id) do
    case fetch_node(node_id) do
      {:ok, node} -> node
      _ -> nil
    end
  end

  @doc "Reads a durable node; `{:ok, nil}` only when the registry confirms it is absent."
  @spec fetch_node(binary()) :: {:ok, map() | nil} | {:error, :store_unavailable}
  def fetch_node(node_id) when is_binary(node_id) do
    case safe_db(fn ->
           DB.query_one(
             "SELECT node_json FROM nodes_registry WHERE node_id = ?1 AND node_json != ?2",
             [node_id, @reserved_sentinel]
           )
         end) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, [json]} ->
        case decode_map(json) do
          {:ok, node} when is_map(node) -> {:ok, node}
          _ -> {:ok, nil}
        end

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @spec list_nodes() :: list()
  def list_nodes do
    case fetch_nodes() do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  @spec fetch_nodes() :: {:ok, list()} | {:error, :store_unavailable}
  def fetch_nodes do
    case safe_db(fn ->
           DB.query_all(
             "SELECT node_id, node_json FROM nodes_registry WHERE node_json != ?1",
             [@reserved_sentinel]
           )
         end) do
      {:ok, rows} ->
        decoded =
          Enum.flat_map(rows, fn [node_id, json] ->
            case decode_map(json) do
              {:ok, node} when is_map(node) -> [{node_id, node}]
              _ -> []
            end
          end)

        {:ok, decoded}

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @doc false
  def delete_node(node_id) when is_binary(node_id) do
    safe_db(fn -> DB.exec("DELETE FROM nodes_registry WHERE node_id = ?1", [node_id]) end)
  end

  @doc """
  Reserves a trimmed durable node name for one node ID. A name never equals
  another durable node's ID, so exact-ID-first selectors cannot be shadowed
  after restart.
  """
  @spec reserve_node_name(binary(), binary()) ::
          :ok | {:error, :invalid_name | {:name_taken, binary()} | term()}
  def reserve_node_name(name, node_id) when is_binary(name) and is_binary(node_id) do
    name = String.trim(name)

    if name == "" do
      {:error, :invalid_name}
    else
      now = System.system_time(:millisecond)

      safe_db(fn ->
        DB.transaction(fn conn ->
          with {:ok, conflict} <- find_name_conflict(conn, name, node_id) do
            if conflict do
              {:error, {:name_taken, name}}
            else
              claim_node_name(conn, name, node_id, now)
            end
          end
        end)
      end)
    end
  end

  @doc "Releases a durable node-name reservation if it still belongs to the node."
  @spec release_node_name(binary() | nil, binary()) :: :ok
  def release_node_name(name, node_id) when is_binary(name) and is_binary(node_id) do
    name = String.trim(name)

    if name != "" do
      now = System.system_time(:millisecond)

      _ =
        safe_db(fn ->
          DB.transaction(fn conn ->
            case Sqlite.query_one(
                   conn,
                   "SELECT node_json FROM nodes_registry WHERE node_id = ?1 AND node_name = ?2",
                   [node_id, name]
                 ) do
              {:ok, [@reserved_sentinel]} ->
                Sqlite.exec(
                  conn,
                  "DELETE FROM nodes_registry WHERE node_id = ?1 AND node_name = ?2",
                  [node_id, name]
                )

              {:ok, [_json]} ->
                Sqlite.exec(
                  conn,
                  "UPDATE nodes_registry SET node_name = NULL, updated_at_ms = ?1 WHERE node_id = ?2 AND node_name = ?3",
                  [now, node_id, name]
                )

              _ ->
                :ok
            end
          end)
        end)
    end

    :ok
  end

  def release_node_name(_name, _node_id), do: :ok

  @spec put_challenge(binary(), map()) :: :ok | {:error, term()}
  def put_challenge(token, value) when is_binary(token) and is_map(value) do
    ensure_sweep(DB, :node_challenges_ttl, "node_challenges")

    expires_at_ms =
      invite_field(value, :expires_at_ms) ||
        System.system_time(:millisecond) + @default_challenge_ttl_ms

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO node_challenges (challenge_id, challenge_json, expires_at_ms)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(challenge_id) DO UPDATE SET
          challenge_json = excluded.challenge_json,
          expires_at_ms = excluded.expires_at_ms
        """,
        [token, encode_map(value), expires_at_ms]
      )
    end)
  end

  @spec get_challenge(binary()) :: map() | nil
  def get_challenge(token) when is_binary(token) do
    case fetch_challenge(token) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  @doc "Strict read of a node challenge; `{:ok, nil}` only when absent."
  @spec fetch_challenge(binary()) :: {:ok, map() | nil} | {:error, :store_unavailable}
  def fetch_challenge(token) when is_binary(token) do
    case safe_db(fn ->
           DB.query_one("SELECT challenge_json FROM node_challenges WHERE challenge_id = ?1", [
             token
           ])
         end) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, [json]} ->
        case decode_map(json) do
          {:ok, value} when is_map(value) -> {:ok, value}
          _ -> {:ok, nil}
        end

      {:error, _} ->
        {:error, :store_unavailable}
    end
  end

  @doc "Atomically retrieves and consumes a one-time node challenge."
  @spec take_challenge(binary()) :: map() | nil | {:error, term()}
  def take_challenge(token) when is_binary(token) do
    case safe_db(fn ->
           DB.transaction(fn conn ->
             case Sqlite.query_one(
                    conn,
                    "SELECT challenge_json FROM node_challenges WHERE challenge_id = ?1",
                    [token]
                  ) do
               {:ok, nil} ->
                 nil

               {:ok, [json]} ->
                 case Sqlite.exec(
                        conn,
                        "DELETE FROM node_challenges WHERE challenge_id = ?1",
                        [token]
                      ) do
                   :ok ->
                     case decode_map(json) do
                       {:ok, value} when is_map(value) -> value
                       _ -> nil
                     end

                   {:error, reason} ->
                     {:error, reason}
                 end

               {:error, reason} ->
                 {:error, reason}
             end
           end)
         end) do
      {:error, _} -> {:error, :store_unavailable}
      result -> result
    end
  end

  @spec delete_challenge(binary()) :: :ok | {:error, term()}
  def delete_challenge(token) when is_binary(token) do
    safe_db(fn -> DB.exec("DELETE FROM node_challenges WHERE challenge_id = ?1", [token]) end)
  end

  # Private helpers

  defp find_name_conflict(conn, name, node_id) do
    case Sqlite.query_one(
           conn,
           "SELECT node_id FROM nodes_registry WHERE (node_name = ?1 OR node_id = ?1) AND node_id != ?2 LIMIT 1",
           [name, node_id]
         ) do
      {:ok, [_other_id]} ->
        {:ok, true}

      {:ok, nil} ->
        # Also verify no durable node whose JSON carries `name` lacks the `node_name` column.
        case Sqlite.query_all(
               conn,
               "SELECT node_id, node_json FROM nodes_registry WHERE node_id != ?1 AND node_json != ?2 AND node_name IS NULL",
               [node_id, @reserved_sentinel]
             ) do
          {:ok, rows} ->
            taken? =
              Enum.any?(rows, fn [_id, json] ->
                case decode_map(json) do
                  {:ok, node} when is_map(node) -> node_name(node) == name
                  _ -> false
                end
              end)

            {:ok, taken?}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp claim_node_name(conn, name, node_id, now) do
    case Sqlite.query_one(
           conn,
           "SELECT node_name FROM nodes_registry WHERE node_id = ?1",
           [node_id]
         ) do
      {:ok, [^name]} ->
        :ok

      {:ok, [_existing_name]} ->
        case Sqlite.exec(
               conn,
               "UPDATE nodes_registry SET node_name = ?1, updated_at_ms = ?2 WHERE node_id = ?3",
               [name, now, node_id]
             ) do
          :ok -> :ok
          {:error, _} -> {:error, {:name_taken, name}}
        end

      {:ok, nil} ->
        case Sqlite.exec_changes(
               conn,
               """
               INSERT OR IGNORE INTO nodes_registry (node_id, node_name, node_json, version, updated_at_ms)
               VALUES (?1, ?2, ?3, 1, ?4)
               """,
               [node_id, name, @reserved_sentinel, now]
             ) do
          {:ok, 1} -> :ok
          {:ok, 0} -> {:error, {:name_taken, name}}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # When writing a node directly via `put_node`, only populate the UNIQUE `node_name`
  # column when another row does not already hold it (preserving direct-insert tests
  # that exercise name-conflict detection at connection/approval time).
  defp resolve_effective_node_name(_conn, _node_id, nil), do: nil

  defp resolve_effective_node_name(conn, node_id, name) do
    case Sqlite.query_one(
           conn,
           "SELECT node_id FROM nodes_registry WHERE node_name = ?1 AND node_id != ?2 LIMIT 1",
           [name, node_id]
         ) do
      {:ok, nil} -> name
      _ -> nil
    end
  end

  defp node_name(node) when is_map(node), do: Map.get(node, :name) || Map.get(node, "name")

  defp non_empty_trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_trimmed(_), do: nil

  defp non_empty_string(value) when is_binary(value) and value != "", do: value
  defp non_empty_string(_), do: nil

  # Pure-JSON encoder/decoder preserving atom keys and atom values losslessly
  # while also accepting plain JSON objects written directly by SQL or tests.
  defp encode_map(term), do: DB.encode_json!(encode_json_value(term))

  defp decode_map(json) when is_binary(json) do
    with {:ok, raw} <- DB.decode_json(json) do
      {:ok, decode_json_value(raw)}
    end
  end

  defp encode_json_value(map) when is_map(map) do
    atom_keys =
      for {k, _v} <- map, is_atom(k), do: Atom.to_string(k)

    base =
      Map.new(map, fn {k, v} ->
        key = if is_atom(k), do: Atom.to_string(k), else: to_string(k)
        {key, encode_json_value(v)}
      end)

    if atom_keys == [] do
      base
    else
      Map.put(base, "__ak__", atom_keys)
    end
  end

  defp encode_json_value(list) when is_list(list), do: Enum.map(list, &encode_json_value/1)
  defp encode_json_value(v) when is_boolean(v) or is_nil(v), do: v
  defp encode_json_value(v) when is_atom(v), do: %{"__atom__" => Atom.to_string(v)}
  defp encode_json_value(v), do: v

  defp decode_json_value(%{"__atom__" => name} = map)
       when map_size(map) == 1 and is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> name
  end

  defp decode_json_value(map) when is_map(map) do
    {atom_keys, rest} = Map.pop(map, "__ak__")
    atom_key_set = if is_list(atom_keys), do: MapSet.new(atom_keys), else: MapSet.new()

    Map.new(rest, fn {k, v} ->
      decoded_key =
        if MapSet.member?(atom_key_set, k) do
          try do
            String.to_existing_atom(k)
          rescue
            ArgumentError -> k
          end
        else
          k
        end

      {decoded_key, decode_json_value(v)}
    end)
  end

  defp decode_json_value(list) when is_list(list), do: Enum.map(list, &decode_json_value/1)
  defp decode_json_value(v), do: v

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
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
