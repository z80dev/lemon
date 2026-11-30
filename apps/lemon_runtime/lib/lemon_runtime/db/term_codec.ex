defmodule LemonRuntime.DB.TermCodec do
  @moduledoc """
  Lossless JSON-value encoding for Elixir terms stored in `LemonRuntime.DB` rows.

  Tuples become `%{"__tuple__" => [...]}`, atoms `%{"__atom__" => name}`, and maps
  record their atom keys under `"__ak__"`. Decoding only restores existing atoms;
  unknown atom names decode as strings. Encode the result with `Jason`.
  """

  @doc "Converts `term` into a JSON-encodable value."
  @spec encode(term()) :: term()
  def encode(tuple) when is_tuple(tuple),
    do: %{"__tuple__" => tuple |> Tuple.to_list() |> Enum.map(&encode/1)}

  def encode(map) when is_map(map) do
    atom_keys = for {k, _} <- map, is_atom(k), do: Atom.to_string(k)

    base =
      Map.new(map, fn {k, v} ->
        {if(is_atom(k), do: Atom.to_string(k), else: to_string(k)), encode(v)}
      end)

    if atom_keys == [], do: base, else: Map.put(base, "__ak__", atom_keys)
  end

  def encode(list) when is_list(list), do: Enum.map(list, &encode/1)
  def encode(v) when is_boolean(v) or is_nil(v), do: v
  def encode(v) when is_atom(v), do: %{"__atom__" => Atom.to_string(v)}
  def encode(v), do: v

  @doc "Restores a term produced by `encode/1` from its decoded JSON value."
  @spec decode(term()) :: term()
  def decode(%{"__tuple__" => elems} = map) when map_size(map) == 1 and is_list(elems),
    do: elems |> Enum.map(&decode/1) |> List.to_tuple()

  def decode(%{"__atom__" => name} = map) when map_size(map) == 1 and is_binary(name),
    do: existing_atom_or_string(name)

  def decode(map) when is_map(map) do
    {atom_keys, rest} = Map.pop(map, "__ak__")
    atom_set = if is_list(atom_keys), do: MapSet.new(atom_keys), else: MapSet.new()

    Map.new(rest, fn {k, v} ->
      key = if MapSet.member?(atom_set, k), do: existing_atom_or_string(k), else: k
      {key, decode(v)}
    end)
  end

  def decode(list) when is_list(list), do: Enum.map(list, &decode/1)
  def decode(v), do: v

  defp existing_atom_or_string(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> name
  end
end
