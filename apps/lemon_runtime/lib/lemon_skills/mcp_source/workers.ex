defmodule LemonSkills.McpSource.Workers do
  @moduledoc false

  alias LemonSkills.McpSource.{ClientRuntime, Config, Scopes}

  @reconnect_base_ms 500
  @reconnect_attempts 4
  @crash_window_ms 30_000
  @crash_storm_limit 5

  # Workers and invocations run under the capped skills task supervisor and
  # are linked to this source, so they never outlive it.
  def start_task(fun) do
    owner = self()

    {:ok,
     Task.Supervisor.async_nolink(LemonSkills.TaskSupervisor, fn ->
       Process.link(owner)
       fun.()
     end)}
  rescue
    # async_nolink raises before spawning when this capped supervisor is full.
    RuntimeError -> {:error, :task_capacity_reached}
  catch
    :exit, {:noproc, _} -> {:error, :task_supervisor_unavailable}
  end

  def start_worker(state, kind, fun) do
    case start_task(fun) do
      {:ok, task} ->
        worker = %{kind: kind, task: task, clients: %{}}
        {:ok, %{state | workers: Map.put(state.workers, task.ref, worker)}, task.ref}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Configuration and project trust are file I/O, so they load in a worker.
  def start_load(state, scope) do
    seq = state.load_seq + 1
    explicit = state.configs
    known = Map.new(state.servers, fn {name, server} -> {name, server.config} end)
    state = %{state | load_seq: seq}

    start_worker(state, {:load, scope, seq}, fn ->
      {:loaded, load_scope(scope, explicit, known)}
    end)
  end

  def start_refresh(state, name) do
    case state.servers[name] do
      %{refresh: nil, reconnect_timer: nil, unavailable: false} = server ->
        source = state.source

        case start_worker(state, {:refresh, name}, fn ->
               {:refreshed, ClientRuntime.refresh_worker(name, server, source)}
             end) do
          {:ok, state, ref} ->
            put_server(state, name, %{server | refresh: ref, refresh_again: false})

          {:error, _reason} ->
            state
        end

      _ ->
        state
    end
  end

  def start_trust_sweep(%{sweep: nil} = state) do
    configs =
      for {name, server} <- state.servers,
          Config.project_provenance(server.config) != nil,
          into: %{},
          do: {name, server.config}

    if configs == %{} do
      state
    else
      case start_worker(state, :sweep, fn -> {:swept, Config.untrusted_names(configs)} end) do
        {:ok, state, ref} -> %{state | sweep: ref}
        {:error, _reason} -> state
      end
    end
  end

  def start_trust_sweep(state), do: state

  def worker_done(state, ref, result) do
    Process.demonitor(ref, [:flush])
    {worker, workers} = Map.pop(state.workers, ref)
    state = %{state | workers: workers}

    case {worker.kind, result} do
      {{:load, scope, seq}, {:loaded, loaded}} ->
        apply_load(state, ref, scope, seq, loaded)

      {{:refresh, name}, {:refreshed, refreshed}} ->
        commit_refresh(state, name, ref, worker, refreshed)

      {:sweep, {:swept, untrusted}} ->
        Scopes.evict_servers(%{state | sweep: nil}, untrusted)
    end
  end

  def worker_failed(state, ref) do
    {worker, workers} = Map.pop(state.workers, ref)
    Enum.each(worker.clients, fn {client, _} -> ClientRuntime.kill_client(client) end)
    state = %{state | workers: workers}

    case worker.kind do
      {:refresh, name} ->
        case state.servers[name] do
          %{refresh: ^ref} = server ->
            refresh_failed(state, name, server, "tool discovery failed")

          _ ->
            state
        end

      :sweep ->
        %{state | sweep: nil}

      {:load, _scope, _seq} ->
        state
    end
  end

  def new_server(source, config) do
    %{
      source: source,
      config: config,
      client: nil,
      client_module: nil,
      connected: false,
      last_error: nil,
      tools: [],
      resources: [],
      prompts: [],
      capabilities: %{},
      notification_token: make_ref(),
      reconnect_timer: nil,
      reconnect_token: nil,
      reconnect_attempt: 0,
      crashes: [],
      unavailable: false,
      refresh: nil,
      refresh_again: false,
      discovered_at: nil
    }
  end

  def record_failure(name, server) do
    now = System.monotonic_time(:millisecond)
    crashes = [now | Enum.filter(server.crashes, &(now - &1 < @crash_window_ms))]
    server = %{server | crashes: crashes}

    if length(crashes) > @crash_storm_limit,
      do: %{server | unavailable: true, last_error: "server unavailable: crash storm"},
      else: schedule_reconnect(name, server)
  end

  def reset_backoff(state) do
    servers =
      Map.new(state.servers, fn {name, server} ->
        if server.reconnect_timer, do: Process.cancel_timer(server.reconnect_timer)

        {name,
         %{
           server
           | reconnect_timer: nil,
             reconnect_token: nil,
             reconnect_attempt: 0,
             crashes: [],
             unavailable: false
         }}
      end)

    %{state | servers: servers}
  end

  def stale?(%{discovered_at: nil}, _state, _now), do: false
  def stale?(server, state, now), do: now - server.discovered_at > state.cache_ttl_ms

  def put_server(state, name, server),
    do: %{state | servers: Map.put(state.servers, name, server)}

  def schedule_refresh(state) do
    if state.refresh_timer do
      Process.cancel_timer(state.refresh_timer)
    end

    timer = Process.send_after(self(), :periodic_refresh, state.refresh_interval_ms)
    %{state | refresh_timer: timer}
  end

  def track_invocation(state, task, from, timeout, timeout_reply) do
    invocation = %{
      task: task,
      from: from,
      caller_ref: Process.monitor(elem(from, 0)),
      timer: Process.send_after(self(), {:invocation_timeout, task.ref}, timeout),
      timeout_reply: timeout_reply
    }

    %{state | invocations: Map.put(state.invocations, task.ref, invocation)}
  end

  def finish_invocation(invocation, reply) do
    Process.cancel_timer(invocation.timer)
    Process.demonitor(invocation.task.ref, [:flush])
    Process.demonitor(invocation.caller_ref, [:flush])
    GenServer.reply(invocation.from, reply)
  end

  def down_invocations(state, ref) do
    {dead, live} =
      Enum.split_with(state.invocations, fn {task_ref, invocation} ->
        task_ref == ref or invocation.caller_ref == ref
      end)

    Enum.each(dead, fn {_ref, invocation} ->
      Process.exit(invocation.task.pid, :kill)
      finish_invocation(invocation, {:error, :outcome_unknown})
    end)

    %{state | invocations: Map.new(live)}
  end

  # ============================================================================
  # Load & refresh commits
  # ============================================================================

  defp load_scope(scope, explicit, known) do
    configs =
      case explicit do
        nil ->
          config = LemonSkills.Config.mcp_config(scope)
          if config.enabled, do: config.servers, else: []

        configs ->
          configs
      end

    # Explicit project-origin configs (e.g. `lemon mcp test`) must not report a
    # ready session after their trust was revoked.
    untrusted_explicit =
      is_list(explicit) and Enum.any?(configs, &(not Config.trusted_config?(&1)))

    configs =
      configs
      |> Enum.filter(&(Config.validate_config(&1) == :ok))
      |> Enum.map(&Config.scope_config(&1, scope))

    candidates = Map.merge(known, Map.new(configs, &{Config.server_name(&1), &1}))

    %{
      configs: configs,
      untrusted: Config.untrusted_names(candidates),
      untrusted_explicit: untrusted_explicit
    }
  end

  # A configuration load replaces only its own scope's server list: servers no
  # scope references any longer are closed, and untrusted project servers are
  # evicted from every scope. Other scopes' cached tools are untouched. Loading
  # never connects; the waiter that needs a server starts it.
  defp apply_load(state, ref, scope, seq, loaded) do
    state =
      if loaded.untrusted_explicit,
        do: %{
          state
          | waiters:
              Map.new(state.waiters, fn {wref, waiter} ->
                {wref,
                 if(ref in Map.values(waiter.loads),
                   do: %{waiter | untrusted: true},
                   else: waiter
                 )}
              end)
        },
        else: state

    cond do
      # Superseded by a newer load, or the scope was evicted after it started.
      seq <= Map.get(state.applied_load, scope, 0) ->
        state

      Scopes.project_scope?(state, scope) and not Map.has_key?(state.scope_owners, scope) ->
        state

      true ->
        new? = not Map.has_key?(state.scopes, scope)

        names =
          loaded.configs
          |> Enum.map(&Config.server_name/1)
          |> Enum.reject(&MapSet.member?(loaded.untrusted, &1))
          |> Enum.uniq()

        state = %{
          state
          | scopes: Map.put(state.scopes, scope, names),
            applied_load: Map.put(state.applied_load, scope, seq)
        }

        state =
          loaded.configs
          |> Enum.reject(&MapSet.member?(loaded.untrusted, Config.server_name(&1)))
          |> Enum.reduce(state, fn config, state ->
            name = Config.server_name(config)

            if Map.has_key?(state.servers, name),
              do: state,
              else: put_server(state, name, new_server(state.source, config))
          end)
          |> Scopes.evict_servers(loaded.untrusted)
          |> Scopes.drop_unreferenced()

        if new? and Scopes.project_scope?(state, scope),
          do: Scopes.enforce_scope_cap(state, scope),
          else: state
    end
  end

  # Commits one server's refresh. A result for a server that was evicted or
  # superseded only releases the worker's clients.
  defp commit_refresh(state, name, ref, worker, result) do
    case state.servers[name] do
      %{refresh: ^ref} = current ->
        current = %{current | refresh: nil}

        state =
          case result do
            :untrusted ->
              release_clients(worker, nil)
              Scopes.evict_servers(put_server(state, name, current), [name])

            {:ok, %{connected: true, client: client} = server, entries}
            when is_pid(client) ->
              if Process.alive?(client),
                do: refresh_succeeded(state, name, current, server, entries, worker),
                else: refresh_failed(state, name, current, server.last_error, worker)

            {:ok, server, _entries} ->
              refresh_failed(state, name, current, server.last_error, worker)
          end

        case state.servers[name] do
          %{refresh_again: true} -> start_refresh(state, name)
          _ -> state
        end

      _ ->
        release_clients(worker, nil)
        state
    end
  end

  defp refresh_succeeded(state, name, current, server, entries, worker) do
    release_clients(worker, server.client)
    if current.reconnect_timer, do: Process.cancel_timer(current.reconnect_timer)

    current =
      current
      |> Map.merge(
        Map.take(server, [
          :client,
          :client_module,
          :connected,
          :tools,
          :resources,
          :prompts,
          :capabilities,
          :notification_token
        ])
      )
      |> Map.merge(%{
        last_error: nil,
        reconnect_timer: nil,
        reconnect_token: nil,
        reconnect_attempt: 0,
        discovered_at: System.monotonic_time(:millisecond)
      })

    cache =
      state.tool_cache
      |> Map.reject(fn {_name, entry} -> entry.server_name == name end)
      |> Map.merge(entries)

    put_server(%{state | tool_cache: cache}, name, current)
  end

  # A failed startup or discovery uses the same backoff and crash-storm
  # breaker as a lost connection, unless a crash already scheduled them.
  defp refresh_failed(state, name, current, last_error, worker \\ nil) do
    if worker, do: release_clients(worker, nil)

    if is_pid(current.client) and Process.alive?(current.client),
      do: ClientRuntime.kill_client(current.client)

    failed = %{
      current
      | client: nil,
        connected: false,
        refresh: nil,
        last_error: last_error || "tool discovery failed",
        tools: [],
        resources: [],
        prompts: [],
        capabilities: %{}
    }

    failed =
      if current.reconnect_timer || current.unavailable,
        do: %{failed | last_error: current.last_error},
        else: record_failure(name, failed)

    cache = Map.reject(state.tool_cache, fn {_name, entry} -> entry.server_name == name end)
    put_server(%{state | tool_cache: cache}, name, failed)
  end

  defp release_clients(worker, keep) do
    Enum.each(worker.clients, fn {client, _} ->
      if client != keep, do: ClientRuntime.kill_client(client)
    end)
  end

  # Jittered exponential backoff: attempt n waits between half and all of
  # base * 2^n. After @reconnect_attempts attempts the server is unavailable
  # until an explicit refresh.
  defp schedule_reconnect(_name, %{unavailable: true} = server), do: server

  defp schedule_reconnect(_name, %{reconnect_attempt: attempt} = server)
       when attempt >= @reconnect_attempts do
    %{server | unavailable: true, last_error: "server unavailable: reconnect exhausted"}
  end

  defp schedule_reconnect(name, server) do
    delay = @reconnect_base_ms * Integer.pow(2, server.reconnect_attempt)
    delay = delay - :rand.uniform(div(delay, 2)) + 1
    token = make_ref()

    %{
      server
      | reconnect_token: token,
        reconnect_timer: Process.send_after(self(), {:mcp_reconnect, name, token}, delay),
        reconnect_attempt: server.reconnect_attempt + 1
    }
  end
end
