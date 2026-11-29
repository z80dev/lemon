defmodule LemonSkills.McpSource.OAuth do
  @moduledoc false

  require Logger

  alias LemonCore.OAuth.LocalCallbackListener
  alias LemonCore.Secrets
  alias LemonSkills.McpSource.{Config, Tools}

  @oauth_authorization_timeout_ms :timer.minutes(5)

  def oauth_token_cache_opts(url, opts) do
    oauth = Keyword.get(opts, :oauth, [])
    configured_secret = Keyword.get(oauth, :token_secret)

    persist? =
      Keyword.get(opts, :persist_oauth_tokens, false) == true or is_binary(configured_secret)

    if persist? do
      secret_name =
        configured_secret || Keyword.get(opts, :oauth_token_secret) ||
          oauth_token_secret_name(url)

      cache = [load: fn -> load_oauth_token_secret(secret_name) end]

      cache =
        if Keyword.get(opts, :volatile_credentials, false) do
          cache
        else
          Keyword.put(cache, :save, fn token ->
            save_oauth_token_secret(secret_name, url, oauth, token)
          end)
        end

      [oauth_token_cache: cache]
    else
      []
    end
  end

  def resolved_http_oauth(oauth) when is_list(oauth) do
    oauth
    |> maybe_resolve_client_secret()
    |> maybe_put_loopback_authorization_provider()
    |> Keyword.drop([:client_secret_secret, :token_secret])
  end

  def resolved_http_oauth(oauth), do: oauth

  def client_start_timeout(oauth, opts) when is_list(oauth) do
    timeout = Keyword.get(oauth, :authorization_timeout_ms)
    ready_timeout = Config.client_ready_timeout_ms(opts)

    if authorization_code_provider?(oauth) and is_integer(timeout) and timeout > 0 do
      max(authorization_attempt_count(oauth) * timeout + 5_000, ready_timeout)
    else
      ready_timeout
    end
  end

  def client_start_timeout(_oauth, opts), do: Config.client_ready_timeout_ms(opts)

  # ============================================================================
  # Authorization code provider & loopback listener
  # ============================================================================

  defp authorization_attempt_count(oauth) do
    if authorization_approval_enabled?(oauth), do: 2, else: 1
  end

  defp maybe_resolve_client_secret(oauth) do
    cond do
      is_binary(Keyword.get(oauth, :client_secret)) and Keyword.get(oauth, :client_secret) != "" ->
        oauth

      is_binary(Keyword.get(oauth, :client_secret_secret)) and
          Keyword.get(oauth, :client_secret_secret) != "" ->
        case Secrets.resolve(Keyword.fetch!(oauth, :client_secret_secret), env_fallback: true) do
          {:ok, secret, _source} -> Keyword.put(oauth, :client_secret, secret)
          _ -> oauth
        end

      true ->
        oauth
    end
  end

  defp maybe_put_loopback_authorization_provider(oauth) do
    redirect_uri = Keyword.get(oauth, :redirect_uri)

    cond do
      authorization_code_provider?(oauth) ->
        oauth

      not pkce_flow?(Keyword.get(oauth, :flow)) ->
        oauth

      not LocalCallbackListener.local_redirect_uri?(redirect_uri) ->
        oauth

      true ->
        Keyword.put(
          oauth,
          :authorization_code_provider,
          loopback_authorization_code_provider(oauth)
        )
    end
  end

  defp authorization_code_provider?(oauth) do
    provider =
      Keyword.get(oauth, :authorization_code_provider) || Keyword.get(oauth, :auth_code_provider)

    is_function(provider, 1) or is_function(provider, 0)
  end

  defp pkce_flow?(flow) when flow in [:authorization_code_pkce, "authorization_code_pkce"],
    do: true

  defp pkce_flow?(_flow), do: false

  defp loopback_authorization_code_provider(oauth) do
    redirect_uri = Keyword.fetch!(oauth, :redirect_uri)
    observer = Keyword.get(oauth, :authorization_request_observer)
    timeout = authorization_timeout_ms(oauth)

    approval_context =
      Keyword.get(oauth, :authorization_approval_context) ||
        Keyword.get(oauth, :approval_context, [])

    channel? = authorization_approval_enabled?(oauth) or authorization_observer?(observer)

    fn authorization_request ->
      with :ok <- require_authorization_channel(channel?, authorization_request),
           {:ok, listener} <-
             LocalCallbackListener.start(redirect_uri,
               expected_state: authorization_request.state
             ) do
        notify_authorization_request(observer, authorization_request)

        # The URL carries state and the PKCE challenge: it reaches the operator
        # only through the approval request or observer, never the log.
        Logger.info(
          "MCP OAuth authorization required for #{authorization_request.resource || "server"} " <>
            "(request #{Config.short_hash(authorization_request.state || "")}); " <>
            "open the authorization URL from the approval request"
        )

        try do
          with :ok <-
                 maybe_request_authorization_approval(
                   authorization_request,
                   oauth,
                   approval_context,
                   timeout
                 ),
               {:ok, callback_url} <- LocalCallbackListener.wait(listener, timeout),
               {:ok, callback} <- parse_loopback_authorization_callback(callback_url) do
            {:ok, callback}
          end
        after
          LocalCallbackListener.stop(listener)
        end
      end
    end
  end

  defp authorization_observer?(observer), do: is_function(observer, 1) or is_pid(observer)

  # The authorization URL is never logged, so without an approval request or an
  # observer nobody could open it: fail now instead of waiting out the timeout.
  defp require_authorization_channel(true, _authorization_request), do: :ok

  defp require_authorization_channel(false, authorization_request) do
    Logger.warning(
      "MCP OAuth authorization for #{authorization_request.resource || "server"} cannot be " <>
        "delivered: authorization_approval is disabled and no authorization_request_observer " <>
        "is configured. Enable authorization_approval, set an observer, or supply an " <>
        "authorization_code_provider."
    )

    {:error, :mcp_oauth_authorization_channel_required}
  end

  defp authorization_timeout_ms(oauth) do
    case Keyword.get(oauth, :authorization_timeout_ms) do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _ -> @oauth_authorization_timeout_ms
    end
  end

  defp maybe_request_authorization_approval(authorization_request, oauth, context, timeout) do
    if authorization_approval_enabled?(oauth) do
      case LemonCore.ExecApprovals.request(%{
             run_id:
               approval_context_value(
                 context,
                 :run_id,
                 "mcp-oauth-#{Tools.server_slug(authorization_request.resource || "server")}"
               ),
             session_key: approval_context_value(context, :session_key, "agent:mcp:oauth"),
             agent_id: approval_context_value(context, :agent_id, nil),
             tool: "mcp_#{Tools.server_slug(authorization_request.resource || "server")}_oauth",
             action: authorization_approval_action(authorization_request),
             rationale: authorization_approval_rationale(authorization_request),
             expires_in_ms: timeout
           }) do
        {:ok, :approved, _scope} -> :ok
        {:ok, :denied} -> {:error, :oauth_authorization_denied}
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp authorization_approval_enabled?(oauth) do
    Keyword.get(oauth, :authorization_approval, true) not in [
      false,
      "false",
      :disabled,
      "disabled"
    ]
  end

  defp authorization_approval_action(authorization_request) do
    %{
      type: "mcp_oauth_authorization",
      authorization_url: authorization_request.authorization_url,
      resource: authorization_request.resource,
      client_id: authorization_request.client_id,
      redirect_uri: authorization_request.redirect_uri,
      scope: authorization_request.scope,
      state_hash: Config.short_hash(authorization_request.state || "")
    }
  end

  defp authorization_approval_rationale(authorization_request) do
    [
      "MCP OAuth authorization required",
      "resource=#{authorization_request.resource || "server"}",
      "client=#{authorization_request.client_id || "unknown"}",
      "scope=#{authorization_request.scope || "unspecified"}",
      "open the authorization URL, complete login, then approve once to continue"
    ]
    |> Enum.join("; ")
  end

  defp notify_authorization_request(observer, authorization_request)
       when is_function(observer, 1) do
    observer.(authorization_request)
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp notify_authorization_request(observer, authorization_request) when is_pid(observer) do
    send(observer, {:mcp_oauth_authorization_request, authorization_request})
    :ok
  end

  defp notify_authorization_request(_observer, _authorization_request), do: :ok

  defp parse_loopback_authorization_callback(callback_url) when is_binary(callback_url) do
    params =
      callback_url
      |> URI.parse()
      |> Map.get(:query)
      |> case do
        query when is_binary(query) -> URI.decode_query(query)
        _ -> %{}
      end

    cond do
      is_binary(params["error"]) and params["error"] != "" ->
        {:error, {:oauth_callback_error, params["error"], params["error_description"]}}

      is_binary(params["code"]) and params["code"] != "" and is_binary(params["state"]) and
          params["state"] != "" ->
        {:ok, %{code: params["code"], state: params["state"]}}

      true ->
        {:error, :invalid_oauth_callback}
    end
  end

  defp approval_context_value(context, key, default) when is_list(context) do
    Keyword.get(context, key, default)
  end

  defp approval_context_value(context, key, default) when is_map(context) do
    Map.get(context, key) || Map.get(context, Atom.to_string(key)) || default
  end

  defp approval_context_value(_context, _key, default), do: default

  # ============================================================================
  # Token secret persistence
  # ============================================================================

  defp oauth_token_secret_name(url) do
    hash =
      :crypto.hash(:sha256, url)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 24)

    "mcp_oauth_http_#{hash}"
  end

  defp load_oauth_token_secret(secret_name) do
    with {:ok, json} <- Secrets.get(secret_name, env_fallback: false),
         {:ok, token} <- Jason.decode(json) do
      {:ok, token}
    else
      _ -> nil
    end
  end

  defp save_oauth_token_secret(secret_name, url, oauth, token) when is_map(token) do
    token =
      token
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Map.new()

    metadata = Map.get(token, "metadata")
    resource = if is_map(metadata), do: Map.get(metadata, "resource"), else: nil

    token =
      Map.merge(token, %{
        "version" => 1,
        "client_id" => Keyword.get(oauth, :client_id),
        "scope" => oauth_scope(oauth),
        "resource" => resource || url,
        "updated_at" => LemonCore.Clock.now_ms()
      })

    case Jason.encode(token) do
      {:ok, json} -> Secrets.set(secret_name, json, provider: "mcp_oauth")
      _ -> :error
    end
  end

  defp oauth_scope(oauth) do
    cond do
      is_binary(Keyword.get(oauth, :scope)) -> Keyword.get(oauth, :scope)
      is_list(Keyword.get(oauth, :scopes)) -> Enum.join(Keyword.get(oauth, :scopes), " ")
      true -> nil
    end
  end
end
