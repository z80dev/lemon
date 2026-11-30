defmodule LemonRouter.RoutingFeedbackStore do
  @moduledoc """
  Routing feedback store backed by the `routing_feedback` table in
  `LemonRuntime.DB` (eliminating the legacy separate `routing_feedback.sqlite3`
  database file).

  Records one row per finalized run, keyed by task fingerprint, and provides
  aggregate queries over outcome rates, durations, and sample sizes so the
  router can suggest a model that has outperformed the configured default
  (`best_model_for_context/2`).
  """

  use GenServer
  require Logger

  alias LemonCore.{Bus, Event, Sqlite}
  alias LemonCore.Events.RoutingFeedback
  alias LemonCore.Sqlite.Server, as: SqliteServer
  alias LemonRuntime.{CoreDB, DB}
  alias LemonRuntime.DB.Migrations
  alias LemonRuntime.DB.Safe, as: SafeDB

  @default_min_sample_size 5
  @default_min_success_rate 0.75
  @default_retention_ms 30 * 24 * 60 * 60 * 1000

  @insert_sql """
  INSERT INTO routing_feedback (fingerprint_key, outcome, duration_ms, recorded_at_ms, run_id)
  VALUES (?1, ?2, ?3, ?4, ?5)
  ON CONFLICT(run_id) DO NOTHING
  """

  @aggregate_sql """
  SELECT outcome, COUNT(*) as count, AVG(duration_ms) as avg_duration_ms
  FROM routing_feedback
  WHERE fingerprint_key = ?1
  GROUP BY outcome
  """

  @count_sql "SELECT COUNT(*) FROM routing_feedback WHERE fingerprint_key = ?1"
  @sweep_sql "DELETE FROM routing_feedback WHERE recorded_at_ms < ?1"

  @list_fingerprints_sql """
  SELECT fingerprint_key,
         COUNT(*) AS total,
         SUM(CASE WHEN outcome='success' THEN 1 ELSE 0 END) AS success_count,
         CAST(ROUND(AVG(CASE WHEN duration_ms IS NOT NULL THEN CAST(duration_ms AS REAL) END)) AS INTEGER) AS avg_duration_ms,
         MAX(recorded_at_ms) AS last_seen_ms
  FROM routing_feedback
  GROUP BY fingerprint_key
  ORDER BY total DESC
  """

  @store_stats_sql """
  SELECT COUNT(*) AS total_records,
         COUNT(DISTINCT fingerprint_key) AS unique_fingerprints,
         MIN(recorded_at_ms) AS oldest_ms,
         MAX(recorded_at_ms) AS newest_ms
  FROM routing_feedback
  """

  @best_model_sql """
  SELECT fingerprint_key,
         COUNT(*) AS total,
         SUM(CASE WHEN outcome='success' THEN 1 ELSE 0 END) AS success_count
  FROM routing_feedback
  WHERE fingerprint_key >= ?1 AND fingerprint_key < ?2
  GROUP BY fingerprint_key
  """

  # ── Public API ────────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    gen_opts = if is_nil(name), do: [], else: [name: name]
    GenServer.start_link(__MODULE__, Keyword.delete(opts, :name), gen_opts)
  end

  @doc "Returns the configured minimum sample size threshold."
  @spec min_sample_size() :: pos_integer()
  def min_sample_size do
    config = Application.get_env(:lemon_router, __MODULE__, [])
    Keyword.get(config, :min_sample_size, @default_min_sample_size)
  end

  @doc """
  Record a routing feedback sample for a fingerprint key.

  Fire-and-forget cast. Returns `:ok` immediately. If the GenServer is not
  running, the call is silently swallowed (non-fatal).
  """
  @spec record(String.t(), atom(), integer() | nil) :: :ok
  def record(fingerprint_key, outcome, duration_ms \\ nil)
      when is_binary(fingerprint_key) and is_atom(outcome) do
    GenServer.cast(__MODULE__, {:record, fingerprint_key, Atom.to_string(outcome), duration_ms})
  catch
    :exit, _ -> :ok
  end

  @doc "List all fingerprint keys with summary stats."
  @spec list_fingerprints() :: {:ok, [map()]} | {:error, term()}
  def list_fingerprints do
    GenServer.call(__MODULE__, :list_fingerprints, 5_000)
  catch
    :exit, _ -> {:error, :not_running}
  end

  @doc "Return store-level summary statistics."
  @spec store_stats() :: {:ok, map()} | {:error, term()}
  def store_stats do
    GenServer.call(__MODULE__, :store_stats, 5_000)
  catch
    :exit, _ -> {:error, :not_running}
  end

  @doc "Return aggregate stats for a fingerprint key."
  @spec aggregate(String.t()) ::
          {:ok, map()} | {:insufficient_data, non_neg_integer()}
  def aggregate(fingerprint_key) when is_binary(fingerprint_key) do
    GenServer.call(__MODULE__, {:aggregate, fingerprint_key}, 5_000)
  catch
    :exit, _ -> {:insufficient_data, 0}
  end

  @doc "Suggest a model for a context key (3-segment prefix) instead of `default_model`."
  @spec best_model_for_context(String.t(), String.t() | nil) :: {:ok, String.t()} | :keep_default
  def best_model_for_context(context_key, default_model) when is_binary(context_key) do
    GenServer.call(__MODULE__, {:best_model_for_context, context_key, default_model}, 5_000)
  catch
    :exit, _ -> :keep_default
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:lemon_router, __MODULE__, []), opts)

    if Keyword.get(config, :subscribe?, true) do
      Bus.subscribe("routing_feedback")
    end

    retention_ms = Keyword.get(config, :retention_ms, @default_retention_ms)
    min_samples = Keyword.get(config, :min_sample_size, @default_min_sample_size)
    min_success_rate = Keyword.get(config, :min_success_rate, @default_min_success_rate)

    case init_db_handle(opts, config) do
      {:ok, db, owns_db?} ->
        unless owns_db? do
          CoreDB.register_sweep(
            :routing_feedback,
            fn conn, now_ms -> Sqlite.exec(conn, @sweep_sql, [now_ms - retention_ms]) end,
            db
          )
        end

        {:ok,
         %{
           db: db,
           owns_db?: owns_db?,
           retention_ms: retention_ms,
           min_sample_size: min_samples,
           min_success_rate: min_success_rate
         }}

      {:error, reason} ->
        Logger.error("[RoutingFeedbackStore] init failed: #{inspect(reason)}")
        {:stop, {:init_failed, reason}}
    end
  end

  @impl true
  def handle_cast({:record, fingerprint_key, outcome_str, duration_ms}, state) do
    do_record_sample(state.db, fingerprint_key, outcome_str, duration_ms, nil)
    {:noreply, state}
  end

  @impl true
  def handle_call({:aggregate, fingerprint_key}, _from, state) do
    {:reply, do_aggregate(state, fingerprint_key), state}
  end

  def handle_call(:list_fingerprints, _from, state) do
    {:reply, do_list_fingerprints(state.db), state}
  end

  def handle_call(:store_stats, _from, state) do
    {:reply, do_store_stats(state.db), state}
  end

  def handle_call({:best_model_for_context, context_key, default_model}, _from, state) do
    {:reply, do_best_model_for_context(state, context_key, default_model), state}
  end

  @impl true
  def handle_info(
        %Event{
          type: :routing_feedback,
          payload: %RoutingFeedback{
            fingerprint_key: fingerprint_key,
            outcome: outcome,
            duration_ms: duration_ms
          },
          meta: meta
        },
        state
      )
      when is_binary(fingerprint_key) and is_atom(outcome) do
    run_id = if is_map(meta) and is_binary(meta[:run_id]), do: meta[:run_id]
    do_record_sample(state.db, fingerprint_key, Atom.to_string(outcome), duration_ms, run_id)
    {:noreply, state}
  end

  def handle_info(%Event{type: :routing_feedback, payload: payload}, state)
      when is_map(payload) and not is_struct(payload) do
    handle_info(
      %Event{
        type: :routing_feedback,
        ts_ms: Event.now_ms(),
        payload: RoutingFeedback.from_map(payload)
      },
      state
    )
  end

  def handle_info(:sweep, state) do
    cutoff = System.system_time(:millisecond) - state.retention_ms
    _ = safe_exec(state.db, @sweep_sql, [cutoff])
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{owns_db?: true, db: pid}) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # ── Private helpers ────────────────────────────────────────────────────────────

  defp init_db_handle(opts, config) do
    cond do
      Keyword.has_key?(opts, :db) ->
        {:ok, Keyword.fetch!(opts, :db), false}

      Keyword.has_key?(opts, :path) ->
        # Isolated test instances get a private in-memory SQLite server so they
        # never collide with LemonRuntime.DB and never create routing_feedback.sqlite3.
        case SqliteServer.start_link(path: :memory, migrations: Migrations.all(), sweep: false) do
          {:ok, pid} -> {:ok, pid, true}
          {:error, reason} -> {:error, reason}
        end

      Keyword.has_key?(config, :db) ->
        {:ok, Keyword.fetch!(config, :db), false}

      true ->
        {:ok, DB, false}
    end
  end

  defp do_record_sample(db, fingerprint_key, outcome_str, duration_ms, run_id) do
    now = System.system_time(:millisecond)

    case safe_exec(db, @insert_sql, [fingerprint_key, outcome_str, duration_ms, now, run_id]) do
      :ok -> :ok
      err -> Logger.warning("[RoutingFeedbackStore] record failed: #{inspect(err)}")
    end
  end

  defp do_aggregate(state, fingerprint_key) do
    total = fetch_count(state.db, fingerprint_key)

    if total < state.min_sample_size do
      {:insufficient_data, total}
    else
      case safe_query_all(state.db, @aggregate_sql, [fingerprint_key]) do
        {:ok, rows} ->
          {:ok, build_aggregate(fingerprint_key, total, rows)}

        {:error, reason} ->
          Logger.warning("[RoutingFeedbackStore] aggregate query failed: #{inspect(reason)}")
          {:insufficient_data, total}
      end
    end
  end

  defp fetch_count(db, fingerprint_key) do
    case safe_query_one(db, @count_sql, [fingerprint_key]) do
      {:ok, [n]} when is_integer(n) -> n
      _ -> 0
    end
  end

  defp build_aggregate(fingerprint_key, total, rows) do
    outcomes =
      Enum.reduce(rows, %{}, fn [outcome_str, count, _avg], acc ->
        atom = safe_to_atom(outcome_str)
        Map.put(acc, atom, count)
      end)

    mean_duration =
      rows
      |> Enum.filter(fn [_, _, avg] -> is_number(avg) end)
      |> case do
        [] ->
          nil

        valid_rows ->
          weighted_sum =
            Enum.reduce(valid_rows, 0.0, fn [_, count, avg], acc ->
              acc + count * avg
            end)

          total_with_duration = Enum.sum(Enum.map(valid_rows, fn [_, count, _] -> count end))
          if total_with_duration > 0, do: weighted_sum / total_with_duration, else: nil
      end

    success_count = Map.get(outcomes, :success, 0)
    success_rate = if total > 0, do: success_count / total, else: 0.0

    %{
      fingerprint_key: fingerprint_key,
      total: total,
      outcomes: outcomes,
      success_rate: Float.round(success_rate, 4),
      mean_duration_ms: if(mean_duration, do: round(mean_duration))
    }
  end

  defp do_list_fingerprints(db) do
    case safe_query_all(db, @list_fingerprints_sql, []) do
      {:ok, rows} ->
        entries =
          Enum.map(rows, fn [key, total, success_count, avg_dur, last_seen] ->
            %{
              fingerprint_key: key,
              total: total,
              success_count: success_count || 0,
              avg_duration_ms: avg_dur,
              last_seen_ms: last_seen
            }
          end)

        {:ok, entries}

      err ->
        Logger.warning("[RoutingFeedbackStore] list_fingerprints failed: #{inspect(err)}")
        {:error, :query_failed}
    end
  end

  defp do_store_stats(db) do
    case safe_query_one(db, @store_stats_sql, []) do
      {:ok, [total_records, unique_fps, oldest_ms, newest_ms]} ->
        {:ok,
         %{
           total_records: total_records,
           unique_fingerprints: unique_fps,
           oldest_ms: oldest_ms,
           newest_ms: newest_ms
         }}

      err ->
        Logger.warning("[RoutingFeedbackStore] store_stats failed: #{inspect(err)}")
        {:error, :query_failed}
    end
  end

  defp do_best_model_for_context(state, context_key, default_model) do
    case safe_query_all(state.db, @best_model_sql, [context_key <> "|", context_key <> "}"]) do
      {:ok, rows} ->
        rows
        |> models_by_stats()
        |> suggest(state, default_model)

      err ->
        Logger.warning("[RoutingFeedbackStore] best_model_for_context failed: #{inspect(err)}")
        :keep_default
    end
  end

  defp models_by_stats(rows) do
    Enum.reduce(rows, %{}, fn [fp_key, total, success_count], acc ->
      model = fp_key |> String.split("|") |> List.last()
      prev = Map.get(acc, model, %{total: 0, success_count: 0})

      Map.put(acc, model, %{
        total: prev.total + total,
        success_count: prev.success_count + (success_count || 0)
      })
    end)
  end

  defp suggest(by_model, state, default_model) do
    best =
      by_model
      |> Enum.filter(fn {model, %{total: total} = stats} ->
        model != "-" and total >= state.min_sample_size and
          success_rate(stats) >= state.min_success_rate
      end)
      |> Enum.max_by(fn {_model, stats} -> success_rate(stats) end, fn -> nil end)

    default_stats =
      by_model
      |> Enum.filter(fn {model, _stats} -> default_model?(model, default_model) end)
      |> Enum.reduce(%{total: 0, success_count: 0}, fn {_model, stats}, acc ->
        %{total: acc.total + stats.total, success_count: acc.success_count + stats.success_count}
      end)

    cond do
      is_nil(best) ->
        :keep_default

      not is_binary(default_model) ->
        {:ok, elem(best, 0)}

      default_model?(elem(best, 0), default_model) ->
        :keep_default

      default_stats.total >= state.min_sample_size and
          success_rate(elem(best, 1)) > success_rate(default_stats) ->
        {:ok, elem(best, 0)}

      true ->
        :keep_default
    end
  end

  defp success_rate(%{total: total, success_count: success}), do: success / max(total, 1)

  defp default_model?(model, default_model) when is_binary(default_model) do
    model == default_model or model == unprefixed(default_model)
  end

  defp default_model?(_model, _default_model), do: false

  defp unprefixed(selector) do
    case String.split(selector, [":", "/"], parts: 2) do
      [_provider, model] -> model
      [model] -> model
    end
  end

  defp safe_to_atom(str) when is_binary(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> :unknown
  end

  defp safe_exec(db, sql, params) do
    DB.exec(db, sql, params)
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_query_all(db, sql, params) do
    DB.query_all(db, sql, params)
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_query_one(db, sql, params) do
    DB.query_one(db, sql, params)
  catch
    :exit, reason -> {:error, reason}
  end
end
