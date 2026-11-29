defmodule LemonSkills.McpSource.Tools do
  @moduledoc false

  alias LemonAgent.Types.AgentTool
  alias LemonAi.Types.TextContent
  alias LemonSkills.McpSource.Config

  @spec execution_name(String.t(), String.t(), String.t()) :: String.t()
  def execution_name(name, url, raw_name) do
    profile_alias(name, url, {:tool, raw_name}, "mcp_#{server_slug(name)}_#{tool_slug(raw_name)}")
  end

  def valid_remote_name?(name),
    do:
      is_binary(name) and String.valid?(name) and byte_size(name) in 1..128 and
        not Regex.match?(~r/[\x00-\x20\x7f]/, name)

  def profile_alias(name, url, selector, prefix) do
    uri = URI.parse(url)
    scheme = String.downcase(uri.scheme)
    host = String.downcase(uri.host)
    default_port = if scheme == "https", do: 443, else: 80
    port = if uri.port == default_port, do: nil, else: uri.port

    endpoint =
      URI.to_string(%{uri | scheme: scheme, host: host, port: port, path: uri.path || "/"})

    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary({name, endpoint, selector}))
      |> binary_part(0, 16)
      |> Base.encode16(case: :lower)

    String.slice(prefix, 0, 31) <> "_" <> digest
  end

  def approval_selector({:tool, raw_name}), do: raw_name
  def approval_selector({:utility, :list_resources, _}), do: "resources/list"
  def approval_selector({:utility, :read_resource, _}), do: "resources/read"
  def approval_selector({:utility, :list_prompts, _}), do: "prompts/list"
  def approval_selector({:utility, :get_prompt, _}), do: "prompts/get"

  # Names one server's discovered tools and builds its cache entries. Tool
  # closures capture this source's pid, so they cannot cross into another.
  def publish_tools(server_name, server, wrapped, source) do
    tools =
      Enum.map(wrapped, fn {tool, original_name} ->
        name = published_name(server.config, server_name, tool, original_name)

        tool = %{
          tool
          | name: name,
            execute: fn _id, params, _signal, _update ->
              LemonSkills.McpSource.call_tool(source, name, params, [])
            end
        }

        {tool, original_name}
      end)

    now = System.monotonic_time(:millisecond)

    entries =
      Map.new(tools, fn {tool, original_name} ->
        {tool.name,
         %{tool: tool, cached_at: now, server_name: server_name, original_name: original_name}}
      end)

    {%{server | tools: Enum.map(tools, &elem(&1, 0))}, entries}
  end

  def published_name({:http, url, opts}, server_name, tool, original_name) do
    if Keyword.get(opts, :profile_owned, false) do
      profile_name = Keyword.fetch!(opts, :name)

      case original_name do
        {:tool, raw_name} ->
          execution_name(profile_name, url, raw_name)

        {:utility, _, _} ->
          profile_alias(
            profile_name,
            url,
            {:utility, approval_selector(original_name)},
            tool.name
          )
      end
    else
      legacy_execution_name(tool.name, server_name, original_name)
    end
  end

  def published_name(_config, server_name, tool, original_name),
    do: legacy_execution_name(tool.name, server_name, original_name)

  def wrap_mcp_tool(command, mcp_tool) do
    original_name = map_value(mcp_tool, "name") || map_value(mcp_tool, :name)
    tool_name = "mcp_#{server_slug(command)}_#{tool_slug(original_name)}"
    description = map_value(mcp_tool, "description") || map_value(mcp_tool, :description) || ""
    parameters = map_value(mcp_tool, "inputSchema") || map_value(mcp_tool, :inputSchema) || %{}

    # MCP's configured request deadline owns cancellation/unknown-outcome
    # classification; an independent AgentTool timer would race that reply.
    {%AgentTool{
       name: tool_name,
       effect: mcp_effect(mcp_tool),
       timeout_ms: :infinity,
       description: description,
       parameters: parameters,
       label: "MCP #{original_name}",
       execute: nil
     }, {:tool, original_name}}
  end

  def resource_utility_tools(command, filters) do
    [
      utility_tool(
        command,
        "resources_list",
        "List MCP resources",
        %{
          "type" => "object",
          "properties" => %{}
        },
        {:utility, :list_resources, filters}
      ),
      utility_tool(
        command,
        "resource_read",
        "Read an MCP resource by URI",
        %{
          "type" => "object",
          "properties" => %{
            "uri" => %{"type" => "string", "description" => "MCP resource URI"}
          },
          "required" => ["uri"]
        },
        {:utility, :read_resource, filters}
      )
    ]
  end

  def prompt_utility_tools(command, filters) do
    [
      utility_tool(
        command,
        "prompts_list",
        "List MCP prompts",
        %{
          "type" => "object",
          "properties" => %{}
        },
        {:utility, :list_prompts, filters}
      ),
      utility_tool(
        command,
        "prompt_get",
        "Get an MCP prompt by name",
        %{
          "type" => "object",
          "properties" => %{
            "name" => %{"type" => "string", "description" => "MCP prompt name"},
            "arguments" => %{"type" => "object", "description" => "Prompt arguments"}
          },
          "required" => ["name"]
        },
        {:utility, :get_prompt, filters}
      )
    ]
  end

  def filter_config(opts) do
    %{
      profile_owned: Keyword.get(opts, :profile_owned, false),
      enabled_tools: Keyword.get(opts, :enabled_tools),
      allow_tools: Keyword.get(opts, :allow_tools, []),
      block_tools: Keyword.get(opts, :block_tools, []),
      allow_resources: Keyword.get(opts, :allow_resources, []),
      block_resources: Keyword.get(opts, :block_resources, []),
      allow_prompts: Keyword.get(opts, :allow_prompts, []),
      block_prompts: Keyword.get(opts, :block_prompts, [])
    }
  end

  def tool_allowed?(tool, filters) do
    names = names_for(tool, ["name"])

    Enum.any?(names, &(String.valid?(&1) and &1 != "")) and
      (not filters.profile_owned or Enum.any?(names, &valid_remote_name?/1)) and
      (is_nil(filters.enabled_tools) or Enum.any?(names, &(&1 in filters.enabled_tools))) and
      allowed?(names, filters.allow_tools, filters.block_tools)
  end

  def executable_call_allowed?(config, {:tool, name}),
    do: tool_allowed?(%{"name" => name}, filter_config(Config.config_options(config)))

  def executable_call_allowed?(config, {:utility, _, _}),
    do: not Keyword.has_key?(Config.config_options(config), :enabled_tools)

  def resource_allowed?(resource, filters) do
    resource
    |> names_for(["uri", "name"])
    |> allowed?(filters.allow_resources, filters.block_resources)
  end

  def prompt_allowed?(prompt, filters) do
    prompt
    |> names_for(["name"])
    |> allowed?(filters.allow_prompts, filters.block_prompts)
  end

  def ensure_resource_allowed(uri, filters) do
    if allowed?([uri], filters.allow_resources, filters.block_resources) do
      :ok
    else
      {:error, {:blocked_resource, uri}}
    end
  end

  def ensure_prompt_allowed(name, filters) do
    if allowed?([name], filters.allow_prompts, filters.block_prompts) do
      :ok
    else
      {:error, {:blocked_prompt, name}}
    end
  end

  def content_blocks(content) when is_list(content) do
    Enum.map(content, fn
      %{"type" => "text", "text" => text} when is_binary(text) ->
        %TextContent{text: text}

      %{type: "text", text: text} when is_binary(text) ->
        %TextContent{text: text}

      item ->
        %TextContent{text: Jason.encode!(item)}
    end)
  end

  def content_blocks(content), do: [%TextContent{text: inspect(content)}]

  def json_content(value), do: [%TextContent{text: Jason.encode!(value)}]

  def required_string(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:missing_param, key}}
    end
  end

  def map_value(map, key) when is_map(map), do: Map.get(map, key)
  def map_value(_map, _key), do: nil

  def server_slug(command) do
    command
    |> Path.basename()
    |> tool_slug()
  end

  def tool_slug(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
  end

  def tool_slug(_), do: "tool"

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp legacy_execution_name(prefix, server_name, original_name) do
    digest = Config.short_hash(:erlang.term_to_binary({server_name, original_name}))
    String.slice(prefix, 0, 47) <> "_" <> digest
  end

  defp mcp_effect(tool) do
    annotations = map_value(tool, "annotations") || map_value(tool, :annotations) || %{}

    if (map_value(annotations, "readOnlyHint") || map_value(annotations, :readOnlyHint)) === true,
      do: :none,
      else: :external
  end

  defp utility_tool(command, suffix, description, parameters, call_spec) do
    tool_name = "mcp_#{server_slug(command)}_#{suffix}"

    # Utilities use the same bounded MCP request owner, not a second tool timer.
    {%AgentTool{
       name: tool_name,
       effect: :none,
       timeout_ms: :infinity,
       description: description,
       parameters: parameters,
       label: "MCP #{suffix}",
       execute: nil
     }, call_spec}
  end

  defp names_for(map, keys) do
    keys
    |> Enum.flat_map(fn key -> [map_value(map, key), map_value(map, String.to_atom(key))] end)
    |> Enum.filter(&is_binary/1)
  end

  defp allowed?(values, allow, block) do
    allowed_by_allow = allow == [] or Enum.any?(values, &(&1 in allow))
    blocked_by_block = Enum.any?(values, &(&1 in block))
    allowed_by_allow and not blocked_by_block
  end
end
