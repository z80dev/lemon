defmodule LemonSkills.McpSource.ClientRuntime do
  @moduledoc false

  alias LemonAgent.Types.AgentToolResult
  alias LemonMCP.Client
  alias LemonSkills.McpSource.{Config, OAuth, Tools}

  # Every spawn and reconnect re-checks a project-origin server's provenance.
  def refresh_worker(name, server, source) do
    if Config.trusted_config?(server.config) do
      {server, wrapped} = refresh_server(name, server)
      {server, entries} = Tools.publish_tools(name, server, wrapped, source)
      {:ok, server, entries}
    else
      :untrusted
    end
  end

  def refresh_server(name, server) do
    server =
      if is_pid(server.client) and Process.alive?(server.client),
        do: server,
        else: %{server | notification_token: make_ref()}

    do_refresh_server(name, server)
  end

  def call_mcp_entry(client_mod, client, {:tool, original_name}, params, opts) do
    timeout = Keyword.get(opts, :timeout_ms, Config.default_client_request_timeout_ms())

    case client_call(client_mod, :call_tool, [client, original_name, params, timeout]) do
      {:ok, content} ->
        {:ok,
         %AgentToolResult{
           content: Tools.content_blocks(content),
           details: %{mcp: true},
           trust: :untrusted
         }}

      {:error, {:tool_error, content}} ->
        {:error, {:tool_error, Tools.content_blocks(content)}}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  end

  def call_mcp_entry(client_mod, client, {:utility, :list_resources, filters}, _params, opts) do
    timeout = Keyword.get(opts, :timeout_ms, Config.default_client_request_timeout_ms())

    with {:ok, resources} <- client_call(client_mod, :list_resources, [client, timeout]) do
      filtered = Enum.filter(resources, &Tools.resource_allowed?(&1, filters))

      {:ok,
       %AgentToolResult{
         content: Tools.json_content(filtered),
         details: %{mcp: true},
         trust: :untrusted
       }}
    end
  end

  def call_mcp_entry(client_mod, client, {:utility, :read_resource, filters}, params, opts) do
    timeout = Keyword.get(opts, :timeout_ms, Config.default_client_request_timeout_ms())

    with {:ok, uri} <- Tools.required_string(params, "uri"),
         :ok <- Tools.ensure_resource_allowed(uri, filters),
         {:ok, contents} <- client_call(client_mod, :read_resource, [client, uri, timeout]) do
      {:ok,
       %AgentToolResult{
         content: Tools.json_content(contents),
         details: %{mcp: true},
         trust: :untrusted
       }}
    end
  end

  def call_mcp_entry(client_mod, client, {:utility, :list_prompts, filters}, _params, opts) do
    timeout = Keyword.get(opts, :timeout_ms, Config.default_client_request_timeout_ms())

    with {:ok, prompts} <- client_call(client_mod, :list_prompts, [client, timeout]) do
      filtered = Enum.filter(prompts, &Tools.prompt_allowed?(&1, filters))

      {:ok,
       %AgentToolResult{
         content: Tools.json_content(filtered),
         details: %{mcp: true},
         trust: :untrusted
       }}
    end
  end

  def call_mcp_entry(client_mod, client, {:utility, :get_prompt, filters}, params, opts) do
    timeout = Keyword.get(opts, :timeout_ms, Config.default_client_request_timeout_ms())

    with {:ok, name} <- Tools.required_string(params, "name"),
         :ok <- Tools.ensure_prompt_allowed(name, filters),
         arguments <- Map.get(params, "arguments", %{}),
         true <- is_map(arguments) || {:error, {:invalid_param, "arguments must be an object"}},
         {:ok, prompt} <- client_call(client_mod, :get_prompt, [client, name, arguments, timeout]) do
      {:ok,
       %AgentToolResult{
         content: Tools.json_content(prompt),
         details: %{mcp: true},
         trust: :untrusted
       }}
    end
  end

  def client_call({:ok, client_mod}, function, args), do: client_call(client_mod, function, args)
  def client_call({:error, reason}, _function, _args), do: {:error, reason}

  def client_call(client_mod, function, args) when is_atom(client_mod) do
    # Cached state/capability reads are local. Keep uncertainty after any
    # dispatched protocol operation, including failed discovery and timeouts.
    if function in [
         :list_tools,
         :call_tool,
         :list_resources,
         :read_resource,
         :list_prompts,
         :get_prompt
       ] and function_exported?(client_mod, function, length(args)) do
      LemonCore.NativeProcess.unsupported!()
    end

    apply(client_mod, function, args)
  rescue
    _ -> {:error, :client_error}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_connected}
  end

  def list_advertised_tools(_client_mod, _client, %{tools: false}), do: {:ok, []}

  def list_advertised_tools(client_mod, client, _capabilities),
    do: client_call(client_mod, :list_tools, [client, Config.default_client_request_timeout_ms()])

  def close_client(%{client: client, client_module: client_mod})
      when is_pid(client) and is_atom(client_mod) do
    if Process.alive?(client) do
      client_call(client_mod, :close, [client])
      if Process.alive?(client), do: GenServer.stop(client, :shutdown, 5_000)
    end

    :ok
  catch
    :exit, _ ->
      Process.exit(client, :kill)
      :ok
  end

  def close_client(_server), do: :ok

  # Closing can take the client's own shutdown time; it never runs in the
  # source process.
  def close_client_async(%{client: client} = server) when is_pid(client) do
    case Task.Supervisor.start_child(LemonSkills.TaskSupervisor, fn -> close_client(server) end) do
      {:ok, _pid} -> :ok
      _ -> kill_client(client)
    end
  catch
    :exit, _ -> kill_client(client)
  end

  def close_client_async(_server), do: :ok

  def kill_client(client) when is_pid(client), do: Process.exit(client, :kill)
  def kill_client(_), do: :ok

  # ============================================================================
  # Transport refresh & startup
  # ============================================================================

  defp do_refresh_server(_server_name, %{config: config} = server)
       when elem(config, 0) == :stdio do
    {command, _args, opts} = Config.stdio_parts(config)
    refresh_transport(server, :stdio, Keyword.get(opts, :name, command), opts)
  end

  defp do_refresh_server(_server_name, %{config: config} = server)
       when elem(config, 0) in [:http, :sse] do
    transport = elem(config, 0)
    {url, opts} = Config.http_parts(config)
    refresh_transport(server, transport, Keyword.get(opts, :name, url), opts)
  end

  defp refresh_transport(server, transport, label, opts) do
    filters = Tools.filter_config(opts)

    case ensure_client(server, transport) do
      {:ok, client} ->
        client_mod = server_client_module(transport)
        capabilities = client_capabilities(client_mod, client)

        case list_advertised_tools(client_mod, client, capabilities) do
          {:ok, tools} ->
            wrapped =
              tools
              |> Enum.filter(&Tools.tool_allowed?(&1, filters))
              |> Enum.map(&Tools.wrap_mcp_tool(label, &1))

            {resource_tools, resources} =
              discover_resource_utility_tools(label, client_mod, client, filters, capabilities)

            {prompt_tools, prompts} =
              discover_prompt_utility_tools(label, client_mod, client, filters, capabilities)

            wrapped = wrapped ++ resource_tools ++ prompt_tools
            agent_tools = Enum.map(wrapped, fn {tool, _original_name} -> tool end)

            {%{
               server
               | client: client,
                 client_module: client_mod,
                 connected: true,
                 last_error: nil,
                 tools: agent_tools,
                 resources: resources,
                 prompts: prompts,
                 capabilities: capabilities
             }, wrapped}

          {:error, _reason} ->
            close_client(%{client: client, client_module: client_mod})

            {%{
               server
               | connected: false,
                 client_module: client_mod,
                 last_error: "tool discovery failed",
                 tools: [],
                 resources: [],
                 prompts: [],
                 capabilities: %{}
             }, []}
        end

      {:error, _reason} ->
        {%{
           server
           | connected: false,
             client_module: nil,
             last_error: "connection failed",
             tools: [],
             resources: [],
             prompts: [],
             capabilities: %{}
         }, []}
    end
  end

  defp ensure_client(%{client: client} = server, transport) when is_pid(client) do
    client_mod = server_client_module(transport)

    if Process.alive?(client) and client_call(client_mod, :state, [client]) == :ready do
      {:ok, client}
    else
      close_client(server)
      ensure_client(%{server | client: nil}, transport)
    end
  end

  # Every spawn and reconnect re-checks a project-origin server's provenance.
  defp ensure_client(%{config: config} = server, transport) do
    if Config.trusted_config?(config),
      do: start_client(server, transport),
      else: {:error, :project_untrusted}
  end

  defp start_client(%{config: config} = server, :stdio) do
    {command, args, source_opts} = Config.stdio_parts(config)

    opts =
      [
        command: command,
        args: args,
        cwd: Keyword.get(source_opts, :cwd),
        env: Keyword.get(source_opts, :env, []),
        port_open: &LemonCore.NativeProcess.open/2,
        timeout_ms:
          Keyword.get(source_opts, :timeout_ms, Config.default_client_request_timeout_ms())
      ] ++ notification_opts(server)

    case System.find_executable(command) do
      executable when is_binary(executable) ->
        start_ready_client(
          Client,
          opts,
          Config.client_ready_timeout_ms(source_opts),
          server.source
        )

      nil ->
        {:error, :executable_not_found}
    end
  end

  defp start_client(%{config: config} = server, :http) do
    {url, opts} = Config.http_parts(config)
    oauth = OAuth.resolved_http_oauth(Keyword.get(opts, :oauth, []))

    client_opts =
      [
        url: url,
        headers: Keyword.get(opts, :headers, []),
        oauth: oauth,
        timeout: OAuth.client_start_timeout(oauth, opts),
        timeout_ms: Keyword.get(opts, :timeout_ms, Config.default_client_request_timeout_ms())
      ] ++
        Keyword.take(opts, [:origin_policy, :destination_pin]) ++
        OAuth.oauth_token_cache_opts(url, opts) ++ notification_opts(server)

    start_ready_client(
      Client.HTTP,
      client_opts,
      Config.client_ready_timeout_ms(opts),
      server.source
    )
  end

  defp start_client(%{config: config} = server, :sse) do
    {url, opts} = Config.http_parts(config)
    ready_timeout_ms = Config.client_ready_timeout_ms(opts)

    client_opts =
      [
        url: url,
        headers: Keyword.get(opts, :headers, []),
        timeout: ready_timeout_ms,
        timeout_ms: Keyword.get(opts, :timeout_ms, Config.default_client_request_timeout_ms())
      ] ++ Keyword.take(opts, [:origin_policy]) ++ notification_opts(server)

    start_ready_client(Client.SSE, client_opts, ready_timeout_ms, server.source)
  end

  defp start_ready_client(client_mod, opts, timeout, source) do
    # Startup may dispatch remote work even if readiness subsequently fails.
    LemonCore.NativeProcess.unsupported!()

    # start_link can return an init error and deliver the linked child's exit.
    # Shield that startup window so a failed handshake remains connection_failed
    # rather than crashing the whole discovery worker. The source still owns
    # cancellation and can kill this worker even while it traps linked exits.
    trap_exit = Process.flag(:trap_exit, true)

    try do
      with {:ok, client} <- client_mod.start_link(opts),
           :ok <- GenServer.call(source, {:worker_client, self(), client, client_mod}) do
        Process.unlink(client)

        case await_ready(client_mod, client, timeout) do
          :ok ->
            {:ok, client}

          error ->
            close_client(%{client: client, client_module: client_mod})
            error
        end
      end
    after
      Process.flag(:trap_exit, trap_exit)
      if not Process.alive?(source), do: exit(:shutdown)
    end
  end

  defp notification_opts(server) do
    owner = server.source
    name = Config.server_name(server.config)
    token = server.notification_token

    [
      notification_handler: fn notification ->
        send(owner, {:mcp_notification, name, token, notification})
        :ok
      end
    ]
  end

  defp server_client_module(:stdio), do: Client
  defp server_client_module(:http), do: Client.HTTP
  defp server_client_module(:sse), do: Client.SSE

  defp await_ready(client_mod, client, timeout_ms) do
    case await_ready_until(client_mod, client, System.monotonic_time(:millisecond) + timeout_ms) do
      :ok ->
        :ok

      error ->
        close_client(%{client: client, client_module: client_mod})
        error
    end
  end

  # A client that exits before its handshake (e.g. the stdio server process
  # failed to start) cannot become ready; report that now instead of blocking
  # this server for the rest of the ready deadline.
  defp await_ready_until(client_mod, client, deadline) do
    case client_call(client_mod, :state, [client]) do
      :ready ->
        :ok

      {:error, :not_connected} = error ->
        error

      _starting ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :ready_timeout}
        else
          Process.sleep(50)
          await_ready_until(client_mod, client, deadline)
        end
    end
  end

  defp discover_resource_utility_tools(
         _command,
         _client_mod,
         _client,
         %{enabled_tools: names},
         _caps
       )
       when is_list(names),
       do: {[], []}

  defp discover_resource_utility_tools(_command, _client_mod, _client, _filters, %{
         resources: false
       }),
       do: {[], []}

  defp discover_resource_utility_tools(command, client_mod, client, filters, _capabilities) do
    timeout = Config.default_client_request_timeout_ms()

    case client_call(client_mod, :list_resources, [client, timeout]) do
      {:ok, resources} ->
        resources = Enum.filter(resources, &Tools.resource_allowed?(&1, filters))
        {Tools.resource_utility_tools(command, filters), resources}

      _ ->
        {[], []}
    end
  end

  defp discover_prompt_utility_tools(
         _command,
         _client_mod,
         _client,
         %{enabled_tools: names},
         _caps
       )
       when is_list(names),
       do: {[], []}

  defp discover_prompt_utility_tools(_command, _client_mod, _client, _filters, %{prompts: false}),
    do: {[], []}

  defp discover_prompt_utility_tools(command, client_mod, client, filters, _capabilities) do
    timeout = Config.default_client_request_timeout_ms()

    case client_call(client_mod, :list_prompts, [client, timeout]) do
      {:ok, prompts} ->
        prompts = Enum.filter(prompts, &Tools.prompt_allowed?(&1, filters))
        {Tools.prompt_utility_tools(command, filters), prompts}

      _ ->
        {[], []}
    end
  end

  defp client_capabilities(client_mod, client) do
    case client_call(client_mod, :server_capabilities, [client]) do
      {:ok, capabilities} when is_map(capabilities) -> capability_summary(capabilities)
      _ -> %{}
    end
  end

  defp capability_summary(capabilities) do
    %{
      tools: Map.has_key?(capabilities, "tools") or Map.has_key?(capabilities, :tools),
      resources:
        Map.has_key?(capabilities, "resources") or Map.has_key?(capabilities, :resources),
      prompts: Map.has_key?(capabilities, "prompts") or Map.has_key?(capabilities, :prompts)
    }
  end
end
