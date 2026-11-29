defmodule LemonSkills.McpSource.Config do
  @moduledoc false

  @client_ready_timeout_ms 5_000
  @client_request_timeout_ms 10_000

  @spec default_client_request_timeout_ms() :: pos_integer()
  def default_client_request_timeout_ms, do: @client_request_timeout_ms

  @spec validate_config(term()) :: :ok | {:error, String.t()}
  def validate_config({:stdio, command, args})
      when is_binary(command) and is_list(args) do
    cond do
      String.trim(command) == "" -> {:error, "stdio command cannot be empty"}
      not Enum.all?(args, &is_binary/1) -> {:error, "stdio args must be strings"}
      true -> :ok
    end
  end

  def validate_config({:stdio, command, args, opts})
      when is_binary(command) and is_list(args) and is_list(opts) do
    with :ok <- LemonSkills.Config.validate_mcp_metadata(opts) do
      case LemonSkills.Config.validate_mcp_servers([{:stdio, command, args, opts}]) do
        {:ok, _} -> :ok
        {:error, [{:invalid, _, reason}]} -> {:error, reason}
      end
    end
  end

  def validate_config({:http, url, opts}) when is_binary(url) and is_list(opts) do
    with :ok <- LemonSkills.Config.validate_mcp_metadata(opts),
         :ok <- validate_http_url(url),
         :ok <- validate_http_opts(opts) do
      :ok
    end
  end

  def validate_config({:http, url}) when is_binary(url) do
    validate_config({:http, url, []})
  end

  def validate_config({:sse, url, opts}) when is_binary(url) and is_list(opts) do
    with :ok <- LemonSkills.Config.validate_mcp_metadata(opts),
         :ok <- validate_http_url(url),
         :ok <- validate_http_opts(opts) do
      :ok
    end
  end

  def validate_config({:sse, url}) when is_binary(url) do
    validate_config({:sse, url, []})
  end

  def validate_config(config) do
    {:error, "invalid MCP server config: #{inspect(config)}"}
  end

  def server_name(config) do
    :crypto.hash(:sha256, :erlang.term_to_binary(config))
    |> Base.encode16(case: :lower)
  end

  def short_hash(value) when is_binary(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  def scope_key(opts) do
    case Keyword.get(opts, :cwd) do
      nil -> nil
      cwd -> Path.expand(cwd)
    end
  end

  def source_scope(%{configs: configs, cwd: cwd}, _opts) when is_list(configs),
    do: scope_key(cwd: cwd)

  def source_scope(_state, opts), do: scope_key(opts)

  def scope_config({:stdio, command, args}, scope),
    do: scope_config({:stdio, command, args, []}, scope)

  def scope_config({:stdio, command, args, opts}, scope) do
    cwd = Keyword.get(opts, :cwd, scope)
    opts = if cwd, do: Keyword.put(opts, :cwd, Path.expand(cwd, scope || File.cwd!())), else: opts
    {:stdio, command, args, opts}
  end

  def scope_config(config, _scope), do: config

  def stdio_parts({:stdio, command, args}), do: {command, args, []}
  def stdio_parts({:stdio, command, args, opts}), do: {command, args, opts}

  def http_parts({:http, url}), do: {url, []}
  def http_parts({:http, url, opts}), do: {url, opts}
  def http_parts({:sse, url}), do: {url, []}
  def http_parts({:sse, url, opts}), do: {url, opts}

  def config_options({:stdio, _, _, opts}), do: opts
  def config_options({transport, _, opts}) when transport in [:http, :sse], do: opts
  def config_options(_), do: []

  def client_ready_timeout_ms(opts) do
    Keyword.get(opts, :ready_timeout_ms, @client_ready_timeout_ms)
  end

  def request_timeout(opts, config) do
    source_opts =
      case config do
        {:stdio, _, _, opts} -> opts
        {:stdio, _, _} -> []
        {_, _, opts} -> opts
        _ -> []
      end

    case Keyword.get(
           opts,
           :timeout_ms,
           Keyword.get(source_opts, :timeout_ms, @client_request_timeout_ms)
         ) do
      timeout when is_integer(timeout) and timeout > 0 -> min(timeout, 300_000)
      _ -> @client_request_timeout_ms
    end
  end

  def project_provenance(config) do
    case config do
      {:stdio, _command, _args, opts} -> Keyword.get(opts, :project_trust)
      {transport, _url, opts} when transport in [:http, :sse] -> Keyword.get(opts, :project_trust)
      _ -> nil
    end
  end

  def trusted_config?(config) do
    case project_provenance(config) do
      nil -> true
      provenance -> LemonSkills.McpDiscovery.project_trusted?(provenance)
    end
  end

  def untrusted_names(configs_by_name) do
    {names, _checked} =
      Enum.reduce(configs_by_name, {MapSet.new(), %{}}, fn {name, config}, {names, checked} ->
        case project_provenance(config) do
          nil ->
            {names, checked}

          provenance ->
            trusted =
              Map.get_lazy(checked, provenance, fn ->
                LemonSkills.McpDiscovery.project_trusted?(provenance)
              end)

            {if(trusted, do: names, else: MapSet.put(names, name)),
             Map.put(checked, provenance, trusted)}
        end
      end)

    names
  end

  # ============================================================================
  # Validation helpers
  # ============================================================================

  defp validate_http_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and not is_nil(host) ->
        :ok

      _ ->
        {:error, "invalid HTTP URL: #{url}"}
    end
  end

  defp validate_filter_opts(opts) do
    allowed_keys = [
      :enabled_tools,
      :allow_tools,
      :block_tools,
      :allow_resources,
      :block_resources,
      :allow_prompts,
      :block_prompts
    ]

    case Enum.find(opts, fn {key, value} -> key in allowed_keys and not string_list?(value) end) do
      nil ->
        with :ok <-
               validate_positive_timeout(Keyword.get(opts, :ready_timeout_ms), "ready_timeout_ms") do
          validate_positive_timeout(Keyword.get(opts, :timeout_ms), "timeout_ms")
        end

      {key, _value} ->
        {:error, "#{key} must be a list of strings"}
    end
  end

  defp validate_positive_timeout(nil, _name), do: :ok
  defp validate_positive_timeout(value, _name) when is_integer(value) and value > 0, do: :ok

  defp validate_positive_timeout(_value, name) do
    {:error, "#{name} must be a positive integer"}
  end

  defp string_list?(value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp validate_http_opts(opts) do
    with :ok <- validate_filter_opts(opts),
         :ok <- validate_http_headers(Keyword.get(opts, :headers, [])),
         :ok <- validate_http_token_persistence(opts),
         :ok <- validate_http_oauth(Keyword.get(opts, :oauth, [])) do
      :ok
    end
  end

  defp validate_http_token_persistence(opts) do
    persist? = Keyword.get(opts, :persist_oauth_tokens)
    secret = Keyword.get(opts, :oauth_token_secret)

    cond do
      not is_nil(persist?) and not is_boolean(persist?) ->
        {:error, "persist_oauth_tokens must be a boolean"}

      not is_nil(secret) and (not is_binary(secret) or secret == "") ->
        {:error, "oauth_token_secret must be a non-empty string"}

      true ->
        :ok
    end
  end

  defp validate_http_headers(headers) when is_list(headers) do
    if Enum.all?(headers, fn {key, value} -> is_binary(key) and is_binary(value) end) do
      :ok
    else
      {:error, "headers must be a list of string tuples"}
    end
  end

  defp validate_http_headers(_headers), do: {:error, "headers must be a list of string tuples"}

  defp validate_http_oauth([]), do: :ok
  defp validate_http_oauth(nil), do: :ok

  defp validate_http_oauth(oauth) when is_list(oauth) do
    client_id = Keyword.get(oauth, :client_id)
    client_secret = Keyword.get(oauth, :client_secret)
    client_secret_secret = Keyword.get(oauth, :client_secret_secret)
    token_secret = Keyword.get(oauth, :token_secret)
    flow = Keyword.get(oauth, :flow)
    redirect_uri = Keyword.get(oauth, :redirect_uri)
    scope = Keyword.get(oauth, :scope)
    scopes = Keyword.get(oauth, :scopes)
    authorization_timeout_ms = Keyword.get(oauth, :authorization_timeout_ms)
    token_auth_method = Keyword.get(oauth, :token_auth_method)
    authorization_code_provider = Keyword.get(oauth, :authorization_code_provider)

    cond do
      not is_binary(client_id) or client_id == "" ->
        {:error, "oauth.client_id must be a non-empty string"}

      requires_client_secret?(flow, authorization_code_provider) and
        not configured_secret?(client_secret) and not configured_secret?(client_secret_secret) ->
        {:error, "oauth.client_secret must be a non-empty string"}

      not is_nil(client_secret_secret) and not configured_secret?(client_secret_secret) ->
        {:error, "oauth.client_secret_secret must be a non-empty string"}

      not is_nil(token_secret) and not configured_secret?(token_secret) ->
        {:error, "oauth.token_secret must be a non-empty string"}

      not is_nil(flow) and not oauth_flow?(flow) ->
        {:error, "oauth.flow must be client_credentials or authorization_code_pkce"}

      not is_nil(redirect_uri) and not is_binary(redirect_uri) ->
        {:error, "oauth.redirect_uri must be a string"}

      not is_nil(scope) and not is_binary(scope) ->
        {:error, "oauth.scope must be a string"}

      not is_nil(scopes) and not string_list?(scopes) ->
        {:error, "oauth.scopes must be a list of strings"}

      not is_nil(authorization_timeout_ms) and
          (not is_integer(authorization_timeout_ms) or authorization_timeout_ms <= 0) ->
        {:error, "oauth.authorization_timeout_ms must be a positive integer"}

      not is_nil(token_auth_method) and
          token_auth_method not in [
            :client_secret_post,
            :client_secret_basic,
            :post,
            :basic,
            "client_secret_post",
            "client_secret_basic",
            "post",
            "basic"
          ] ->
        {:error, "oauth.token_auth_method must be client_secret_post or client_secret_basic"}

      true ->
        :ok
    end
  end

  defp validate_http_oauth(_oauth), do: {:error, "oauth must be a keyword list"}

  defp requires_client_secret?(flow, authorization_code_provider) do
    not auth_code_flow?(flow) and not is_function(authorization_code_provider)
  end

  defp configured_secret?(value), do: is_binary(value) and value != ""

  defp oauth_flow?(flow),
    do:
      flow in [
        :client_credentials,
        :authorization_code_pkce,
        "client_credentials",
        "authorization_code_pkce",
        "pkce"
      ]

  defp auth_code_flow?(flow),
    do: flow in [:authorization_code_pkce, "authorization_code_pkce", "pkce"]
end
