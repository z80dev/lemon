defmodule LemonChannels.Telegram.KnownTargetStore do
  @moduledoc """
  Typed wrapper for Telegram known-target metadata backed by `LemonRuntime.DB`.
  """

  alias LemonCore.Sqlite
  alias LemonRuntime.DB
  alias LemonRuntime.DB.Safe, as: SafeDB
  alias LemonRuntime.DB.TermCodec

  @channel "telegram"
  @table :telegram_known_targets

  @doc "Logical table identifier for Telegram known targets."
  @spec table() :: atom()
  def table, do: @table

  @spec get(term()) :: term()
  def get(key) do
    case SafeDB.guard(fn ->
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

    SafeDB.guard(fn ->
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
    SafeDB.guard(fn ->
      DB.exec(
        "DELETE FROM channel_known_targets WHERE channel = ?1 AND target_key = ?2",
        [@channel, encode_key(key)]
      )
    end)
  end

  @spec list() :: list()
  def list do
    case SafeDB.guard(fn ->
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

  defp encode_key(key), do: DB.encode_json!(TermCodec.encode(key))

  defp encode_entry(key, value),
    do: DB.encode_json!(%{"k" => TermCodec.encode(key), "v" => TermCodec.encode(value)})

  defp decode_entry(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, %{"k" => k, "v" => v}} -> {:ok, {TermCodec.decode(k), TermCodec.decode(v)}}
      _ -> :error
    end
  end

  defp decode_entry_value(json) do
    case decode_entry(json) do
      {:ok, {_k, v}} -> v
      :error -> nil
    end
  end
end
