defmodule LemonSkills.McpSource.Waiters do
  @moduledoc false

  alias LemonSkills.McpSource.Workers

  # A waiter first waits for the configuration loads it started, then for the
  # server refreshes its mode needs, and is answered from committed state.
  # Modes: `:snapshot` (plain discovery), `:force` (`force_refresh: true`),
  # `:ready` (fail-closed session discovery) and `:refresh`.
  def add_waiter(state, from, mode, scopes, timeout) do
    started =
      Enum.reduce_while(scopes, {:ok, state, %{}}, fn scope, {:ok, state, loads} ->
        case Workers.start_load(state, scope) do
          {:ok, state, ref} -> {:cont, {:ok, state, Map.put(loads, scope, ref)}}
          {:error, reason} -> {:halt, {:error, reason, state}}
        end
      end)

    case started do
      {:ok, state, loads} ->
        ref = make_ref()

        waiter = %{
          from: from,
          caller_ref: Process.monitor(elem(from, 0)),
          timer: Process.send_after(self(), {:waiter_timeout, ref}, timeout),
          mode: mode,
          scopes: scopes,
          loads: loads,
          refreshes: nil,
          untrusted: false
        }

        progress_waiters(%{state | waiters: Map.put(state.waiters, ref, waiter)})

      {:error, reason, state} ->
        GenServer.reply(from, {:error, reason})
        state
    end
  end

  def progress_waiters(state) do
    Enum.reduce(state.waiters, state, fn {ref, waiter}, state ->
      progress_waiter(state, ref, waiter)
    end)
  end

  # A plain discovery past its wait bound serves the committed snapshot of a
  # loaded scope; nothing else is ever reported as an empty success.
  def waiter_timeout(state, %{mode: :snapshot, scopes: [scope]} = waiter) do
    if Map.has_key?(state.scopes, scope),
      do: waiter_reply(state, waiter),
      else: {:error, :timeout}
  end

  def waiter_timeout(_state, _waiter), do: {:error, :timeout}

  def reply_waiter(state, ref, waiter, reply) do
    Process.cancel_timer(waiter.timer)
    Process.demonitor(waiter.caller_ref, [:flush])
    GenServer.reply(waiter.from, reply)
    %{state | waiters: Map.delete(state.waiters, ref)}
  end

  def down_waiters(state, ref) do
    case Enum.find(state.waiters, fn {_ref, waiter} -> waiter.caller_ref == ref end) do
      {waiter_ref, waiter} ->
        Process.cancel_timer(waiter.timer)
        %{state | waiters: Map.delete(state.waiters, waiter_ref)}

      nil ->
        state
    end
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp progress_waiter(state, ref, %{refreshes: nil} = waiter) do
    if Enum.any?(waiter.loads, fn {_scope, load} -> Map.has_key?(state.workers, load) end) do
      state
    else
      {state, refreshes} = begin_refreshes(state, waiter)
      waiter = %{waiter | refreshes: refreshes}
      progress_waiter(%{state | waiters: Map.put(state.waiters, ref, waiter)}, ref, waiter)
    end
  end

  defp progress_waiter(state, ref, waiter) do
    pending? =
      Enum.any?(waiter.refreshes, fn {name, worker} ->
        match?(%{refresh: ^worker}, state.servers[name])
      end)

    if pending?, do: state, else: reply_waiter(state, ref, waiter, waiter_reply(state, waiter))
  end

  defp begin_refreshes(state, %{mode: :ready, untrusted: true}), do: {state, %{}}

  defp begin_refreshes(state, waiter) do
    now = System.monotonic_time(:millisecond)

    names =
      if waiter.mode == :refresh,
        do: Map.keys(state.servers),
        else: waiter.scopes |> Enum.flat_map(&Map.get(state.scopes, &1, [])) |> Enum.uniq()

    Enum.reduce(names, {state, %{}}, fn name, {state, refreshes} ->
      server = state.servers[name]

      start? =
        waiter.mode != :snapshot or not server.connected or is_nil(server.discovered_at) or
          Workers.stale?(server, state, now)

      state = if start?, do: Workers.start_refresh(state, name), else: state
      server = state.servers[name]

      # A snapshot waits only for servers without a usable connection; a
      # connected server keeps serving its snapshot while it refreshes.
      wait? =
        is_reference(server.refresh) and
          (waiter.mode != :snapshot or not server.connected or is_nil(server.discovered_at))

      {state, if(wait?, do: Map.put(refreshes, name, server.refresh), else: refreshes)}
    end)
  end

  defp waiter_reply(_state, %{mode: :refresh}), do: :ok
  defp waiter_reply(_state, %{mode: :ready, untrusted: true}), do: {:error, :project_untrusted}

  defp waiter_reply(state, %{mode: :ready}) do
    servers = Map.values(state.servers)

    cond do
      Enum.any?(servers, &(&1.last_error == "connection failed")) ->
        {:error, :connection_failed}

      Enum.any?(servers, &(not &1.connected)) ->
        {:error, :discovery_failed}

      true ->
        {:ok, connected_tools(state, Map.keys(state.servers))}
    end
  end

  defp waiter_reply(state, %{scopes: [scope]}) do
    case Map.fetch(state.scopes, scope) do
      {:ok, names} -> connected_tools(state, names)
      :error -> {:error, :discovery_failed}
    end
  end

  defp connected_tools(state, names) do
    names = MapSet.new(names)

    state.tool_cache
    |> Map.values()
    |> Enum.filter(fn entry ->
      MapSet.member?(names, entry.server_name) and
        match?(%{connected: true}, state.servers[entry.server_name])
    end)
    |> Enum.map(& &1.tool)
    |> Enum.sort_by(& &1.name)
  end
end
