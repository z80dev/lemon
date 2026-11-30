defmodule LemonComputerUse.ServerTest do
  use ExUnit.Case, async: false

  import LemonComputerUse.TestSupport

  alias LemonAgent.Types.AgentToolResult
  alias LemonAi.Types.{ImageContent, TextContent}
  alias LemonComputerUse.{ContextContributor, Server}
  alias LemonComputerUse.Tools.{Common, Js, JsReset}
  alias LemonCore.Events.RunCompleted

  setup context do
    start_fake_server(context)
  end

  defp opts(extra \\ []) do
    Keyword.merge(
      [session_id: "sess-1", run_id: "run-#{System.unique_integer([:positive])}"],
      extra
    )
  end

  defp run(tool, params, signal \\ nil), do: tool.execute.("call-1", params, signal, nil)

  test "concurrent first callers share the supervised nonce", %{server: server} do
    session = self()

    tasks =
      for index <- 1..32 do
        Task.async(fn ->
          Common.call_context([session_id: "concurrent", session_pid: session], "call-#{index}")
        end)
      end

    turns =
      Enum.map(tasks, fn task ->
        assert {:ok, context} = Task.await(task)
        context.turn_id
      end)

    assert length(Enum.uniq(turns)) == 1
    assert :ets.info(Server, :owner) == server
    assert {:ok, nonce} = Server.boot_nonce()
    assert byte_size(nonce) == 16
  end

  test "catalog and nonce disappear with their owner and rebuild on restart", %{server: server} do
    assert {:ok, nonce} = Server.boot_nonce()
    task = Task.async(fn -> Server.catalog() end)
    assert {:ok, catalog} = Task.await(task, 10_000)
    assert Server.cached_catalog() == catalog
    assert :ets.info(Server, :owner) == server

    stop_supervised!(Server)
    assert Server.cached_catalog() == nil
    assert Server.boot_nonce() == {:error, :unavailable}

    assert {:error, "Computer use is not running in this Lemon runtime."} =
             Common.call_context([session_id: "absent", session_pid: self()], "call")

    assert :ets.whereis(Server) == :undefined

    restarted = start_supervised!({Server, []})
    assert Server.cached_catalog() == nil
    assert :ets.info(Server, :owner) == restarted
    assert {:ok, fresh_nonce} = Server.boot_nonce()
    refute fresh_nonce == nonce
    assert {:ok, ^catalog} = Server.catalog()
    assert Server.cached_catalog() == catalog
  end

  test "builds the tools from the runtime's own descriptors and exposes its instructions" do
    assert ContextContributor.contribute(%{}) == :skip

    js = Js.tool("/tmp", opts())
    reset = JsReset.tool("/tmp", opts())

    assert js.name == "cua_js"
    assert reset.name == "cua_js_reset"
    assert js.timeout_ms == :infinity
    assert reset.timeout_ms == :infinity
    assert js.description =~ "Fake js tool."
    assert js.description =~ "`cua_repl.js` is the `cua_js` tool"
    assert js.parameters["required"] == ["code"]

    assert {:ok,
            %{title: "Computer use", body: "Fake computer-use instructions.", placement: :system}} =
             ContextContributor.contribute(%{})
  end

  test "forwards text and images unchanged and marks them untrusted" do
    js = Js.tool("/tmp", opts())

    assert %AgentToolResult{
             content: [
               %TextContent{text: "shot"},
               %ImageContent{data: "iVBORw0KGgo=", mime_type: "image/png"}
             ],
             trust: :untrusted,
             is_error: false
           } = run(js, %{"code" => "image"})

    assert %AgentToolResult{
             content: [%TextContent{text: "boom"}],
             is_error: true,
             trust: :untrusted
           } =
             run(js, %{"code" => "error"})
  end

  test "sends the Lemon session and run as the LCU session and turn", %{log: log} do
    js = Js.tool("/tmp", opts(run_id: "run-abc", session_id: "sess-xyz"))
    assert %AgentToolResult{content: [%TextContent{text: "hi"}]} = run(js, %{"code" => "text:hi"})

    assert [%{"sessionId" => "sess-xyz", "turnId" => "run-abc", "toolCallId" => "call-1"}] =
             log |> requests() |> Enum.filter(&(&1["type"] == "call"))
  end

  test "a session outside a run gets one stable turn per session process", %{log: log} do
    session = spawn(fn -> Process.sleep(:infinity) end)
    tool_opts = [session_id: "sess-norun", session_pid: session]

    run(Js.tool("/tmp", tool_opts), %{"code" => "text:a"})
    run(JsReset.tool("/tmp", tool_opts), %{})

    turns = log |> requests() |> Enum.filter(&(&1["type"] == "call")) |> Enum.map(& &1["turnId"])
    assert [turn, turn] = turns
    assert String.starts_with?(turn, "session-sess-norun-")

    Process.exit(session, :kill)

    assert eventually(fn ->
             Enum.any?(requests(log), &(&1["type"] == "turnEnded" and &1["turnId"] == turn))
           end) == true
  end

  test "ends the LCU turn when the Lemon run completes", %{log: log} do
    js = Js.tool("/tmp", opts(run_id: "run-done"))
    run(js, %{"code" => "text:x"})

    event =
      LemonCore.Event.new(
        :run_completed,
        RunCompleted.new(%{completed: %{ok: true}}),
        %{run_id: "run-done"}
      )

    LemonCore.Bus.broadcast("run:run-done", event)

    assert eventually(fn ->
             Enum.any?(requests(log), fn request ->
               request["type"] == "turnEnded" and request["turnId"] == "run-done" and
                 request["sessionId"] == "sess-1" and request["event"] == "Stop"
             end)
           end) == true
  end

  test "routes native-app approval requests to the call's Lemon approval context" do
    parent = self()

    approve = fn request ->
      send(parent, {:approval, request})
      {:ok, :approved, :approve_once}
    end

    js =
      Js.tool(
        "/tmp",
        opts(session_key: "agent:main:x", approval_context: %{approval_request_fun: approve})
      )

    assert %AgentToolResult{content: [%TextContent{text: "approval:accept"}]} =
             run(js, %{"code" => "elicit:com.apple.calculator"})

    assert_received {:approval,
                     %{
                       tool: "computer_use",
                       action: %{"app" => "com.apple.calculator"},
                       session_id: "sess-1",
                       session_key: "agent:main:x",
                       tool_call_id: "call-1",
                       rationale: "Allow Computer Use to use com.apple.calculator?"
                     }}
  end

  test "routes website approval requests as origin approvals" do
    parent = self()

    approve = fn request ->
      send(parent, {:approval, request})
      {:ok, :approved, :approve_once}
    end

    js = Js.tool("/tmp", opts(approval_context: %{approval_request_fun: approve}))

    assert %AgentToolResult{content: [%TextContent{text: "approval:accept"}]} =
             run(js, %{"code" => "origin:https://example.com:8765"})

    assert_received {:approval,
                     %{tool: "computer_use", action: %{"origin" => "https://example.com:8765"}}}

    never = fn _request ->
      send(parent, :asked_for_lemon_web)
      {:ok, :approved, :approve_once}
    end

    js = Js.tool("/tmp", opts(approval_context: %{approval_request_fun: never}))

    assert %AgentToolResult{content: [%TextContent{text: "approval:decline"}]} =
             run(js, %{"code" => "origin:http://localhost:#{LemonCore.Runtime.Env.control_port()}"})

    refute_received :asked_for_lemon_web
  end

  test "a denied approval declines and Lemon's own apps are declined without asking" do
    deny = fn _request -> {:ok, :denied} end

    js = Js.tool("/tmp", opts(approval_context: %{approval_request_fun: deny}))

    assert %AgentToolResult{content: [%TextContent{text: "approval:decline"}]} =
             run(js, %{"code" => "elicit:com.apple.TextEdit"})

    test_pid = self()

    never = fn _request ->
      send(test_pid, :asked_for_lemon)
      {:ok, :approved, :approve_once}
    end

    js = Js.tool("/tmp", opts(approval_context: %{approval_request_fun: never}))

    assert %AgentToolResult{content: [%TextContent{text: "approval:decline"}]} =
             run(js, %{"code" => "elicit:org.lemonbot.mac"})

    refute_received :asked_for_lemon
  end

  test "call cancellation is delivered by a message without a polling tick" do
    signal = LemonAgent.AbortSignal.new()
    parent = self()

    server =
      spawn_link(fn ->
        receive do
          {:"$gen_cast", {:call, caller, ref, "js", %{}, %{}}} ->
            send(parent, {:waiting, caller})

            receive do
              {:"$gen_cast", {:cancel, ^ref}} ->
                send(caller, {ref, {:error, :aborted}})
            end
        end
      end)

    task = Task.async(fn -> Server.call("js", %{}, %{}, signal, server) end)
    assert_receive {:waiting, caller}
    assert [{^caller, _}] = Registry.lookup(LemonAgent.AbortSignal.Registry, signal)
    send(caller, {:lemon_abort, signal, :abort})
    assert Task.await(task) == {:error, :aborted}
    assert Registry.lookup(LemonAgent.AbortSignal.Registry, signal) == []
  end

  test "an abort cancels the call in flight and its pending approval" do
    signal = LemonAgent.AbortSignal.new()
    parent = self()

    approve = fn _request ->
      send(parent, {:approval_waiting, self()})

      receive do
        :approve -> {:ok, :approved, :approve_once}
      end
    end

    js = Js.tool("/tmp", opts(approval_context: %{approval_request_fun: approve}))
    task = Task.async(fn -> run(js, %{"code" => "elicit:com.apple.calculator"}, signal) end)
    assert_receive {:approval_waiting, approval}, 5_000
    monitor = Process.monitor(approval)
    LemonAgent.AbortSignal.abort(signal)

    assert %AgentToolResult{is_error: true, content: [%TextContent{text: text}]} =
             Task.await(task, 5_000)

    assert text =~ "aborted"
    assert_receive {:DOWN, ^monitor, :process, ^approval, :killed}

    # The server stays usable.
    assert %AgentToolResult{content: [%TextContent{text: "after"}]} =
             run(js, %{"code" => "text:after"})
  end

  test "a bridge crash fails the call as possibly applied and the next call reconnects" do
    js = Js.tool("/tmp", opts())

    assert %AgentToolResult{is_error: true, content: [%TextContent{text: text}]} =
             run(js, %{"code" => "crash"})

    assert text =~ "may already have taken effect"
    assert Server.status().last_error == :bridge_exited
    assert Server.cached_catalog() == nil

    assert %AgentToolResult{content: [%TextContent{text: "again"}]} =
             run(js, %{"code" => "text:again"})

    assert %{tools: [_ | _]} = Server.cached_catalog()
  end

  test "stop synchronously kills the bridge group including orphaned grandchildren", %{
    server: server
  } do
    pids = start_process_tree()

    :ok = GenServer.stop(server)

    assert_processes_stopped(pids)
  end

  test "bridge exit kills orphaned grandchildren before reporting an unknown outcome" do
    pids = start_process_tree()

    assert {:error, {:bridge_exited, 3}} =
             Server.call("js", %{"code" => "crash"}, %{session_id: "tree", turn_id: "tree"})

    assert_processes_stopped(pids)
    assert Server.status().bridge == :stopped
  end

  @tag connect_hang: true, connect_timeout_ms: 100
  test "the shared handshake deadline releases callers and closes a stalled bridge", %{
    server: server,
    log: log
  } do
    task = Task.async(fn -> Server.catalog(server, :infinity) end)
    assert Task.await(task, 5_000) == {:error, :connect_timeout}

    assert %{busy: false, connected: false, bridge: :stopped, last_error: :connect_timeout} =
             Server.status(server)

    refute Enum.any?(requests(log), &(&1["type"] == "call"))
  end

  @tag connect_fail: true
  test "an unavailable runtime yields an explanatory tool and error result" do
    js = Js.tool("/tmp", opts())
    assert js.description =~ "Currently unavailable"
    assert js.parameters["required"] == ["code"]

    assert %AgentToolResult{is_error: true, content: [%TextContent{text: text}]} =
             run(js, %{"code" => "text:x"})

    assert text =~ "connect refused"

    # Later tool builds answer the known failure at once instead of waiting.
    {micros, result} = :timer.tc(fn -> Server.catalog() end)
    assert {:error, {:bridge_error, "connect refused", _}} = result
    assert micros < 500_000
  end

  test "a call without a session is refused before reaching the runtime", %{log: log} do
    js = Js.tool("/tmp", [])
    assert {:error, message} = run(js, %{"code" => "text:x"})
    assert message =~ "needs a Lemon session"
    refute Enum.any?(requests(log), &(&1["type"] == "call"))
  end

  defp start_process_tree do
    assert {:ok, %{"content" => [%{"text" => encoded}]}} =
             Server.call("js", %{"code" => "process_tree"}, %{session_id: "tree", turn_id: "tree"})

    [root, grandchild] = pids = Jason.decode!(encoded)
    assert root > 1
    assert grandchild > 1

    on_exit(fn ->
      if os_process_alive?(grandchild), do: LemonCore.ProcessGroup.terminate(root, grace_ms: 0)
    end)

    assert Enum.all?(pids, &os_process_alive?/1)
    pids
  end

  defp assert_processes_stopped(pids) do
    Enum.each(pids, fn pid ->
      refute os_process_alive?(pid), "OS process #{pid} survived cleanup"
    end)
  end

  defp os_process_alive?(pid) do
    case System.cmd("ps", ["-o", "stat=", "-p", to_string(pid)], stderr_to_stdout: true) do
      {status, 0} ->
        status = String.trim(status)
        status != "" and not String.starts_with?(status, "Z")

      {_output, _status} ->
        false
    end
  end
end
