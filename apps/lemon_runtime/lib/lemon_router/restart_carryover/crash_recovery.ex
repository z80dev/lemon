defmodule LemonRouter.RestartCarryover.CrashRecovery do
  @moduledoc """
  Durable private restart descriptors and a bounded, content-free operator view
  backed by `router_crash_recovery` in `LemonRuntime.DB`.

  Descriptors are committed before dispatch, independently of the permanent,
  content-free admission fences. Boot recovery is serialized by RunOrchestrator;
  an uncertain mutation is never retried in the same boot. The three-attempt
  policy is shared with graceful carryover and counts before execution starts.
  """

  alias LemonCore.{ExecutionCommand, MapHelpers, ResumeToken, RunRequest, RunStore, Sqlite, Store}
  alias LemonRouter.{RestartCarryover, RunOrchestrator}
  alias LemonRuntime.CoreDB

  @table :router_crash_recovery
  @max_attempts 3
  @max_view 100

  def table, do: @table
  def max_attempts, do: @max_attempts

  @doc false
  def capture(%{request: %RunRequest{} = request, execution_request: command}, enabled?) do
    if enabled?, do: capture_resumable(request, command), else: :ok
  end

  defp capture_resumable(%RunRequest{} = request, command) do
    request = %RunRequest{
      request
      | cwd: command.cwd,
        resume: command.resume,
        tool_policy: command.tool_policy,
        meta: RunStore.execution_projection(request.meta || %{})
    }

    now = System.system_time(:millisecond)

    descriptor =
      case portable(request, command.meta || %{}) do
        {:ok, request} -> %{request: request, state: :ready}
        {:error, reason} -> %{state: :unresumable, reason: reason}
      end
      |> Map.put(:updated_at_ms, now)

    case put_descriptor_new(Store, request.run_id, descriptor) do
      :ok -> :ok
      {:error, :exists} -> :ok
      _ -> {:error, :outcome_unknown}
    end
  end

  defp portable(request, meta) do
    cond do
      MapHelpers.get_key(meta, :node) not in [nil, "", "local"] ->
        {:error, :remote_invocation}

      MapHelpers.get_key(meta, :invocation_proof_verified) == true or
          MapHelpers.get_key(meta, :mcp_servers) not in [nil, []] ->
        {:error, :invocation_bound}

      true ->
        RestartCarryover.portable_request(request)
    end
  end

  @doc false
  def bind_resume(run_id, %ResumeToken{engine: "lemon"} = resume) do
    case fetch_descriptor(Store, run_id) do
      {:ok, %{request: %RunRequest{} = request} = descriptor} ->
        command = %ExecutionCommand{
          run_id: run_id,
          session_key: request.session_key,
          prompt: request.prompt,
          meta: request.meta,
          tool_policy: request.tool_policy
        }

        with :ok <- LemonRouter.ResumeResolver.bind(resume, command),
             :ok <-
               cas_descriptor(
                 Store,
                 run_id,
                 descriptor,
                 %{descriptor | request: %{request | resume: resume}}
               ) do
          :ok
        end

      {:ok, _absent_or_unresumable} ->
        :ok

      _ ->
        {:error, :outcome_unknown}
    end
  end

  def bind_resume(_run_id, _resume), do: {:error, :invalid_resume}

  @doc false
  def continuation(run_id, attempt) do
    case fetch_descriptor(Store, run_id) do
      {:ok, %{request: %RunRequest{} = request}} ->
        with {:ok, calls} <- unknown_calls(request) do
          titles = Enum.map(calls, &"#{&1.name} (#{&1.id})")

          meta =
            request.meta
            |> Map.drop([:disable_auto_resume, "disable_auto_resume"])
            |> Map.merge(%{
              restart_continuation: true,
              crash_resume: true,
              restart_attempt: attempt
            })

          {:ok,
           %RunRequest{
             request
             | prompt: RestartCarryover.continue_prompt({:uncertain, titles}, request.prompt),
               images: [],
               queue_mode: :collect,
               meta: meta
           }}
        end

      {:ok, _} ->
        {:error, :unresumable}

      _ ->
        {:error, :unavailable}
    end
  end

  defp unknown_calls(%RunRequest{resume: nil}), do: {:ok, []}

  defp unknown_calls(%RunRequest{cwd: cwd, resume: resume}) do
    CodingAgent.ControlPlaneProvider.query(:interrupted_tool_calls, [cwd, resume])
  end

  @doc false
  def reconcile(admissions, opts \\ []) do
    abandon = Keyword.get(opts, :abandon, &RunOrchestrator.abandon_orphan/3)
    carried = carried_sources(Keyword.get(opts, :carryover, []))
    recover = Keyword.get(opts, :recover, &RunOrchestrator.recover_orphan/2)

    Enum.reduce(admissions, %{resumed: 0, abandoned: 0, skipped: 0, pending: 0}, fn
      {run_id, admission}, acc when is_binary(run_id) and is_map(admission) ->
        result =
          if MapSet.member?(carried, run_id),
            do: settle_orphan(fn -> abandon.(run_id, admission, :graceful_carryover) end),
            else: settle_orphan(fn -> recover.(run_id, admission) end)

        case result do
          {:ok, disposition} when disposition in [:resumed, :abandoned, :skipped] ->
            Map.update!(acc, disposition, &(&1 + 1))

          _ ->
            Map.update!(acc, :pending, &(&1 + 1))
        end

      _, acc ->
        acc
    end)
  end

  defp settle_orphan(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, :outcome_unknown}
  end

  defp carried_sources(rows) do
    for {_key, %{items: items}} <- rows,
        %{interrupted_run_id: original, request: %RunRequest{run_id: carried}} <- items,
        is_binary(original) and original != carried,
        into: MapSet.new(),
        do: original
  end

  @doc false
  def settle(server, run_id) do
    case fetch_descriptor(server, run_id) do
      {:ok, nil} ->
        :ok

      {:ok, %{state: :resumed, request: _request} = current} ->
        put_descriptor(server, run_id, Map.delete(current, :request))

      {:ok, %{state: :resumed}} ->
        :ok

      {:ok, %{state: :abandoned}} ->
        :ok

      {:ok, _} ->
        delete_descriptor(server, run_id)

      error ->
        error
    end
  end

  @doc false
  def record(run_id, state, reason, attempts) do
    replacement = %{
      state: state,
      reason: reason,
      attempts: attempts,
      updated_at_ms: System.system_time(:millisecond)
    }

    with {:ok, current} <- fetch_descriptor(Store, run_id) do
      descriptor =
        if state == :resumed and is_map(current),
          do: Map.merge(current, replacement),
          else: replacement

      put_descriptor(Store, run_id, descriptor)
    end
  end

  @doc "Return at most 100 recent recovery decisions, without prompts, paths or tool arguments."
  def operator_view(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 20) |> max(0) |> min(@max_view)

    with {:ok, rows} <- fetch_all_descriptors() do
      entries =
        rows
        |> Enum.filter(fn {_id, row} -> row[:state] in [:resumed, :abandoned] end)
        |> Enum.sort_by(fn {id, row} -> {-row.updated_at_ms, id} end)
        |> Enum.take(limit)
        |> Enum.map(fn {id, row} ->
          row |> Map.take([:state, :reason, :attempts, :updated_at_ms]) |> Map.put(:run_id, id)
        end)

      {:ok, entries}
    end
  end

  @doc false
  def fetch_descriptor(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      case CoreDB.query_one(
             "SELECT descriptor_json FROM router_crash_recovery WHERE run_id = ?1",
             [run_id]
           ) do
        {:ok, nil} ->
          {:ok, nil}

        {:ok, [json]} ->
          case CoreDB.decode_json(json) do
            {:ok, row} -> {:ok, row}
            _ -> {:error, :store_unavailable}
          end

        {:error, _} ->
          {:error, :store_unavailable}
      end
    else
      Store.fetch(server, @table, run_id)
    end
  end

  @doc false
  def delete_descriptor(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      CoreDB.write_durable(fn conn ->
        Sqlite.exec(conn, "DELETE FROM router_crash_recovery WHERE run_id = ?1", [run_id])
      end)
    else
      Store.delete(server, @table, run_id, durable: true)
    end
  end

  @doc false
  def fetch_all_descriptors do
    case CoreDB.query_all("SELECT run_id, descriptor_json FROM router_crash_recovery") do
      {:ok, rows} -> decode_descriptor_rows(rows, [])
      {:error, _} -> {:error, :store_unavailable}
    end
  end

  @doc false
  def clear_for_test do
    CoreDB.exec("DELETE FROM router_crash_recovery")
  end

  defp put_descriptor_new(server, run_id, descriptor) do
    if CoreDB.default_db?(server) do
      now = Map.get(descriptor, :updated_at_ms) || System.system_time(:millisecond)
      json = CoreDB.encode_json!(descriptor)

      CoreDB.write_durable(fn conn ->
        case Sqlite.exec_changes(
               conn,
               """
               INSERT OR IGNORE INTO router_crash_recovery
                 (run_id, descriptor_json, version, updated_at_ms)
               VALUES (?1, ?2, 1, ?3)
               """,
               [run_id, json, now]
             ) do
          {:ok, 1} -> :ok
          {:ok, 0} -> {:error, :exists}
          {:error, reason} -> {:error, reason}
        end
      end)
    else
      Store.put_new(server, @table, run_id, descriptor, durable: true)
    end
  end

  @doc false
  def put_descriptor(server \\ Store, run_id, descriptor) do
    if CoreDB.default_db?(server) do
      now = Map.get(descriptor, :updated_at_ms) || System.system_time(:millisecond)
      json = CoreDB.encode_json!(descriptor)

      CoreDB.write_durable(fn conn ->
        Sqlite.exec(
          conn,
          """
          INSERT INTO router_crash_recovery (run_id, descriptor_json, version, updated_at_ms)
          VALUES (?1, ?2, 1, ?3)
          ON CONFLICT(run_id) DO UPDATE SET
            descriptor_json = excluded.descriptor_json,
            version = router_crash_recovery.version + 1,
            updated_at_ms = excluded.updated_at_ms
          """,
          [run_id, json, now]
        )
      end)
    else
      Store.put(server, @table, run_id, descriptor, durable: true)
    end
  end

  defp cas_descriptor(server, run_id, expected, replacement) do
    if CoreDB.default_db?(server) do
      now = Map.get(replacement, :updated_at_ms) || System.system_time(:millisecond)
      json = CoreDB.encode_json!(replacement)

      CoreDB.write_durable(fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT descriptor_json, version FROM router_crash_recovery WHERE run_id = ?1",
               [run_id]
             ) do
          {:ok, [stored_json, version]} ->
            with {:ok, current} <- CoreDB.decode_json(stored_json),
                 true <- current == expected do
              case Sqlite.exec_changes(
                     conn,
                     """
                     UPDATE router_crash_recovery
                     SET descriptor_json = ?1, version = version + 1, updated_at_ms = ?2
                     WHERE run_id = ?3 AND version = ?4
                     """,
                     [json, now, run_id, version]
                   ) do
                {:ok, 1} -> :ok
                {:ok, 0} -> {:error, :mismatch}
                {:error, reason} -> {:error, reason}
              end
            else
              false -> {:error, :mismatch}
              {:error, _} -> {:error, :outcome_unknown}
            end

          {:ok, nil} ->
            {:error, :mismatch}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    else
      Store.compare_and_swap(server, @table, run_id, expected, replacement, durable: true)
    end
  end

  defp decode_descriptor_rows([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_descriptor_rows([[run_id, json] | rest], acc) do
    case CoreDB.decode_json(json) do
      {:ok, row} -> decode_descriptor_rows(rest, [{run_id, row} | acc])
      _ -> {:error, :store_unavailable}
    end
  end
end
