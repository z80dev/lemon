defmodule CodingAgent.TaskProgressBindingServer do
  @moduledoc """
  GenServer that owns transient ETS tables for task progress bindings.

  This store is intentionally ETS-only and transient. It maintains a primary
  binding table keyed by `child_run_id`, a secondary index keyed by `task_id`,
  and a private expiration index swept periodically in this owner's mailbox.
  """

  use GenServer

  alias CodingAgent.ExpiryIndex

  @binding_table :coding_agent_task_progress_bindings
  @task_index_table :coding_agent_task_progress_binding_task_index
  @default_ttl_seconds 86_400
  @default_cleanup_interval_seconds 300

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case GenServer.start_link(__MODULE__, opts, name: name) do
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  def binding_table_name, do: @binding_table
  def task_index_table_name, do: @task_index_table

  def ensure_tables(server \\ __MODULE__) do
    GenServer.call(server, :ensure_tables, 5_000)
  end

  def cleanup(server \\ __MODULE__, ttl_seconds \\ @default_ttl_seconds) do
    GenServer.call(server, {:cleanup, ttl_seconds}, 30_000)
  end

  def put_binding(server \\ __MODULE__, binding) when is_map(binding) do
    GenServer.call(server, {:put_binding, binding}, 5_000)
  end

  def mark_completed(server \\ __MODULE__, child_run_id) when is_binary(child_run_id) do
    GenServer.call(server, {:mark_completed, child_run_id}, 5_000)
  end

  def delete_binding(server \\ __MODULE__, child_run_id) when is_binary(child_run_id) do
    GenServer.call(server, {:delete_binding, child_run_id}, 5_000)
  end

  def clear(server \\ __MODULE__) do
    GenServer.call(server, :clear, 5_000)
  end

  def get_by_task_id(server \\ __MODULE__, task_id) when is_binary(task_id) do
    GenServer.call(server, {:get_by_task_id, task_id}, 5_000)
  end

  def get_by_child_run_id(server \\ __MODULE__, child_run_id) when is_binary(child_run_id) do
    GenServer.call(server, {:get_by_child_run_id, child_run_id}, 5_000)
  end

  def list_all(server \\ __MODULE__) do
    GenServer.call(server, :list_all, 5_000)
  end

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, _} -> {:state, :redacted}
      {:message, _} -> {:message, :redacted}
      {:reason, _} -> {:reason, :redacted}
      {:log, _} -> {:log, []}
      pair -> pair
    end)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    table = Keyword.get(opts, :table, @binding_table)

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :protected, :set, read_concurrency: true])
    end

    if :ets.whereis(@task_index_table) == :undefined do
      :ets.new(@task_index_table, [:named_table, :protected, :set, read_concurrency: true])
    end

    schedule_cleanup()

    {:ok,
     %{
       table: table,
       task_index_table: @task_index_table,
       expiry_index: ExpiryIndex.new()
     }}
  end

  @impl true
  def handle_call(:ensure_tables, _from, state) do
    {:reply, :ok, state}
  end

  def handle_call({:cleanup, ttl_seconds}, _from, state) do
    {:reply, {:ok, do_cleanup(state, ttl_seconds)}, state}
  end

  def handle_call({:put_binding, binding}, _from, state) do
    :ok = upsert_binding(state, binding)
    {:reply, :ok, state}
  end

  def handle_call({:mark_completed, child_run_id}, _from, state) do
    case :ets.lookup(state.table, child_run_id) do
      [{^child_run_id, binding}] ->
        updated_binding =
          binding
          |> Map.put(:status, :completed)
          |> Map.put(:completed_at_ms, System.system_time(:millisecond))

        put_row(state, child_run_id, updated_binding)
        {:reply, :ok, state}

      [] ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:delete_binding, child_run_id}, _from, state) do
    {:reply, delete_binding_row(state, child_run_id), state}
  end

  def handle_call(:clear, _from, state) do
    :ets.delete_all_objects(state.table)
    :ets.delete_all_objects(state.task_index_table)
    ExpiryIndex.clear(state.expiry_index)
    {:reply, :ok, state}
  end

  def handle_call({:get_by_task_id, task_id}, _from, state) do
    reply =
      case :ets.lookup(state.task_index_table, task_id) do
        [{^task_id, child_run_id}] -> lookup_binding(state, child_run_id)
        [] -> {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call({:get_by_child_run_id, child_run_id}, _from, state) do
    {:reply, lookup_binding(state, child_run_id), state}
  end

  def handle_call(:list_all, _from, state) do
    bindings =
      :ets.foldl(fn {_child_run_id, binding}, acc -> [binding | acc] end, [], state.table)
      |> Enum.sort_by(& &1.inserted_at_ms)

    {:reply, bindings, state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    ttl =
      Application.get_env(
        :coding_agent,
        :task_progress_binding_store_ttl_seconds,
        @default_ttl_seconds
      )

    _ = do_cleanup(state, ttl)
    schedule_cleanup()
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @doc false
  def expiry_timestamp({_id, binding}) do
    case binding[:inserted_at_ms] do
      timestamp when is_integer(timestamp) -> timestamp
      _ -> nil
    end
  end

  defp put_row(state, child_run_id, binding) do
    :ets.insert(state.table, {child_run_id, binding})
    ExpiryIndex.put(state.expiry_index, child_run_id, expiry_timestamp({child_run_id, binding}))
    :ok
  end

  defp upsert_binding(state, %{child_run_id: child_run_id, task_id: task_id} = binding) do
    :ok = delete_binding_row(state, child_run_id)

    case :ets.lookup(state.task_index_table, task_id) do
      [{^task_id, existing_child_run_id}] -> delete_binding_row(state, existing_child_run_id)
      [] -> :ok
    end

    put_row(state, child_run_id, binding)
    :ets.insert(state.task_index_table, {task_id, child_run_id})
    :ok
  end

  defp lookup_binding(state, child_run_id) do
    case :ets.lookup(state.table, child_run_id) do
      [{^child_run_id, binding}] -> {:ok, binding}
      [] -> {:error, :not_found}
    end
  end

  defp delete_binding_row(state, child_run_id) do
    case :ets.lookup(state.table, child_run_id) do
      [{^child_run_id, binding}] ->
        :ets.delete(state.table, child_run_id)
        ExpiryIndex.delete(state.expiry_index, child_run_id)
        :ets.delete(state.task_index_table, binding.task_id)
        :ok

      [] ->
        :ok
    end
  end

  defp do_cleanup(state, ttl_seconds) do
    cutoff = System.system_time(:millisecond) - ttl_seconds * 1_000
    ids = ExpiryIndex.expired_ids(state.expiry_index, cutoff)
    Enum.count(ids, fn id -> delete_binding_row(state, id) == :ok end)
  end

  defp schedule_cleanup do
    interval =
      Application.get_env(
        :coding_agent,
        :task_progress_binding_store_cleanup_interval_seconds,
        @default_cleanup_interval_seconds
      )

    Process.send_after(self(), :cleanup, interval * 1_000)
  end
end
