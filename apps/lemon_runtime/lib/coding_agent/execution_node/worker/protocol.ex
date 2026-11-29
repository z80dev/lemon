defmodule CodingAgent.ExecutionNode.Worker.Protocol do
  @moduledoc """
  Declared protocol capabilities, payload validation helpers, and shared socket
  messaging utilities for `CodingAgent.ExecutionNode.Worker`.
  """

  alias CodingAgent.ExecutionNode.{Codec, Features}

  @protocol_version 1
  @execution_protocol_version 2
  @max_control_text_bytes 16 * 1_024
  @approval_decisions %{
    "approve_once" => :approve_once,
    "approve_session" => :approve_session,
    "approve_agent" => :approve_agent,
    "approve_global" => :approve_global,
    "deny" => :deny,
    "outcome_unknown" => :outcome_unknown
  }
  @host_io_methods [
    "node.host.info",
    "node.fs.list",
    "node.fs.stat",
    "node.fs.read",
    "node.fs.write",
    "node.fs.mkdir",
    "node.fs.move",
    "node.fs.delete.preview",
    "node.fs.delete",
    "node.secrets.set",
    "node.secrets.list",
    "node.secrets.delete",
    "node.secrets.receipt"
  ]
  @shell_methods ["node.shell.open", "node.shell.input", "node.shell.resize", "node.shell.close"]
  @process_methods ["node.process.run", "node.process.get", "node.process.cancel"]
  @provider_methods Enum.map(
                      LemonCore.ProviderManagement.operations(),
                      &("node.providers.management." <> &1)
                    )
  @process_capability %{
    "version" => 1,
    "maxStdinBytes" => 1_048_576,
    "maxOutputBytes" => 1_048_576,
    "maxTimeoutMs" => 1_800_000,
    "maxArgvBytes" => 131_072
  }
  @capabilities %{
    "coding_agent.run" => %{
      "version" => @execution_protocol_version,
      "nativePrivacyContext" => %{"version" => 1},
      "executionContext" => %{"version" => 1}
    },
    "node.invoke.event" => %{"version" => @protocol_version, "maxBytes" => 65_536},
    "node.enrollment" => %{"version" => 1, "inviteCodes" => true, "repairInvites" => true},
    "node.mcp.discover" => %{"version" => @protocol_version},
    "node.profile.sync" => %{"version" => @protocol_version},
    "node.profile.sync.status" => %{"version" => @protocol_version},
    "node.profile.paths" => %{"version" => @protocol_version},
    "memory.list" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.search" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.get" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.add" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.delete" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.transfer.prepare" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.transfer.snapshot" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.transfer.validate" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.transfer.preview" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.transfer.apply" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.transfer.status" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.transfer.inspect" => %{"version" => @protocol_version, "contextVersion" => 1},
    "memory.transfer.release" => %{"version" => @protocol_version, "contextVersion" => 1},
    "node.invoke.control" => %{
      "version" => @protocol_version,
      "operations" => ["steer", "redirect"],
      "maxTextBytes" => @max_control_text_bytes
    },
    "node.invoke.cancel" => true
  }

  def execution_protocol_version, do: @execution_protocol_version
  def max_control_text_bytes, do: @max_control_text_bytes
  def approval_decisions, do: @approval_decisions
  def host_io_methods, do: @host_io_methods
  def shell_methods, do: @shell_methods
  def process_methods, do: @process_methods
  def provider_methods, do: @provider_methods

  @doc "Declared protocol capabilities, shared by pairing and installed-runtime inspection."
  def capabilities do
    @capabilities
    |> Map.merge(
      Map.new(
        @host_io_methods ++
          @shell_methods ++
          @provider_methods ++
          ["node.capabilities.get", "node.runtime.features"],
        &{&1, true}
      )
    )
    |> Map.merge(Map.new(@process_methods, &{&1, @process_capability}))
    |> Map.put(CodingAgent.NodeTools.method(), CodingAgent.NodeTools.capability())
  end

  @doc "Live runtime compatibility, without asserting provider login or OS grants."
  def runtime_features do
    capabilities = capabilities()

    Features.snapshot(capabilities)
    |> Map.put("capabilities", capabilities)
    |> Map.put(
      "nativePrivacyContext",
      get_in(capabilities, ["coding_agent.run", "nativePrivacyContext"])
    )
  end

  def request(state, method, params, tag) do
    state.services.socket_module.request(state.socket, method, params, tag, 30_000)
  end

  def send_invoke_error(state, invoke_id, reason) do
    request(
      state,
      "node.invoke.result",
      %{"invokeId" => invoke_id, "error" => Codec.json_safe(reason)},
      {:invoke_result, invoke_id}
    )

    state
  end

  def send_host_io_result(state, invoke_id, {:ok, result}) do
    request(
      state,
      "node.invoke.result",
      %{"invokeId" => invoke_id, "result" => result},
      {:invoke_result, invoke_id}
    )

    state
  end

  def send_host_io_result(state, invoke_id, {:error, reason}),
    do: send_invoke_error(state, invoke_id, reason)

  def host_io_opts(state) do
    [
      default_cwd: state.default_cwd,
      allowed_roots: state.allowed_roots,
      node_id: state.node_id
    ]
  end

  def targeted?(payload, state) do
    node_id = payload["nodeId"]
    node_name = payload["nodeName"]

    cond do
      is_binary(node_id) -> node_id == state.node_id
      is_binary(node_name) -> node_name == state.name
      true -> false
    end
  end

  def known_invocation?(state, invoke_id) do
    Map.has_key?(state.invocations, invoke_id) or Map.has_key?(state.shells, invoke_id) or
      Map.has_key?(state.process_tasks, invoke_id) or capability_waiter?(state, invoke_id)
  end

  def capability_waiter?(%{capability_probe: %{waiters: waiters, queued: queued}}, invoke_id),
    do: invoke_id in waiters or invoke_id in queued

  def capability_waiter?(_state, _invoke_id), do: false

  def put_invocation(state, invoke_id, invocation) do
    %{state | invocations: Map.put(state.invocations, invoke_id, invocation)}
  end

  def invocation_for_run(state, run_id) when is_binary(run_id) do
    Enum.find(state.invocations, fn {_id, invocation} ->
      Map.get(invocation, :run_id) == run_id
    end)
  end

  def invocation_for_run(_state, _run_id), do: nil

  def validate_invocation_payload("coding_agent.run", args, _state) do
    case LemonCore.JSONPayload.validate(args, LemonCore.ToolPolicy.execution_json_opts()) do
      {:ok, _} -> nil
      {:error, reason} -> reason
    end
  end

  def validate_invocation_payload(_method, args, state), do: validate_payload(args, state)

  def validate_payload(args, state) do
    case LemonCore.JSONPayload.validate(
           args,
           LemonCore.ToolPolicy.execution_json_opts(max_bytes: payload_limit(state))
         ) do
      {:ok, _stats} -> nil
      {:error, reason} -> {:invalid_request_payload, payload_error_kind(reason)}
    end
  end

  def update_payload_limit(state, hello) do
    advertised = get_in(hello, ["policy", "maxPayload"])

    if is_integer(advertised) and advertised > 0 do
      %{state | max_payload_bytes: advertised}
    else
      state
    end
  end

  def payload_limit(%{max_payload_bytes: bytes}) when is_integer(bytes) and bytes > 0, do: bytes
  def payload_limit(_state), do: LemonCore.JSONPayload.default_max_bytes()

  def result_content_limit(state), do: max(payload_limit(state) - 8_192, 1)

  def notify(%{notify_pid: pid}, message) when is_pid(pid) do
    send(pid, {:execution_node_worker, self(), message})
  end

  def notify(_state, _message), do: :ok

  def safe_reason(reason) do
    reason
    |> inspect(limit: 10, printable_limit: 500)
    |> String.slice(0, 1_000)
  end

  defp payload_error_kind({kind, _detail})
       when kind in [:max_bytes, :max_depth, :max_items, :not_json_safe],
       do: kind

  defp payload_error_kind(_reason), do: :invalid
end
