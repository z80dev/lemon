defmodule CodingAgent.ExpiryIndex do
  @moduledoc """
  Private O(log n) expiration index for CodingAgent store servers.

  Maintains two unnamed private ETS tables owned by the calling store server:
  an `:ordered_set` keyed by `{timestamp_ms, id}` and a `:set` keyed by `id`.
  Sweeps walk only the expired prefix without scanning retained rows or copying
  their logs/events.
  """

  @type t :: %{
          expiry: :ets.tid(),
          by_id: :ets.tid()
        }

  @doc "Creates a new private expiration index owned by the calling process."
  @spec new() :: t()
  def new do
    %{
      expiry: :ets.new(__MODULE__, [:ordered_set, :private]),
      by_id: :ets.new(__MODULE__, [:set, :private])
    }
  end

  @doc "Updates or removes the expiration index entry for `id`."
  @spec put(t(), term(), integer() | nil) :: :ok
  def put(index, id, timestamp_ms) do
    delete(index, id)

    if is_integer(timestamp_ms) do
      :ets.insert(index.expiry, {{timestamp_ms, id}})
      :ets.insert(index.by_id, {id, timestamp_ms})
    end

    :ok
  end

  @doc "Removes `id` from the expiration index if present."
  @spec delete(t(), term()) :: :ok
  def delete(index, id) do
    case :ets.take(index.by_id, id) do
      [{^id, timestamp_ms}] -> :ets.delete(index.expiry, {timestamp_ms, id})
      [] -> :ok
    end

    :ok
  end

  @doc "Clears all entries from the expiration index."
  @spec clear(t()) :: :ok
  def clear(index) do
    :ets.delete_all_objects(index.expiry)
    :ets.delete_all_objects(index.by_id)
    :ok
  end

  @doc "Returns all indexed IDs whose timestamp is `<= cutoff_ms`."
  @spec expired_ids(t(), integer()) :: [term()]
  def expired_ids(index, cutoff_ms) when is_integer(cutoff_ms) do
    collect_expired(index.expiry, :ets.first(index.expiry), cutoff_ms, [])
  end

  defp collect_expired(_table, :"$end_of_table", _cutoff, ids), do: ids

  defp collect_expired(table, {timestamp, id} = key, cutoff, ids) when timestamp <= cutoff do
    collect_expired(table, :ets.next(table, key), cutoff, [id | ids])
  end

  defp collect_expired(_table, _key, _cutoff, ids), do: ids
end
