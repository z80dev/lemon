defmodule LemonEvals.PairedCleanup do
  @moduledoc """
  Offline teardown of a paired attempt's private SQLite process and native
  ledgers.

  Configure before runtime boot and verify immediately afterwards. Run recovery
  only after the owning runtime has stopped. Recovery starts no applications,
  admits no work and never releases capacity or infers ownership from a PID or
  session. Only the shared local birth/member proof authorizes group signalling;
  escaped, remote and otherwise unobservable workloads fail closed.
  """

  alias CodingAgent.{ProcessStoreServer, StoreCodec}
  alias LemonCore.{Durable, NativeProcess, ProcessGroup, Sqlite}

  @sqlite_magic "SQLite format 3\0"
  @native_manifest {:manifest, %{version: 1, kind: :native_processes}}
  @native_manifest_key "__manifest__"

  @doc "Bind fresh private ledgers before runtime boot, never an operator's store."
  def configure! do
    path = System.fetch_env!("LEMON_EVAL_PROCESS_STORE")

    for file <- [path, path <> ".native"] do
      {:error, :enoent} = File.lstat(file)
    end

    # NativeProcess establishes the directory with durable creation barriers.
    :ok = NativeProcess.configure!(path <> ".native")

    {:ok, conn} = Sqlite.open(path)

    try do
      :ok = Sqlite.exec(conn, "PRAGMA journal_mode=DELETE")
      :ok = Sqlite.exec(conn, ProcessStoreServer.private_schema_sql())
      File.chmod!(path, 0o600)
      sync!(conn, path)
      :ok = Durable.sync_directory(Path.dirname(path))
    after
      :ok = Sqlite.close(conn)
    end

    Application.put_env(:coding_agent, :process_store_path, path)
    :ok
  end

  @doc "Require the booted store and native tracker to own the configured ledgers."
  def verify! do
    path = System.fetch_env!("LEMON_EVAL_PROCESS_STORE")

    %{
      state: %{db_path: ^path, storage_initialized: true, loaded_from_storage: true},
      info: %{backend: :sqlite, status: :open, path: ^path}
    } = ProcessStoreServer.storage_status()

    NativeProcess.verify!(path <> ".native")
    :ok
  end

  @doc "Recover both ledgers without booting a runtime; unknown evidence is an error."
  def recover(path) do
    deadline = System.monotonic_time(:millisecond) + 5_000

    # Visit both ledgers even when one fails. Never let SQLite create missing
    # evidence, or mistake a missing native declaration for an empty workload.
    results =
      Enum.map([{path, :processes}, {path <> ".native", :native}], fn {file, kind} ->
        recover_ledger(file, kind, deadline)
      end)

    if Enum.all?(results, &(&1 == :ok)), do: :ok, else: {:error, :cleanup_unverified}
  end

  defp recover_ledger(path, kind, deadline) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         true <- sqlite_file?(path),
         false <- ledger_open?(path),
         {:ok, conn} <- open_existing_ledger(path) do
      try do
        case load_ledger_rows(conn, kind) do
          {:ok, rows} ->
            Enum.reduce(rows, :ok, fn row, result ->
              case recover_record(conn, path, row, kind, deadline) do
                :ok -> result
                _ -> {:error, :cleanup_unverified}
              end
            end)

          _ ->
            {:error, :cleanup_unverified}
        end
      after
        _ = Sqlite.close(conn)
      end
    else
      _ -> {:error, :cleanup_unverified}
    end
  rescue
    _ -> {:error, :cleanup_unverified}
  catch
    _, _ -> {:error, :cleanup_unverified}
  end

  defp sqlite_file?(path) do
    case File.open(path, [:read, :binary], fn io -> IO.binread(io, 16) end) do
      {:ok, @sqlite_magic} -> true
      _ -> false
    end
  end

  defp open_existing_ledger(path) do
    with {:ok, conn} <- Sqlite.open(path, busy_timeout_ms: 0) do
      # Confirm no live writer holds an exclusive lock on the ledger.
      case Sqlite.exec(conn, "PRAGMA journal_mode=DELETE") do
        :ok ->
          case Sqlite.exec(conn, "BEGIN EXCLUSIVE; COMMIT;") do
            :ok ->
              {:ok, conn}

            {:error, reason} ->
              _ = Sqlite.close(conn)
              {:error, reason}
          end

        {:error, reason} ->
          _ = Sqlite.close(conn)
          {:error, reason}
      end
    end
  end

  defp ledger_open?(path) do
    expanded = Path.expand(path)
    process_store_owns?(expanded) or native_process_owns?(expanded)
  end

  defp process_store_owns?(expanded) do
    case Process.whereis(ProcessStoreServer) do
      pid when is_pid(pid) ->
        case ProcessStoreServer.storage_status(pid) do
          %{state: %{db_path: db_path, storage_initialized: true}} when is_binary(db_path) ->
            Path.expand(db_path) == expanded

          _ ->
            false
        end

      nil ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp native_process_owns?(expanded) do
    case Process.whereis(NativeProcess) do
      pid when is_pid(pid) ->
        case GenServer.call(pid, :path, 1_000) do
          ledger_path when is_binary(ledger_path) -> Path.expand(ledger_path) == expanded
          _ -> false
        end

      nil ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp load_ledger_rows(conn, :processes) do
    with {:ok, raw_rows} <-
           Sqlite.query_all(
             conn,
             "SELECT process_id, record_json, logs_json FROM coding_processes"
           ) do
      Enum.reduce_while(raw_rows, {:ok, []}, fn [id, record_json, logs_json], {:ok, acc} ->
        with {:ok, record} <- StoreCodec.decode(record_json),
             {:ok, logs} <- StoreCodec.decode(logs_json) do
          {:cont, {:ok, [{id, record, logs} | acc]}}
        else
          _ -> {:halt, {:error, :malformed_row}}
        end
      end)
    end
  end

  defp load_ledger_rows(conn, :native) do
    with {:ok, raw_rows} <-
           Sqlite.query_all(conn, "SELECT row_key, row_json FROM native_ledger"),
         {:ok, decoded} <- decode_native_rows(raw_rows),
         true <- has_exact_manifest?(decoded) do
      {:ok, Enum.map(decoded, fn {_key, row} -> row end)}
    else
      _ -> {:error, :cleanup_unverified}
    end
  end

  defp decode_native_rows(raw_rows) do
    Enum.reduce_while(raw_rows, {:ok, []}, fn [key, json], {:ok, acc} ->
      case NativeProcess.decode_row(json) do
        {:ok, row} -> {:cont, {:ok, [{key, row} | acc]}}
        {:error, _} -> {:halt, {:error, :malformed_row}}
      end
    end)
  end

  defp has_exact_manifest?(decoded) do
    case Enum.filter(decoded, fn {key, _row} -> key == @native_manifest_key end) do
      [{@native_manifest_key, row}] -> row == @native_manifest
      _ -> false
    end
  end

  defp recover_record(conn, path, row, kind, deadline) do
    case row do
      @native_manifest when kind == :native ->
        :ok

      {id, record, logs}
      when is_binary(id) and byte_size(id) > 0 and is_map(record) and
             (is_map(logs) or (kind == :processes and is_list(logs))) ->
        recover_declared_row(conn, path, row, kind, deadline)

      _ ->
        {:error, :cleanup_unverified}
    end
  rescue
    _ -> {:error, :cleanup_unverified}
  catch
    _, _ -> {:error, :cleanup_unverified}
  end

  defp recover_declared_row(
         _conn,
         _path,
         {_id,
          %{
            backend: :unsupported,
            workload_identity: nil,
            root_exited: false,
            capacity_held: false,
            termination_confirmed: false,
            launch_classification: :rejected
          }, _logs},
         :native,
         _deadline
       ),
       do: :ok

  defp recover_declared_row(
         conn,
         path,
         {_id,
          %{
            backend: :local,
            workload_identity: identity,
            root_exited: exited,
            capacity_held: held,
            termination_confirmed: confirmed
          }, _logs} = row,
         :native,
         deadline
       )
       when is_boolean(exited) and is_boolean(held) and is_boolean(confirmed) do
    if ProcessGroup.valid_identity?(identity),
      do: recover_row(conn, path, :native, row, deadline),
      else: {:error, :cleanup_unverified}
  end

  defp recover_declared_row(_conn, _path, _row, :native, _deadline),
    do: {:error, :cleanup_unverified}

  defp recover_declared_row(conn, path, row, :processes, deadline),
    do: recover_row(conn, path, :processes, row, deadline)

  # Durable terminal confirmation or a never-admitted queue entry can prove
  # that a process record without a workload witness needs no native recovery.
  defp recover_row(
         _conn,
         _path,
         _kind,
         {_id, %{termination_confirmed: true, capacity_held: false}, _logs},
         _deadline
       ),
       do: :ok

  defp recover_row(
         _conn,
         _path,
         _kind,
         {_id, %{capacity_held: false, launch_classification: classification} = record, _logs},
         _deadline
       )
       when classification in [:queued, :rejected, :expired, :canceled] do
    if Map.get(record, :workload_identity) == nil,
      do: :ok,
      else: {:error, :cleanup_unverified}
  end

  defp recover_row(
         conn,
         path,
         kind,
         {id, %{backend: :local, workload_identity: identity} = record, logs},
         deadline
       ) do
    if ProcessGroup.valid_identity?(identity) and is_boolean(Map.get(record, :root_exited, false)),
      do: recover_group(conn, path, kind, id, record, logs, deadline),
      else: {:error, :cleanup_unverified}
  end

  defp recover_row(_conn, _path, _kind, _row, _deadline), do: {:error, :cleanup_unverified}

  defp recover_group(conn, path, kind, id, record, logs, deadline) do
    identity = record.workload_identity
    root_exited = Map.get(record, :root_exited, false)

    case ProcessGroup.workload_group_status(identity, root_exited) do
      :terminated ->
        :ok

      {:alive, observed} ->
        # Persist in the SAME ledger, with a host-crash barrier, before signal.
        # An interrupted recovery must retain its surviving-member proof.
        record = remember(conn, path, kind, id, record, logs, observed)

        if System.monotonic_time(:millisecond) < deadline do
          persist = fn final ->
            _record = remember(conn, path, kind, id, record, logs, final)
            # A previous failed barrier may have left this same witness in SQLite.
            # Unchanged membership must never bypass the host-crash barrier.
            sync!(conn, path)
            :ok
          end

          case ProcessGroup.terminate(observed,
                 signal: :sigkill,
                 root_exited: root_exited,
                 before_signal: persist
               ) do
            {:terminated, _} ->
              :ok

            {:error, _, observed} ->
              _record = remember(conn, path, kind, id, record, logs, observed)
              {:error, :cleanup_unverified}
          end
        else
          {:error, :cleanup_unverified}
        end

      {:unknown, observed} ->
        _record = remember(conn, path, kind, id, record, logs, observed)
        {:error, :cleanup_unverified}
    end
  end

  defp remember(conn, path, kind, id, record, logs, identity) do
    updated = Map.put(record, :workload_identity, identity)

    if updated != record do
      persist_row!(conn, kind, id, updated, logs)
      sync!(conn, path)
    end

    updated
  end

  defp persist_row!(conn, :processes, id, record, logs) do
    now_ms = System.system_time(:millisecond)

    :ok =
      Sqlite.with_durability(conn, fn c ->
        Sqlite.transaction(c, fn tx ->
          Sqlite.exec(
            tx,
            """
            UPDATE coding_processes
            SET record_json = ?2, logs_json = ?3, updated_at_ms = ?4
            WHERE process_id = ?1
            """,
            [id, StoreCodec.encode!(record), StoreCodec.encode!(logs), now_ms]
          )
        end)
      end)
  end

  defp persist_row!(conn, :native, id, record, logs) do
    json = NativeProcess.encode_row!({id, record, logs})

    :ok =
      Sqlite.with_durability(conn, fn c ->
        Sqlite.transaction(c, fn tx ->
          Sqlite.exec(
            tx,
            "INSERT INTO native_ledger (row_key, row_json) VALUES (?1, ?2) ON CONFLICT(row_key) DO UPDATE SET row_json = excluded.row_json",
            [id, json]
          )
        end)
      end)
  end

  defp sync!(conn, path) do
    :ok =
      Sqlite.with_durability(conn, fn c ->
        Sqlite.transaction(c, fn _ -> :ok end)
      end)

    :ok = Durable.sync_file(path)
  end
end
