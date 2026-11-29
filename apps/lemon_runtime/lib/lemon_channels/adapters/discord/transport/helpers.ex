defmodule LemonChannels.Adapters.Discord.Transport.Helpers do
  @moduledoc """
  Shared utility, configuration, interaction-option, and async task helpers for
  `LemonChannels.Adapters.Discord.Transport` and its submodules.
  """

  require Logger

  alias LemonChannels.Adapters.Discord.{AsyncSupervisor, ThreadResolver}

  def start_task(fun) do
    owner = Process.get(:discord_transport, self())

    case LemonCore.TaskSupervisor.start_child(
           AsyncSupervisor,
           fn ->
             Process.put(:discord_transport, owner)
             fun.()
           end
         ) do
      {:ok, _pid} = result ->
        result

      {:error, _reason} = error ->
        Logger.warning("discord background task admission failed; work will not be replayed")
        error
    end
  end

  def subscription(action, topic) do
    case Process.get(:discord_transport) do
      nil -> apply(LemonCore.Bus, action, [topic])
      owner -> send(owner, {:discord_subscription, action, topic})
    end
  end

  def interaction_user_id(interaction) do
    member_user_id =
      interaction |> map_get(:member) |> map_get(:user) |> map_get(:id) |> parse_id()

    member_user_id || interaction |> map_get(:user) |> map_get(:id) |> parse_id()
  end

  # Every interaction passes through ThreadResolver.put_location/1 on entry,
  # so these read the same {parent channel, thread} pair messages use.
  def interaction_channel_id(interaction), do: ThreadResolver.location!(interaction).channel_id
  def interaction_thread_id(interaction), do: ThreadResolver.location!(interaction).thread_id

  def option_value(interaction, option_name) do
    options =
      interaction
      |> map_get(:data)
      |> map_get(:options)

    options
    |> List.wrap()
    |> Enum.find_value(fn option ->
      if map_get(option, :name) == option_name, do: map_get(option, :value), else: nil
    end)
    |> normalize_blank()
  end

  def nested_option_value(interaction, subcommand, option_name) do
    options =
      interaction
      |> map_get(:data)
      |> map_get(:options)
      |> List.wrap()

    sub_options =
      Enum.find_value(options, [], fn option ->
        if map_get(option, :name) == subcommand, do: map_get(option, :options) || [], else: nil
      end)

    sub_options
    |> List.wrap()
    |> Enum.find_value(fn option ->
      if map_get(option, :name) == option_name, do: map_get(option, :value), else: nil
    end)
    |> normalize_blank()
  end

  def subcommand(interaction) do
    interaction
    |> map_get(:data)
    |> map_get(:options)
    |> List.wrap()
    |> List.first()
    |> map_get(:name)
  end

  # An absent list leaves channels unrestricted, but a configured list is a
  # closed set even when empty: revoking the last channel must stay deny-all
  # across restarts instead of reopening every channel.
  def parse_allowed_channel_ids(value) when is_list(value),
    do: value |> Enum.map(&parse_id/1) |> Enum.filter(&is_integer/1) |> MapSet.new()

  def parse_allowed_channel_ids(_), do: nil

  def parse_allowed_ids(value) when is_list(value) do
    ids = value |> Enum.map(&parse_id/1) |> Enum.filter(&is_integer/1)
    if ids == [], do: nil, else: MapSet.new(ids)
  end

  def parse_allowed_ids(_), do: nil

  def parse_id(value) when is_integer(value), do: value

  def parse_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, _} -> id
      :error -> nil
    end
  end

  def parse_id(_), do: nil

  def merge_config(base, nil), do: base
  def merge_config(base, cfg) when is_map(cfg), do: Map.merge(base || %{}, cfg)

  def merge_config(base, cfg) when is_list(cfg) do
    if Keyword.keyword?(cfg), do: Map.merge(base || %{}, Enum.into(cfg, %{})), else: base || %{}
  end

  def cfg_get(config, key, default \\ nil) when is_map(config) do
    Map.get(config, key, Map.get(config, Atom.to_string(key), default))
  end

  def normalize_blank(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  def normalize_blank(value) when is_integer(value) or is_boolean(value), do: value
  def normalize_blank(_), do: nil

  def maybe_to_string(value) when is_integer(value), do: Integer.to_string(value)
  def maybe_to_string(value) when is_binary(value), do: value
  def maybe_to_string(_), do: nil

  def map_get(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  def map_get(_, _), do: nil

  def maybe_put(map, _key, nil), do: map
  def maybe_put(map, key, value), do: Map.put(map, key, value)
end
