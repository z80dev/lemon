defmodule CodingAgent.ExecutionNode.Worker.Connection do
  @moduledoc """
  Controller connection lifecycle, token resolution, pairing exchange, parking,
  credential watch, reprobing, and status persistence for
  `CodingAgent.ExecutionNode.Worker`.
  """

  require Logger

  alias CodingAgent.ExecutionNode.ConnectFailure
  alias CodingAgent.ExecutionNode.Worker.{Invocations, Protocol}
  alias CodingAgent.StatePaths

  def connect_initial(state, opts) do
    if Keyword.get(opts, :pair, false) or is_binary(state.invite_code) do
      with {:ok, state} <-
             if(is_binary(state.invite_code),
               do: {:ok, state},
               else: prepare_pairing_identity(state)
             ) do
        connect_pairing(state, Keyword.get(opts, :operator_token))
      end
    else
      token_opt = Keyword.get(opts, :token)

      case resolve_token(state, token_opt) do
        {:ok, token, expected_node_id} ->
          connect_authenticated(state, token, expected_node_id)

        {:error, :missing_node_token} ->
          park(state, {:needs_enrollment, "credential_missing"})

        {:error, :stored_token_controller_mismatch} ->
          park(state, {:needs_enrollment, "controller_mismatch"})

        {:error, :stored_token_missing_node_id} ->
          park(state, {:needs_enrollment, "credential_unreadable"})

        {:error, {:token_load_failed, _reason}} ->
          park(state, {:needs_enrollment, "credential_unreadable"})
      end
    end
  end

  def connect_pairing(state, operator_token) do
    connect_params =
      if is_binary(state.invite_code) do
        %{
          "role" => "enrollment",
          "auth" => %{"inviteCode" => state.invite_code},
          "client" => %{"id" => "lemon-execution-node-pair:#{state.name}"}
        }
      else
        %{"role" => "operator", "client" => %{"id" => "lemon-execution-node-pair:#{state.name}"}}
        |> maybe_put_auth(operator_token)
      end

    start_socket(state, :pairing, connect_params)
  end

  def connect_authenticated(state, token, expected_node_id) do
    connect_params = %{
      "auth" => %{"token" => token},
      "client" => %{"id" => "lemon-execution-node:#{state.name}"},
      "capabilities" => Protocol.capabilities()
    }

    write_status(state, "starting", nil, expected_node_id || state.node_id)

    with {:ok, state} <- start_socket(state, :node, connect_params) do
      {:ok,
       %{
         state
         | current_token: token,
           expected_node_id: expected_node_id
       }}
    end
  end

  def start_socket(state, mode, connect_params) do
    opts =
      state.services.socket_opts
      |> Keyword.merge(owner: self(), url: state.controller, connect_params: connect_params)

    case state.services.socket_module.start_link(opts) do
      {:ok, socket} ->
        {:ok, %{state | socket: socket, socket_mode: mode, pairing_stage: nil}}

      {:error, reason} ->
        {:error, {:socket_start_failed, reason}}
    end
  end

  # ── Link transitions ────────────────────────────────────────────────────

  def handle_connected(hello, state) do
    case state.socket_mode do
      :pairing ->
        state = Protocol.update_payload_limit(state, hello)
        state = resume_pairing(state)
        Protocol.notify(state, {:status, :pairing})
        {:keep_state, state}

      :node ->
        state = Protocol.update_payload_limit(state, hello)
        node_id = get_in(hello, ["auth", "clientId"]) || get_in(hello, ["identity", "nodeId"])

        cond do
          not is_binary(node_id) or node_id == "" ->
            park(state, {:needs_reauthorization, "node_identity_mismatch"})

          is_binary(state.expected_node_id) and state.expected_node_id != node_id ->
            park(state, {:needs_reauthorization, "node_identity_mismatch"})

          true ->
            state = %{state | node_id: node_id, rejected_fingerprint: nil}
            write_status(state, "online", nil, node_id)
            Protocol.notify(state, {:status, :online, node_id})
            {:next_state, :online, Invocations.report_active(state)}
        end
    end
  end

  def handle_connect_retry(state) do
    state = Invocations.cancel_all_invocations(state)
    Protocol.notify(state, {:status, :reconnecting})
    write_status(state, "reconnecting", nil, state.node_id)
    {:next_state, :reconnecting, %{state | node_id: nil}}
  end

  def handle_disconnected(reason, state) do
    state = Invocations.cancel_all_invocations(state)
    Protocol.notify(state, {:status, :reconnecting})
    write_status(state, "reconnecting", nil, nil)

    Logger.warning(
      "Execution node connection lost; reconnecting: #{Protocol.safe_reason(reason)}"
    )

    {:next_state, :reconnecting, %{state | node_id: nil}}
  end

  def handle_authentication_error(error, state) do
    case state.socket_mode do
      :node ->
        case ConnectFailure.classify(error) do
          {kind, reason} ->
            park(state, {kind, reason})

          :transient ->
            state = Invocations.cancel_all_invocations(state)
            Protocol.notify(state, {:status, :reconnecting})
            write_status(state, "reconnecting", nil, nil)
            {:next_state, :reconnecting, %{state | node_id: nil}}
        end

      :pairing ->
        Protocol.notify(state, {:status, :authentication_error})

        send(
          self(),
          {:stop_after_authentication_error, pairing_authentication_failure(error, state)}
        )

        {:keep_state, state}
    end
  end

  def handle_credential_watch(state) do
    case resolve_token(state, nil) do
      {:ok, token, node_id} ->
        new_fp = token_fingerprint(token)

        if new_fp != state.rejected_fingerprint do
          Logger.info("Saved credentials updated for node #{state.name}; resuming")
          Protocol.notify(state, {:status, :starting})

          state_to_connect = %{
            state
            | rejected_fingerprint: nil,
              token_opt: nil,
              current_token: token,
              expected_node_id: node_id
          }

          case connect_authenticated(state_to_connect, token, node_id) do
            {:ok, new_state} ->
              {:next_state, :connecting, new_state, [{{:timeout, :reprobe}, :cancel}]}

            {:error, _reason} ->
              {:keep_state, state, [credential_watch_timeout(state)]}
          end
        else
          {:keep_state, state, [credential_watch_timeout(state)]}
        end

      _ ->
        {:keep_state, state, [credential_watch_timeout(state)]}
    end
  end

  def handle_reprobe(kind, reason, state) do
    token_result =
      if is_binary(state.current_token) and state.current_token != "" do
        {:ok, state.current_token, state.expected_node_id || state.node_id}
      else
        resolve_token(state, nil)
      end

    case token_result do
      {:ok, token, node_id} ->
        Logger.info("Re-probing connection for node #{state.name}")
        Protocol.notify(state, {:status, :starting})

        state_to_connect = %{
          state
          | current_token: token,
            expected_node_id: node_id
        }

        case connect_authenticated(state_to_connect, token, node_id) do
          {:ok, new_state} ->
            {:next_state, :connecting, new_state}

          {:error, _reason} ->
            park(state, {kind, reason})
        end

      _ ->
        {:keep_state, state, [reprobe_timeout(state, kind)]}
    end
  end

  # ── Pairing protocol ────────────────────────────────────────────────────

  def handle_pair_request_ok(payload, state) do
    case payload["pairingId"] do
      pairing_id when is_binary(pairing_id) and pairing_id != "" ->
        Protocol.request(state, "node.pair.approve", %{"pairingId" => pairing_id}, :pair_approve)
        {:keep_state, %{state | pairing_id: pairing_id, pairing_stage: :approving}}

      _ ->
        {:stop, {:pairing_failed, :missing_pairing_id}, state}
    end
  end

  def handle_pair_approve_ok(payload, state) do
    case payload["challengeToken"] do
      challenge when is_binary(challenge) and challenge != "" ->
        tag = {:pair_challenge, payload["nodeId"]}
        Protocol.request(state, "connect.challenge", %{"challenge" => challenge}, tag)

        recovery_token = payload["token"] || state.recovery_token
        {:keep_state, %{state | pairing_stage: :challenging, recovery_token: recovery_token}}

      _ ->
        {:stop, {:pairing_failed, :missing_challenge_token}, state}
    end
  end

  def handle_pair_challenge_ok(approved_node_id, payload, state) do
    token = payload["token"]
    node_id = get_in(payload, ["identity", "nodeId"]) || approved_node_id

    with true <- is_binary(token) and token != "",
         true <- is_binary(node_id) and node_id != "",
         :ok <-
           state.services.token_store_module.save(
             state.name,
             %{
               "token" => token,
               "nodeId" => node_id,
               "controller" => state.controller,
               "recoveryToken" => state.recovery_token
             },
             state.services.token_store_opts
           ) do
      old_socket = state.socket
      :ok = state.services.socket_module.stop(old_socket)

      case connect_authenticated(
             %{state | socket: nil, pairing_stage: nil, invite_code: nil},
             token,
             node_id
           ) do
        {:ok, new_state} ->
          Protocol.notify(new_state, {:status, :paired, node_id})
          {:next_state, :connecting, new_state}

        {:error, reason} ->
          {:stop, reason, state}
      end
    else
      false -> {:stop, {:pairing_failed, :missing_session_token}, state}
      {:error, reason} -> {:stop, {:token_store_failed, reason}, state}
    end
  end

  def handle_pairing_error(reason, %{invite_code: code} = state)
      when is_binary(code) and reason in [:disconnected, :timeout] do
    {:stop, {:pairing_failed, :outcome_unknown}, state}
  end

  def handle_pairing_error(_reason, %{invite_code: code} = state) when is_binary(code),
    do: {:stop, {:pairing_failed, :outcome_unknown}, state}

  def handle_pairing_error(reason, state) when reason in [:disconnected, :timeout] do
    state = if reason == :timeout, do: resume_pairing(state), else: state
    {:keep_state, state}
  end

  def handle_pairing_error(reason, state),
    do: {:stop, {:pairing_failed, Protocol.safe_reason(reason)}, state}

  def resume_pairing(%{pairing_id: pairing_id} = state)
      when is_binary(pairing_id) and pairing_id != "" do
    Protocol.request(state, "node.pair.approve", %{"pairingId" => pairing_id}, :pair_approve)
    %{state | pairing_stage: :approving}
  end

  def resume_pairing(state) do
    params =
      %{
        "nodeType" => "coding_agent",
        "nodeName" => state.name,
        "capabilities" => Protocol.capabilities()
      }
      |> then(fn params ->
        if is_binary(state.invite_code),
          do: Map.put(params, "inviteCode", state.invite_code),
          else: maybe_put_recovery(params, state)
      end)

    Protocol.request(state, "node.pair.request", params, :pair_request)
    %{state | pairing_stage: :requesting}
  end

  # ── Parking & status ────────────────────────────────────────────────────

  def park(state, {kind, reason}) do
    reason = normalize_reason(reason)
    Logger.warning("Execution node #{state.name} parked (#{kind}: #{reason})")

    state = Invocations.cancel_all_invocations(state)

    if is_pid(state.socket) do
      Process.unlink(state.socket)

      try do
        GenServer.stop(state.socket, :normal)
      catch
        :exit, _ -> :ok
      end
    end

    Protocol.notify(state, {:status, kind, reason})
    write_status(state, to_string(kind), reason, state.node_id || state.expected_node_id)

    fingerprint =
      cond do
        is_binary(state.current_token) and state.current_token != "" ->
          token_fingerprint(state.current_token)

        is_binary(state.token_opt) and state.token_opt != "" ->
          token_fingerprint(state.token_opt)

        true ->
          state.rejected_fingerprint
      end

    state = %{
      state
      | socket: nil,
        socket_mode: :node,
        rejected_fingerprint: fingerprint
    }

    {:next_state, {:parked, kind, reason}, state,
     [credential_watch_timeout(state), reprobe_timeout(state, kind)]}
  end

  def write_status(state, status_state, reason, node_id) do
    normalized_reason = normalize_reason(reason)

    payload = %{
      "version" => 1,
      "localName" => state.name,
      "state" => to_string(status_state),
      "reason" => normalized_reason,
      "nodeId" => if(is_binary(node_id) and node_id != "", do: node_id, else: nil),
      "changedAtMs" => System.system_time(:millisecond),
      "osPid" => os_pid()
    }

    writer = state.services.status_writer || (&StatePaths.write_status/2)
    writer.(state.name, payload)
  end

  # ── Input validation ────────────────────────────────────────────────────

  def controller_url(url, allow_insecure?) when is_binary(url) do
    uri = URI.parse(String.trim(url))

    cond do
      uri.scheme == "wss" and is_binary(uri.host) and uri.host != "" ->
        {:ok, URI.to_string(uri)}

      uri.scheme == "ws" and loopback_host?(uri.host) ->
        {:ok, URI.to_string(uri)}

      uri.scheme == "ws" and is_binary(uri.host) and uri.host != "" and allow_insecure? == true ->
        {:ok, URI.to_string(uri)}

      uri.scheme == "ws" and is_binary(uri.host) and uri.host != "" ->
        {:error, :insecure_controller_url}

      true ->
        {:error, :invalid_controller_url}
    end
  end

  def controller_url(_url, _allow_insecure?), do: {:error, :invalid_controller_url}

  def existing_directory(cwd) when is_binary(cwd) do
    expanded = Path.expand(cwd)
    if File.dir?(expanded), do: {:ok, expanded}, else: {:error, {:cwd_not_found, expanded}}
  end

  def existing_directory(_cwd), do: {:error, :invalid_cwd}

  def nonempty(value, reason) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, reason}
      trimmed -> {:ok, trimmed}
    end
  end

  def nonempty(_value, reason), do: {:error, reason}

  # ── Private helpers ─────────────────────────────────────────────────────

  defp pairing_authentication_failure(error, %{invite_code: code} = state) when is_binary(code) do
    if is_nil(state.pairing_stage) and match?(%{"code" => "UNAUTHORIZED"}, error),
      do: {:pairing_failed, :invite_rejected},
      else: {:pairing_failed, :outcome_unknown}
  end

  defp pairing_authentication_failure(error, state),
    do: authentication_failure_reason(error, state.socket_mode)

  defp authentication_failure_reason(error, :pairing) do
    message =
      case error do
        %{"message" => message} when is_binary(message) -> String.downcase(message)
        _ -> ""
      end

    cond do
      String.contains?(message, "operator authentication is required") ->
        :controller_operator_token_not_configured

      String.contains?(message, "operator token is required") ->
        :operator_token_required

      String.contains?(message, "operator token is invalid") ->
        :operator_token_invalid

      true ->
        :operator_authentication_failed
    end
  end

  defp resolve_token(_state, token) when is_binary(token) and token != "",
    do: {:ok, token, nil}

  defp resolve_token(state, _token) do
    load_opts =
      state.services.token_store_opts
      |> Keyword.put(:controller, state.controller)
      |> maybe_put_requested_node_id(state.requested_node_id)

    case state.services.token_store_module.load(state.name, load_opts) do
      {:ok, record} ->
        stored_token(record, state.controller)

      {:error, :not_found} ->
        {:error, :missing_node_token}

      {:error, :controller_mismatch} ->
        {:error, :stored_token_controller_mismatch}

      {:error, reason} ->
        {:error, {:token_load_failed, reason}}

      _ ->
        {:error, :missing_node_token}
    end
  end

  defp stored_token(record, controller) do
    token = record["token"]
    node_id = record["nodeId"]

    cond do
      record["controller"] != controller -> {:error, :stored_token_controller_mismatch}
      not is_binary(node_id) or node_id == "" -> {:error, :stored_token_missing_node_id}
      not is_binary(token) or token == "" -> {:error, :missing_node_token}
      true -> {:ok, token, node_id}
    end
  end

  defp prepare_pairing_identity(state) do
    load_opts =
      state.services.token_store_opts
      |> Keyword.put(:controller, state.controller)
      |> maybe_put_requested_node_id(state.requested_node_id)

    case state.services.token_store_module.load(state.name, load_opts) do
      {:ok, record} ->
        node_id = record["nodeId"]
        recovery_token = record["recoveryToken"]

        cond do
          not is_binary(node_id) or node_id == "" ->
            {:error, :stored_token_missing_node_id}

          is_binary(recovery_token) and recovery_token != "" ->
            {:ok, %{state | recovery_node_id: node_id, recovery_token: recovery_token}}

          state.repair ->
            {:ok, %{state | recovery_node_id: node_id}}

          true ->
            {:error, :missing_node_recovery_token}
        end

      {:error, :not_found} when is_binary(state.requested_node_id) and state.repair ->
        {:ok, %{state | recovery_node_id: state.requested_node_id}}

      {:error, :not_found} ->
        {:ok, state}

      {:error, reason} ->
        {:error, {:token_load_failed, reason}}

      _ ->
        {:ok, state}
    end
  end

  defp maybe_put_requested_node_id(opts, node_id) when is_binary(node_id) and node_id != "",
    do: Keyword.put(opts, :node_id, node_id)

  defp maybe_put_requested_node_id(opts, _node_id), do: opts

  defp maybe_put_recovery(params, %{recovery_node_id: node_id, recovery_token: token})
       when is_binary(node_id) and node_id != "" and is_binary(token) and token != "" do
    Map.merge(params, %{"nodeId" => node_id, "recoveryToken" => token})
  end

  defp maybe_put_recovery(params, %{recovery_node_id: node_id, repair: true})
       when is_binary(node_id) and node_id != "" do
    Map.merge(params, %{"nodeId" => node_id, "repair" => true})
  end

  defp maybe_put_recovery(params, _state), do: params

  defp maybe_put_auth(params, token) when is_binary(token) and token != "" do
    Map.put(params, "auth", %{"token" => token})
  end

  defp maybe_put_auth(params, _token), do: params

  # Mirrors LemonCore.Net: literal loopback IPs, or bare `localhost`, which the
  # transport pins to 127.0.0.1 rather than resolving.
  defp loopback_host?(host) when is_binary(host) do
    String.downcase(host) == "localhost" or LemonCore.LoopbackListener.literal_loopback?(host)
  end

  defp loopback_host?(_host), do: false

  defp credential_watch_timeout(state) do
    {:state_timeout, state.watch_interval_ms || 5_000, :credential_watch}
  end

  defp reprobe_timeout(state, kind) do
    {{:timeout, :reprobe}, probe_interval_ms(state, kind), :reprobe}
  end

  defp probe_interval_ms(%{probe_interval_ms: ms}, _kind) when is_integer(ms) and ms > 0, do: ms

  defp probe_interval_ms(_state, :conflict), do: 60_000

  defp probe_interval_ms(_state, kind) when kind in [:needs_reauthorization, :needs_enrollment] do
    base = 900_000
    jitter = :rand.uniform(round(base * 0.4) + 1) - round(base * 0.2)
    max(1, base + jitter)
  end

  defp probe_interval_ms(_state, _other), do: 60_000

  defp token_fingerprint(token) when is_binary(token) and token != "" do
    :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
  end

  defp token_fingerprint(_), do: nil

  defp normalize_reason("conflict"), do: "node_name_conflict"
  defp normalize_reason(:conflict), do: "node_name_conflict"
  defp normalize_reason(nil), do: nil
  defp normalize_reason(reason) when is_binary(reason), do: reason
  defp normalize_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp normalize_reason(other), do: to_string(other)

  defp os_pid do
    case Integer.parse(System.pid()) do
      {pid, _} -> pid
      :error -> 0
    end
  end
end
