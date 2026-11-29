defmodule CodingAgent.Session.RootLifecycle do
  @moduledoc """
  Bounded retention of idle executor roots. Like task children, roots park by
  saving their journal and stopping their temporary process; the next request
  restores that journal. Tool resources belong to the live process and expire
  with it, not with an individual turn.

  The five-minute TTL matches the task caller's idle policy. The 32-root cap is
  a conservative caller resource budget, not a measured memory guarantee. Both
  bounds apply only to idle executor roots, never running turns or task children.
  """

  alias CodingAgent.Session.{Invocation, ManualOperation, Persistence}
  alias CodingAgent.SessionRegistry

  @idle_ttl_ms 300_000
  @max_idle_roots 32

  def idle_ttl_ms, do: @idle_ttl_ms
  def max_idle_roots, do: @max_idle_roots

  # ============================================================================
  # Server-side root idle & retention state transitions
  # ============================================================================

  def prepare_root_turn(state, opts) do
    if state.is_streaming or not is_nil(state.pending_prompt_timer_ref) or
         ManualOperation.in_flight?(state) or not agent_idle?(state) do
      {:reply, {:error, :session_busy}, state}
    else
      case Invocation.prepare(state, opts) do
        {:ok, state} -> {:reply, :ok, state |> clear_idle() |> clear_retention()}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    end
  end

  def retain_root(state, ttl) do
    if state.is_streaming or not is_nil(state.pending_prompt_timer_ref) or
         not agent_idle?(state) do
      state = maybe_watch_idle(%{state | root_retention_ttl: ttl})
      {:reply, {:error, :session_busy}, state}
    else
      case Persistence.save(state) do
        {:ok, state} ->
          state = state |> clear_idle() |> clear_retention()
          token = System.unique_integer([:positive, :monotonic])
          timer = Process.send_after(self(), {:park_root, token}, ttl)
          update_idle_token(state, token)
          {:reply, :ok, %{state | root_idle_token: token, root_idle_timer: timer}}

        {:error, reason, state} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  def park_root(state, token) do
    if state.root_idle_token == token and not state.is_streaming and
         is_nil(state.pending_prompt_timer_ref) and agent_idle?(state) do
      {:stop, :normal, :ok, state}
    else
      {:reply, :ok, state}
    end
  end

  def handle_wait_for_idle(state) do
    state = %{state | root_idle_waiter: nil}

    if state.is_streaming or not is_nil(state.pending_prompt_timer_ref) do
      {:noreply, maybe_watch_idle(state)}
    else
      case retain_root(state, state.root_retention_ttl) do
        {:reply, :ok, state} ->
          enforce_cap(max_idle_roots())
          {:noreply, state}

        {:reply, {:error, :session_busy}, state} ->
          {:noreply, state}

        {:reply, {:error, reason}, state} ->
          {:stop, {:root_retention_failed, reason}, state}
      end
    end
  end

  def handle_park_root(state, token) do
    if state.root_idle_token == token and not state.is_streaming and
         is_nil(state.pending_prompt_timer_ref) and agent_idle?(state) do
      {:stop, :normal, state}
    else
      {:noreply, state}
    end
  end

  def maybe_watch_idle(%{root_retention_ttl: nil} = state), do: state

  def maybe_watch_idle(%{root_idle_waiter: ref} = state) when is_reference(ref),
    do: state

  def maybe_watch_idle(%{pending_prompt_timer_ref: ref} = state) when is_reference(ref),
    do: state

  def maybe_watch_idle(state) do
    ref = make_ref()

    case GenServer.call(state.agent, {:wait_for_idle, self(), ref}) do
      :ok -> send(self(), {:wait_for_idle, ref, :ok})
      :registered -> :ok
    end

    %{state | root_idle_waiter: ref}
  end

  def clear_retention(state) do
    if state.root_idle_waiter,
      do: GenServer.cast(state.agent, {:cancel_wait_for_idle, self(), state.root_idle_waiter})

    %{state | root_retention_ttl: nil, root_idle_waiter: nil}
  end

  # Queue acceptance can start the next Agent run before its events reach this
  # owner. Neither invocation authority nor parking may rely on the previous
  # run's terminal flag while that run is closing or queued input is executing.
  def agent_idle?(state) do
    LemonAgent.Agent.wait_for_idle(state.agent, timeout: 0) == :ok
  end

  def clear_idle(state) do
    if state.root_idle_timer, do: Process.cancel_timer(state.root_idle_timer)
    update_idle_token(state, nil)
    %{state | root_idle_token: nil, root_idle_timer: nil}
  end

  defp update_idle_token(state, token) do
    if state.register_session do
      Registry.update_value(state.session_registry, state.session_manager.header.id, fn value ->
        value = Map.merge(value, %{session_key: state.session_key, cwd: state.cwd})

        if is_nil(token),
          do: Map.delete(value, :root_idle),
          else: Map.put(value, :root_idle, token)
      end)
    end
  end

  # No singleton owns session state or waits for journal I/O. The node-wide
  # lock covers only the registry lookup and the cap decision, never a call
  # into a Session: preparing one root (which may open profile MCP or reload
  # tools) must not make another conversation's checkout time out. Eviction
  # cannot strand a checked-out root without the lock: `{:park_root, token}`
  # is fenced by the idle token that `prepare_root_turn` clears, and a root
  # that parked before the call is reported `:missing` and restored.
  def checkout(id, opts) do
    case locked(fn -> SessionRegistry.lookup(id) end) do
      {:ok, pid} ->
        case call(pid, {:prepare_root_turn, opts}) do
          :ok -> {:ok, pid}
          {:error, :session_lost} -> :missing
          error -> error
        end

      :error ->
        :missing

      {:error, :lock_timeout} = error ->
        error
    end
  end

  def retain(pid) do
    with :ok <- call(pid, {:retain_root, @idle_ttl_ms}) do
      locked(fn -> enforce_cap(@max_idle_roots) end)
    end
  end

  @doc false
  def enforce_cap(cap) when is_integer(cap) and cap >= 0 do
    # Token-fenced messages also let a Session enforce the cap after deferred
    # retention without synchronously calling itself when it is the oldest root.
    idle_roots()
    |> Enum.sort_by(fn {_pid, order} -> order end)
    |> then(fn roots -> Enum.take(roots, max(length(roots) - cap, 0)) end)
    |> Enum.each(fn {pid, order} -> send(pid, {:park_root, order}) end)

    :ok
  end

  defp idle_roots do
    Registry.select(CodingAgent.SessionRegistry, [
      {{:_, :"$1", %{root_idle: :"$2"}}, [], [{{:"$1", :"$2"}}]}
    ])
  end

  defp call(pid, message) do
    GenServer.call(pid, message, :infinity)
  catch
    :exit, {:noproc, _} -> {:error, :session_lost}
    :exit, {:normal, _} -> {:error, :session_lost}
    :exit, {:shutdown, _} -> {:error, :session_lost}
  end

  defp locked(fun) do
    case :global.trans({__MODULE__, self()}, fun, [node()], 3) do
      :aborted -> {:error, :lock_timeout}
      result -> result
    end
  end
end
