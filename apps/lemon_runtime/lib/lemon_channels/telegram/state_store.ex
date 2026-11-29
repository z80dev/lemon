defmodule LemonChannels.Telegram.StateStore do
  @moduledoc """
  Typed wrapper for Telegram per-chat resume selection and thread generation
  state backed by `LemonRuntime.DB`. Model and thinking preferences live in
  `LemonCore.PolicyStore`.
  """

  alias LemonCore.ResumeToken
  alias LemonRuntime.DB

  @channel "telegram"

  @spec get_selected_resume(term()) :: term()
  def get_selected_resume(key) do
    case fetch_selected_resume(key) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  @doc "Strict read for admission: an unreadable selection is an error, never none."
  @spec fetch_selected_resume(term()) :: {:ok, term()} | {:error, :store_unavailable}
  def fetch_selected_resume(key) do
    case safe_db(fn ->
           DB.query_one(
             "SELECT resume_json FROM channel_selected_resumes WHERE channel = ?1 AND scope_key = ?2",
             [@channel, encode_key(key)]
           )
         end) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [json]} -> {:ok, decode_resume(json)}
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @spec put_selected_resume(term(), term()) :: :ok | {:error, term()}
  def put_selected_resume(key, value) do
    now = System.system_time(:millisecond)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO channel_selected_resumes (channel, scope_key, resume_json, updated_at_ms)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(channel, scope_key) DO UPDATE SET
          resume_json = excluded.resume_json,
          updated_at_ms = excluded.updated_at_ms
        """,
        [@channel, encode_key(key), encode_resume(value), now]
      )
    end)
  end

  @spec delete_selected_resume(term()) :: :ok | {:error, term()}
  def delete_selected_resume(key) do
    safe_db(fn ->
      DB.exec(
        "DELETE FROM channel_selected_resumes WHERE channel = ?1 AND scope_key = ?2",
        [@channel, encode_key(key)]
      )
    end)
  end

  @spec get_thread_generation(term()) :: term()
  def get_thread_generation(key) do
    case safe_db(fn ->
           DB.query_one(
             "SELECT generation FROM telegram_thread_generations WHERE thread_key = ?1",
             [encode_key(key)]
           )
         end) do
      {:ok, [gen]} when is_integer(gen) -> gen
      _ -> nil
    end
  end

  @spec put_thread_generation(term(), term()) :: :ok | {:error, term()}
  def put_thread_generation(key, value) do
    now = System.system_time(:millisecond)
    gen = normalize_generation(value)

    safe_db(fn ->
      DB.exec(
        """
        INSERT INTO telegram_thread_generations (thread_key, generation, updated_at_ms)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(thread_key) DO UPDATE SET
          generation = excluded.generation,
          updated_at_ms = excluded.updated_at_ms
        """,
        [encode_key(key), gen, now]
      )
    end)
  end

  @spec delete_thread_generation(term()) :: :ok | {:error, term()}
  def delete_thread_generation(key) do
    safe_db(fn ->
      DB.exec("DELETE FROM telegram_thread_generations WHERE thread_key = ?1", [encode_key(key)])
    end)
  end

  defp encode_key(key) when is_binary(key), do: key

  defp encode_key(key) when is_tuple(key),
    do: DB.encode_json!(%{"__tuple__" => Tuple.to_list(key)})

  defp encode_key(key), do: DB.encode_json!(key)

  defp encode_resume(%ResumeToken{engine: engine, value: value}) do
    DB.encode_json!(%{"__type__" => "resume_token", "engine" => engine, "value" => value})
  end

  defp encode_resume(value) when is_map(value) do
    atom_keys = for {k, _} <- value, is_atom(k), do: Atom.to_string(k)

    base =
      Map.new(value, fn {k, v} ->
        {if(is_atom(k), do: Atom.to_string(k), else: to_string(k)), v}
      end)

    DB.encode_json!(if(atom_keys == [], do: base, else: Map.put(base, "__ak__", atom_keys)))
  end

  defp encode_resume(value), do: DB.encode_json!(value)

  defp decode_resume(json) when is_binary(json) do
    case DB.decode_json(json) do
      {:ok, %{"__type__" => "resume_token", "engine" => engine, "value" => value}} ->
        %ResumeToken{engine: engine, value: value}

      {:ok, %{"__ak__" => atom_keys} = map} when is_list(atom_keys) ->
        atom_set = MapSet.new(atom_keys)

        map
        |> Map.delete("__ak__")
        |> Map.new(fn {k, v} ->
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

          {key, v}
        end)

      {:ok, other} ->
        other

      {:error, _} ->
        nil
    end
  end

  defp normalize_generation(gen) when is_integer(gen), do: gen
  defp normalize_generation(%{generation: gen}) when is_integer(gen), do: gen
  defp normalize_generation(%{"generation" => gen}) when is_integer(gen), do: gen
  defp normalize_generation(_), do: 0

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end
end
