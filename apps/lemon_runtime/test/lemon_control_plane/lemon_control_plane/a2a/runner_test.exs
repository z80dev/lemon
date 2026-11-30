defmodule LemonControlPlane.A2A.RunnerTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias LemonControlPlane.A2A.{Handler, Router, Runner}
  alias LemonCore.RateLimiter
  alias LemonCore.{RunStore, Store}
  alias LemonSkills.A2AStore
  alias LemonSkills.A2A.Protocol

  defmodule BlockingSubmitter do
    @owner_key {__MODULE__, :owner}

    def set_owner(owner), do: :persistent_term.put(@owner_key, owner)
    def clear_owner, do: :persistent_term.erase(@owner_key)

    @impl true
    def submit(request) do
      send(:persistent_term.get(@owner_key), {:a2a_submit_blocked, request, self()})

      receive do
        {:release_a2a_submit, {:raise, message}} -> raise message
        {:release_a2a_submit, result} -> result
      after
        5_000 -> {:error, :test_submit_timeout}
      end
    end

    @impl true
    defdelegate run_receipt(run_id), to: LemonRouter.RunOrchestrator
  end

  defmodule AbortRouter do
    @owner_key {__MODULE__, :owner}
    @result_key {__MODULE__, :result}

    def set_owner(owner), do: :persistent_term.put(@owner_key, owner)
    def set_result(result), do: :persistent_term.put(@result_key, result)

    def clear do
      :persistent_term.erase(@owner_key)
      :persistent_term.erase(@result_key)
    end

    @impl true
    def abort_run(run_id, reason) do
      send(:persistent_term.get(@owner_key), {:a2a_abort_requested, run_id, reason})

      case :persistent_term.get(@result_key, :ok) do
        {:raise, message} -> raise message
        result -> result
      end
    end
  end

  setup do
    previous_config = Application.get_env(:lemon_control_plane, :a2a_config)
    previous_bridge = LemonRouter.TestHelper.snapshot()

    previous_loopback =
      Application.get_env(:lemon_control_plane, :allow_unauthenticated_loopback_operator)

    # Runner fixtures use the local peer to exercise lifecycle and redaction,
    # not authentication. Opt into that tokenless test identity explicitly.
    Application.put_env(:lemon_control_plane, :allow_unauthenticated_loopback_operator, true)

    Application.put_env(:lemon_control_plane, :a2a_config, %{
      host: "127.0.0.1",
      port: 9901,
      peers: %{},
      reply_timeout_ms: 1_000,
      rate_limit_per_minute: 100,
      max_context_turns: 100
    })

    BlockingSubmitter.set_owner(self())
    AbortRouter.set_owner(self())
    AbortRouter.set_result(:ok)

    if is_nil(Process.whereis(LemonControlPlane.A2A.RateLimiter)) do
      start_supervised!(
        {RateLimiter,
         profile: :a2a,
         name: LemonControlPlane.A2A.RateLimiter,
         limit: fn -> LemonControlPlane.A2A.Config.current().rate_limit_per_minute end}
      )
    end

    :ok =
      LemonRouter.TestHelper.configure(
        run_orchestrator: BlockingSubmitter,
        router: AbortRouter
      )

    on_exit(fn ->
      restore_env(:lemon_control_plane, :a2a_config, previous_config)
      LemonRouter.TestHelper.restore(previous_bridge)

      restore_env(
        :lemon_control_plane,
        :allow_unauthenticated_loopback_operator,
        previous_loopback
      )

      BlockingSubmitter.clear_owner()
      AbortRouter.clear()
    end)

    :ok
  end

  test "cancellation remains terminal when a blocked submit later fails" do
    secret = "A2A_SUBMIT_SECRET_#{System.unique_integer([:positive])}"
    context_id = unique_id("blocked-context")
    message_id = unique_id("blocked-message")

    assert {:stream, task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, request, runner_pid}
    run_id = request.run_id

    runner_ref = Process.monitor(runner_pid)

    assert {:ok, canceled} = Handler.handle("CancelTask", %{"id" => task_id}, "local")
    assert get_in(canceled, ["status", "state"]) == "TASK_STATE_CANCELED"
    assert_receive {:a2a_abort_requested, ^run_id, :a2a_peer_canceled}

    send(
      runner_pid,
      {:release_a2a_submit,
       {:error, {:submission_failed, %{credential: secret, path: "/private/#{secret}"}}}}
    )

    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :normal}

    assert %{state: "TASK_STATE_CANCELED", answer: nil, error: nil} =
             A2AStore.get_task(task_id)

    refute inspect(A2AStore.get_task(task_id)) =~ secret
    cleanup_task(task_id, context_id, message_id, run_id)
  end

  test "cancellation wins a delayed successful completion without recording an agent turn" do
    context_id = unique_id("success-context")
    message_id = unique_id("success-message")

    assert {:stream, task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, request, runner_pid}
    run_id = request.run_id

    runner_ref = Process.monitor(runner_pid)

    assert {:ok, canceled} = Handler.handle("CancelTask", %{"id" => task_id}, "local")
    assert get_in(canceled, ["status", "state"]) == "TASK_STATE_CANCELED"
    assert_receive {:a2a_abort_requested, ^run_id, :a2a_peer_canceled}

    context = A2AStore.get_context(:inbound, "local", context_id)

    assert :ok =
             RunStore.finalize(run_id, %{
               session_key: context.session_key,
               agent_id: context.agent_id,
               origin: :control_plane,
               prompt: "redacted test prompt",
               completed: %{ok: true, answer: "late successful answer"}
             })

    send(runner_pid, {:release_a2a_submit, {:ok, run_id}})
    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :normal}

    assert %{state: "TASK_STATE_CANCELED", answer: nil, error: nil} =
             A2AStore.get_task(task_id)

    assert %{turn_count: 0} = A2AStore.get_context(:inbound, "local", context_id)

    assert {:ok, [%{id: ^message_id, role: "ROLE_USER"}]} = A2AStore.history("local", context_id)

    cleanup_task(task_id, context_id, message_id, run_id)
  end

  test "an outcome-unknown submit reconciles the original run without submitting twice" do
    context_id = unique_id("accepted-unknown-context")
    message_id = unique_id("accepted-unknown-message")

    assert {:stream, task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, request, runner_pid}
    run_id = request.run_id
    runner_ref = Process.monitor(runner_pid)
    context = A2AStore.get_context(:inbound, "local", context_id)

    assert :ok =
             RunStore.finalize(run_id, %{
               session_key: context.session_key,
               agent_id: context.agent_id,
               origin: :control_plane,
               prompt: "redacted test prompt",
               completed: %{ok: true, answer: "accepted before acknowledgement was lost"}
             })

    send(runner_pid, {:release_a2a_submit, {:error, :outcome_unknown}})
    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :normal}

    assert %{
             state: "TASK_STATE_COMPLETED",
             answer: "accepted before acknowledgement was lost",
             error: nil
           } = A2AStore.get_task(task_id)

    refute_receive {:a2a_submit_blocked, _request, _runner_pid}, 50
    assert %{turn_count: 1} = context = A2AStore.get_context(:inbound, "local", context_id)
    assert context.session_key == request.session_key
    cleanup_task(task_id, context_id, message_id, run_id)
  end

  test "replaying the same inbound message id returns its original task without resubmission" do
    context_id = unique_id("replay-context")
    message_id = unique_id("replay-message")

    assert {:stream, task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, request, runner_pid}
    run_id = request.run_id

    assert {:stream, ^task_id} = start_message(context_id, message_id)
    refute_receive {:a2a_submit_blocked, _duplicate_request, _duplicate_runner}, 100

    send(runner_pid, {:release_a2a_submit, {:error, :definite_rejection}})
    runner_ref = Process.monitor(runner_pid)
    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :normal}, 1_000

    assert {:ok, [%{id: ^message_id, task_id: ^task_id}]} = A2AStore.history("local", context_id)
    cleanup_task(task_id, context_id, message_id, run_id)
  end

  test "replay reclaims an expired launch lease for a submitted durable task" do
    context_id = unique_id("launch-crash-context")
    message_id = unique_id("launch-crash-message")
    task_id = unique_id("launch-crash-task")
    run_id = unique_id("launch-crash-run")

    assert {:ok, _context} =
             A2AStore.ensure_context(:inbound, "local", context_id, %{
               agent_id: "default",
               session_key: "agent:default:main"
             })

    assert :ok =
             A2AStore.put_task(%{
               id: task_id,
               direction: :inbound,
               peer_id: "local",
               context_id: context_id,
               run_id: run_id,
               state: "TASK_STATE_SUBMITTED",
               runner_lease_id: "dead-runner",
               runner_lease_expires_at_ms: 0
             })

    assert {:ok, _message} =
             A2AStore.append_message(%{
               id: message_id,
               direction: :inbound,
               peer_id: "local",
               context_id: context_id,
               task_id: task_id,
               role: "ROLE_USER",
               text: "resume me"
             })

    assert {:stream, ^task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, %{run_id: ^run_id} = request, runner_pid}, 1_000

    assert String.starts_with?(request.meta.router_replay_identity, "a2a:v1:")
    refute request.meta.router_replay_identity =~ context_id
    refute request.meta.router_replay_identity =~ task_id

    send(runner_pid, {:release_a2a_submit, {:error, :definite_rejection}})

    cleanup_task(task_id, context_id, message_id, run_id)
  end

  test "a stale runner cannot overwrite a task after a newer lease accepts it" do
    config = Application.fetch_env!(:lemon_control_plane, :a2a_config)
    Application.put_env(:lemon_control_plane, :a2a_config, Map.put(config, :reply_timeout_ms, 25))

    for stale_result <- [
          {:error, :definite_rejection},
          {:error, :test_submit_timeout},
          {:raise, "stale submit crashed"}
        ] do
      context_id = unique_id("stale-owner-context")
      message_id = unique_id("stale-owner-message")

      assert {:stream, task_id} = start_message(context_id, message_id)
      assert_receive {:a2a_submit_blocked, %{run_id: run_id}, first_runner}, 1_000

      assert {:ok, _expired} =
               A2AStore.update_task(task_id, &Map.put(&1, :runner_lease_expires_at_ms, 0))

      assert {:stream, ^task_id} = start_message(context_id, message_id)
      assert_receive {:a2a_submit_blocked, %{run_id: ^run_id}, second_runner}, 1_000

      send(second_runner, {:release_a2a_submit, {:ok, run_id}})

      assert eventually(fn ->
               match?(%{state: "TASK_STATE_WORKING"}, A2AStore.get_task(task_id))
             end)

      send(first_runner, {:release_a2a_submit, stale_result})
      first_ref = Process.monitor(first_runner)
      assert_receive {:DOWN, ^first_ref, :process, ^first_runner, _reason}, 1_000

      assert %{state: "TASK_STATE_WORKING"} = A2AStore.get_task(task_id)
      cleanup_task(task_id, context_id, message_id, run_id)
    end
  end

  test "an unresolved outcome-unknown submit stays reattachable and later reconciles" do
    config = Application.fetch_env!(:lemon_control_plane, :a2a_config)
    Application.put_env(:lemon_control_plane, :a2a_config, Map.put(config, :reply_timeout_ms, 25))

    context_id = unique_id("unresolved-unknown-context")
    message_id = unique_id("unresolved-unknown-message")

    assert {:stream, task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, request, runner_pid}
    run_id = request.run_id
    runner_ref = Process.monitor(runner_pid)

    send(runner_pid, {:release_a2a_submit, {:error, :outcome_unknown}})
    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :normal}, 1_000

    assert %{
             state: "TASK_STATE_WORKING",
             answer: nil,
             error: "Run submission outcome is being reconciled"
           } = A2AStore.get_task(task_id)

    refute_receive {:a2a_submit_blocked, _request, _runner_pid}, 50

    context = A2AStore.get_context(:inbound, "local", context_id)

    assert :ok =
             RunStore.finalize(run_id, %{
               session_key: context.session_key,
               agent_id: context.agent_id,
               origin: :control_plane,
               prompt: "redacted test prompt",
               completed: %{ok: true, answer: "reconciled later"}
             })

    assert {:ok, rendered} = Handler.handle("GetTask", %{"id" => task_id}, "local")
    assert get_in(rendered, ["status", "state"]) == "TASK_STATE_COMPLETED"

    assert {:ok, rendered_again} = Handler.handle("GetTask", %{"id" => task_id}, "local")
    assert get_in(rendered_again, ["status", "state"]) == "TASK_STATE_COMPLETED"

    assert %{state: "TASK_STATE_COMPLETED", answer: "reconciled later", error: nil} =
             A2AStore.get_task(task_id)

    assert %{turn_count: 1} = A2AStore.get_context(:inbound, "local", context_id)

    assert Enum.map(elem(A2AStore.history("local", context_id), 1), & &1.role) == [
             "ROLE_USER",
             "ROLE_AGENT"
           ]

    cleanup_task(task_id, context_id, message_id, run_id)
  end

  test "a recorded rejection resolves an unknown A2A task without another submission" do
    context_id = unique_id("rejected-unknown-context")
    message_id = unique_id("rejected-unknown-message")
    assert {:stream, task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, %{run_id: run_id}, runner_pid}
    runner_ref = Process.monitor(runner_pid)

    on_exit(fn ->
      LemonRouter.AdmissionStore.delete_admission(run_id)
      cleanup_task(task_id, context_id, message_id, run_id)
    end)

    assert :ok =
             LemonRouter.AdmissionStore.put_admission(run_id, %{
               state: "rejected",
               terminal: true
             })

    send(runner_pid, {:release_a2a_submit, {:error, :outcome_unknown}})
    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :normal}, 1_000

    assert {:ok, rendered} = Handler.handle("GetTask", %{"id" => task_id}, "local")
    assert get_in(rendered, ["status", "state"]) == "TASK_STATE_FAILED"
    refute_receive {:a2a_submit_blocked, _request, _pid}, 100
  end

  test "an accepted run reply timeout stays reattachable and later reconciles" do
    config = Application.fetch_env!(:lemon_control_plane, :a2a_config)
    Application.put_env(:lemon_control_plane, :a2a_config, Map.put(config, :reply_timeout_ms, 25))

    context_id = unique_id("accepted-timeout-context")
    message_id = unique_id("accepted-timeout-message")

    assert {:stream, task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, request, runner_pid}
    run_id = request.run_id
    runner_ref = Process.monitor(runner_pid)

    send(runner_pid, {:release_a2a_submit, {:ok, run_id}})
    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :normal}, 1_000

    assert %{
             state: "TASK_STATE_WORKING",
             answer: nil,
             error: "Run submission outcome is being reconciled"
           } = A2AStore.get_task(task_id)

    context = A2AStore.get_context(:inbound, "local", context_id)

    assert :ok =
             RunStore.finalize(run_id, %{
               session_key: context.session_key,
               agent_id: context.agent_id,
               origin: :control_plane,
               prompt: "redacted test prompt",
               completed: %{ok: true, answer: "accepted run completed later"}
             })

    assert {:ok, rendered} = Handler.handle("GetTask", %{"id" => task_id}, "local")
    assert get_in(rendered, ["status", "state"]) == "TASK_STATE_COMPLETED"

    assert %{state: "TASK_STATE_COMPLETED", answer: "accepted run completed later", error: nil} =
             A2AStore.get_task(task_id)

    cleanup_task(task_id, context_id, message_id, run_id)
  end

  test "CancelTask JSON-RPC errors never expose router reasons, paths, or secrets" do
    secret = "A2A_CANCEL_SECRET_#{System.unique_integer([:positive])}"
    private_path = "/private/a2a/#{secret}"
    task_id = unique_id("cancel-error-task")

    :ok =
      A2AStore.put_task(%{
        id: task_id,
        direction: :inbound,
        peer_id: "local",
        context_id: unique_id("cancel-error-context"),
        run_id: unique_id("cancel-error-run"),
        state: "TASK_STATE_WORKING"
      })

    for router_result <- [
          {:error, {:router_bug, %{credential: secret, path: private_path, reason: secret}}},
          {:raise, "router exception #{secret} at #{private_path}"}
        ] do
      AbortRouter.set_result(router_result)

      response = cancel_over_wire(task_id, unique_id("rpc"))

      assert response.status == 200

      expected_message =
        if match?({:raise, _message}, router_result),
          do: "Task cancellation outcome is unknown",
          else: "Task cancellation failed"

      assert response.body["error"] == %{
               "code" => -32_603,
               "message" => expected_message
             }

      refute response.raw_body =~ secret
      refute response.raw_body =~ private_path
      refute response.raw_body =~ "router_bug"
      refute response.raw_body =~ "router exception"
      assert %{state: "TASK_STATE_WORKING"} = A2AStore.get_task(task_id)
    end

    AbortRouter.set_result({:error, :unavailable})
    unavailable = cancel_over_wire(task_id, unique_id("rpc"))

    assert unavailable.body["error"] == %{
             "code" => -32_603,
             "message" => "Task cancellation is temporarily unavailable"
           }

    refute unavailable.raw_body =~ secret

    AbortRouter.set_result({:error, :outcome_unknown})
    uncertain = cancel_over_wire(task_id, unique_id("rpc"))

    assert uncertain.body["error"] == %{
             "code" => -32_603,
             "message" => "Task cancellation outcome is unknown"
           }

    assert %{state: "TASK_STATE_WORKING"} = A2AStore.get_task(task_id)
    LemonRuntime.DB.exec("DELETE FROM a2a_tasks WHERE task_id = ?1", [task_id])
  end

  test "default inbound peer runs cannot call kanban; an explicit peer allow-list entry can" do
    assert {:error, _} = submitted_kanban_policy()

    config = Application.fetch_env!(:lemon_control_plane, :a2a_config)

    Application.put_env(
      :lemon_control_plane,
      :a2a_config,
      Map.put(config, :peers, %{
        "local" => %{agent_id: "default", allow_tools: ["read", "kanban"]}
      })
    )

    assert {:ok, policy} = submitted_kanban_policy()
    refute LemonCore.ToolPolicy.allowed?(policy, "bash")
  end

  defp submitted_kanban_policy do
    context_id = unique_id("kanban-policy-context")
    message_id = unique_id("kanban-policy-message")

    assert {:stream, task_id} = start_message(context_id, message_id)
    assert_receive {:a2a_submit_blocked, request, runner_pid}
    runner_ref = Process.monitor(runner_pid)
    send(runner_pid, {:release_a2a_submit, {:error, :definite_rejection}})
    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :normal}, 1_000
    cleanup_task(task_id, context_id, message_id, request.run_id)

    if LemonCore.ToolPolicy.allowed?(request.tool_policy, "kanban"),
      do: {:ok, request.tool_policy},
      else: {:error, request.tool_policy}
  end

  test "runner capacity rejection releases the durable task lease without submitting" do
    name = LemonControlPlane.A2A.TaskSupervisor
    original_supervisor = Process.whereis(name)
    true = Process.unregister(name)

    try do
      supervisor =
        start_supervised!(LemonCore.TaskSupervisor.child_spec(name: name, max_children: 1))

      assert {:ok, _blocker} =
               LemonCore.TaskSupervisor.start_child(supervisor, fn ->
                 receive do
                   :finish -> :ok
                 end
               end)

      assert_rejected_launch(:task_capacity_reached)
    after
      stop_supervised(name)
      true = Process.register(original_supervisor, name)
    end
  end

  test "unavailable runner supervisor releases the durable task lease without submitting" do
    name = LemonControlPlane.A2A.TaskSupervisor
    supervisor = Process.whereis(name)
    true = Process.unregister(name)

    try do
      assert_rejected_launch(:task_supervisor_unavailable)
    after
      true = Process.register(supervisor, name)
    end
  end

  defp assert_rejected_launch(reason) do
    context_id = unique_id("admission-context")
    message_id = unique_id("admission-message")

    assert {:error, ^reason} = Runner.start("local", context_id, "please help", message_id)
    assert %{task_id: task_id} = A2AStore.get_message(message_id)
    task = A2AStore.get_task(task_id)
    on_exit(fn -> cleanup_task(task_id, context_id, message_id, task.run_id) end)

    assert task.state == "TASK_STATE_SUBMITTED"
    assert is_nil(task[:runner_lease_id])
    assert is_nil(task[:runner_lease_expires_at_ms])
    refute_received {:a2a_submit_blocked, _, _}

    assert {:error, -32_603, "Internal error"} = start_message(context_id, message_id)
    assert A2AStore.get_message(message_id).task_id == task_id
    assert A2AStore.get_task(task_id).run_id == task.run_id
    refute_received {:a2a_submit_blocked, _, _}
  end

  defp start_message(context_id, message_id) do
    Handler.handle(
      "SendStreamingMessage",
      %{
        "message" =>
          Protocol.message("ROLE_USER", "please help",
            context_id: context_id,
            message_id: message_id
          )
      },
      "local"
    )
  end

  defp cancel_over_wire(task_id, request_id) do
    body = Protocol.request("CancelTask", %{"id" => task_id}, request_id)

    conn =
      :post
      |> conn("/", Jason.encode!(body))
      # The router refuses non-loopback Host headers from loopback peers.
      |> Map.put(:host, "localhost")
      |> put_req_header("content-type", "application/json")
      |> Router.call([])

    %{status: conn.status, raw_body: conn.resp_body, body: Jason.decode!(conn.resp_body)}
  end

  defp cleanup_task(task_id, context_id, message_id, run_id) do
    case A2AStore.get_context(:inbound, "local", context_id) do
      %{session_key: session_key} -> RunStore.delete_session(session_key)
      _ -> :ok
    end

    Store.delete(:runs, run_id)
    LemonRuntime.DB.exec("DELETE FROM a2a_tasks WHERE task_id = ?1", [task_id])
    LemonRuntime.DB.exec("DELETE FROM a2a_messages WHERE message_id = ?1", [message_id])

    LemonRuntime.DB.exec(
      "DELETE FROM a2a_contexts WHERE direction = 'inbound' AND peer_id = 'local' AND context_id = ?1",
      [context_id]
    )
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  defp unique_id(prefix),
    do: "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"

  defp eventually(fun, attempts \\ 300)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
