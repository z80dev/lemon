defmodule LemonAutomation.GoalSessionParticipant do
  @moduledoc """
  `LemonCore.SessionLifecycle.Participant` for the session goal: deleting a
  session clears its goal (emitting `:goal_cleared`, which stops goal loops).
  Reset keeps the goal; it states what the session is working toward, not
  conversation content.
  """

  @behaviour LemonCore.SessionLifecycle.Participant

  alias LemonAutomation.GoalStore

  @impl true
  def snapshot(session_key, :delete),
    do: GoalStore.snapshot_row(session_key)

  @impl true
  def delete(session_key, :delete, _row),
    do: GoalStore.clear(session_key, record_introspection: false)

  @impl true
  def verify_deleted(session_key, :delete, _row) do
    case GoalStore.snapshot_row(session_key) do
      {:ok, nil} -> :ok
      {:ok, _remaining} -> {:error, :rows_remain}
      {:error, _} = error -> error
    end
  end

  @impl true
  def restore(_session_key, :delete, row), do: GoalStore.restore_row(row)
end
