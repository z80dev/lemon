defmodule LemonChannels.Telegram.KnownTargetStore do
  @moduledoc """
  Typed wrapper for Telegram known-target metadata backed by `LemonRuntime.DB`.
  """

  alias LemonCore.Sqlite
  alias LemonRuntime.DB

  @channel "telegram"
  @table :telegram_known_targets

  @doc "Logical table identifier for Telegram known targets."
  @spec table() :: atom()
  def table, do: @table

  @spec get(term()) :: term()
  def get(key) do
    case safe_db(fn ->
           DB.query_one(
             "SELECT target_json FROM channel_known_targets WHERE channel = ?1 AND target_key = ?2",
             [@channel, encode_key(key)]
           )
         end) do
      {:ok, [json]} -> decode_entry_value(json)
      _ -> nil
    end
  end

  @spec put(term(), map()) :: :ok | {:error, term()}
  def put(key, value) do
    now = System.system_time(:millisecond)
    encoded_key = encode_key(key)
    encoded_val = encode_entry(key, value)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO channel_known_targets (channel, target_key, target_json, updated_at_ms)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(channel, target_key) DO UPDATE SET
          target_json = excluded.target_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [@channel, encoded_key, encoded_val, now]
      )
    end)
  end

  @doc false
  def delete(key) do
    safe_db(fn ->
      DB.exec(
        "DELETE FROM channel_known_targets WHERE channel = ?1 AND target_key = ?2",
        [@channel, encode_key(key)]
      )
    end)
  end

  @spec list() :: list()
  def list do
    case safe_db(fn ->
           DB.query_all(
             "SELECT target_json FROM channel_known_targets WHERE channel = ?1",
             [@channel]
           )
         end) do
      {:ok, rows} -> decode_rows(rows)
      _ -> []
    end
  end

  @spec list_available() :: list()
  def list_available do
    if Process.whereis(DB) do
      list()
    else
      list_from_configured_db()
    end
  end

  defp list_from_configured_db do
    case DB.resolve_path() do
      path when is_binary(path) ->
        if File.exists?(path) do
          case Sqlite.with_readonly(path, fn conn ->
                 Sqlite.query_all(
                   conn,
                   "SELECT target_json FROM channel_known_targets WHERE channel = ?1",
                   [@channel]
                 )
               end) do
            {:ok, rows} -> decode_rows(rows)
            _ -> []
          end
        else
          []
        end

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp decode_rows(rows) do
    Enum.flat_map(rows, fn [json] ->
      case decode_entry(json) do
        {:ok, {k, v}} -> [{k, v}]
        :error -> []
      end
    end)
  end

  defp encode_key(key), do: DB.encode_json!(encode_term(key))

  defp encode_entry(key, value),
    do: DB.encode_json!(%{"k" => encode_term(key), "v" => encode_term(value)})

  defp decode_entry(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, %{"k" => k, "v" => v}} -> {:ok, {decode_term(k), decode_term(v)}}
      _ -> :error
    end
  end

  defp decode_entry_value(json) do
    case decode_entry(json) do
      {:ok, {_k, v}} -> v
      :error -> nil
    end
  end

  defp encode_term(tuple) when is_tuple(tuple),
    do: %{"__tuple__" => tuple |> Tuple.to_list() |> Enum.map(&encode_term/1)}

  defp encode_term(map) when is_map(map) do
    atom_keys = for {k, _} <- map, is_atom(k), do: Atom.to_string(k)

    base =
      Map.new(map, fn {k, v} ->
        {if(is_atom(k), do: Atom.to_string(k), else: to_string(k)), encode_term(v)}
      end)

    if atom_keys == [], do: base, else: Map.put(base, "__ak__", atom_keys)
  end

  defp encode_term(list) when is_list(list), do: Enum.map(list, &encode_term/1)
  defp encode_term(v) when is_boolean(v) or is_nil(v), do: v
  defp encode_term(v) when is_atom(v), do: %{"__atom__" => Atom.to_string(v)}
  defp encode_term(v), do: v

  defp decode_term(%{"__tuple__" => elems} = map) when map_size(map) == 1 and is_list(elems),
    do: elems |> Enum.map(&decode_term/1) |> List.to_tuple()

  defp decode_term(%{"__atom__" => name} = map) when map_size(map) == 1 and is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> name
  end

  defp decode_term(map) when is_map(map) do
    {atom_keys, rest} = Map.pop(map, "__ak__")
    atom_set = if is_list(atom_keys), do: MapSet.new(atom_keys), else: MapSet.new()

    Map.new(rest, fn {k, v} ->
      key =
        if MapSet.member?(atom_set, k) do
          try do
            String.to_existing_atom(k)
          rescue
            ArgumentError -> k
          end
        else
          k
        end

      {key, decode_term(v)}
    end)
  end

  defp decode_term(list) when is_list(list), do: Enum.map(list, &decode_term/1)
  defp decode_term(v), do: v

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
