defmodule LemonSkills.McpSource.Scopes do
  @moduledoc false

  alias LemonSkills.McpSource.{ClientRuntime, Config}

  def own_scope(state), do: Config.scope_key(cwd: state.cwd)

  def project_scope?(state, scope), do: is_binary(scope) and scope != own_scope(state)

  def hold_scope(state, scope, pid) do
    if project_scope?(state, scope) do
      owners = Map.update(state.scope_owners, scope, MapSet.new([pid]), &MapSet.put(&1, pid))

      monitors =
        Map.put_new_lazy(state.owner_monitors, pid, fn -> Process.monitor(pid) end)

      %{state | scope_owners: owners, owner_monitors: monitors}
    else
      state
    end
  end

  def release_owner(state, pid, ref) do
    case state.owner_monitors do
      %{^pid => ^ref} ->
        state = %{state | owner_monitors: Map.delete(state.owner_monitors, pid)}

        Enum.reduce(state.scope_owners, state, fn {scope, owners}, state ->
          cond do
            not MapSet.member?(owners, pid) ->
              state

            MapSet.size(owners) == 1 ->
              evict_scope(state, scope)

            true ->
              %{
                state
                | scope_owners: Map.put(state.scope_owners, scope, MapSet.delete(owners, pid))
              }
          end
        end)

      _ ->
        state
    end
  end

  # Forgets a project scope and closes the servers no other scope references.
  # A load still in flight for it is discarded when it completes.
  def evict_scope(state, scope) do
    owners = Map.get(state.scope_owners, scope, MapSet.new())
    scope_owners = Map.delete(state.scope_owners, scope)
    held = scope_owners |> Map.values() |> Enum.reduce(MapSet.new(), &MapSet.union/2)

    monitors =
      Enum.reduce(owners, state.owner_monitors, fn pid, monitors ->
        if MapSet.member?(held, pid) do
          monitors
        else
          if ref = monitors[pid], do: Process.demonitor(ref, [:flush])
          Map.delete(monitors, pid)
        end
      end)

    drop_unreferenced(%{
      state
      | scopes: Map.delete(state.scopes, scope),
        scope_owners: scope_owners,
        owner_monitors: monitors,
        scope_used: Map.delete(state.scope_used, scope),
        applied_load: Map.put(state.applied_load, scope, state.load_seq)
    })
  end

  # Past the cap the least recently used project scopes are evicted (their
  # stdio clients close); a later discovery in that directory reloads them.
  def enforce_scope_cap(state, keep) do
    loaded = state.scopes |> Map.keys() |> Enum.filter(&project_scope?(state, &1))
    excess = length(loaded) - state.max_project_scopes

    if excess > 0 do
      loaded
      |> List.delete(keep)
      |> Enum.sort_by(&Map.get(state.scope_used, &1, 0))
      |> Enum.take(excess)
      |> Enum.reduce(state, &evict_scope(&2, &1))
    else
      state
    end
  end

  def touch_scope(state, scope) do
    if project_scope?(state, scope),
      do: %{
        state
        | scope_used: Map.put(state.scope_used, scope, System.monotonic_time(:millisecond))
      },
      else: state
  end

  def touch_server_scopes(state, name) do
    Enum.reduce(state.scopes, state, fn {scope, names}, state ->
      if name in names, do: touch_scope(state, scope), else: state
    end)
  end

  # Closes and forgets servers in every scope, cancelling their reconnects
  # and in-flight refreshes.
  def evict_servers(state, names) do
    present = Enum.filter(names, &Map.has_key?(state.servers, &1))

    if present == [] do
      state
    else
      state =
        Enum.reduce(present, state, fn name, state ->
          server = state.servers[name]
          if server.reconnect_timer, do: Process.cancel_timer(server.reconnect_timer)
          ClientRuntime.close_client_async(server)
          stop_worker(state, server.refresh)
        end)

      evicted = MapSet.new(present)

      %{
        state
        | servers: Map.drop(state.servers, present),
          scopes:
            Map.new(state.scopes, fn {scope, names} ->
              {scope, Enum.reject(names, &MapSet.member?(evicted, &1))}
            end),
          tool_cache:
            Map.reject(state.tool_cache, fn {_, entry} ->
              MapSet.member?(evicted, entry.server_name)
            end)
      }
    end
  end

  def drop_unreferenced(state) do
    retained = state.scopes |> Map.values() |> List.flatten() |> MapSet.new()

    evict_servers(
      state,
      for({name, _} <- state.servers, not MapSet.member?(retained, name), do: name)
    )
  end

  def stop_worker(state, nil), do: state

  def stop_worker(state, ref) do
    case Map.pop(state.workers, ref) do
      {nil, _workers} ->
        state

      {worker, workers} ->
        Process.exit(worker.task.pid, :kill)
        Process.demonitor(ref, [:flush])
        Enum.each(worker.clients, fn {client, _} -> ClientRuntime.kill_client(client) end)
        %{state | workers: workers}
    end
  end
end
