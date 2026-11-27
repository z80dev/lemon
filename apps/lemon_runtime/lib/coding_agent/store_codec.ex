defmodule CodingAgent.StoreCodec do
  @moduledoc """
  Lossless JSON codec for CodingAgent relational SQLite `*_json` columns.

  Encodes Elixir records, events, and logs into UTF-8 JSON text while preserving
  atom keys/values, tuples, structs, integer-keyed maps, and raw binary digests
  (such as SHA-256 fingerprints). Transient VM-local references (PIDs, ports,
  refs, functions) serialize as `nil` so persisted rows never fail encoding.
  """

  @tag_key "$t"

  @doc "Encodes an Elixir term to a JSON string."
  @spec encode!(term()) :: String.t()
  def encode!(term) do
    term
    |> to_json()
    |> Jason.encode!()
  end

  @doc "Decodes a JSON string previously encoded with `encode!/1`."
  @spec decode(String.t()) :: {:ok, term()} | {:error, term()}
  def decode(json) when is_binary(json) do
    with {:ok, decoded} <- Jason.decode(json) do
      {:ok, from_json(decoded)}
    end
  end

  @doc "Decodes a JSON string previously encoded with `encode!/1`, raising on error."
  @spec decode!(String.t()) :: term()
  def decode!(json) when is_binary(json) do
    json
    |> Jason.decode!()
    |> from_json()
  end

  @doc "Extracts a terminal base timestamp in milliseconds from a store record."
  @spec terminal_timestamp_ms(map()) :: integer() | nil
  def terminal_timestamp_ms(record) when is_map(record) do
    case record[:completed_at] || record[:updated_at] || record[:inserted_at] do
      timestamp when is_integer(timestamp) -> timestamp * 1_000
      _ -> nil
    end
  end

  def terminal_timestamp_ms(_), do: nil

  @doc "Normalizes a status atom or string into a non-empty string for SQLite columns."
  @spec status_string(term(), String.t()) :: String.t()
  def status_string(status, default \\ "unknown")

  def status_string(status, _default) when is_atom(status) and not is_nil(status),
    do: Atom.to_string(status)

  def status_string(status, _default) when is_binary(status) and status != "", do: status
  def status_string(_, default), do: default

  @doc "Converts a second-precision record field to milliseconds, falling back to `default_ms`."
  @spec seconds_to_ms(term(), integer()) :: integer()
  def seconds_to_ms(sec, _default_ms) when is_integer(sec), do: sec * 1_000
  def seconds_to_ms(_, default_ms), do: default_ms

  @doc "Encodes an arbitrary term into a JSON-compatible Elixir data structure."
  @spec to_json(term()) :: term()
  def to_json(nil), do: nil
  def to_json(true), do: true
  def to_json(false), do: false
  def to_json(value) when is_integer(value) or is_float(value), do: value

  def to_json(atom) when is_atom(atom) do
    %{@tag_key => "a", "v" => Atom.to_string(atom)}
  end

  def to_json(bin) when is_binary(bin) do
    if String.valid?(bin) do
      bin
    else
      %{@tag_key => "b", "v" => Base.encode64(bin)}
    end
  end

  def to_json(list) when is_list(list) do
    encode_list(list, [])
  end

  def to_json(tuple) when is_tuple(tuple) do
    %{@tag_key => "t", "v" => tuple |> Tuple.to_list() |> Enum.map(&to_json/1)}
  end

  def to_json(%mod{} = struct) do
    entries =
      struct
      |> Map.from_struct()
      |> Enum.map(fn {k, v} -> [to_json(k), to_json(v)] end)

    %{@tag_key => "s", "m" => Atom.to_string(mod), "e" => entries}
  end

  def to_json(map) when is_map(map) do
    cond do
      map_size(map) == 0 ->
        %{}

      all_atom_keys?(map) ->
        %{
          @tag_key => "am",
          "v" => Map.new(map, fn {k, v} -> {Atom.to_string(k), to_json(v)} end)
        }

      plain_string_map?(map) ->
        Map.new(map, fn {k, v} -> {k, to_json(v)} end)

      true ->
        %{
          @tag_key => "m",
          "e" => Enum.map(map, fn {k, v} -> [to_json(k), to_json(v)] end)
        }
    end
  end

  # Transient BEAM terms (refs, pids, ports, functions) cannot survive restarts.
  def to_json(_transient), do: nil

  @doc "Decodes a JSON-compatible Elixir data structure back to its original Elixir term."
  @spec from_json(term()) :: term()
  def from_json(%{@tag_key => "a", "v" => name}) when is_binary(name) do
    String.to_atom(name)
  end

  def from_json(%{@tag_key => "b", "v" => b64}) when is_binary(b64) do
    Base.decode64!(b64)
  end

  def from_json(%{@tag_key => "t", "v" => items}) when is_list(items) do
    items |> Enum.map(&from_json/1) |> List.to_tuple()
  end

  def from_json(%{@tag_key => "il", "h" => head, "tl" => tail}) when is_list(head) do
    Enum.reduce(Enum.reverse(head), from_json(tail), fn item, acc -> [from_json(item) | acc] end)
  end

  def from_json(%{@tag_key => "s", "m" => mod_name, "e" => entries})
      when is_binary(mod_name) and is_list(entries) do
    mod = String.to_atom(mod_name)

    fields =
      Map.new(entries, fn [k, v] ->
        {from_json(k), from_json(v)}
      end)

    struct(mod, fields)
  end

  def from_json(%{@tag_key => "am", "v" => map}) when is_map(map) do
    Map.new(map, fn {k, v} -> {String.to_atom(k), from_json(v)} end)
  end

  def from_json(%{@tag_key => "m", "e" => entries}) when is_list(entries) do
    Map.new(entries, fn [k, v] -> {from_json(k), from_json(v)} end)
  end

  def from_json(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, from_json(v)} end)
  end

  def from_json(list) when is_list(list) do
    Enum.map(list, &from_json/1)
  end

  def from_json(primitive), do: primitive

  defp encode_list([], acc), do: Enum.reverse(acc)

  defp encode_list([head | tail], acc) when is_list(tail),
    do: encode_list(tail, [to_json(head) | acc])

  defp encode_list([head | tail], acc) do
    %{@tag_key => "il", "h" => Enum.reverse([to_json(head) | acc]), "tl" => to_json(tail)}
  end

  defp all_atom_keys?(map) do
    Enum.all?(map, fn {k, _v} -> is_atom(k) end)
  end

  defp plain_string_map?(map) do
    Enum.all?(map, fn {k, _v} -> is_binary(k) and k != @tag_key and String.valid?(k) end)
  end
end
