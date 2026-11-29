defmodule LemonRouter.NativeFollowupAdmissionStore do
  @moduledoc false

  alias LemonCore.Sqlite
  alias LemonRuntime.CoreDB

  def fetch(profile_id) do
    locked(profile_id, fn ->
      with :ok <- CoreDB.confirm_durable(),
           {:ok, row} <-
             CoreDB.query_one(
               "SELECT config_json FROM native_followup_admissions WHERE profile_id = ?1",
               [profile_id]
             ) do
        case row do
          nil ->
            {:ok, nil}

          [json] ->
            case CoreDB.decode_json(json) do
              {:ok, config} -> {:ok, config}
              _ -> {:error, :store_unavailable}
            end
        end
      end
    end)
  end

  def put(%{profile_id: profile_id} = config) do
    locked(profile_id, fn ->
      now = System.system_time(:millisecond)
      json = CoreDB.encode_json!(config)

      case CoreDB.write_durable(fn conn ->
             Sqlite.exec(
               conn,
               """
               INSERT INTO native_followup_admissions (profile_id, config_json, updated_at_ms)
               VALUES (?1, ?2, ?3)
               ON CONFLICT(profile_id) DO UPDATE SET
                 config_json = excluded.config_json,
                 updated_at_ms = excluded.updated_at_ms
               """,
               [profile_id, json, now]
             )
           end) do
        :ok ->
          :ok

        error ->
          # A failed durable write must not leave newly published authority.
          _ =
            CoreDB.write_durable(fn conn ->
              Sqlite.exec(
                conn,
                "DELETE FROM native_followup_admissions WHERE profile_id = ?1",
                [profile_id]
              )
            end)

          error
      end
    end)
  end

  @doc false
  def delete(profile_id) do
    locked(profile_id, fn ->
      CoreDB.write_durable(fn conn ->
        Sqlite.exec(
          conn,
          "DELETE FROM native_followup_admissions WHERE profile_id = ?1",
          [profile_id]
        )
      end)
    end)
  end

  defp locked(profile_id, callback) do
    case :global.trans({{__MODULE__, profile_id}, self()}, callback, [node()], 3) do
      :aborted -> {:error, :store_unavailable}
      result -> result
    end
  end
end
