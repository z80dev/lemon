defmodule LemonCore.NativeProcess do
  @moduledoc """
  Native launch seam with opt-in, eval-only durable ownership tracking.

  Without `:lemon_core, :native_process_ledger`, launches are unchanged. The eval
  harness configures a private SQLite ledger before application boot. Every
  tracked launch first syncs an intent, then opens a stdin-gated local process,
  syncs its birth/member witness, and only then releases execution. Failed
  observation or persistence never degrades to an untracked launch. The ledger
  is independent of application startup and of the coding ProcessStore.

  Tracking proves local process-group ownership, not containment of descendants
  which deliberately leave the group, remote work, or adapter-managed sessions.
  """

  use GenServer

  alias LemonCore.{Durable, ProcessGroup, Sqlite}

  @manifest_key "__manifest__"
  @manifest {:manifest, %{version: 1, kind: :native_processes}}
  @tag_key "$t"

  @schema_sql """
  CREATE TABLE IF NOT EXISTS native_ledger (
    row_key TEXT PRIMARY KEY,
    row_json TEXT NOT NULL
  );
  """

  @upsert_sql """
  INSERT INTO native_ledger (row_key, row_json)
  VALUES (?1, ?2)
  ON CONFLICT(row_key) DO UPDATE SET row_json = excluded.row_json
  """

  @doc false
  def manifest, do: @manifest

  @doc false
  def manifest_key, do: @manifest_key

  @doc false
  def schema_sql, do: @schema_sql

  @doc false
  def configure!(path) when is_binary(path) do
    # Set the opt-in first: any concurrent launch fails closed until init returns.
    Application.put_env(:lemon_core, :native_process_ledger, path)
    {:ok, _pid} = GenServer.start(__MODULE__, path, name: __MODULE__)
    :ok
  end

  @doc false
  def verify!(path), do: ^path = GenServer.call(__MODULE__, :path)

  @doc false
  def snapshot, do: GenServer.call(__MODULE__, :snapshot, :infinity)

  @doc false
  def read_ledger(path) when is_binary(path) do
    Sqlite.with_readonly(path, fn conn ->
      with {:ok, rows} <- Sqlite.query_all(conn, "SELECT row_key, row_json FROM native_ledger") do
        {:ok,
         Enum.map(rows, fn [_key, json] ->
           decode_row!(json)
         end)}
      end
    end)
  end

  @doc false
  def lookup_ledger(path, id) when is_binary(path) and is_binary(id) do
    case Sqlite.with_readonly(path, fn conn ->
           Sqlite.query_one(
             conn,
             "SELECT row_json FROM native_ledger WHERE row_key = ?1",
             [id]
           )
         end) do
      {:ok, nil} -> []
      {:ok, [json]} -> [decode_row!(json)]
      {:error, reason} -> raise "failed to read native process ledger: #{inspect(reason)}"
    end
  end

  def open(spec, opts) do
    case Application.get_env(:lemon_core, :native_process_ledger) do
      nil -> Port.open(spec, opts)
      path -> tracked_open(path, spec, opts)
    end
  end

  def cmd(command, args, opts \\ []) do
    case Application.get_env(:lemon_core, :native_process_ledger) do
      nil -> System.cmd(command, args, opts)
      _path -> tracked_cmd(command, args, opts)
    end
  end

  # Whole-workload support is explicit. Call before an operation whose native
  # group is not its whole workload (for example a debugger attachment).
  def unsupported! do
    if path = Application.get_env(:lemon_core, :native_process_ledger) do
      GenServer.call(__MODULE__, {:intent, path, :unsupported}, :infinity)
    end
  end

  def reject_unsupported!(nil), do: :ok

  def reject_unsupported!(id) do
    path = Application.fetch_env!(:lemon_core, :native_process_ledger)
    GenServer.call(__MODULE__, {:rejected, path, id}, :infinity)
  end

  defp tracked_open(path, spec, opts) do
    with {:unix, _} <- :os.type(),
         {:spawn_executable, executable} <- spec,
         executable = to_string(executable),
         true <- Path.type(executable) == :absolute,
         false <- Enum.any?(opts, &unsupported_option?/1) do
      args = Keyword.get(opts, :args, [])

      gated_args = [
        "-c",
        "( IFS= read -r lemon_gate ) && exec \"$@\"",
        "lemon-native",
        executable | args
      ]

      gated_opts = List.keystore(opts, :args, 0, {:args, gated_args})
      id = GenServer.call(__MODULE__, {:intent, path, :local}, :infinity)
      port = Port.open({:spawn_executable, "/bin/sh"}, gated_opts)

      try do
        {:os_pid, pid} = Port.info(port, :os_pid)
        {:ok, identity} = ProcessGroup.capture_workload_group(pid)
        :ok = GenServer.call(__MODULE__, {:captured, path, id, identity}, :infinity)
        true = Port.command(port, "\n")
        port
      catch
        kind, reason ->
          if Port.info(port), do: Port.close(port)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    else
      _ -> raise "native workload cannot be durably observed"
    end
  end

  defp unsupported_option?(:nouse_stdio), do: true
  defp unsupported_option?({:packet, _}), do: true
  defp unsupported_option?({:arg0, _}), do: true
  defp unsupported_option?(_), do: false

  defp tracked_cmd(command, args, opts) do
    executable = System.find_executable(command) || raise ArgumentError, "executable not found"
    {into, opts} = Keyword.pop(opts, :into, "")
    {timeout, opts} = Keyword.pop(opts, :timeout, :infinity)

    unless timeout == :infinity or (is_integer(timeout) and timeout > 0) do
      raise ArgumentError, "invalid tracked command timeout"
    end

    deadline =
      if timeout == :infinity, do: :infinity, else: System.monotonic_time(:millisecond) + timeout

    port_opts =
      Enum.reduce(opts, [:binary, :exit_status, :use_stdio, :hide, {:args, args}], fn
        {:stderr_to_stdout, true}, acc ->
          [:stderr_to_stdout | acc]

        {:stderr_to_stdout, false}, acc ->
          acc

        {:cd, cwd}, acc ->
          [{:cd, cwd} | acc]

        {:env, env}, acc ->
          converted =
            Enum.map(env, fn {key, value} ->
              {to_charlist(key), if(value in [nil, false], do: false, else: to_charlist(value))}
            end)

          [{:env, converted} | acc]

        {:parallelism, value}, acc ->
          [{:parallelism, value} | acc]

        option, _acc ->
          raise ArgumentError, "unsupported tracked command option: #{inspect(elem(option, 0))}"
      end)

    {acc, collector} = Collectable.into(into)

    try do
      port = open({:spawn_executable, executable}, port_opts)

      try do
        collect_command(port, acc, collector, deadline)
      after
        if Port.info(port), do: Port.close(port)
      end
    catch
      kind, reason ->
        collector.(acc, :halt)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp collect_command(port, acc, collector, deadline) do
    remaining =
      if deadline == :infinity,
        do: :infinity,
        else: max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} ->
        collect_command(port, collector.(acc, {:cont, data}), collector, deadline)

      {^port, {:exit_status, status}} ->
        {collector.(acc, :done), status}
    after
      remaining -> raise "native command timed out"
    end
  end

  @impl true
  def init(path) do
    # Refuse old ledgers before SQLite can open or mutate them.
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      _ -> raise "native process ledger already exists"
    end

    establish_directory!(Path.dirname(Path.expand(path)))

    {:ok, conn} = Sqlite.open(path)

    try do
      :ok = Sqlite.exec(conn, "PRAGMA journal_mode=DELETE")
      :ok = Sqlite.exec(conn, @schema_sql)
      File.chmod!(path, 0o600)
      persist_raw!(conn, path, @manifest_key, @manifest)
      :ok = Durable.sync_directory(Path.dirname(path))
    catch
      kind, reason ->
        _ = Sqlite.close(conn)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end

    Process.send_after(self(), :observe, 50)
    {:ok, %{path: path, conn: conn, active: %{}}}
  end

  @impl true
  def terminate(_reason, state) do
    _ = if state[:conn], do: Sqlite.close(state.conn)
    :ok
  end

  @impl true
  def handle_call(:path, _from, state), do: {:reply, state.path, state}

  def handle_call(:snapshot, _from, state) do
    state = observe(state)

    {:ok, raw_rows} =
      Sqlite.query_all(
        state.conn,
        "SELECT row_key, row_json FROM native_ledger WHERE row_key != ?1",
        [@manifest_key]
      )

    rows =
      Enum.reduce(raw_rows, [], fn [_key, json], acc ->
        case decode_row!(json) do
          @manifest -> acc
          row -> [row | acc]
        end
      end)

    {:reply, rows, state}
  end

  def handle_call({:intent, path, backend}, _from, %{path: path} = state) do
    id = System.unique_integer([:positive, :monotonic]) |> Integer.to_string()

    record = %{
      backend: backend,
      capacity_held: true,
      termination_confirmed: false,
      workload_identity: nil,
      root_exited: false
    }

    persist!(state.conn, state.path, id, record)
    {:reply, id, state}
  end

  def handle_call({:rejected, path, id}, _from, %{path: path} = state) do
    [{^id, %{backend: :unsupported, workload_identity: nil} = record, %{}}] =
      lookup!(state.conn, id)

    record =
      record
      |> Map.put(:capacity_held, false)
      |> Map.put(:launch_classification, :rejected)

    persist!(state.conn, state.path, id, record)
    {:reply, :ok, state}
  end

  def handle_call({:captured, path, id, identity}, _from, %{path: path} = state) do
    true = ProcessGroup.valid_identity?(identity)
    [{^id, %{backend: :local, workload_identity: nil} = record, %{}}] = lookup!(state.conn, id)
    record = %{record | workload_identity: identity}
    persist!(state.conn, state.path, id, record)
    {:reply, :ok, %{state | active: Map.put(state.active, id, record)}}
  end

  @impl true
  def handle_info(:observe, state) do
    state = observe(state)
    Process.send_after(self(), :observe, 50)
    {:noreply, state}
  end

  defp observe(state) do
    statuses =
      state.active
      |> Map.new(fn {id, record} -> {id, record.workload_identity} end)
      |> ProcessGroup.workload_group_statuses()

    active =
      Enum.reduce(state.active, %{}, fn {id, record}, active ->
        case Map.fetch!(statuses, id) do
          :terminated ->
            persist!(state.conn, state.path, id, %{
              record
              | termination_confirmed: true,
                capacity_held: false
            })

            active

          {_status, identity} ->
            updated = %{record | workload_identity: identity}
            if updated != record, do: persist!(state.conn, state.path, id, updated)
            Map.put(active, id, updated)
        end
      end)

    %{state | active: active}
  end

  defp lookup!(conn, id) do
    case Sqlite.query_one(conn, "SELECT row_json FROM native_ledger WHERE row_key = ?1", [id]) do
      {:ok, [json]} -> [decode_row!(json)]
      {:ok, nil} -> []
    end
  end

  defp persist!(conn, path, id, record) do
    persist_raw!(conn, path, id, {id, record, %{}})
  end

  defp persist_raw!(conn, path, row_key, row) do
    json = encode_row!(row)

    :ok =
      Sqlite.with_durability(conn, fn c ->
        Sqlite.transaction(c, fn tx ->
          Sqlite.exec(tx, @upsert_sql, [row_key, json])
        end)
      end)

    :ok = Durable.sync_file(path)
  end

  defp establish_directory!(directory) do
    case File.lstat(directory) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:error, :enoent} ->
        parent = Path.dirname(directory)
        establish_directory!(parent)
        File.mkdir!(directory)
        :ok = Durable.sync_directory(parent)

      _ ->
        raise "native process ledger directory unavailable"
    end
  end

  # Lossless tagged JSON codec shared with PairedCleanup (matches CodingAgent.StoreCodec).

  @doc false
  def encode_row!(term), do: term |> to_json() |> Jason.encode!()

  @doc false
  def decode_row(json) when is_binary(json) do
    with {:ok, decoded} <- Jason.decode(json) do
      {:ok, from_json(decoded)}
    end
  end

  @doc false
  def decode_row!(json) when is_binary(json), do: json |> Jason.decode!() |> from_json()

  defp to_json(nil), do: nil
  defp to_json(true), do: true
  defp to_json(false), do: false
  defp to_json(value) when is_integer(value) or is_float(value), do: value
  defp to_json(atom) when is_atom(atom), do: %{@tag_key => "a", "v" => Atom.to_string(atom)}

  defp to_json(bin) when is_binary(bin) do
    if String.valid?(bin), do: bin, else: %{@tag_key => "b", "v" => Base.encode64(bin)}
  end

  defp to_json(list) when is_list(list), do: Enum.map(list, &to_json/1)

  defp to_json(tuple) when is_tuple(tuple),
    do: %{@tag_key => "t", "v" => tuple |> Tuple.to_list() |> Enum.map(&to_json/1)}

  defp to_json(map) when is_map(map) do
    cond do
      map_size(map) == 0 ->
        %{}

      Enum.all?(map, fn {k, _} -> is_atom(k) end) ->
        %{
          @tag_key => "am",
          "v" => Map.new(map, fn {k, v} -> {Atom.to_string(k), to_json(v)} end)
        }

      Enum.all?(map, fn {k, _} -> is_binary(k) and k != @tag_key and String.valid?(k) end) ->
        Map.new(map, fn {k, v} -> {k, to_json(v)} end)

      true ->
        %{@tag_key => "m", "e" => Enum.map(map, fn {k, v} -> [to_json(k), to_json(v)] end)}
    end
  end

  defp to_json(_), do: nil

  defp from_json(%{@tag_key => "a", "v" => name}) when is_binary(name), do: String.to_atom(name)
  defp from_json(%{@tag_key => "b", "v" => b64}) when is_binary(b64), do: Base.decode64!(b64)

  defp from_json(%{@tag_key => "t", "v" => items}) when is_list(items),
    do: items |> Enum.map(&from_json/1) |> List.to_tuple()

  defp from_json(%{@tag_key => "am", "v" => map}) when is_map(map),
    do: Map.new(map, fn {k, v} -> {String.to_atom(k), from_json(v)} end)

  defp from_json(%{@tag_key => "m", "e" => entries}) when is_list(entries),
    do: Map.new(entries, fn [k, v] -> {from_json(k), from_json(v)} end)

  defp from_json(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, from_json(v)} end)
  defp from_json(list) when is_list(list), do: Enum.map(list, &from_json/1)
  defp from_json(primitive), do: primitive
end
