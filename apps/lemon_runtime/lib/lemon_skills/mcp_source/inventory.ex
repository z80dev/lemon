defmodule LemonSkills.McpSource.Inventory do
  @moduledoc false

  alias LemonSkills.McpSource.{ClientRuntime, Config, Tools}

  def status(state) do
    %{
      disabled: false,
      servers:
        Map.new(state.servers, fn {name, server} ->
          {name,
           %{
             connected: server.connected,
             tool_count: length(server.tools),
             resource_count: length(Map.get(server, :resources, [])),
             prompt_count: length(Map.get(server, :prompts, [])),
             capabilities: Map.get(server, :capabilities, %{}),
             last_error: server.last_error
           }}
        end),
      cached_tools: map_size(state.tool_cache),
      cache_ttl_ms: state.cache_ttl_ms
    }
  end

  def inventory(state, opts) do
    scope = Config.source_scope(state, opts)
    project_scopes = state.scopes |> Map.keys() |> Enum.filter(&is_binary/1) |> Enum.sort()

    case Map.fetch(state.scopes, scope) do
      {:ok, names} ->
        servers =
          names
          |> Enum.flat_map(fn name ->
            case Map.fetch(state.servers, name) do
              {:ok, server} -> [inventory_entry(name, server, state.tool_cache)]
              :error -> []
            end
          end)

        %{disabled: false, loaded: true, servers: servers, project_scopes: project_scopes}

      :error ->
        %{disabled: false, loaded: false, servers: [], project_scopes: project_scopes}
    end
  end

  def approval_policy(state) do
    Map.new(state.tool_cache, fn {name, entry} ->
      config = state.servers[entry.server_name].config
      opts = Config.config_options(config)

      default = Keyword.get(opts, :approval, :never)
      selector = Tools.approval_selector(entry.original_name)
      mode = Map.get(Keyword.get(opts, :tool_approvals, %{}), selector, default)

      mode = if Keyword.get(opts, :profile_owned, false), do: :never, else: mode
      {name, if(mode in [:never, "never"], do: :never, else: :always)}
    end)
  end

  def remote_tool_inventory(servers) do
    Enum.reduce_while(servers, {:ok, []}, fn
      {_,
       %{
         connected: true,
         client: client,
         client_module: mod,
         config: config,
         capabilities: capabilities
       }},
      {:ok, acc} ->
        values = config_redact_values(config)
        public_name = Keyword.get(Config.config_options(config), :name)

        with true <- scrub_inventory(public_name, values) == public_name,
             {:ok, tools} when is_list(tools) <-
               ClientRuntime.list_advertised_tools(mod, client, capabilities) do
          {:cont, {:ok, acc ++ Enum.map(tools, &scrub_remote_tool(&1, values))}}
        else
          _ -> {:halt, {:error, :discovery_failed}}
        end

      _, _ ->
        {:halt, {:error, :discovery_failed}}
    end)
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp inventory_entry(name, server, tool_cache) do
    {transport, label, opts} = inventory_identity(server.config)

    tools =
      tool_cache
      |> Enum.filter(fn {_published, entry} -> entry.server_name == name end)
      |> Enum.map(fn {published, entry} ->
        {kind, remote} =
          case entry.original_name do
            {:tool, raw} -> {:tool, raw}
            {:utility, kind, _filters} -> {kind, nil}
          end

        %{name: published, remote_name: remote, kind: kind, description: entry.tool.description}
      end)
      |> Enum.sort_by(&{&1.kind != :tool, &1.name})

    %{
      id: String.slice(name, 0, 16),
      name: Keyword.get(opts, :name),
      label: label,
      transport: transport,
      connected: server.connected,
      last_error: server.last_error,
      tool_count: length(server.tools),
      resource_count: length(Map.get(server, :resources, [])),
      prompt_count: length(Map.get(server, :prompts, [])),
      approval:
        if(Keyword.get(opts, :approval, :never) in [:never, "never"], do: :never, else: :always),
      tools: tools
    }
  end

  defp inventory_identity({:stdio, command, args}),
    do: inventory_identity({:stdio, command, args, []})

  defp inventory_identity({:stdio, command, _args, opts}),
    do: {:stdio, command |> String.trim() |> Path.basename(), opts}

  defp inventory_identity({transport, url}) when transport in [:http, :sse],
    do: inventory_identity({transport, url, []})

  defp inventory_identity({transport, url, opts}) when transport in [:http, :sse] do
    label =
      case URI.parse(url) do
        %URI{host: host, port: port, scheme: scheme} when is_binary(host) and host != "" ->
          if port in [nil, URI.default_port(scheme)], do: host, else: "#{host}:#{port}"

        _ ->
          nil
      end

    {transport, label, opts}
  end

  defp config_redact_values(config) do
    opts = Config.config_options(config)

    (Keyword.get(opts, :redact_values, []) ++
       Enum.map(Keyword.get(opts, :headers, []), &elem(&1, 1)))
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  defp scrub_remote_tool(tool, values) do
    name = Tools.map_value(tool, "name") || Tools.map_value(tool, :name)
    schema = Tools.map_value(tool, "inputSchema") || Tools.map_value(tool, :inputSchema)

    annotations =
      Tools.map_value(tool, "annotations") || Tools.map_value(tool, :annotations) || %{}

    %{
      "name" => if(scrub_inventory(name, values) == name, do: name, else: nil),
      "description" =>
        scrub_inventory(
          Tools.map_value(tool, "description") || Tools.map_value(tool, :description) || "",
          values
        ),
      "inputSchema" => if(safe_inventory_schema?(schema, values), do: schema, else: nil),
      "annotations" => %{
        "readOnlyHint" =>
          (Tools.map_value(annotations, "readOnlyHint") ||
             Tools.map_value(annotations, :readOnlyHint)) === true
      }
    }
  end

  defp safe_inventory_schema?(schema, values) when is_map(schema) do
    case Jason.encode(schema) do
      {:ok, json} when byte_size(json) <= 32_768 -> scrub_inventory(schema, values) == schema
      _ -> false
    end
  rescue
    _ -> false
  end

  defp safe_inventory_schema?(_, _), do: false

  defp scrub_inventory(value, values) when is_binary(value) do
    value = Enum.reduce(values, value, &String.replace(&2, &1, "[REDACTED]"))
    LemonCore.Redact.text(value, drop_keys: true)
  end

  defp scrub_inventory(value, values) when is_map(value),
    do:
      Map.new(value, fn {key, nested} ->
        {scrub_inventory(key, values), scrub_inventory(nested, values)}
      end)

  defp scrub_inventory(value, values) when is_list(value),
    do: Enum.map(value, &scrub_inventory(&1, values))

  defp scrub_inventory(value, _values), do: value
end
