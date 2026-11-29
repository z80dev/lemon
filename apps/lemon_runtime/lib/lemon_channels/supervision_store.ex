defmodule LemonChannels.SupervisionStore do
  @moduledoc """
  Channels-owned durable run bindings and terminal-notice intents backed by
  `LemonRuntime.DB`.

  Reads preserve store failures, and all mutations compare exact snapshots. Keys
  are hashed so generic diagnostics never contain session or notice text.
  """

  alias LemonCore.Sqlite
  alias LemonRuntime.DB

  @type identity ::
          {:goal | :kanban | :cron, binary(), binary(), :completed | :failed | :cancelled}
  @type binding :: %{session_key: binary(), target: LemonChannels.Supervision.target()}
  @type delivery_state ::
          :pending | :submitting | :queued | :delivered | :failed | :unknown | :rejected
  @type notice :: %{
          identity: identity(),
          target: LemonChannels.Supervision.target(),
          text: binary(),
          delivery_state: delivery_state(),
          attempts: non_neg_integer(),
          reason: atom() | nil,
          updated_at_ms: integer()
        }

  @spec binding(DB.server(), binary()) :: {:ok, binding() | nil} | {:error, atom()}
  def binding(db, run_id) do
    case safe_db(fn ->
           DB.query_one(
             db,
             "SELECT binding_json FROM channels_supervision_bindings WHERE run_id_hash = ?1",
             [key(run_id)]
           )
         end) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_binding(json)
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @spec bind(DB.server(), binary(), binding()) :: :ok | {:error, atom()}
  def bind(db, run_id, binding) do
    run_hash = key(run_id)
    now = System.system_time(:millisecond)

    case safe_db(fn ->
           DB.transaction(db, fn conn ->
             case Sqlite.exec_changes(
                    conn,
                    """
                    INSERT OR IGNORE INTO channels_supervision_bindings (run_id_hash, binding_json, created_at_ms)
                    VALUES (?1, ?2, ?3)
                    """,
                    [run_hash, encode_binding(binding), now]
                  ) do
               {:ok, 1} ->
                 :ok

               {:ok, 0} ->
                 case Sqlite.query_one(
                        conn,
                        "SELECT binding_json FROM channels_supervision_bindings WHERE run_id_hash = ?1",
                        [run_hash]
                      ) do
                   {:ok, [json]} ->
                     case decode_binding(json) do
                       {:ok, ^binding} -> :ok
                       {:ok, _} -> {:error, :binding_conflict}
                       _ -> {:error, :store_unavailable}
                     end

                   _ ->
                     {:error, :store_unavailable}
                 end

               {:error, _} ->
                 {:error, :store_unavailable}
             end
           end)
         end) do
      :ok -> :ok
      {:error, :binding_conflict} -> {:error, :binding_conflict}
      _ -> {:error, :store_unavailable}
    end
  end

  @spec notice(DB.server(), identity()) :: {:ok, notice() | nil} | {:error, atom()}
  def notice(db, identity) do
    case safe_db(fn ->
           DB.query_one(
             db,
             "SELECT notice_json FROM channels_supervision_notices WHERE identity_hash = ?1",
             [key(identity)]
           )
         end) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> decode_notice(json)
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @spec replace_notice(DB.server(), identity(), notice() | nil, notice()) ::
          :ok | {:error, atom()}
  def replace_notice(db, identity, nil, replacement) do
    id_hash = key(identity)
    now = Map.get(replacement, :updated_at_ms) || System.system_time(:millisecond)

    case safe_db(fn ->
           DB.exec_changes(
             db,
             """
             INSERT OR IGNORE INTO channels_supervision_notices (identity_hash, notice_json, version, updated_at_ms)
             VALUES (?1, ?2, 1, ?3)
             """,
             [id_hash, encode_notice(replacement), now]
           )
         end) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :mismatch}
      _ -> {:error, :store_unavailable}
    end
  end

  def replace_notice(db, identity, expected, replacement) when is_map(expected) do
    id_hash = key(identity)
    now = Map.get(replacement, :updated_at_ms) || System.system_time(:millisecond)

    case safe_db(fn ->
           DB.transaction(db, fn conn ->
             case Sqlite.query_one(
                    conn,
                    "SELECT notice_json, version FROM channels_supervision_notices WHERE identity_hash = ?1",
                    [id_hash]
                  ) do
               {:ok, [json, version]} ->
                 if decode_notice(json) == {:ok, expected} do
                   case Sqlite.exec_changes(
                          conn,
                          """
                          UPDATE channels_supervision_notices
                          SET notice_json = ?1, version = version + 1, updated_at_ms = ?2
                          WHERE identity_hash = ?3 AND version = ?4
                          """,
                          [encode_notice(replacement), now, id_hash, version]
                        ) do
                     {:ok, 1} -> :ok
                     {:ok, 0} -> {:error, :mismatch}
                     {:error, _} -> {:error, :store_unavailable}
                   end
                 else
                   {:error, :mismatch}
                 end

               {:ok, nil} ->
                 {:error, :mismatch}

               {:error, _} ->
                 {:error, :store_unavailable}
             end
           end)
         end) do
      :ok -> :ok
      {:error, :mismatch} -> {:error, :mismatch}
      _ -> {:error, :store_unavailable}
    end
  end

  @spec notices(DB.server()) :: {:ok, [notice()]} | {:error, atom()}
  def notices(db) do
    case safe_db(fn ->
           DB.query_all(db, "SELECT notice_json FROM channels_supervision_notices", [])
         end) do
      {:ok, rows} ->
        records =
          Enum.flat_map(rows, fn [json] ->
            case decode_notice(json) do
              {:ok, record} -> [record]
              _ -> []
            end
          end)

        {:ok, records}

      _ ->
        {:error, :store_unavailable}
    end
  end

  @doc false
  def delete_binding(db \\ DB, run_id) do
    safe_db(fn ->
      DB.exec(db, "DELETE FROM channels_supervision_bindings WHERE run_id_hash = ?1", [
        key(run_id)
      ])
    end)
  end

  @doc false
  def delete_notice(db \\ DB, identity) do
    safe_db(fn ->
      DB.exec(db, "DELETE FROM channels_supervision_notices WHERE identity_hash = ?1", [
        key(identity)
      ])
    end)
  end

  defp encode_binding(%{session_key: session_key, target: target}) do
    DB.encode_json!(%{
      "session_key" => session_key,
      "target" => encode_target(target)
    })
  end

  defp decode_binding(json) when is_binary(json) do
    with {:ok, %{"session_key" => session_key, "target" => target}} <- DB.decode_json(json),
         {:ok, decoded_target} <- decode_target(target) do
      {:ok, %{session_key: session_key, target: decoded_target}}
    else
      _ -> {:error, :store_unavailable}
    end
  end

  defp encode_notice(%{
         identity: {kind, id, run_id, status},
         target: target,
         text: text,
         delivery_state: delivery_state,
         attempts: attempts,
         reason: reason,
         updated_at_ms: updated_at_ms
       }) do
    DB.encode_json!(%{
      "identity" => [Atom.to_string(kind), id, run_id, Atom.to_string(status)],
      "target" => encode_target(target),
      "text" => text,
      "delivery_state" => Atom.to_string(delivery_state),
      "attempts" => attempts,
      "reason" => if(is_nil(reason), do: nil, else: Atom.to_string(reason)),
      "updated_at_ms" => updated_at_ms
    })
  end

  defp decode_notice(json) when is_binary(json) do
    with {:ok,
          %{
            "identity" => [kind, id, run_id, status],
            "target" => target,
            "text" => text,
            "delivery_state" => delivery_state,
            "attempts" => attempts,
            "reason" => reason,
            "updated_at_ms" => updated_at_ms
          }} <- DB.decode_json(json),
         {:ok, decoded_target} <- decode_target(target),
         {:ok, kind_atom} <- decode_atom(kind),
         {:ok, status_atom} <- decode_atom(status),
         {:ok, state_atom} <- decode_atom(delivery_state),
         {:ok, reason_atom} <- decode_nullable_atom(reason) do
      {:ok,
       %{
         identity: {kind_atom, id, run_id, status_atom},
         target: decoded_target,
         text: text,
         delivery_state: state_atom,
         attempts: attempts,
         reason: reason_atom,
         updated_at_ms: updated_at_ms
       }}
    else
      _ -> {:error, :store_unavailable}
    end
  end

  defp encode_target(%{channel_id: channel_id, account_id: account_id, peer: peer}) do
    %{
      "channel_id" => channel_id,
      "account_id" => account_id,
      "peer" => %{
        "kind" => Atom.to_string(peer.kind),
        "id" => peer.id,
        "thread_id" => peer[:thread_id]
      }
    }
  end

  defp decode_target(%{
         "channel_id" => channel_id,
         "account_id" => account_id,
         "peer" => %{"kind" => kind, "id" => id} = peer
       }) do
    with {:ok, kind_atom} <- decode_atom(kind) do
      {:ok,
       %{
         channel_id: channel_id,
         account_id: account_id,
         peer: %{
           kind: kind_atom,
           id: id,
           thread_id: Map.get(peer, "thread_id")
         }
       }}
    end
  end

  defp decode_target(_), do: {:error, :invalid_target}

  defp decode_nullable_atom(nil), do: {:ok, nil}
  defp decode_nullable_atom(value), do: decode_atom(value)

  defp decode_atom(value) when is_binary(value) do
    {:ok, String.to_existing_atom(value)}
  rescue
    ArgumentError -> {:error, :invalid_atom}
  end

  defp decode_atom(_), do: {:error, :invalid_atom}

  defp key(value), do: :crypto.hash(:sha256, :erlang.term_to_binary(value)) |> Base.encode16()

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
