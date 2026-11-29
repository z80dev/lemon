defmodule LemonControlPlane.SessionMaintenance do
  @moduledoc false

  require Logger

  alias CodingAgent.ControlPlaneProvider
  alias LemonCore.{RuntimeCache, Sqlite}
  alias LemonRuntime.DB

  @table "session_maintenance_previews"
  @sweep_id :session_maintenance_previews_ttl
  # Operator-surface policy: ten-minute, single-use previews; at most 32 private
  # plans of 8 MiB each. Display bounds never truncate the authorized plan.
  @ttl_ms 600_000
  @max_previews 32
  @max_plan_bytes 8 * 1024 * 1024
  @display_limit 100

  @doc "Registers the periodic SQL TTL sweep for `session_maintenance_previews`."
  @spec register_sweeps(DB.server()) :: :ok
  def register_sweeps(db \\ DB) do
    ensure_sweep(db)
  end

  def maintenance(opts) do
    cutoff = Keyword.get(opts, :older_than_ms)

    cond do
      not is_integer(cutoff) or cutoff <= 0 ->
        {:error, :invalid_older_than_ms}

      Keyword.get(opts, :dry_run, true) != false ->
        preview(cutoff)

      true ->
        execute(cutoff, Keyword.get(opts, :confirm_token))
    end
  end

  defp preview(cutoff) do
    provider = ControlPlaneProvider.provider()

    with {:ok, plan} <- call(provider, :session_maintenance_plan, [cutoff]),
         true <- valid_plan?(plan),
         true <- :erlang.external_size(plan) <= @max_plan_bytes,
         {:ok, token} <- retain(provider, cutoff, plan) do
      {:ok, report(plan, cutoff, token, true)}
    else
      _ -> {:error, :maintenance_unavailable}
    end
  end

  defp retain(provider, cutoff, plan) do
    ensure_sweep(DB)

    locked(fn ->
      owner = Process.whereis(DB)
      now = System.system_time(:millisecond)

      case is_pid(owner) do
        true ->
          owner_tag = owner_token(owner)
          token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
          expires_at_ms = now + @ttl_ms
          sequence = System.unique_integer([:positive, :monotonic])

          entry = %{
            provider: provider,
            older_than_ms: cutoff,
            plan: plan,
            store_owner: owner,
            expires_at_ms: expires_at_ms,
            sequence: sequence
          }

          preview_json = encode_entry(entry)

          case safe_db(fn ->
                 DB.write_durable(owner, fn conn ->
                   with :ok <-
                          Sqlite.exec(
                            conn,
                            "DELETE FROM #{@table} WHERE expires_at_ms <= ?1 OR session_key != ?2",
                            [now, owner_tag]
                          ),
                        :ok <-
                          Sqlite.exec(
                            conn,
                            """
                            DELETE FROM #{@table}
                            WHERE token NOT IN (
                              SELECT token FROM #{@table}
                              WHERE session_key = ?1
                              ORDER BY version DESC
                              LIMIT ?2
                            )
                            """,
                            [owner_tag, @max_previews - 1]
                          ),
                        :ok <-
                          Sqlite.exec(
                            conn,
                            """
                            INSERT INTO #{@table} (token, session_key, preview_json, version, expires_at_ms)
                            VALUES (?1, ?2, ?3, ?4, ?5)
                            """,
                            [token, owner_tag, preview_json, sequence, expires_at_ms]
                          ) do
                     :ok
                   end
                 end)
               end) do
            :ok ->
              if Process.whereis(DB) == owner,
                do: {:ok, token},
                else: {:error, :maintenance_unavailable}

            _ ->
              {:error, :maintenance_unavailable}
          end

        false ->
          {:error, :maintenance_unavailable}
      end
    end)
  end

  defp execute(_cutoff, token) when not is_binary(token) or token == "",
    do: {:error, :confirmation_required}

  defp execute(cutoff, token) do
    with {:ok, entry} <- consume(cutoff, token) do
      report = report(entry.plan, cutoff, token, false)

      case execute_plan(entry.provider, entry.plan) do
        {:ok, result} -> finish(report, result, true)
        {:error, :confirmation_mismatch} -> {:error, :confirmation_mismatch}
        {:error, {:partial_failure, result}} -> finish(report, result, false)
        # Never reached: the consumed preview applied nothing.
        :not_dispatched -> {:error, :maintenance_unavailable}
        # Reached and failed, or answered malformed: deletions may have applied.
        _ -> {:error, :outcome_unknown}
      end
    end
  end

  defp consume(cutoff, token) do
    locked(fn ->
      case Process.whereis(DB) do
        owner when is_pid(owner) ->
          owner_tag = owner_token(owner)
          now = System.system_time(:millisecond)

          case safe_db(fn ->
                 DB.write_durable(owner, fn conn ->
                   case Sqlite.query_one(
                          conn,
                          "SELECT preview_json, session_key, expires_at_ms FROM #{@table} WHERE token = ?1",
                          [token]
                        ) do
                     {:ok, nil} ->
                       {:error, :confirmation_mismatch}

                     {:ok, [preview_json, session_key, expires_at_ms]} ->
                       # Consume durably before dispatch; never execute after an unknown write.
                       case Sqlite.exec_changes(
                              conn,
                              "DELETE FROM #{@table} WHERE token = ?1",
                              [token]
                            ) do
                         {:ok, 1} ->
                           {:ok, preview_json, session_key, expires_at_ms}

                         {:ok, 0} ->
                           {:error, :confirmation_mismatch}

                         {:error, _} ->
                           {:error, :maintenance_unavailable}
                       end

                     {:error, _} ->
                       {:error, :maintenance_unavailable}
                   end
                 end)
               end) do
            {:ok, preview_json, session_key, expires_at_ms} ->
              with {:ok, entry} <- decode_entry(preview_json),
                   true <- session_key == owner_tag,
                   true <- entry[:older_than_ms] == cutoff,
                   true <- entry[:provider] == ControlPlaneProvider.provider(),
                   true <- entry[:store_owner] == Process.whereis(DB),
                   true <- is_integer(expires_at_ms) and expires_at_ms > now,
                   true <- is_integer(entry[:expires_at_ms]) and entry.expires_at_ms > now do
                {:ok, entry}
              else
                _ -> {:error, :confirmation_mismatch}
              end

            {:error, :confirmation_mismatch} ->
              {:error, :confirmation_mismatch}

            _ ->
              {:error, :maintenance_unavailable}
          end

        _ ->
          {:error, :maintenance_unavailable}
      end
    end)
  end

  defp encode_entry(entry) do
    DB.encode_json!(%{
      "older_than_ms" => entry.older_than_ms,
      "provider" => Atom.to_string(entry.provider),
      "expires_at_ms" => entry.expires_at_ms,
      "sequence" => entry.sequence,
      "_etf" => entry |> :erlang.term_to_binary() |> Base.encode64()
    })
  end

  defp decode_entry(json) when is_binary(json) do
    with {:ok, %{"_etf" => encoded}} when is_binary(encoded) <- DB.decode_json(json),
         {:ok, bin} <- Base.decode64(encoded),
         %{} = entry <- :erlang.binary_to_term(bin, [:safe]) do
      {:ok, entry}
    else
      _ -> {:error, :invalid_preview}
    end
  rescue
    ArgumentError -> {:error, :invalid_preview}
  end

  defp owner_token(pid) when is_pid(pid) do
    pid |> :erlang.term_to_binary() |> Base.encode64()
  end

  defp finish(report, result, success?) when is_map(result) do
    archived = result[:archived_count]
    swept = result[:swept_count]

    if is_integer(archived) and archived >= 0 and archived <= report.archive_count and
         is_integer(swept) and swept >= 0 and swept <= report.orphan_count do
      verified =
        success? and result[:verified] == true and
          archived == report.archive_count and swept == report.orphan_count

      report = %{report | archived_count: archived, swept_count: swept, verified: verified}
      if verified, do: {:ok, report}, else: {:error, {:partial_failure, report}}
    else
      {:error, :outcome_unknown}
    end
  end

  defp finish(_report, _result, _success?), do: {:error, :outcome_unknown}

  defp report(plan, cutoff, token, dry_run) do
    %{
      dry_run: dry_run,
      older_than_ms: cutoff,
      confirmation_token: token,
      archive_count: Enum.count(plan.candidates, &(&1.kind == :archive)),
      orphan_count: Enum.count(plan.candidates, &(&1.kind == :orphan_artifact)),
      archived_count: 0,
      swept_count: 0,
      candidates:
        plan.candidates
        |> Enum.take(@display_limit)
        |> Enum.map(fn candidate ->
          %{
            kind: candidate.kind,
            id: Base.encode16(:crypto.hash(:sha256, candidate.id), case: :lower),
            bytes: candidate.bytes
          }
        end),
      verified: false
    }
  end

  defp valid_plan?(%{candidates: candidates}) when is_list(candidates) do
    Enum.all?(candidates, fn
      %{kind: kind, id: id, bytes: bytes}
      when kind in [:archive, :orphan_artifact] and is_binary(id) and
             is_integer(bytes) and bytes >= 0 ->
        true

      _ ->
        false
    end)
  end

  defp valid_plan?(_), do: false

  defp call(provider, function, args) do
    safe_invoke(provider, function, args,
      unavailable: {:error, :maintenance_unavailable},
      log: "SessionMaintenance plan",
      log_level: :warning
    )
  end

  defp execute_plan(provider, plan) do
    safe_invoke(provider, :session_maintenance_execute, [plan],
      unavailable: :not_dispatched,
      exception: {:error, :outcome_unknown},
      exit: {:error, :outcome_unknown},
      throw: {:error, :outcome_unknown},
      log: "SessionMaintenance execute"
    )
  end

  defp safe_invoke(module, function, args, opts) do
    if is_atom(module) and not is_nil(module) and Code.ensure_loaded?(module) and
         function_exported?(module, function, length(args)) do
      apply(module, function, args)
    else
      Keyword.get(opts, :unavailable)
    end
  rescue
    _ -> invoke_failed(module, function, args, opts, :exception, :exception)
  catch
    :exit, reason -> invoke_failed(module, function, args, opts, :exit, exit_class(reason))
    :throw, _ -> invoke_failed(module, function, args, opts, :throw, :throw)
  end

  defp invoke_failed(module, function, args, opts, kind, failure_class) do
    label = Keyword.get(opts, :log, "SessionMaintenance")
    default_level = if kind == :exit, do: :warning, else: :error
    level = Keyword.get(opts, :log_level, default_level)

    Logger.log(
      level,
      "#{label} callback failed callback=#{Exception.format_mfa(module, function, length(args))} " <>
        "failure_class=#{failure_class}"
    )

    Keyword.get(opts, kind, Keyword.get(opts, :unavailable))
  end

  defp exit_class(:noproc), do: :no_process
  defp exit_class({:noproc, _}), do: :no_process
  defp exit_class(:timeout), do: :timeout
  defp exit_class({:timeout, _}), do: :timeout
  defp exit_class(_), do: :exit

  defp locked(fun) do
    case :global.trans({{__MODULE__, :previews}, self()}, fun, [node()], 3) do
      :aborted -> {:error, :maintenance_unavailable}
      result -> result
    end
  end

  defp ensure_sweep(db) do
    with pid when is_pid(pid) <- GenServer.whereis(db) do
      cache_key = {:lemon_db_sweep, pid, @sweep_id}

      if safe_cache_get(cache_key) != true do
        _ = DB.register_sweep(db, @sweep_id, &DB.sweep_expired(&1, @table, &2))
        safe_cache_put(cache_key, true)
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_cache_get(key) do
    RuntimeCache.get(key)
  rescue
    ArgumentError -> nil
  end

  defp safe_cache_put(key, value) do
    RuntimeCache.put(key, value)
  rescue
    ArgumentError -> :ok
  end

  defp safe_db(fun) do
    fun.()
  rescue
    _ -> {:error, :maintenance_unavailable}
  catch
    :exit, _ -> {:error, :maintenance_unavailable}
  end
end
