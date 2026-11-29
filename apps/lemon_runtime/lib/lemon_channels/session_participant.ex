defmodule LemonChannels.SessionParticipant do
  @moduledoc """
  `LemonCore.SessionLifecycle.Participant` for channel-owned session state.

  Delete and reset both remove the Telegram message→session and message→resume
  index rows of the session (a reply to an old message must not resume the
  deleted or reset conversation) and Discord's pending selected resume.
  """

  @behaviour LemonCore.SessionLifecycle.Participant

  alias LemonChannels.Telegram.ResumeIndexStore
  alias LemonRuntime.DB

  @impl true
  def snapshot(session_key, _operation) do
    with {:ok, index_rows} <- ResumeIndexStore.fetch_session_rows(session_key),
         {:ok, discord_rows} <- fetch_discord_selected_resume(session_key) do
      {:ok, %{index_rows: index_rows, discord_rows: discord_rows}}
    end
  end

  @impl true
  def delete(_session_key, _operation, %{index_rows: index_rows, discord_rows: discord_rows}) do
    with :ok <- ResumeIndexStore.delete_session_rows(index_rows),
         :ok <- delete_discord_selected_resumes(discord_rows) do
      :ok
    end
  end

  @impl true
  def verify_deleted(
        session_key,
        _operation,
        %{index_rows: index_rows, discord_rows: discord_rows}
      ) do
    with :ok <- ResumeIndexStore.verify_session_rows_deleted(session_key, index_rows),
         {:ok, []} <- fetch_discord_selected_resume(session_key),
         :ok <- verify_discord_rows_absent(discord_rows) do
      :ok
    else
      {:ok, _remaining} -> {:error, :rows_remain}
      error -> error
    end
  end

  @impl true
  def restore(_session_key, _operation, %{index_rows: index_rows, discord_rows: discord_rows}) do
    with :ok <- ResumeIndexStore.restore_session_rows(index_rows),
         :ok <- restore_discord_selected_resumes(discord_rows) do
      :ok
    end
  end

  defp fetch_discord_selected_resume(session_key) do
    case safe_db(fn ->
           DB.query_one(
             "SELECT resume_json, updated_at_ms FROM channel_selected_resumes WHERE channel = 'discord' AND scope_key = ?1",
             [session_key]
           )
         end) do
      {:ok, nil} -> {:ok, []}
      {:ok, [resume_json, updated_at_ms]} -> {:ok, [{session_key, resume_json, updated_at_ms}]}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  defp delete_discord_selected_resumes([]), do: :ok

  defp delete_discord_selected_resumes(rows) do
    Enum.reduce_while(rows, :ok, fn {scope_key, _json, _ts}, :ok ->
      case safe_db(fn ->
             DB.exec(
               "DELETE FROM channel_selected_resumes WHERE channel = 'discord' AND scope_key = ?1",
               [scope_key]
             )
           end) do
        :ok -> {:cont, :ok}
        {:error, _} -> {:halt, {:error, :store_unavailable}}
      end
    end)
  end

  defp verify_discord_rows_absent(rows) do
    Enum.reduce_while(rows, :ok, fn {scope_key, _json, _ts}, :ok ->
      case fetch_discord_selected_resume(scope_key) do
        {:ok, []} -> {:cont, :ok}
        {:ok, _remaining} -> {:halt, {:error, :rows_remain}}
        {:error, _} -> {:halt, {:error, :store_unavailable}}
      end
    end)
  end

  defp restore_discord_selected_resumes([]), do: :ok

  defp restore_discord_selected_resumes(rows) do
    Enum.reduce_while(rows, :ok, fn {scope_key, resume_json, updated_at_ms}, :ok ->
      case safe_db(fn ->
             DB.exec(
               """
               INSERT INTO channel_selected_resumes (channel, scope_key, resume_json, updated_at_ms)
               VALUES ('discord', ?1, ?2, ?3)
               ON CONFLICT(channel, scope_key) DO UPDATE SET
                 resume_json = excluded.resume_json,
                 updated_at_ms = excluded.updated_at_ms
               """,
               [scope_key, resume_json, updated_at_ms]
             )
           end) do
        :ok -> {:cont, :ok}
        {:error, _} -> {:halt, {:error, :store_unavailable}}
      end
    end)
  end

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
