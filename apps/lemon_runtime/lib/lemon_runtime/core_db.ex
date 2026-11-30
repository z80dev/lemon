defmodule LemonRuntime.CoreDB do
  @moduledoc false

  alias LemonCore.{Sqlite, Store}
  alias LemonRuntime.DB

  @default_call_timeout_ms 5_000
  @test_hook_key {__MODULE__, :test_hook}

  @doc false
  @spec put_test_hook((atom(), map() -> term())) :: :ok
  def put_test_hook(fun) when is_function(fun, 2) do
    LemonCore.RuntimeCache.put(@test_hook_key, fun)
    :ok
  end

  @doc false
  @spec clear_test_hook() :: :ok
  def clear_test_hook do
    LemonCore.RuntimeCache.put(@test_hook_key, nil)
    :ok
  end

  @doc "Returns true when `server` targets the default runtime DB rather than a custom Store."
  @spec default_db?(term()) :: boolean()
  def default_db?(server), do: server in [Store, DB]

  @doc "Returns true when `db` process is currently registered and alive."
  @spec available?(DB.server()) :: boolean()
  def available?(db \\ DB), do: is_pid(GenServer.whereis(db))

  @doc "Runs a read query returning `{:ok, rows}` or `{:error, :store_unavailable}`."
  @spec query_all(String.t()) :: {:ok, [Sqlite.row()]} | {:error, :store_unavailable}
  def query_all(sql) when is_binary(sql), do: query_all(DB, sql, [])

  @spec query_all(DB.server() | String.t(), String.t() | [Sqlite.param()]) ::
          {:ok, [Sqlite.row()]} | {:error, :store_unavailable}
  def query_all(sql, params) when is_binary(sql) and is_list(params),
    do: query_all(DB, sql, params)

  def query_all(db, sql) when is_binary(sql), do: query_all(db, sql, [])

  @spec query_all(DB.server(), String.t(), [Sqlite.param()]) ::
          {:ok, [Sqlite.row()]} | {:error, :store_unavailable}
  def query_all(db, sql, params) when is_binary(sql) and is_list(params) do
    run_with_hook(:query_all, %{db: db, sql: sql, params: params}, :read, fn
      nil ->
        case safe_call(fn -> DB.query_all(db, sql, params) end, :read) do
          {:ok, rows} when is_list(rows) -> {:ok, rows}
          _ -> {:error, :store_unavailable}
        end

      in_db_fun ->
        case safe_call(
               fn ->
                 Sqlite.Server.transaction(
                   db,
                   fn conn ->
                     in_db_fun.(conn)
                     Sqlite.query_all(conn, sql, params)
                   end,
                   timeout: @default_call_timeout_ms
                 )
               end,
               :read
             ) do
          {:ok, rows} when is_list(rows) -> {:ok, rows}
          _ -> {:error, :store_unavailable}
        end
    end)
  end

  @doc "Runs a read query returning `{:ok, row | nil}` or `{:error, :store_unavailable}`."
  @spec query_one(String.t()) :: {:ok, Sqlite.row() | nil} | {:error, :store_unavailable}
  def query_one(sql) when is_binary(sql), do: query_one(DB, sql, [])

  @spec query_one(DB.server() | String.t(), String.t() | [Sqlite.param()]) ::
          {:ok, Sqlite.row() | nil} | {:error, :store_unavailable}
  def query_one(sql, params) when is_binary(sql) and is_list(params),
    do: query_one(DB, sql, params)

  def query_one(db, sql) when is_binary(sql), do: query_one(db, sql, [])

  @spec query_one(DB.server(), String.t(), [Sqlite.param()]) ::
          {:ok, Sqlite.row() | nil} | {:error, :store_unavailable}
  def query_one(db, sql, params) when is_binary(sql) and is_list(params) do
    run_with_hook(:query_one, %{db: db, sql: sql, params: params}, :read, fn
      nil ->
        case safe_call(fn -> DB.query_one(db, sql, params) end, :read) do
          {:ok, row} -> {:ok, row}
          _ -> {:error, :store_unavailable}
        end

      in_db_fun ->
        case safe_call(
               fn ->
                 Sqlite.Server.transaction(
                   db,
                   fn conn ->
                     in_db_fun.(conn)
                     Sqlite.query_one(conn, sql, params)
                   end,
                   timeout: @default_call_timeout_ms
                 )
               end,
               :read
             ) do
          {:ok, row} -> {:ok, row}
          _ -> {:error, :store_unavailable}
        end
    end)
  end

  @doc "Executes a write SQL statement."
  @spec exec(String.t()) :: :ok | {:error, term()}
  def exec(sql) when is_binary(sql), do: exec(DB, sql, [])

  @spec exec(DB.server() | String.t(), String.t() | [Sqlite.param()]) :: :ok | {:error, term()}
  def exec(sql, params) when is_binary(sql) and is_list(params), do: exec(DB, sql, params)
  def exec(db, sql) when is_binary(sql), do: exec(db, sql, [])

  @spec exec(DB.server(), String.t(), [Sqlite.param()]) :: :ok | {:error, term()}
  def exec(db, sql, params) when is_binary(sql) and is_list(params) do
    run_with_hook(:exec, %{db: db, sql: sql, params: params}, :write, fn
      nil ->
        safe_call(fn -> DB.exec(db, sql, params) end, :write)

      in_db_fun ->
        safe_call(
          fn ->
            Sqlite.Server.transaction(
              db,
              fn conn ->
                in_db_fun.(conn)
                Sqlite.exec(conn, sql, params)
              end,
              timeout: @default_call_timeout_ms
            )
          end,
          :write
        )
    end)
  end

  @doc "Executes a DML statement returning `{:ok, changes}`."
  @spec exec_changes(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def exec_changes(sql) when is_binary(sql), do: exec_changes(DB, sql, [])

  @spec exec_changes(DB.server() | String.t(), String.t() | [Sqlite.param()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def exec_changes(sql, params) when is_binary(sql) and is_list(params),
    do: exec_changes(DB, sql, params)

  def exec_changes(db, sql) when is_binary(sql), do: exec_changes(db, sql, [])

  @spec exec_changes(DB.server(), String.t(), [Sqlite.param()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def exec_changes(db, sql, params) when is_binary(sql) and is_list(params) do
    run_with_hook(:exec_changes, %{db: db, sql: sql, params: params}, :write, fn
      nil ->
        safe_call(fn -> DB.exec_changes(db, sql, params) end, :write)

      in_db_fun ->
        safe_call(
          fn ->
            Sqlite.Server.transaction(
              db,
              fn conn ->
                in_db_fun.(conn)
                Sqlite.exec_changes(conn, sql, params)
              end,
              timeout: @default_call_timeout_ms
            )
          end,
          :write
        )
    end)
  end

  @doc "Runs `fun.(conn)` inside a `BEGIN IMMEDIATE` transaction."
  @spec transaction((Sqlite.conn() -> term())) :: term()
  def transaction(fun) when is_function(fun, 1), do: transaction(DB, %{}, fun)

  @spec transaction(DB.server() | map(), (Sqlite.conn() -> term())) :: term()
  def transaction(meta, fun) when is_map(meta) and is_function(fun, 1),
    do: transaction(DB, meta, fun)

  def transaction(db, fun) when is_function(fun, 1), do: transaction(db, %{}, fun)

  @spec transaction(DB.server(), map(), (Sqlite.conn() -> term())) :: term()
  def transaction(db, meta, fun) when is_map(meta) and is_function(fun, 1) do
    run_with_hook(:transaction, Map.put(meta, :db, db), :write, fn
      nil ->
        safe_call(fn -> DB.transaction(db, fun) end, :write)

      in_db_fun ->
        safe_call(
          fn ->
            Sqlite.Server.transaction(
              db,
              fn conn ->
                in_db_fun.(conn)
                fun.(conn)
              end,
              timeout: @default_call_timeout_ms
            )
          end,
          :write
        )
    end)
  end

  @doc """
  Runs `fun.(conn)` inside a durable `BEGIN IMMEDIATE` transaction
  (`PRAGMA synchronous=FULL` + `fullfsync=ON` on Darwin).

  Any non-domain error (such as timeout or backend failure) is normalized to
  `{:error, :outcome_unknown}` unless listed in `preserved_errors`.
  """
  @spec write_durable((Sqlite.conn() -> term())) :: term()
  def write_durable(fun) when is_function(fun, 1),
    do: write_durable(DB, fun, [:exists, :mismatch], %{})

  @spec write_durable(
          DB.server() | (Sqlite.conn() -> term()),
          (Sqlite.conn() -> term()) | [atom()] | map()
        ) :: term()
  def write_durable(fun, preserved_errors)
      when is_function(fun, 1) and is_list(preserved_errors),
      do: write_durable(DB, fun, preserved_errors, %{})

  def write_durable(fun, meta) when is_function(fun, 1) and is_map(meta),
    do: write_durable(DB, fun, [:exists, :mismatch], meta)

  def write_durable(db, fun) when is_function(fun, 1),
    do: write_durable(db, fun, [:exists, :mismatch], %{})

  @spec write_durable(DB.server(), (Sqlite.conn() -> term()), [atom()], map()) :: term()
  def write_durable(db, fun, preserved_errors, meta \\ %{})
      when is_function(fun, 1) and is_list(preserved_errors) and is_map(meta) do
    result =
      run_with_hook(:write_durable, Map.put(meta, :db, db), :durable, fn
        nil ->
          safe_call(fn -> DB.write_durable(db, fun) end, :durable)

        in_db_fun ->
          safe_call(
            fn ->
              Sqlite.Server.write_durable(
                db,
                fn conn ->
                  in_db_fun.(conn)
                  fun.(conn)
                end,
                timeout: @default_call_timeout_ms
              )
            end,
            :durable
          )
      end)

    case result do
      {:error, reason} when is_atom(reason) ->
        if reason in preserved_errors, do: {:error, reason}, else: {:error, :outcome_unknown}

      {:error, {:already_finalized, _}} = error ->
        error

      {:error, _other} ->
        {:error, :outcome_unknown}

      other ->
        other
    end
  end

  @doc "Runs `fun.(conn)` durably without collapsing error reasons."
  @spec write_durable_raw(DB.server(), (Sqlite.conn() -> term())) :: term()
  def write_durable_raw(db \\ DB, fun) when is_function(fun, 1) do
    run_with_hook(:write_durable_raw, %{db: db}, :durable, fn
      nil ->
        safe_call(fn -> DB.write_durable(db, fun) end, :durable)

      in_db_fun ->
        safe_call(
          fn ->
            DB.write_durable(db, fn conn ->
              in_db_fun.(conn)
              fun.(conn)
            end)
          end,
          :durable
        )
    end)
  end

  @doc "Confirms `LemonRuntime.DB` is reachable without forcing a WAL checkpoint."
  @spec confirm_durable(DB.server()) :: :ok | {:error, :store_unavailable}
  def confirm_durable(db \\ DB) do
    run_with_hook(:confirm_durable, %{db: db}, :read, fn
      _ ->
        case safe_call(fn -> DB.ping(db) end, :read) do
          :ok -> :ok
          _ -> {:error, :store_unavailable}
        end
    end)
  end

  @doc "Checkpoints WAL (`TRUNCATE`) on `LemonRuntime.DB`."
  @spec sync(DB.server()) :: :ok | {:error, term()}
  def sync(db \\ DB) do
    run_with_hook(:sync, %{db: db}, :write, fn
      _ -> safe_call(fn -> DB.sync(db) end, :write)
    end)
  end

  @doc "Registers a periodic sweep job on `LemonRuntime.DB`, ignoring unavailability."
  @spec register_sweep(term(), LemonCore.Sqlite.Server.sweep_fun(), DB.server()) :: :ok
  def register_sweep(id, fun, db \\ DB) do
    if available?(db) do
      _ = safe_call(fn -> DB.register_sweep(db, id, fun) end, :read)
    end

    :ok
  end

  @doc "Registers all standard TTL sweeps for Core Runtime & Router tables."
  @spec register_default_sweeps(DB.server()) :: :ok
  def register_default_sweeps(db \\ DB) do
    Enum.each(
      [
        {"chat_states", :chat_states},
        {"exec_approvals_pending", :exec_approvals_pending},
        {"session_reset_previews", :session_reset_previews}
      ],
      fn {table, id} ->
        register_sweep(id, fn conn, now_ms -> DB.sweep_expired(conn, table, now_ms) end, db)
      end
    )

    compacted_tombstone =
      encode_json!(%{state: "aborted", reason_code: :aborted, expires_at_ms: nil})

    register_sweep(
      :router_abort_tombstones,
      fn conn, now_ms ->
        Sqlite.exec_changes(
          conn,
          """
          UPDATE router_abort_tombstones
          SET tombstone_json = ?1,
              expires_at_ms = NULL,
              version = version + 1,
              updated_at_ms = ?2
          WHERE expires_at_ms IS NOT NULL AND expires_at_ms <= ?2
          """,
          [compacted_tombstone, now_ms]
        )
      end,
      db
    )
  end

  @doc "Returns a stable string identifier for the current DB owner process."
  @spec owner_token(DB.server()) :: String.t() | nil
  def owner_token(db \\ DB) do
    case GenServer.whereis(db) do
      pid when is_pid(pid) -> "#{node(pid)}:#{List.to_string(:erlang.pid_to_list(pid))}"
      _ -> nil
    end
  end

  # ── Deterministic, zero-term_to_binary JSON codec ─────────────────────────

  @doc "Encodes an Elixir term as pure UTF-8 JSON."
  @spec encode_json(term()) :: {:ok, String.t()} | {:error, term()}
  def encode_json(term) do
    term |> to_json_value() |> Jason.encode()
  rescue
    error -> {:error, error}
  end

  @doc "Encodes an Elixir term as pure UTF-8 JSON, raising on error."
  @spec encode_json!(term()) :: String.t()
  def encode_json!(term), do: term |> to_json_value() |> Jason.encode!()

  @doc "Decodes JSON created by `encode_json/1` back into Elixir terms."
  @spec decode_json(String.t()) :: {:ok, term()} | {:error, term()}
  def decode_json(json) when is_binary(json) do
    with {:ok, raw} <- Jason.decode(json) do
      {:ok, from_json_value(raw)}
    end
  rescue
    error -> {:error, error}
  end

  def decode_json(_other), do: {:error, :invalid_json}

  @doc "Decodes JSON created by `encode_json!/1`, raising on error."
  @spec decode_json!(String.t()) :: term()
  def decode_json!(json) when is_binary(json) do
    json |> Jason.decode!() |> from_json_value()
  end

  @doc "Computes a deterministic SHA-256 digest of a term encoded as canonical JSON."
  @spec term_digest(term()) :: binary()
  def term_digest(term) do
    :crypto.hash(:sha256, canonical_iodata(to_json_value(term)))
  end

  defp to_json_value(nil), do: nil
  defp to_json_value(true), do: true
  defp to_json_value(false), do: false
  defp to_json_value(val) when is_integer(val) or is_float(val), do: val

  defp to_json_value(val) when is_binary(val) do
    if String.valid?(val) do
      val
    else
      %{"__t" => "bin", "v" => Base.encode64(val)}
    end
  end

  defp to_json_value(val) when is_atom(val) do
    %{"__t" => "atom", "v" => Atom.to_string(val)}
  end

  defp to_json_value(%MapSet{} = set) do
    %{"__t" => "mapset", "v" => Enum.map(MapSet.to_list(set), &to_json_value/1)}
  end

  defp to_json_value(%mod{} = struct) do
    fields =
      struct
      |> Map.from_struct()
      |> Map.new(fn {k, v} -> {Atom.to_string(k), to_json_value(v)} end)

    %{"__t" => "struct", "m" => Atom.to_string(mod), "f" => fields}
  end

  defp to_json_value(map) when is_map(map) do
    cond do
      map_size(map) == 0 ->
        %{}

      all_atom_keys?(map) ->
        %{
          "__t" => "amap",
          "v" => Map.new(map, fn {k, v} -> {Atom.to_string(k), to_json_value(v)} end)
        }

      all_plain_binary_keys?(map) ->
        Map.new(map, fn {k, v} -> {k, to_json_value(v)} end)

      true ->
        %{
          "__t" => "map",
          "v" => Enum.map(map, fn {k, v} -> [to_json_value(k), to_json_value(v)] end)
        }
    end
  end

  defp to_json_value(tuple) when is_tuple(tuple) do
    %{"__t" => "tuple", "v" => Enum.map(Tuple.to_list(tuple), &to_json_value/1)}
  end

  defp to_json_value(list) when is_list(list) do
    encode_list(list, [])
  end

  defp to_json_value(pid) when is_pid(pid) do
    %{
      "__t" => "pid",
      "n" => Atom.to_string(node(pid)),
      "v" => List.to_string(:erlang.pid_to_list(pid))
    }
  end

  defp to_json_value(other) do
    %{"__t" => "inspect", "v" => inspect(other)}
  end

  defp encode_list([], acc), do: Enum.reverse(acc)
  defp encode_list([h | t], acc), do: encode_list(t, [to_json_value(h) | acc])

  defp encode_list(improper_tail, acc) do
    %{"__t" => "improper", "h" => Enum.reverse(acc), "t" => to_json_value(improper_tail)}
  end

  defp all_atom_keys?(map) do
    Enum.all?(map, fn {k, _v} -> is_atom(k) end)
  end

  defp all_plain_binary_keys?(map) do
    Enum.all?(map, fn {k, _v} -> is_binary(k) and k != "__t" and String.valid?(k) end)
  end

  defp from_json_value(%{"__t" => "atom", "v" => str}) when is_binary(str) do
    safe_to_existing_atom(str)
  end

  defp from_json_value(%{"__t" => "bin", "v" => b64}) when is_binary(b64) do
    Base.decode64!(b64)
  end

  defp from_json_value(%{"__t" => "tuple", "v" => items}) when is_list(items) do
    items |> Enum.map(&from_json_value/1) |> List.to_tuple()
  end

  defp from_json_value(%{"__t" => "mapset", "v" => items}) when is_list(items) do
    items |> Enum.map(&from_json_value/1) |> MapSet.new()
  end

  defp from_json_value(%{"__t" => "amap", "v" => entries}) when is_map(entries) do
    Map.new(entries, fn {k, v} -> {safe_to_existing_atom(k), from_json_value(v)} end)
  end

  defp from_json_value(%{"__t" => "map", "v" => pairs}) when is_list(pairs) do
    Map.new(pairs, fn [k, v] -> {from_json_value(k), from_json_value(v)} end)
  end

  defp from_json_value(%{"__t" => "struct", "m" => mod_str, "f" => fields})
       when is_binary(mod_str) and is_map(fields) do
    decoded_fields =
      Map.new(fields, fn {k, v} -> {safe_to_existing_atom(k), from_json_value(v)} end)

    case safe_to_existing_module(mod_str) do
      {:ok, mod} -> struct(mod, decoded_fields)
      :error -> decoded_fields
    end
  end

  defp from_json_value(%{"__t" => "pid", "n" => node_str, "v" => pid_str})
       when is_binary(node_str) and is_binary(pid_str) do
    if node_str == Atom.to_string(node()) do
      try do
        :erlang.list_to_pid(String.to_charlist(pid_str))
      rescue
        ArgumentError -> nil
      end
    else
      nil
    end
  end

  defp from_json_value(%{"__t" => "improper", "h" => heads, "t" => tail}) when is_list(heads) do
    decoded_tail = from_json_value(tail)
    Enum.reduce(Enum.reverse(heads), decoded_tail, fn h, acc -> [from_json_value(h) | acc] end)
  end

  defp from_json_value(%{"__t" => "inspect", "v" => str}), do: str

  defp from_json_value(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, from_json_value(v)} end)
  end

  defp from_json_value(list) when is_list(list) do
    Enum.map(list, &from_json_value/1)
  end

  defp from_json_value(scalar), do: scalar

  defp safe_to_existing_atom(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> str
  end

  defp safe_to_existing_module(mod_str) do
    mod = String.to_existing_atom(mod_str)

    if Code.ensure_loaded?(mod) and function_exported?(mod, :__struct__, 0) do
      {:ok, mod}
    else
      :error
    end
  rescue
    ArgumentError -> :error
  end

  # Canonical JSON serialization with sorted object keys for stable digests.
  defp canonical_iodata(map) when is_map(map) do
    entries =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, v} -> [Jason.encode_to_iodata!(k), ":", canonical_iodata(v)] end)
      |> Enum.intersperse(",")

    ["{", entries, "}"]
  end

  defp canonical_iodata(list) when is_list(list) do
    ["[", Enum.intersperse(Enum.map(list, &canonical_iodata/1), ","), "]"]
  end

  defp canonical_iodata(scalar), do: Jason.encode_to_iodata!(scalar)

  # ── Safe GenServer error normalization ───────────────────────────────────

  defp run_with_hook(op, meta, kind, exec_fun) do
    case LemonCore.RuntimeCache.get(@test_hook_key, nil) do
      nil ->
        exec_fun.(nil)

      hook when is_function(hook, 2) ->
        case hook.(op, meta) do
          :passthrough ->
            exec_fun.(nil)

          :ok ->
            exec_fun.(nil)

          {:before_db, before_fun} when is_function(before_fun, 1) ->
            _ = DB.transaction(Map.get(meta, :db, DB), before_fun)
            exec_fun.(nil)

          {:in_db, in_db_fun} when is_function(in_db_fun, 1) ->
            exec_fun.(in_db_fun)

          {:after_db_error, reason} ->
            _ = exec_fun.(nil)

            case kind do
              :read -> {:error, :store_unavailable}
              _ -> {:error, reason}
            end

          :timeout ->
            case kind do
              :read -> {:error, :store_unavailable}
              _ -> {:error, :outcome_unknown}
            end

          {:error, reason} ->
            case kind do
              :read -> {:error, :store_unavailable}
              _ -> {:error, reason}
            end
        end
    end
  end

  defp safe_call(fun, kind) do
    fun.()
  catch
    :exit, {:noproc, _} ->
      {:error, :store_unavailable}

    :exit, {:shutdown, _} ->
      {:error, :store_unavailable}

    :exit, _reason ->
      case kind do
        :read -> {:error, :store_unavailable}
        :write -> {:error, :outcome_unknown}
        :durable -> {:error, :outcome_unknown}
      end
  end

  @doc false
  def default_call_timeout_ms, do: @default_call_timeout_ms
end
