defmodule LemonSkills.McpSource do
  @moduledoc """
  MCP (Model Context Protocol) tool source: connects to configured MCP servers,
  caches the tools they advertise, and invokes them on behalf of an agent.

  The application starts a global source under `LemonSkills.McpSource`.
  Session owners can start isolated instances with `name: nil` (or a registered
  name) and `configs: [...]`; explicit configurations never reload global config.
  Per-instance discovery and calls accept the source pid. Cached tool closures
  capture that pid, so they cannot cross into a replacement session.

  ## Configuration

  Servers come from `LemonSkills.Config.mcp_servers/0`, which reads the
  `LEMON_MCP_SERVERS` environment variable (a JSON array) and falls back to
  `config :lemon_skills, :mcp_servers`. Each entry is a `t:server_config/0`
  tuple: `:stdio` (command plus args), `:http`, or `:sse` (URL). Validate one
  with `validate_config/1` before installing it.

  ## Disabled mode

  MCP is off when `config :lemon_skills, :mcp_disabled` is true, when
  `LEMON_MCP_DISABLED` is set to a truthy value, or when no MCP client library
  is available in the release. The GenServer still starts — it is part of the
  supervision tree either way — but answers as an empty source: `[]` from
  `discover_tools/1`, `:error` from `get_tool/1`, and
  `{:error, :mcp_disabled}` from `call_tool/3`. Check with `mcp_enabled?/0`.

  ## Caching and scopes

  Each working directory is a scope with its own server list (stdio servers
  run in that directory). A configuration load replaces only its own scope's
  list and cached tools; other scopes keep theirs. A project scope is held by
  the processes that discovered it (normally a session): when the last one
  exits, the scope is evicted and the clients no other scope uses are closed.
  At most `:max_project_scopes` project scopes stay loaded (default 16, or
  `config :lemon_skills, :mcp_max_project_scopes`); beyond that
  the least recently used scope is evicted and reloads on its next discovery.

  `discover_tools/2` reloads the scope's configuration and serves the committed
  snapshot of its connected servers. It waits at most `:discovery_wait_ms`
  (default ten seconds, or `config :lemon_skills, :mcp_discovery_wait_ms`) for
  servers that have no usable connection yet; slower servers keep connecting
  in the background, one supervised worker per server, and appear in later
  discoveries. A connected server's snapshot is refreshed in the background
  once it is older than five minutes. Pass `force_refresh: true`, or call
  `refresh/0`, to re-ask every server and wait for the result (at most ten
  minutes, including OAuth; expiry returns `{:error, :timeout}`).

  A failed startup, failed discovery or lost connection retries with jittered
  exponential backoff (about 0.5, 1, 2 and 4 seconds); after that, or after
  more than five failures within thirty seconds, the server is unavailable
  until an explicit `refresh/0`. Periodic refreshes never retry it.

  Status, inventory and approval reads serve committed state and never wait for
  a worker. Tool requests retain their configured timeout (at most five
  minutes). A dispatched request that times out or loses its connection returns
  `{:error, :outcome_unknown}`: it may have executed and must not be replayed.
  Closing a source cancels its workers and releases provisional and live clients.

  ## Native workload ownership

  Stdio clients use `LemonCore.NativeProcess.open/2` through the standalone MCP
  library's host callback. When native tracking is enabled, client startup and
  dispatched protocol requests record unsupported whole-workload ownership:
  a local process group cannot contain arbitrary MCP descendants or remote work.
  Failed responses and timeouts retain that uncertainty. Cached reads and proven
  pre-dispatch refusals (such as a missing executable or invalid tool parameters)
  do not record work.
  """

  use GenServer

  alias LemonAgent.Types.{AgentTool, AgentToolResult}

  alias LemonSkills.McpSource.{
    ClientRuntime,
    Config,
    Inventory,
    Scopes,
    Tools,
    Waiters,
    Workers
  }

  @default_cache_ttl_ms :timer.minutes(5)
  @default_refresh_interval_ms :timer.minutes(1)
  @default_discovery_wait_ms :timer.seconds(10)
  @default_max_project_scopes 16
  # MCP caller policy: one ten-minute budget covers configuration I/O,
  # discovery and OAuth for forced refreshes. Tool calls inherit the existing
  # five-minute request cap; five seconds allows local reply delivery.
  @operation_timeout_ms :timer.minutes(10)
  @call_timeout_ms :timer.minutes(5) + 5_000
  @list_changed_methods [
    "notifications/tools/list_changed",
    "notifications/resources/list_changed",
    "notifications/prompts/list_changed"
  ]

  @typedoc "MCP server configuration"
  @type server_config ::
          {:stdio, command :: String.t(), args :: [String.t()]}
          | {:stdio, command :: String.t(), args :: [String.t()], opts :: keyword()}
          | {:http, url :: String.t(), opts :: keyword()}
          | {:sse, url :: String.t(), opts :: keyword()}

  # ============================================================================
  # Client API
  # ============================================================================

  @doc """
  Start the MCP source GenServer.

  ## Options

  - `:name` — registration (default `#{inspect(__MODULE__)}`; `nil` for none)
  - `:configs` / `:cwd` — explicit server configurations and their directory;
    such a source never reloads global configuration
  - `:owner`, `:custodian` — processes whose exit stops the source
  - `:cache_ttl_ms`, `:refresh_interval_ms` — snapshot age and refresh tick
  - `:discovery_wait_ms` — bound for a plain `discover_tools/2`
  - `:max_project_scopes` — loaded project scopes before LRU eviction
  """
  def start_link(opts \\ []) do
    opts = Keyword.put(opts, :disabled, not mcp_enabled?())

    registration =
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, registration)
  end

  @doc """
  Returns the tools of the connected MCP servers configured for one scope.

  Each tool is a `LemonAgent.Types.AgentTool` whose `execute` closure routes back
  through `call_tool/3`, so the caller can merge them straight into an agent's
  tool list. The calling process holds the `:cwd` project scope until it exits.

  ## Options

  - `:cwd` — project scope (default: the global scope)
  - `:force_refresh` — re-query every server of the scope and wait for the
    result instead of serving the snapshot (default: `false`)

  Without `:force_refresh` the reply is bounded by `:discovery_wait_ms`: servers
  still connecting after that are omitted and keep connecting in the background.

  Returns `[]` when MCP is disabled, and also when it is enabled but no server is
  configured or reachable — a caller cannot distinguish those cases from the
  return value alone; use `status/0` or `mcp_enabled?/0` for that.
  Worker admission, configuration-load or deadline failures return
  `{:error, reason}` rather than treating an unavailable discovery as an empty
  successful inventory.
  """
  @spec discover_tools(keyword()) :: [AgentTool.t()] | {:error, atom()}
  def discover_tools(opts \\ []), do: discover_tools(__MODULE__, opts)

  @spec discover_tools(GenServer.server(), keyword()) :: [AgentTool.t()] | {:error, atom()}
  def discover_tools(server, opts) do
    GenServer.call(server, {:discover_tools, opts}, @operation_timeout_ms + 5_000)
  end

  @doc "Discover all configured clients, failing closed if any connection or discovery fails."
  def discover_ready(server),
    do: GenServer.call(server, :discover_ready, @operation_timeout_ms + 5_000)

  @doc """
  Stable profile-native execution alias for a public server name, HTTP endpoint,
  and raw remote tool name. The public endpoint includes path/query; host/scheme
  case and default ports are canonicalized. Credentials, allowlists and DNS pins
  never enter the identity. Aliases are at most 64 ASCII bytes.
  """
  @spec execution_name(String.t(), String.t(), String.t()) :: String.t()
  def execution_name(name, url, raw_name), do: Tools.execution_name(name, url, raw_name)

  @doc false
  def valid_remote_name?(name), do: Tools.valid_remote_name?(name)

  @doc """
  Read the connected clients' raw-name tool inventory, independent of executable
  allowlists. Credentials are scrubbed before leaving the source; schemas that
  would require redaction are omitted rather than silently changed.
  """
  def remote_tools(server) do
    GenServer.call(server, :remote_tools, @operation_timeout_ms + 5_000)
  catch
    :exit, _ -> {:error, :discovery_failed}
  end

  @doc """
  Return locally configured approval modes keyed by published tool name.

  `:tool_approvals` selectors are raw remote tool names, or MCP method names
  `resources/list`, `resources/read`, `prompts/list`, and `prompts/get` for the
  host-provided utility tools. Remote metadata never supplies approval policy.
  Profile-owned HTTP sessions report `:never` here only to defer to the native
  ToolPolicy/approval floor; this metadata is not an authorization grant.
  """
  def approval_policy(server \\ __MODULE__), do: GenServer.call(server, :approval_policy)

  @doc """
  Looks up a single discovered tool by its namespaced name.

  Returns `{:ok, tool}` when the name is in the current cache, and `:error` when
  it is not — including when MCP is disabled, or when the tool exists on a server
  that has not been discovered yet (call `discover_tools/1` first).
  """
  @spec get_tool(String.t()) :: {:ok, AgentTool.t()} | :error
  def get_tool(name) when is_binary(name) do
    GenServer.call(__MODULE__, {:get_tool, name})
  end

  @doc """
  Invokes a discovered MCP tool and returns its result.

  `tool_name` is the namespaced name from `discover_tools/1` and `params` is the
  argument map matching that tool's schema. `opts` is passed through to the MCP
  client for the request.

  Returns `{:ok, %LemonAgent.Types.AgentToolResult{}}` on success, or
  `{:error, reason}`: `:mcp_disabled` when MCP is off, `:not_found` when the name
  is not in the tool cache, `:not_connected` when the owning server is configured
  but its client is down, or the error term the MCP client reported. Requests
  default to 10 seconds (maximum 5 minutes). A timeout or lost connection after
  dispatch returns `:outcome_unknown`, never proof of cancellation; invocations
  are never automatically replayed.
  """
  @spec call_tool(String.t(), map(), keyword()) ::
          {:ok, AgentToolResult.t()} | {:error, term()}
  def call_tool(tool_name, params, opts \\ []),
    do: call_tool(__MODULE__, tool_name, params, opts)

  def call_tool(server, tool_name, params, opts) do
    GenServer.call(server, {:call_tool, tool_name, params, opts}, @call_timeout_ms)
  catch
    :exit, {:noproc, _} -> {:error, :not_connected}
    :exit, _ -> {:error, :outcome_unknown}
  end

  @doc """
  Re-queries every configured MCP server and replaces the tool cache.

  Returns `:ok` after refresh, or `{:error, :timeout}` if its overall deadline expires.
  """
  @spec refresh(GenServer.server()) :: :ok | {:error, atom()}
  def refresh(server \\ __MODULE__) do
    GenServer.call(server, :refresh, @operation_timeout_ms + 5_000)
  end

  @doc """
  Returns a map describing every configured MCP server: its connection state and
  the tools it contributed. Intended for diagnostics (`mix lemon.doctor`, the
  control plane status method), not for control flow.
  """
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  end

  @doc """
  Returns a credential-free inventory of the servers configured for one scope
  (`cwd: nil`, the default, is the global/application scope), in configuration
  order.

  Each server reports a stable `id` (configuration digest prefix), the configured
  `name`, a `label` (executable basename or URL host — never arguments, paths,
  URL credentials, headers or environment), its transport, connection state, the
  source's fixed `last_error` text, counts, approval default, and the published
  tools (published name, raw remote name or utility kind, remote description).

  This is a pure read: it neither reloads configuration nor connects. A scope
  that has never been discovered reports `loaded: false`. `project_scopes` lists
  every project directory a session has loaded (for project trust status).
  `refresh/0` reloads every loaded scope and reconnects.
  """
  @spec inventory(keyword()) :: map()
  def inventory(opts \\ []), do: inventory(__MODULE__, opts)

  @spec inventory(GenServer.server(), keyword()) :: map()
  def inventory(server, opts), do: GenServer.call(server, {:inventory, opts})

  @doc """
  Checks one server configuration without installing it.

  Returns `:ok`, or `{:error, message}` with a human-readable reason: an empty
  stdio command, a URL that is not valid HTTP(S), or a tuple that is not a
  recognised `t:server_config/0` shape at all. `LemonSkills.Config.mcp_servers/0`
  entries are checked with the same rules by
  `LemonSkills.Config.validate_mcp_servers/1`.
  """
  @spec validate_config(server_config()) :: :ok | {:error, String.t()}
  def validate_config(config), do: Config.validate_config(config)

  @doc """
  True when MCP tools can be used in this runtime.

  False when `config :lemon_skills, :mcp_disabled` is true or when
  `LEMON_MCP_DISABLED` is `1`/`true`/`yes` (any case). Read at boot to decide
  how the GenServer starts, and safe to call from anywhere afterwards — it
  consults configuration, not the server's state.
  """
  @spec mcp_enabled?() :: boolean()
  def mcp_enabled? do
    not (Application.get_env(:lemon_skills, :mcp_disabled, false) ||
           System.get_env("LEMON_MCP_DISABLED") in ["1", "true", "TRUE", "yes", "YES"])
  end

  # ============================================================================
  # Server Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    disabled = Keyword.get(opts, :disabled, false)

    monitor_refs =
      for key <- [:owner, :custodian], pid = Keyword.get(opts, key), is_pid(pid), into: %{} do
        {key, Process.monitor(pid)}
      end

    owner_refs = Map.values(monitor_refs)

    if disabled do
      {:ok,
       %{
         disabled: true,
         tool_cache: %{},
         servers: %{},
         owner_refs: owner_refs,
         custodian_ref: monitor_refs[:custodian]
       }}
    else
      state = %{
        disabled: false,
        servers: %{},
        tool_cache: %{},
        scopes: %{},
        cache_ttl_ms: Keyword.get(opts, :cache_ttl_ms, @default_cache_ttl_ms),
        refresh_interval_ms:
          Keyword.get(opts, :refresh_interval_ms, @default_refresh_interval_ms),
        discovery_wait_ms:
          Keyword.get_lazy(opts, :discovery_wait_ms, fn ->
            Application.get_env(:lemon_skills, :mcp_discovery_wait_ms, @default_discovery_wait_ms)
          end),
        max_project_scopes:
          Keyword.get_lazy(opts, :max_project_scopes, fn ->
            Application.get_env(
              :lemon_skills,
              :mcp_max_project_scopes,
              @default_max_project_scopes
            )
          end),
        refresh_timer: nil,
        configs: Keyword.get(opts, :configs),
        cwd: Keyword.get(opts, :cwd),
        source: self(),
        owner_refs: owner_refs,
        custodian_ref: monitor_refs[:custodian],
        scope_owners: %{},
        owner_monitors: %{},
        scope_used: %{},
        load_seq: 0,
        applied_load: %{},
        workers: %{},
        waiters: %{},
        sweep: nil,
        invocations: %{}
      }

      state =
        case Workers.start_load(state, Scopes.own_scope(state)) do
          {:ok, state, _ref} -> state
          {:error, _reason} -> state
        end

      {:ok, Workers.schedule_refresh(state)}
    end
  end

  @impl true
  def handle_call(:discover_ready, _from, %{disabled: true} = state) do
    {:reply, {:error, :mcp_disabled}, state}
  end

  def handle_call(:discover_ready, from, state) do
    {:noreply,
     Waiters.add_waiter(state, from, :ready, [Scopes.own_scope(state)], @operation_timeout_ms)}
  end

  def handle_call(:remote_tools, _from, %{disabled: true} = state) do
    {:reply, {:error, :mcp_disabled}, state}
  end

  def handle_call(:remote_tools, from, state) do
    servers = state.servers

    case Workers.start_task(fn -> Inventory.remote_tool_inventory(servers) end) do
      {:ok, task} ->
        {:noreply,
         Workers.track_invocation(state, task, from, @operation_timeout_ms, {:error, :timeout})}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:approval_policy, _from, state) do
    {:reply, Inventory.approval_policy(state), state}
  end

  def handle_call({:discover_tools, _opts}, _from, %{disabled: true} = state) do
    {:reply, [], state}
  end

  # The caller holds a project scope until it exits. A plain discovery serves
  # the committed snapshot once the scope's configuration is loaded, waiting
  # at most `discovery_wait_ms` for servers that have no usable connection
  # yet; refreshes continue in the background.
  def handle_call({:discover_tools, opts}, {pid, _} = from, state) do
    scope = Config.source_scope(state, opts)
    state = state |> Scopes.hold_scope(scope, pid) |> Scopes.touch_scope(scope)

    {mode, timeout} =
      if Keyword.get(opts, :force_refresh, false),
        do: {:force, @operation_timeout_ms},
        else: {:snapshot, state.discovery_wait_ms}

    {:noreply, Waiters.add_waiter(state, from, mode, [scope], timeout)}
  end

  def handle_call({:get_tool, _name}, _from, %{disabled: true} = state) do
    {:reply, :error, state}
  end

  def handle_call({:get_tool, name}, _from, state) do
    result =
      case Map.get(state.tool_cache, name) do
        nil -> :error
        %{tool: tool} -> {:ok, tool}
      end

    {:reply, result, state}
  end

  def handle_call({:call_tool, _tool_name, _params, _opts}, _from, %{disabled: true} = state) do
    {:reply, {:error, :mcp_disabled}, state}
  end

  def handle_call({:call_tool, tool_name, params, opts}, from, state) do
    case Map.get(state.tool_cache, tool_name) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %{server_name: server_name, original_name: original_name} ->
        case Map.get(state.servers, server_name) do
          %{client: client, client_module: client_mod, connected: true, config: config}
          when is_pid(client) ->
            dispatch_tool_call(
              state,
              from,
              server_name,
              client_mod,
              client,
              config,
              original_name,
              params,
              opts
            )

          _ ->
            {:reply, {:error, :not_connected}, state}
        end
    end
  end

  def handle_call(:refresh, _from, %{disabled: true} = state) do
    {:reply, :ok, state}
  end

  # Clears every backoff and breaker, reloads the global scope and every
  # loaded project scope (so revoked project servers are evicted rather than
  # reconnected), then refreshes every server.
  def handle_call(:refresh, from, state) do
    state = Workers.reset_backoff(state)
    scopes = Enum.uniq([Scopes.own_scope(state) | Map.keys(state.scopes)])
    {:noreply, Waiters.add_waiter(state, from, :refresh, scopes, @operation_timeout_ms)}
  end

  def handle_call(:status, _from, %{disabled: true} = state) do
    {:reply, %{disabled: true, servers: %{}, cached_tools: 0}, state}
  end

  def handle_call(:status, _from, state) do
    {:reply, Inventory.status(state), state}
  end

  def handle_call({:inventory, _opts}, _from, %{disabled: true} = state) do
    {:reply, %{disabled: true, loaded: false, servers: [], project_scopes: []}, state}
  end

  def handle_call({:inventory, opts}, _from, state) do
    {:reply, Inventory.inventory(state, opts), state}
  end

  # A worker registers each client it starts, so cancelling the worker also
  # releases its provisional clients.
  def handle_call({:worker_client, worker, client, mod}, _from, state) do
    case Enum.find(Map.get(state, :workers, %{}), fn {_ref, w} -> w.task.pid == worker end) do
      {ref, w} ->
        Process.link(client)
        workers = Map.put(state.workers, ref, %{w | clients: Map.put(w.clients, client, mod)})
        {:reply, :ok, %{state | workers: workers}}

      nil ->
        ClientRuntime.kill_client(client)
        {:reply, {:error, :discovery_failed}, state}
    end
  end

  def handle_call({:handoff_custodian, custodian}, _from, state) do
    if state.custodian_ref, do: Process.demonitor(state.custodian_ref, [:flush])
    ref = Process.monitor(custodian)
    refs = [ref | List.delete(state.owner_refs, state.custodian_ref)]
    {:reply, :ok, %{state | custodian_ref: ref, owner_refs: refs}}
  end

  @impl true
  def handle_cast(:close, state), do: {:stop, :normal, state}

  @impl true
  def handle_info(:periodic_refresh, %{disabled: true} = state) do
    {:noreply, state}
  end

  # Only connected servers whose snapshot is older than the cache TTL are
  # refreshed. Disconnected servers retry on their own backoff timer, and an
  # unavailable server waits for an explicit `refresh/1`.
  def handle_info(:periodic_refresh, state) do
    now = System.monotonic_time(:millisecond)

    state =
      Enum.reduce(state.servers, state, fn {name, server}, state ->
        if server.connected and Workers.stale?(server, state, now),
          do: Workers.start_refresh(state, name),
          else: state
      end)

    {:noreply, state |> Workers.start_trust_sweep() |> Workers.schedule_refresh()}
  end

  def handle_info({ref, result}, %{workers: workers} = state) when is_map_key(workers, ref) do
    {:noreply, state |> Workers.worker_done(ref, result) |> Waiters.progress_waiters()}
  end

  def handle_info({ref, result}, %{invocations: invocations} = state)
      when is_map_key(invocations, ref) do
    {invocation, invocations} = Map.pop(invocations, ref)
    Workers.finish_invocation(invocation, result)
    {:noreply, %{state | invocations: invocations}}
  end

  def handle_info({ref, _result}, state) when is_reference(ref), do: {:noreply, state}

  def handle_info({:waiter_timeout, ref}, state) do
    case state.waiters do
      %{^ref => waiter} ->
        {:noreply,
         Waiters.reply_waiter(state, ref, waiter, Waiters.waiter_timeout(state, waiter))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:invocation_timeout, ref}, state) do
    case Map.pop(state.invocations, ref) do
      {nil, _} ->
        {:noreply, state}

      {invocation, invocations} ->
        Process.exit(invocation.task.pid, :kill)
        Workers.finish_invocation(invocation, invocation.timeout_reply)
        {:noreply, %{state | invocations: invocations}}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    cond do
      ref in state.owner_refs ->
        {:stop, :normal, state}

      state.disabled ->
        {:noreply, state}

      Map.has_key?(state.workers, ref) ->
        {:noreply, state |> Workers.worker_failed(ref) |> Waiters.progress_waiters()}

      true ->
        state =
          state
          |> Workers.down_invocations(ref)
          |> Waiters.down_waiters(ref)
          |> Scopes.release_owner(pid, ref)
          |> Waiters.progress_waiters()

        {:noreply, state}
    end
  end

  def handle_info({:EXIT, client, _reason}, state) do
    case Enum.find(state.servers, fn {_name, server} -> server.client == client end) do
      {name, server} ->
        server = %{
          server
          | client: nil,
            connected: false,
            last_error: "client disconnected; reconnecting"
        }

        {:noreply, Workers.put_server(state, name, Workers.record_failure(name, server))}

      nil ->
        {:noreply, state}
    end
  end

  # A notification can arrive from a new client before its refresh commits:
  # an in-flight refresh runs once more after it completes.
  def handle_info({:mcp_notification, name, token, %{method: method}}, state)
      when method in @list_changed_methods do
    case state.servers[name] do
      %{refresh: ref} = server when is_reference(ref) ->
        {:noreply, Workers.put_server(state, name, %{server | refresh_again: true})}

      %{notification_token: ^token, connected: true} ->
        {:noreply, state |> Workers.start_refresh(name) |> Waiters.progress_waiters()}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:mcp_notification, _, _, _}, state), do: {:noreply, state}

  def handle_info({:mcp_reconnect, name, token}, state) do
    case state.servers[name] do
      %{reconnect_token: ^token, unavailable: false} = server ->
        state =
          Workers.put_server(state, name, %{server | reconnect_timer: nil, reconnect_token: nil})

        {:noreply, state |> Workers.start_refresh(name) |> Waiters.progress_waiters()}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def terminate(_reason, %{disabled: true}), do: :ok

  def terminate(_reason, state) do
    Enum.each(state.workers, fn {_ref, worker} ->
      Process.exit(worker.task.pid, :kill)
      Enum.each(worker.clients, fn {client, _} -> ClientRuntime.kill_client(client) end)
    end)

    Enum.each(state.invocations, fn {_, invocation} ->
      Process.exit(invocation.task.pid, :kill)
    end)

    Enum.each(state.servers, fn {_name, server} -> ClientRuntime.kill_client(server.client) end)
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp dispatch_tool_call(
         state,
         from,
         server_name,
         client_mod,
         client,
         config,
         original_name,
         params,
         opts
       ) do
    if Tools.executable_call_allowed?(config, original_name) do
      timeout = Config.request_timeout(opts, config)

      case Workers.start_task(fn ->
             try do
               case ClientRuntime.call_mcp_entry(client_mod, client, original_name, params,
                      timeout_ms: timeout
                    ) do
                 {:error, reason}
                 when reason in [:timeout, :not_connected, :connection_closed] ->
                   {:error, :outcome_unknown}

                 reply ->
                   reply
               end
             rescue
               _ -> {:error, :invalid_tool_result}
             catch
               :exit, _ -> {:error, :outcome_unknown}
             end
           end) do
        {:ok, task} ->
          # Invocation caller policy: the protocol deadline owns remote
          # timeout; one second only bounds local worker/reply teardown.
          state =
            state
            |> Scopes.touch_server_scopes(server_name)
            |> Workers.track_invocation(task, from, timeout + 1_000, {:error, :outcome_unknown})

          {:noreply, state}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end
end
