defmodule LemonRouter.RunReceiptStore do
  @moduledoc """
  Content-free admission receipts, owned by the router and keyed by fixed run ID
  in `LemonRuntime.DB` (`run_receipts`).

  `fetch/1` distinguishes absence from storage failure. `put/1` writes the initial
  disposition once; `update/2` uses compare-and-swap and never creates a missing
  receipt. Only mode and target can change after admission. An optional private
  `:request_identity` digest binds orchestrator replay to its admission identity;
  it is not a wire projection field. Before retargeting a merge, the coordinator
  fences existing receipts as `:outcome_unknown` until the applied disposition
  is durable. Prompts, execution metadata and error terms are never retained here.
  """

  require Logger

  alias LemonCore.{MapHelpers, Sqlite, Store}
  alias LemonRouter.AdmissionStore
  alias LemonRuntime.CoreDB

  @table :run_receipts
  @keys [
    :run_id,
    :session_key,
    :agent_id,
    :profile_id,
    :dependent_profile_ids,
    :state,
    :effective_mode,
    :target_run_id,
    :request_identity,
    :terminal
  ]
  @modes [
    :new_run,
    :queued,
    :merged,
    :steer_pending,
    :steer,
    :steer_backlog_pending,
    :steer_backlog,
    :redirect_pending,
    :redirect,
    :interrupt
  ]

  @type receipt :: %{
          required(:run_id) => binary(),
          required(:session_key) => binary(),
          required(:state) => :accepted | :outcome_unknown,
          required(:effective_mode) => atom() | nil,
          required(:target_run_id) => binary() | nil,
          optional(:request_identity) => binary(),
          optional(:profile_id) => binary() | nil,
          optional(:agent_id) => binary() | nil,
          optional(:dependent_profile_ids) => [binary()],
          optional(:terminal) => true
        }

  @doc false
  def fetch_all do
    with {:ok, rows} <- CoreDB.query_all("SELECT run_id, receipt_json FROM run_receipts"),
         :ok <- confirm_durable(Store) do
      Enum.reduce_while(rows, {:ok, []}, fn [id, json], {:ok, acc} ->
        with {:ok, row} <- CoreDB.decode_json(json),
             {:ok, receipt} <- normalize(row, id) do
          {:cont, {:ok, [{id, receipt} | acc]}}
        else
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc false
  def retain_terminal_evidence(server \\ Store, run_id) do
    with {:ok, decision} <- LemonCore.TerminalOutbox.decision(server, run_id),
         {:ok, terminal?} <- terminal_evidence?(server, run_id, decision) do
      if terminal? do
        with :ok <- mark_admission_terminal(server, run_id),
             :ok <- mark_receipt_terminal(server, run_id) do
          LemonRouter.RestartCarryover.CrashRecovery.settle(server, run_id)
        end
      else
        :ok
      end
    end
  end

  defp terminal_evidence?(_server, _run_id, decision) when is_map(decision), do: {:ok, true}

  defp terminal_evidence?(server, run_id, nil) do
    with {:ok, record} <- Store.fetch(server, :runs, run_id) do
      {:ok, is_map(record) and is_map(MapHelpers.get_key(record, :summary))}
    end
  end

  @doc false
  def retain_terminal_evidence_best_effort(server \\ Store, run_id) do
    case retain_terminal_evidence(server, run_id) do
      :ok ->
        :ok

      error ->
        Logger.error(
          "Terminal run evidence was not retained run_id=#{inspect(run_id)} " <>
            "reason=#{LemonCore.StatusRedaction.inspect_reason(error)}"
        )

        error
    end
  end

  defp mark_admission_terminal(server, run_id) do
    case AdmissionStore.fetch_admission(server, run_id) do
      {:ok, nil} ->
        :ok

      {:ok, %{terminal: true}} ->
        :ok

      {:ok, current} when is_map(current) ->
        case AdmissionStore.cas_admission(
               server,
               run_id,
               current,
               Map.put(current, :terminal, true)
             ) do
          :ok -> :ok
          {:error, :mismatch} -> mark_admission_terminal(server, run_id)
          error -> error
        end

      _ ->
        {:error, :invalid_terminal_evidence}
    end
  end

  defp mark_receipt_terminal(server, run_id) do
    case fetch_raw_receipt(server, run_id) do
      {:ok, nil} ->
        :ok

      {:ok, %{terminal: true}} ->
        :ok

      {:ok, current} when is_map(current) ->
        case cas_receipt(server, run_id, current, Map.put(current, :terminal, true)) do
          :ok -> :ok
          {:error, :mismatch} -> mark_receipt_terminal(server, run_id)
          error -> error
        end

      _ ->
        {:error, :invalid_terminal_evidence}
    end
  end

  @spec fetch(Store.server(), binary()) :: {:ok, receipt() | nil} | {:error, term()}
  def fetch(server \\ Store, run_id) do
    case fetch_raw_receipt(server, run_id) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, receipt} ->
        with {:ok, receipt} <- normalize(receipt, run_id),
             :ok <- confirm_durable(server) do
          {:ok, receipt}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @spec put(Store.server(), receipt()) :: :ok | {:error, term()}
  def put(server \\ Store, receipt)

  def put(server, receipt) when is_map(receipt) do
    with {:ok, receipt} <-
           normalize(Map.delete(receipt, :dependent_profile_ids), Map.get(receipt, :run_id)),
         {:ok, admission} <- AdmissionStore.fetch_admission(server, receipt.run_id) do
      receipt =
        case LemonRouter.NativeLineage.dependent_profile_ids(admission) do
          [] -> receipt
          dependencies -> Map.put(receipt, :dependent_profile_ids, dependencies)
        end

      case put_receipt_new(server, receipt) do
        :ok ->
          retain_terminal_evidence(server, receipt.run_id)

        {:error, :exists} ->
          existing_receipt(server, receipt)

        {:error, _reason} = error ->
          error
      end
    end
  end

  def put(_server, _receipt), do: {:error, :invalid_receipt}

  @doc "Updates only an existing receipt's effective mode and invocation target."
  @spec update(Store.server(), binary(), map()) :: :ok | {:error, term()}
  def update(server \\ Store, run_id, changes) when is_map(changes) do
    case fetch(server, run_id) do
      {:ok, nil} ->
        :ok

      {:ok, current} ->
        replacement =
          current
          |> Map.merge(Map.take(changes, [:effective_mode, :target_run_id]))
          |> Map.put(:state, :accepted)

        with {:ok, replacement} <- normalize(replacement, run_id) do
          if replacement == current do
            :ok
          else
            case cas_receipt(server, run_id, current, replacement) do
              :ok -> :ok
              {:error, :mismatch} -> update(server, run_id, changes)
              {:error, _reason} = error -> error
            end
          end
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Durably fences an existing receipt before its merge target can change."
  @spec mark_unknown(Store.server(), binary()) :: :ok | {:error, term()}
  def mark_unknown(server \\ Store, run_id) do
    case fetch(server, run_id) do
      {:ok, nil} ->
        :ok

      {:ok, %{state: :outcome_unknown}} ->
        :ok

      {:ok, current} ->
        replacement = %{
          current
          | state: :outcome_unknown,
            effective_mode: nil,
            target_run_id: nil
        }

        case cas_receipt(server, run_id, current, replacement) do
          :ok -> :ok
          {:error, :mismatch} -> mark_unknown(server, run_id)
          {:error, _reason} = error -> error
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  def delete(server \\ Store, run_id), do: delete_for_test(server, run_id)

  @doc false
  def delete_for_test(server \\ Store, run_id) do
    if CoreDB.default_db?(server) do
      CoreDB.exec("DELETE FROM run_receipts WHERE run_id = ?1", [run_id])
    else
      Store.delete(server, @table, run_id)
    end
  end

  # -- DB / custom-store primitives -------------------------------------------

  defp fetch_raw_receipt(server, run_id) do
    if CoreDB.default_db?(server) do
      case CoreDB.query_one("SELECT receipt_json FROM run_receipts WHERE run_id = ?1", [run_id]) do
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

  defp put_receipt_new(server, receipt) do
    if CoreDB.default_db?(server) do
      now = System.system_time(:millisecond)
      json = CoreDB.encode_json!(receipt)
      mode = if receipt.effective_mode, do: Atom.to_string(receipt.effective_mode), else: nil
      terminal = if Map.get(receipt, :terminal) == true, do: 1, else: 0

      CoreDB.write_durable(fn conn ->
        case Sqlite.exec_changes(
               conn,
               """
               INSERT OR IGNORE INTO run_receipts
                 (run_id, session_key, state, effective_mode, target_run_id, terminal, receipt_json, version, updated_at_ms)
               VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1, ?8)
               """,
               [
                 receipt.run_id,
                 receipt.session_key,
                 Atom.to_string(receipt.state),
                 mode,
                 receipt.target_run_id,
                 terminal,
                 json,
                 now
               ]
             ) do
          {:ok, 1} -> :ok
          {:ok, 0} -> {:error, :exists}
          {:error, reason} -> {:error, reason}
        end
      end)
    else
      Store.put_new(server, @table, receipt.run_id, receipt, durable: true)
    end
  end

  defp cas_receipt(server, run_id, expected, replacement) do
    if CoreDB.default_db?(server) do
      now = System.system_time(:millisecond)
      json = CoreDB.encode_json!(replacement)

      mode =
        if Map.get(replacement, :effective_mode),
          do: Atom.to_string(replacement.effective_mode),
          else: nil

      terminal = if Map.get(replacement, :terminal) == true, do: 1, else: 0

      CoreDB.write_durable(fn conn ->
        case Sqlite.query_one(
               conn,
               "SELECT receipt_json, version FROM run_receipts WHERE run_id = ?1",
               [run_id]
             ) do
          {:ok, [stored_json, version]} ->
            with {:ok, current} <- CoreDB.decode_json(stored_json),
                 true <- current == expected do
              case Sqlite.exec_changes(
                     conn,
                     """
                     UPDATE run_receipts
                     SET session_key = ?1,
                         state = ?2,
                         effective_mode = ?3,
                         target_run_id = ?4,
                         terminal = ?5,
                         receipt_json = ?6,
                         version = version + 1,
                         updated_at_ms = ?7
                     WHERE run_id = ?8 AND version = ?9
                     """,
                     [
                       replacement.session_key,
                       Atom.to_string(replacement.state),
                       mode,
                       replacement.target_run_id,
                       terminal,
                       json,
                       now,
                       run_id,
                       version
                     ]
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

  defp existing_receipt(server, receipt) do
    case fetch(server, receipt.run_id) do
      {:ok, ^receipt} -> :ok
      {:ok, _other} -> {:error, :receipt_conflict}
      {:error, _reason} = error -> error
    end
  end

  defp confirm_durable(server) do
    result =
      if CoreDB.default_db?(server),
        do: CoreDB.confirm_durable(),
        else: Store.confirm_durable(server)

    case result do
      :ok -> :ok
      {:error, reason} -> {:error, {:sync_failed, reason}}
    end
  end

  defp normalize(
         %{
           run_id: run_id,
           session_key: session_key,
           state: :accepted,
           effective_mode: mode,
           target_run_id: target
         } = receipt,
         run_id
       )
       when is_binary(run_id) and run_id != "" and is_binary(session_key) and
              session_key != "" and mode in @modes and is_binary(target) and target != "" do
    normalize_identity(receipt)
  end

  defp normalize(
         %{
           run_id: run_id,
           session_key: session_key,
           state: :outcome_unknown,
           effective_mode: nil,
           target_run_id: nil
         } = receipt,
         run_id
       )
       when is_binary(run_id) and run_id != "" and is_binary(session_key) and session_key != "" do
    normalize_identity(receipt)
  end

  defp normalize(_receipt, _run_id), do: {:error, :invalid_receipt}

  defp normalize_identity(receipt) do
    dependencies = Map.get(receipt, :dependent_profile_ids, [])

    if is_list(dependencies) and Enum.all?(dependencies, &(is_binary(&1) and &1 != "")) do
      case Map.get(receipt, :request_identity) do
        nil -> {:ok, receipt |> Map.take(@keys) |> Map.delete(:request_identity)}
        identity when is_binary(identity) and identity != "" -> {:ok, Map.take(receipt, @keys)}
        _invalid -> {:error, :invalid_receipt}
      end
    else
      {:error, :invalid_receipt}
    end
  end
end
