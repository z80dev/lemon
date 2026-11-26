defmodule LemonRouter.RunOrchestratorTest do
  use ExUnit.Case, async: false

  alias LemonCore.ResumeToken
  alias LemonCore.RunRequest
  alias LemonRouter.{PendingCompactionStore, RunOrchestrator}

  @moduledoc """
  Tests for RunOrchestrator including cwd and tool_policy override handling.
  """

  defmodule BlockingRunProcess do
    @moduledoc false
    use GenServer

    def child_spec(opts) do
      run_id = opts[:run_id] || System.unique_integer([:positive])

      %{
        id: {__MODULE__, run_id},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary,
        shutdown: 5_000
      }
    end

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      {:ok, opts}
    end

    @impl true
    def handle_cast({:abort, _reason}, state), do: {:stop, :normal, state}
  end

  defmodule CapturingRunProcess do
    @moduledoc false
    use GenServer

    def child_spec(opts) do
      run_id = opts[:run_id] || System.unique_integer([:positive])

      %{
        id: {__MODULE__, run_id},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary,
        shutdown: 5_000
      }
    end

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      if is_pid(opts[:notify_pid]) do
        send(opts[:notify_pid], {:captured_job, opts[:execution_request]})
        send(opts[:notify_pid], {:captured_run_opts, opts})
      end

      {:ok, opts, {:continue, :auto_stop}}
    end

    @impl true
    def handle_continue(:auto_stop, state) do
      {:stop, :normal, state}
    end
  end

  defmodule PersistentCapturingRunProcess do
    @moduledoc false
    use GenServer

    def child_spec(opts) do
      run_id = opts[:run_id] || System.unique_integer([:positive])

      %{
        id: {__MODULE__, run_id},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary,
        shutdown: 5_000
      }
    end

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      if is_pid(opts[:notify_pid]) do
        send(opts[:notify_pid], {:captured_run_opts, opts})
      end

      {:ok, opts}
    end
  end

  defmodule RunOrchestratorFailingRunProcess do
    @moduledoc false

    def start_link(_opts), do: {:error, :run_failed_to_start}

    def child_spec(opts) do
      run_id = opts[:run_id] || System.unique_integer([:positive])

      %{
        id: {__MODULE__, run_id},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary,
        shutdown: 5_000
      }
    end
  end

  defmodule RunOrchestratorEventBridgeStub do
    @moduledoc false

    def subscribe_run(run_id), do: notify({:bridge_subscribed, run_id})
    def unsubscribe_run(run_id), do: notify({:bridge_unsubscribed, run_id})

    defp notify(message) do
      case Application.get_env(:lemon_router, :event_bridge_test_pid) do
        pid when is_pid(pid) -> send(pid, message)
        _ -> :ok
      end

      :ok
    end
  end

  defmodule AbortCaptureCoordinator do
    def abort_run(run_id, reason) do
      send(
        Application.fetch_env!(:lemon_router, :abort_capture_pid),
        {:abort_dispatched, run_id, reason}
      )

      :ok
    end
  end

  defmodule AdmissionOutcomeCoordinator do
    @moduledoc false

    def submit(_conversation_key, _submission) do
      case Application.fetch_env!(:lemon_router, :admission_outcome) do
        {:return, value} -> value
        {:raise, message} -> raise message
        {:throw, value} -> throw(value)
        {:exit, value} -> exit(value)
      end
    end

    def abort_run(_run_id, _reason), do: :ok
  end

  defmodule UnavailableRunStore do
    @moduledoc false
    def fetch(_run_id), do: {:error, :store_unavailable}
  end

  defmodule AdmissionBarrierBackend do
    @behaviour LemonCore.Store.Backend

    def init(opts), do: {:ok, %{data: %{}, refuse_sync: opts[:refuse_sync], initial_barriers: 1}}

    def put(state, table, key, value),
      do: {:ok, %{state | data: Map.put(state.data, {table, key}, value)}}

    def put_new(state, table, key, value) do
      if Map.has_key?(state.data, {table, key}),
        do: {:exists, state},
        else: put(state, table, key, value)
    end

    def get(state, table, key), do: {:ok, Map.get(state.data, {table, key}), state}

    def delete(state, table, key),
      do: {:ok, %{state | data: Map.delete(state.data, {table, key})}}

    def list(state, table),
      do: {:ok, for({{^table, key}, value} <- state.data, do: {key, value}), state}

    # Admit the durable claim, then fail the submitting commit before dispatch.
    def sync(%{initial_barriers: 1} = state), do: {:ok, %{state | initial_barriers: 0}}
    def sync(%{refuse_sync: true}), do: {:error, :barrier_refused}
    def sync(state), do: {:ok, state}
  end

  setup do
    ensure_pubsub()

    original_bridge_impl = Application.get_env(:lemon_control_plane, :event_bridge_impl)
    original_bridge_test_pid = Application.get_env(:lemon_router, :event_bridge_test_pid)
    original_run_store = Application.get_env(:lemon_router, :run_store)
    Application.put_env(:lemon_router, :event_bridge_test_pid, self())

    :ok =
      Application.put_env(
        :lemon_control_plane,
        :event_bridge_impl,
        RunOrchestratorEventBridgeStub
      )

    # Start RunOrchestrator if not running
    case Process.whereis(RunOrchestrator) do
      nil ->
        {:ok, pid} = RunOrchestrator.start_link([])

        original_profiles_state = :sys.get_state(LemonRouter.AgentProfiles)

        :sys.replace_state(LemonRouter.AgentProfiles, fn state ->
          %{state | profiles: Map.put_new(state.profiles, "test", test_profile())}
        end)

        on_exit(fn ->
          if Process.alive?(pid), do: GenServer.stop(pid)

          :sys.replace_state(LemonRouter.AgentProfiles, fn _ -> original_profiles_state end)

          restore_event_bridge_impl(original_bridge_impl)

          case original_bridge_test_pid do
            nil -> Application.delete_env(:lemon_router, :event_bridge_test_pid)
            bridge_pid -> Application.put_env(:lemon_router, :event_bridge_test_pid, bridge_pid)
          end

          restore_env(:lemon_router, :run_store, original_run_store)
        end)

        {:ok, orchestrator_pid: pid}

      pid ->
        original_profiles_state = :sys.get_state(LemonRouter.AgentProfiles)

        :sys.replace_state(LemonRouter.AgentProfiles, fn state ->
          %{state | profiles: Map.put_new(state.profiles, "test", test_profile())}
        end)

        on_exit(fn ->
          :sys.replace_state(LemonRouter.AgentProfiles, fn _ -> original_profiles_state end)

          restore_event_bridge_impl(original_bridge_impl)

          case original_bridge_test_pid do
            nil -> Application.delete_env(:lemon_router, :event_bridge_test_pid)
            bridge_pid -> Application.put_env(:lemon_router, :event_bridge_test_pid, bridge_pid)
          end

          restore_env(:lemon_router, :run_store, original_run_store)
        end)

        {:ok, orchestrator_pid: pid}
    end
  end

  describe "submit/1" do
    test "fixed run ids are idempotent across concurrent and sequential replay" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_idempotent_#{System.unique_integer([:positive])}"
      session_key = "agent:idempotent:test:#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: PersistentCapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      replay =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: session_key,
          agent_id: "test",
          prompt: "stable payload",
          queue_mode: :collect
        })

      results =
        1..8
        |> Task.async_stream(fn _ -> RunOrchestrator.submit(orchestrator_pid, replay) end,
          ordered: false,
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.uniq(results) == [{:ok, run_id}]
      assert_receive {:captured_run_opts, %{run_id: ^run_id}}
      refute_receive {:captured_run_opts, %{run_id: ^run_id}}, 100
      assert {:ok, ^run_id} = RunOrchestrator.submit(orchestrator_pid, replay)
      refute_receive {:captured_run_opts, %{run_id: ^run_id}}, 100
    end

    test "receipt replay serializes concurrent sends and survives the admission owner restart" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_receipt_#{System.unique_integer([:positive])}"
      session_key = "agent:receipt:test:#{System.unique_integer([:positive])}"

      on_exit(fn ->
        LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
        LemonCore.Store.delete(:run_receipts, run_id)
      end)

      opts = [
        run_supervisor: run_supervisor,
        run_process_module: PersistentCapturingRunProcess,
        run_process_opts: %{notify_pid: self()}
      ]

      {:ok, orchestrator} = GenServer.start_link(RunOrchestrator, opts)

      intent =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: session_key,
          agent_id: "test",
          prompt: "same intent",
          queue_mode: :collect
        })

      receipts =
        1..8
        |> Task.async_stream(
          fn _ -> RunOrchestrator.submit_with_receipt(orchestrator, intent) end,
          ordered: false,
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, {:ok, receipt}} -> receipt end)

      assert [receipt] = Enum.uniq(receipts)
      assert receipt.run_id == run_id
      assert receipt.target_run_id == run_id
      assert receipt.effective_mode == :new_run
      assert_receive {:captured_run_opts, %{run_id: ^run_id}}
      refute_receive {:captured_run_opts, %{run_id: ^run_id}}, 100
      :ok = GenServer.stop(orchestrator)
      {:ok, replacement} = GenServer.start_link(RunOrchestrator, opts)
      assert {:ok, ^receipt} = RunOrchestrator.submit_with_receipt(replacement, intent)
      assert {:ok, ^receipt} = RunOrchestrator.run_receipt(run_id)

      assert {:error, :run_id_conflict} =
               RunOrchestrator.submit_with_receipt(replacement, %{
                 intent
                 | prompt: "another intent"
               })

      refute_receive {:captured_run_opts, %{run_id: ^run_id}}, 100
    end

    test "an accepted receipt remains replayable after cancellation fences its execution" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_receipt_cancelled_#{System.unique_integer([:positive])}"

      on_exit(fn ->
        LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
        LemonCore.Store.delete(RunOrchestrator.abort_tombstone_table(), run_id)
        LemonCore.Store.delete(:run_receipts, run_id)
      end)

      orchestrator =
        start_supervised!(
          {RunOrchestrator,
           [name: nil, run_supervisor: run_supervisor, run_process_module: BlockingRunProcess]}
        )

      intent =
        request(%{
          run_id: run_id,
          session_key: "agent:receipt:cancelled:#{run_id}",
          agent_id: "test",
          prompt: "one intent"
        })

      assert {:ok, receipt} = RunOrchestrator.submit_with_receipt(orchestrator, intent)
      assert :ok = RunOrchestrator.register_abort(orchestrator, run_id, :hard_stop)
      assert {:ok, ^receipt} = RunOrchestrator.submit_with_receipt(orchestrator, intent)

      assert {:error, :run_id_conflict} =
               RunOrchestrator.submit_with_receipt(orchestrator, %{intent | prompt: "different"})
    end

    @tag capture_log: true
    test "a failed submitting durability barrier keeps the fixed intent unknown without dispatch" do
      original_store_state = :sys.get_state(LemonCore.Store)

      :sys.replace_state(LemonCore.Store, fn state ->
        {:ok, backend_state} = AdmissionBarrierBackend.init(refuse_sync: true)
        %{state | backend: AdmissionBarrierBackend, backend_state: backend_state}
      end)

      on_exit(fn -> :sys.replace_state(LemonCore.Store, fn _ -> original_store_state end) end)
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_barrier_fixed_#{System.unique_integer([:positive])}"

      opts = [
        name: nil,
        run_supervisor: run_supervisor,
        run_process_module: PersistentCapturingRunProcess,
        run_process_opts: %{notify_pid: self()}
      ]

      orchestrator = start_supervised!({RunOrchestrator, opts}, id: :first_barrier_owner)

      intent =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: "agent:barrier:test:#{run_id}",
          agent_id: "test",
          prompt: "never dispatch without stable fence"
        })

      assert {:error, :outcome_unknown} =
               RunOrchestrator.submit_with_receipt(orchestrator, intent)

      refute_receive {:bridge_subscribed, ^run_id}, 50
      refute_receive {:captured_run_opts, %{run_id: ^run_id}}, 50

      assert {:ok,
              %{run_id: ^run_id, state: :outcome_unknown, effective_mode: nil, target_run_id: nil}} =
               RunOrchestrator.run_receipt(run_id)

      :sys.replace_state(LemonCore.Store, fn state ->
        %{state | backend_state: %{state.backend_state | refuse_sync: false}}
      end)

      stop_supervised!(:first_barrier_owner)
      replacement = start_supervised!({RunOrchestrator, opts}, id: :replacement_barrier_owner)

      assert {:error, :outcome_unknown} =
               RunOrchestrator.submit_with_receipt(replacement, intent)

      # Only a fresh durable fence after the first owner exits proves its
      # handoff was never claimed; neither read nor replay dispatches it.
      assert {:ok, %{run_id: ^run_id, state: :rejected}} =
               RunOrchestrator.run_receipt(run_id)

      refute_receive {:bridge_subscribed, ^run_id}, 50
      refute_receive {:captured_run_opts, %{run_id: ^run_id}}, 50
    end

    test "an accepted receipt survives completion and rejects conflicting run-id reuse" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_completed_replay_#{System.unique_integer([:positive])}"
      session_key = "agent:completed-replay:test:#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      replay =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: session_key,
          agent_id: "test",
          prompt: "stable payload",
          queue_mode: :collect
        })

      assert {:ok, ^run_id} = RunOrchestrator.submit(orchestrator_pid, replay)
      assert_receive {:captured_job, _command}
      assert {:ok, ^run_id} = RunOrchestrator.submit(orchestrator_pid, replay)
      refute_receive {:captured_job, _command}, 100

      conflicting = %{replay | prompt: "different payload"}
      assert {:error, :run_id_conflict} = RunOrchestrator.submit(orchestrator_pid, conflicting)
      refute_receive {:captured_job, _command}, 100
    end

    test "a delivery replay identity ignores local execution details but still binds content" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_delivery_replay_#{System.unique_integer([:positive])}"
      session_key = "agent:delivery-replay:test:#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: PersistentCapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      first =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: session_key,
          agent_id: "test",
          prompt: "stable delivered content",
          images: ["/tmp/first-upload/image.png"],
          tool_policy: %{allow: ["read"]},
          meta: %{router_replay_identity: "delivery:stable", request_id: "request-one"}
        })

      assert {:ok, ^run_id} = RunOrchestrator.submit(orchestrator_pid, first)
      assert_receive {:captured_run_opts, %{run_id: ^run_id}}

      replay = %{
        first
        | images: ["/tmp/retried-upload/image.png"],
          tool_policy: %{allow: ["read", "search"]},
          meta: %{router_replay_identity: "delivery:stable", request_id: "request-two"}
      }

      assert {:ok, ^run_id} = RunOrchestrator.submit(orchestrator_pid, replay)
      refute_receive {:captured_run_opts, %{run_id: ^run_id}}, 100

      assert {:error, :run_id_conflict} =
               RunOrchestrator.submit(orchestrator_pid, %{replay | prompt: "different content"})

      assert {:error, :run_id_conflict} =
               RunOrchestrator.submit(orchestrator_pid, %{
                 replay
                 | session_key: session_key <> ":other"
               })

      assert {:error, :run_id_conflict} =
               RunOrchestrator.submit(orchestrator_pid, %{replay | agent_id: "other-agent"})
    end

    test "direct run identity binds every execution-changing request field" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_semantic_identity_#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)

      {:ok, orchestrator} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: PersistentCapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      original =
        request(%{
          run_id: run_id,
          session_key: "agent:semantic:test",
          agent_id: "test",
          prompt: "same prompt",
          model: "model-a",
          queue_mode: :collect,
          cwd: "/tmp/semantic-a",
          tool_policy: %{allow: ["read"]},
          meta: %{
            execution_node: "local",
            semantic_option: "a",
            invocation_context_key: "principal-a",
            memory_context_key: "private-audience-a",
            memory_context_verified: true,
            shared_memory_grant: false
          }
        })

      assert {:ok, ^run_id} = RunOrchestrator.submit(orchestrator, original)
      assert_receive {:captured_run_opts, %{run_id: ^run_id}}

      for conflicting <- [
            %{original | model: "model-b"},
            %{original | queue_mode: :followup},
            %{original | cwd: "/tmp/semantic-b"},
            %{original | tool_policy: %{allow: ["write"]}},
            %{original | agent_id: "other-agent"},
            %{original | meta: %{execution_node: "remote", semantic_option: "a"}},
            %{original | meta: Map.put(original.meta, :invocation_context_key, "principal-b")},
            %{original | meta: Map.delete(original.meta, :invocation_context_key)},
            %{original | meta: Map.put(original.meta, :memory_context_key, "shared-room-a")},
            %{original | meta: Map.put(original.meta, :memory_context_verified, false)},
            %{original | meta: Map.put(original.meta, :shared_memory_grant, true)}
          ] do
        assert {:error, :run_id_conflict} = RunOrchestrator.submit(orchestrator, conflicting)
      end
    end

    test "definite pre-enqueue rejection is terminal, never unresolved, and retryable" do
      run_id = "run_definite_rejection_#{System.unique_integer([:positive])}"
      previous = Application.get_env(:lemon_router, :session_coordinator)
      Application.put_env(:lemon_router, :session_coordinator, AdmissionOutcomeCoordinator)
      Application.put_env(:lemon_router, :admission_outcome, {:return, {:error, :rejected}})

      on_exit(fn ->
        restore_env(:lemon_router, :session_coordinator, previous)
        Application.delete_env(:lemon_router, :admission_outcome)
        LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
        LemonCore.Store.delete(RunOrchestrator.abort_tombstone_table(), run_id)
      end)

      {:ok, orchestrator} = GenServer.start_link(RunOrchestrator, [])

      replay =
        request(%{
          run_id: run_id,
          session_key: "agent:definite-rejection:test",
          agent_id: "test",
          prompt: "retry me"
        })

      assert {:error, :rejected} = RunOrchestrator.submit(orchestrator, replay)
      rejected = LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)
      assert %{state: "rejected", terminal: true, rejection: "rejected"} = rejected
      assert rejected.scope.session_key == "agent:definite-rejection:test"

      assert {:ok, %{state: :rejected, session_key: "agent:definite-rejection:test"}} =
               RunOrchestrator.run_receipt(run_id)

      # The same request may be submitted again: the rejection reopens to a claim.
      assert {:error, :rejected} = RunOrchestrator.submit(orchestrator, replay)

      assert %{state: "rejected", terminal: true} =
               LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)

      assert :ok = RunOrchestrator.register_abort(orchestrator, run_id, :user_requested)
      assert {:ok, %{state: :aborted}} = RunOrchestrator.run_receipt(run_id)
    end

    @tag capture_log: true
    test "unexpected admission callback failures crash and recover without reopening the fence" do
      previous = Application.get_env(:lemon_router, :session_coordinator)
      Application.put_env(:lemon_router, :session_coordinator, AdmissionOutcomeCoordinator)

      on_exit(fn ->
        restore_env(:lemon_router, :session_coordinator, previous)
        Application.delete_env(:lemon_router, :admission_outcome)
      end)

      for outcome <- [{:raise, "admission callback bug"}, {:throw, :callback_bug}] do
        supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: outcome)
        run_id = "run_callback_failure_#{System.unique_integer([:positive])}"
        on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)
        Application.put_env(:lemon_router, :admission_outcome, outcome)

        {:ok, orchestrator} =
          DynamicSupervisor.start_child(supervisor, %{
            id: RunOrchestrator,
            start: {GenServer, :start_link, [RunOrchestrator, []]}
          })

        monitor = Process.monitor(orchestrator)

        replay =
          request(%{
            run_id: run_id,
            session_key: "agent:callback-failure:#{run_id}",
            agent_id: "test",
            prompt: "never enqueue twice"
          })

        # The crash reaches supervision; the caller sees an unknown outcome.
        assert RunOrchestrator.submit(orchestrator, replay) == {:error, :outcome_unknown}
        assert_receive {:DOWN, ^monitor, :process, ^orchestrator, reason}

        case outcome do
          {:raise, message} ->
            assert {%RuntimeError{message: ^message}, _stack} = reason

          {:throw, value} ->
            assert match?({:bad_return_value, ^value}, reason) or
                     match?({{:nocatch, ^value}, _stack}, reason)
        end

        assert %{state: "submitting"} =
                 LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)

        assert eventually(fn ->
                 match?(
                   [{:undefined, pid, :worker, _}] when is_pid(pid) and pid != orchestrator,
                   DynamicSupervisor.which_children(supervisor)
                 )
               end)

        [{:undefined, recovered, :worker, _}] = DynamicSupervisor.which_children(supervisor)
        Application.put_env(:lemon_router, :admission_outcome, {:return, {:ok, run_id}})
        assert {:error, :outcome_unknown} = RunOrchestrator.submit(recovered, replay)
        assert Process.alive?(recovered)
      end
    end

    test "ambiguous submit outcomes preserve the submitting fence" do
      previous = Application.get_env(:lemon_router, :session_coordinator)
      Application.put_env(:lemon_router, :session_coordinator, AdmissionOutcomeCoordinator)

      on_exit(fn ->
        restore_env(:lemon_router, :session_coordinator, previous)
        Application.delete_env(:lemon_router, :admission_outcome)
      end)

      for {label, outcome} <- [
            {:explicit, {:return, {:error, :outcome_unknown}}},
            {:exit, {:exit, :timeout}},
            {:malformed, {:return, :unexpected}}
          ] do
        run_id = "run_ambiguous_#{label}_#{System.unique_integer([:positive])}"

        on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)
        Application.put_env(:lemon_router, :admission_outcome, outcome)

        replay =
          request(%{
            run_id: run_id,
            session_key: "agent:ambiguous:#{label}",
            agent_id: "test",
            prompt: "do not retry blindly"
          })

        {:ok, orchestrator} = GenServer.start_link(RunOrchestrator, [])
        assert {:error, :outcome_unknown} = RunOrchestrator.submit(orchestrator, replay)

        submitting_receipt =
          LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)

        assert %{state: "submitting", identity: identity} = submitting_receipt
        assert is_binary(identity)

        assert submitting_receipt.scope == %{
                 session_key: replay.session_key,
                 agent_id: "test",
                 profile_id: nil
               }

        secret = "legacy-submitting-secret-#{label}"

        assert :ok =
                 LemonCore.Store.put(
                   RunOrchestrator.admission_table(),
                   run_id,
                   Map.merge(submitting_receipt, %{
                     session_key: secret,
                     submitting_at_ms: 123,
                     expires_at_ms: 456
                   })
                 )

        assert {:error, :outcome_unknown} = RunOrchestrator.submit(orchestrator, replay)

        assert LemonCore.Store.get(RunOrchestrator.admission_table(), run_id) ==
                 submitting_receipt

        refute inspect(LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)) =~ secret
      end
    end

    test "a pending receipt after orchestrator loss never blindly re-enqueues" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_pending_replay_#{System.unique_integer([:positive])}"
      session_key = "agent:pending-replay:test:#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)

      opts = [
        run_supervisor: run_supervisor,
        run_process_module: PersistentCapturingRunProcess,
        run_process_opts: %{notify_pid: self()}
      ]

      {:ok, first_orchestrator} = GenServer.start_link(RunOrchestrator, opts)

      replay =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: session_key,
          agent_id: "test",
          prompt: "stable payload",
          queue_mode: :collect
        })

      assert {:ok, ^run_id} = RunOrchestrator.submit(first_orchestrator, replay)
      assert_receive {:captured_run_opts, %{run_id: ^run_id}}

      entry = LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)
      assert :ok = LemonCore.Store.delete(:run_receipts, run_id)

      assert :ok =
               LemonCore.Store.put(RunOrchestrator.admission_table(), run_id, %{
                 entry
                 | state: "pending"
               })

      :ok = GenServer.stop(first_orchestrator)

      {:ok, recovered_orchestrator} = GenServer.start_link(RunOrchestrator, opts)
      assert {:error, :outcome_unknown} = RunOrchestrator.submit(recovered_orchestrator, replay)
      refute_receive {:captured_run_opts, %{run_id: ^run_id}}, 100
      assert %{state: "pending"} = LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)
    end

    test "a pending receipt does not re-enqueue after the original run completed" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_pending_completed_#{System.unique_integer([:positive])}"
      session_key = "agent:pending-completed:test:#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)

      opts = [
        run_supervisor: run_supervisor,
        run_process_module: CapturingRunProcess,
        run_process_opts: %{notify_pid: self()}
      ]

      {:ok, first_orchestrator} = GenServer.start_link(RunOrchestrator, opts)

      replay =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: session_key,
          agent_id: "test",
          prompt: "stable completed payload",
          queue_mode: :collect
        })

      assert {:ok, ^run_id} = RunOrchestrator.submit(first_orchestrator, replay)
      assert_receive {:captured_job, command}

      entry = LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)

      assert :ok =
               LemonCore.Store.put(RunOrchestrator.admission_table(), run_id, %{
                 entry
                 | state: "pending"
               })

      assert :ok =
               LemonCore.RunStore.finalize(run_id, %{
                 session_key: session_key,
                 completed_at_ms: System.system_time(:millisecond),
                 ok: true,
                 meta: command.meta
               })

      assert eventually(fn -> match?(%{summary: %{}}, LemonCore.RunStore.get(run_id)) end)
      :ok = GenServer.stop(first_orchestrator)

      {:ok, recovered_orchestrator} = GenServer.start_link(RunOrchestrator, opts)
      assert {:ok, ^run_id} = RunOrchestrator.submit(recovered_orchestrator, replay)
      refute_receive {:captured_job, _command}, 100
      assert %{state: "accepted"} = LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)
    end

    test "terminal reconciliation rejects a different session or payload" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_terminal_identity_#{System.unique_integer([:positive])}"
      session_key = "agent:terminal-identity:test:#{System.unique_integer([:positive])}"

      on_exit(fn ->
        LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
        LemonCore.Store.delete(:runs, run_id)
        LemonCore.Store.delete(:native_resume_contexts, {:run, run_id})
      end)

      opts = [
        run_supervisor: run_supervisor,
        run_process_module: CapturingRunProcess,
        run_process_opts: %{notify_pid: self()}
      ]

      {:ok, first_orchestrator} = GenServer.start_link(RunOrchestrator, opts)

      original =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: session_key,
          agent_id: "test",
          prompt: "original terminal payload",
          queue_mode: :collect
        })

      assert {:ok, ^run_id} = RunOrchestrator.submit(first_orchestrator, original)
      assert_receive {:captured_job, command}
      assert :ok = LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)

      assert :ok =
               LemonCore.RunStore.finalize(run_id, %{
                 session_key: session_key,
                 ok: true,
                 meta: command.meta
               })

      assert :ok = LemonCore.Store.ping()
      :ok = GenServer.stop(first_orchestrator)
      {:ok, recovered_orchestrator} = GenServer.start_link(RunOrchestrator, opts)

      cross_session = %{original | session_key: session_key <> ":other"}

      assert {:error, :run_id_conflict} =
               RunOrchestrator.submit(recovered_orchestrator, cross_session)

      refute_receive {:captured_job, _command}, 100

      assert :ok = LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
      different_payload = %{original | prompt: "different terminal payload"}

      assert {:error, :run_id_conflict} =
               RunOrchestrator.submit(recovered_orchestrator, different_payload)

      refute_receive {:captured_job, _command}, 100
    end

    test "a run-store read fault cannot authorize a new submission" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_store_fault_#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)
      Application.put_env(:lemon_router, :run_store, UnavailableRunStore)

      {:ok, orchestrator} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      replay =
        request(%{
          run_id: run_id,
          session_key: "agent:store-fault:test",
          agent_id: "test",
          prompt: "must not run",
          queue_mode: :collect
        })

      assert {:error, :outcome_unknown} = RunOrchestrator.submit(orchestrator, replay)
      refute_receive {:captured_job, _command}, 100
      assert %{state: "claimed"} = LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)

      Application.put_env(:lemon_router, :run_store, LemonCore.RunStore)
      assert {:ok, ^run_id} = RunOrchestrator.submit(orchestrator, replay)
      assert_receive {:captured_job, _command}
    end

    test "accepted and ambiguous submitting admissions remain permanently fenced" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      accepted_run_id = "run_retention_accepted_#{System.unique_integer([:positive])}"
      pending_run_id = "run_retention_pending_#{System.unique_integer([:positive])}"

      on_exit(fn ->
        LemonCore.Store.delete(RunOrchestrator.admission_table(), accepted_run_id)
        LemonCore.Store.delete(RunOrchestrator.admission_table(), pending_run_id)
      end)

      opts = [
        run_supervisor: run_supervisor,
        run_process_module: CapturingRunProcess,
        run_process_opts: %{notify_pid: self()},
        run_admission_retention_ms: 10
      ]

      {:ok, orchestrator} = GenServer.start_link(RunOrchestrator, opts)

      accepted =
        request(%{
          run_id: accepted_run_id,
          session_key: "agent:retention-accepted:test",
          agent_id: "test",
          prompt: "accepted horizon"
        })

      assert {:ok, ^accepted_run_id} = RunOrchestrator.submit(orchestrator, accepted)
      assert_receive {:captured_job, _command}

      accepted_receipt =
        LemonCore.Store.get(RunOrchestrator.admission_table(), accepted_run_id)

      assert %{state: "accepted", identity: identity} = accepted_receipt
      assert is_binary(identity)
      assert accepted_receipt.scope.session_key == accepted.session_key

      secret = "legacy-accepted-session-secret"

      assert :ok =
               LemonCore.Store.put(
                 RunOrchestrator.admission_table(),
                 accepted_run_id,
                 Map.merge(accepted_receipt, %{
                   session_key: secret,
                   accepted_at_ms: 123,
                   expires_at_ms: 456
                 })
               )

      Process.sleep(20)
      assert {:ok, ^accepted_run_id} = RunOrchestrator.submit(orchestrator, accepted)

      assert LemonCore.Store.get(RunOrchestrator.admission_table(), accepted_run_id) ==
               accepted_receipt

      refute inspect(LemonCore.Store.get(RunOrchestrator.admission_table(), accepted_run_id)) =~
               secret

      refute_receive {:captured_job, _command}, 100

      pending =
        request(%{
          run_id: pending_run_id,
          session_key: "agent:retention-pending:test",
          agent_id: "test",
          prompt: "pending fence"
        })

      assert {:ok, ^pending_run_id} = RunOrchestrator.submit(orchestrator, pending)
      assert_receive {:captured_job, _command}

      entry = LemonCore.Store.get(RunOrchestrator.admission_table(), pending_run_id)
      assert :ok = LemonCore.Store.delete(:run_receipts, pending_run_id)

      assert :ok =
               LemonCore.Store.put(RunOrchestrator.admission_table(), pending_run_id, %{
                 entry
                 | state: "submitting"
               })

      Process.sleep(20)
      :ok = GenServer.stop(orchestrator)
      {:ok, recovered} = GenServer.start_link(RunOrchestrator, opts)

      assert {:error, :outcome_unknown} = RunOrchestrator.submit(recovered, pending)
      refute_receive {:captured_job, _command}, 100
    end

    test "receipt compaction evicts only safe expired claims off the admission mailbox" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      suffix = System.unique_integer([:positive])
      expired_admission = "run_cleanup_accepted_#{suffix}"
      expired_claim = "run_cleanup_claimed_#{suffix}"
      legacy_expired_claim = "run_cleanup_legacy_claimed_#{suffix}"
      ambiguous_admission = "run_cleanup_submitting_#{suffix}"
      expired_abort = "run_cleanup_abort_#{suffix}"

      on_exit(fn ->
        for run_id <- [
              expired_admission,
              expired_claim,
              legacy_expired_claim,
              ambiguous_admission
            ] do
          LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
        end

        LemonCore.Store.delete(RunOrchestrator.abort_tombstone_table(), expired_abort)
      end)

      assert :ok =
               LemonCore.Store.put(RunOrchestrator.admission_table(), expired_admission, %{
                 state: "accepted",
                 identity: "accepted-identity",
                 expires_at_ms: 0,
                 session_key: "cleanup-accepted-secret"
               })

      assert :ok =
               LemonCore.Store.put(RunOrchestrator.admission_table(), ambiguous_admission, %{
                 state: "submitting",
                 identity: "submitting-identity",
                 expires_at_ms: 0,
                 session_key: "cleanup-submitting-secret"
               })

      assert :ok =
               LemonCore.Store.put(RunOrchestrator.admission_table(), expired_claim, %{
                 state: "claimed",
                 expires_at_ms: 0
               })

      assert :ok =
               LemonCore.Store.put(RunOrchestrator.admission_table(), legacy_expired_claim, %{
                 state: "claimed",
                 claimed_at_ms: 0,
                 retention_ms: 1
               })

      assert :ok =
               LemonCore.Store.put(RunOrchestrator.abort_tombstone_table(), expired_abort, %{
                 reason: {:secret, "cleanup-abort-secret"},
                 expires_at_ms: 0
               })

      {:ok, _orchestrator} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self()},
          receipt_cleanup_interval_ms: 20
        )

      # Compaction runs on its own timer in a task; no submission triggers it.
      assert eventually(fn ->
               LemonCore.Store.get(RunOrchestrator.admission_table(), expired_claim) == nil and
                 LemonCore.Store.get(RunOrchestrator.abort_tombstone_table(), expired_abort) ==
                   %{state: "aborted", reason_code: :aborted}
             end)

      assert LemonCore.Store.get(RunOrchestrator.admission_table(), expired_admission) == %{
               state: "accepted",
               identity: "accepted-identity"
             }

      assert LemonCore.Store.get(RunOrchestrator.admission_table(), expired_claim) == nil
      assert LemonCore.Store.get(RunOrchestrator.admission_table(), legacy_expired_claim) == nil

      assert LemonCore.Store.get(RunOrchestrator.admission_table(), ambiguous_admission) == %{
               state: "submitting",
               identity: "submitting-identity"
             }

      assert LemonCore.Store.get(RunOrchestrator.abort_tombstone_table(), expired_abort) == %{
               state: "aborted",
               reason_code: :aborted
             }
    end

    test "generates run_id" do
      {run_id, command} =
        capture_submission(
          request(%{
            origin: :control_plane,
            agent_id: "test",
            prompt: "Hello",
            queue_mode: :collect
          })
        )

      assert String.starts_with?(run_id, "run_")
      assert command.run_id == run_id
    end

    test "accepts map input and normalizes to RunRequest" do
      {_run_id, command} =
        capture_submission(%{
          origin: :control_plane,
          agent_id: "test",
          prompt: "Hello from map input"
        })

      assert command.prompt == "Hello from map input"
    end

    test "returns unknown_agent_id error for unconfigured agent" do
      run_id = "run_unknown_agent_#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)

      request =
        request(%{
          run_id: run_id,
          origin: :control_plane,
          session_key: "agent:missing-agent:main",
          agent_id: "missing-agent",
          prompt: "Hello",
          queue_mode: :collect
        })

      result =
        RunOrchestrator.submit(request)

      assert {:error, {:unknown_agent_id, "missing-agent"}} = result

      assert %{state: "rejected", terminal: true, rejection: "unknown_agent_id"} =
               LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)

      assert {:error, {:unknown_agent_id, "missing-agent"}} =
               RunOrchestrator.submit(request)
    end
  end

  describe "admission control" do
    test "an abort tombstone rejects a later submission with the same fixed run id" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: BlockingRunProcess
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
      end)

      run_id = "run_tombstoned_#{System.unique_integer([:positive])}"
      session_key = "agent:tombstone:test:#{System.unique_integer([:positive])}"

      assert :ok = RunOrchestrator.register_abort(orchestrator_pid, run_id, :hard_stop)

      assert {:error, {:run_aborted, :hard_stop}} =
               RunOrchestrator.submit(
                 orchestrator_pid,
                 request(%{
                   run_id: run_id,
                   origin: :goal,
                   session_key: session_key,
                   agent_id: "test",
                   prompt: "must not start"
                 })
               )

      refute_receive {:bridge_subscribed, ^run_id}, 100
      assert %{active: 0} = DynamicSupervisor.count_children(run_supervisor)
    end

    test "a run fenced by its abort before dispatch reads back as aborted, not unknown work" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: BlockingRunProcess
        )

      run_id = "run_fenced_receipt_#{System.unique_integer([:positive])}"
      session_key = "agent:fenced-receipt:test:#{System.unique_integer([:positive])}"

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
        LemonCore.Store.delete(RunOrchestrator.abort_tombstone_table(), run_id)
        LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
      end)

      # Stop reached the router before the submission it raced.
      assert :ok = RunOrchestrator.register_abort(orchestrator_pid, run_id, :user_requested)
      assert {:ok, %{state: :aborted, session_key: nil}} = RunOrchestrator.run_receipt(run_id)

      assert {:error, {:run_aborted, :user_requested}} =
               RunOrchestrator.submit_with_receipt(
                 orchestrator_pid,
                 request(%{
                   run_id: run_id,
                   session_key: session_key,
                   agent_id: "test",
                   prompt: "stopped while submitting"
                 })
               )

      assert %{state: "claimed"} =
               LemonCore.Store.get(RunOrchestrator.admission_table(), run_id)

      assert {:ok,
              %{
                run_id: ^run_id,
                state: :aborted,
                session_key: ^session_key,
                effective_mode: nil,
                target_run_id: nil
              }} = RunOrchestrator.run_receipt(run_id)

      assert {:ok, %{presence: %{unknown: 0, idle: true}}} =
               LemonRouter.RunPresence.query(%{session_key: session_key})

      refute_receive {:bridge_subscribed, ^run_id}, 100
    end

    test "a claim without an abort tombstone stays outcome_unknown" do
      run_id = "run_unfenced_receipt_#{System.unique_integer([:positive])}"
      on_exit(fn -> LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id) end)

      :ok =
        LemonCore.Store.put(RunOrchestrator.admission_table(), run_id, %{
          state: "claimed",
          identity: "identity",
          scope: %{session_key: "agent:unfenced:test", agent_id: "test", profile_id: nil}
        })

      assert {:ok, %{state: :outcome_unknown, session_key: nil}} =
               RunOrchestrator.run_receipt(run_id)

      assert {:error, :not_found} = RunOrchestrator.run_receipt("#{run_id}_missing")
    end

    test "an abort tombstone survives orchestrator restart until its durable expiry" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_durable_tombstone_#{System.unique_integer([:positive])}"
      session_key = "agent:durable-tombstone:test:#{System.unique_integer([:positive])}"

      on_exit(fn ->
        LemonCore.Store.delete(RunOrchestrator.abort_tombstone_table(), run_id)
        LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
      end)

      opts = [
        run_supervisor: run_supervisor,
        run_process_module: CapturingRunProcess,
        run_process_opts: %{notify_pid: self()},
        abort_tombstone_ttl_ms: 60_000
      ]

      {:ok, first_orchestrator} = GenServer.start_link(RunOrchestrator, opts)
      assert :ok = RunOrchestrator.register_abort(first_orchestrator, run_id, :hard_stop)
      :ok = GenServer.stop(first_orchestrator)

      {:ok, recovered_orchestrator} = GenServer.start_link(RunOrchestrator, opts)

      assert {:error, {:run_aborted, :hard_stop}} =
               RunOrchestrator.submit(
                 recovered_orchestrator,
                 request(%{
                   run_id: run_id,
                   session_key: session_key,
                   agent_id: "test",
                   prompt: "must remain cancelled"
                 })
               )

      refute_receive {:captured_job, _command}, 100
    end

    test "abort tombstones never persist or replay arbitrary caller reasons" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_private_tombstone_#{System.unique_integer([:positive])}"
      secret = "operator-secret-#{System.unique_integer([:positive])}"

      on_exit(fn ->
        LemonCore.Store.delete(RunOrchestrator.abort_tombstone_table(), run_id)
      end)

      opts = [
        run_supervisor: run_supervisor,
        run_process_module: CapturingRunProcess,
        run_process_opts: %{notify_pid: self()},
        abort_tombstone_ttl_ms: 10
      ]

      {:ok, first} = GenServer.start_link(RunOrchestrator, opts)
      assert :ok = RunOrchestrator.register_abort(first, run_id, {:private_reason, secret})

      stored = LemonCore.Store.get(RunOrchestrator.abort_tombstone_table(), run_id)
      refute inspect(stored) =~ secret
      assert %{state: "aborted", reason_code: :aborted} = stored

      :ok = GenServer.stop(first)
      Process.sleep(20)
      {:ok, recovered} = GenServer.start_link(RunOrchestrator, opts)

      assert {:error, {:run_aborted, :aborted}} =
               RunOrchestrator.submit(
                 recovered,
                 request(%{
                   run_id: run_id,
                   session_key: "agent:private-tombstone:test",
                   agent_id: "test",
                   prompt: "must stay fenced"
                 })
               )

      assert %{state: "aborted", reason_code: :aborted} =
               LemonCore.Store.get(RunOrchestrator.abort_tombstone_table(), run_id)

      refute inspect(LemonCore.Store.get(RunOrchestrator.abort_tombstone_table(), run_id)) =~
               secret
    end

    test "an expired abort tombstone still fences the run id after restart" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      run_id = "run_expired_tombstone_#{System.unique_integer([:positive])}"

      on_exit(fn ->
        LemonCore.Store.delete(RunOrchestrator.abort_tombstone_table(), run_id)
        LemonCore.Store.delete(RunOrchestrator.admission_table(), run_id)
      end)

      opts = [
        run_supervisor: run_supervisor,
        run_process_module: CapturingRunProcess,
        run_process_opts: %{notify_pid: self()},
        abort_tombstone_ttl_ms: 10
      ]

      {:ok, first_orchestrator} = GenServer.start_link(RunOrchestrator, opts)
      assert :ok = RunOrchestrator.register_abort(first_orchestrator, run_id, :hard_stop)
      :ok = GenServer.stop(first_orchestrator)
      Process.sleep(20)

      {:ok, recovered_orchestrator} = GenServer.start_link(RunOrchestrator, opts)

      assert {:error, {:run_aborted, :aborted}} =
               RunOrchestrator.submit(
                 recovered_orchestrator,
                 request(%{
                   run_id: run_id,
                   session_key: "agent:expired-tombstone:test",
                   agent_id: "test",
                   prompt: "may start after expiry"
                 })
               )

      refute_receive {:captured_job, _command}, 100
    end

    test "abort registration waits beyond the default call timeout for serialized admission" do
      {:ok, orchestrator_pid} = GenServer.start_link(RunOrchestrator, [])
      :ok = :sys.suspend(orchestrator_pid)

      task =
        Task.async(fn ->
          RunOrchestrator.register_abort(
            orchestrator_pid,
            "run_slow_serialized_abort",
            :hard_stop
          )
        end)

      Process.sleep(5_100)

      refute Task.yield(task, 0)
      :ok = :sys.resume(orchestrator_pid)
      assert Task.await(task, 2_000) == :ok
    end

    test "a timed-out abort call still dispatches cancellation with its queued tombstone" do
      previous_coordinator = Application.get_env(:lemon_router, :session_coordinator)
      Application.put_env(:lemon_router, :session_coordinator, AbortCaptureCoordinator)
      Application.put_env(:lemon_router, :abort_capture_pid, self())

      on_exit(fn ->
        if previous_coordinator,
          do: Application.put_env(:lemon_router, :session_coordinator, previous_coordinator),
          else: Application.delete_env(:lemon_router, :session_coordinator)

        Application.delete_env(:lemon_router, :abort_capture_pid)
      end)

      {:ok, orchestrator_pid} = GenServer.start_link(RunOrchestrator, [])
      run_id = "run_abort_after_timeout_#{System.unique_integer([:positive])}"
      :ok = :sys.suspend(orchestrator_pid)

      task =
        Task.async(fn ->
          try do
            RunOrchestrator.register_abort(orchestrator_pid, run_id, :hard_stop, 10)
          catch
            :exit, _reason -> :caller_timed_out
          end
        end)

      assert Task.await(task, 1_000) == :caller_timed_out
      :ok = :sys.resume(orchestrator_pid)
      assert_receive {:abort_dispatched, ^run_id, :hard_stop}

      assert {:error, {:run_aborted, :hard_stop}} =
               RunOrchestrator.submit(
                 orchestrator_pid,
                 request(%{
                   run_id: run_id,
                   origin: :goal,
                   session_key: "agent:abort-timeout:test",
                   agent_id: "test",
                   prompt: "must not start"
                 })
               )
    end

    test "concurrent abort and submission leave no accepted run alive across repetitions" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: BlockingRunProcess
        )

      # Goal runs must carry the identity of their recorded directory.
      goal_cwd = System.tmp_dir!()
      stat = File.stat!(goal_cwd)

      goal_cwd_identity = %{
        "major" => stat.major_device,
        "minor" => stat.minor_device,
        "inode" => stat.inode
      }

      run_ids =
        for iteration <- 1..32 do
          run_id = "run_abort_race_#{iteration}_#{System.unique_integer([:positive])}"
          session_key = "agent:abort-race:test:#{iteration}:#{System.unique_integer([:positive])}"
          parent = self()

          submit_task =
            Task.async(fn ->
              send(parent, {:ready, self()})
              receive do: (:go -> :ok)

              RunOrchestrator.submit(
                orchestrator_pid,
                request(%{
                  run_id: run_id,
                  origin: :goal,
                  session_key: session_key,
                  agent_id: "test",
                  prompt: "race",
                  cwd: goal_cwd,
                  meta: %{cwd_identity: goal_cwd_identity}
                })
              )
            end)

          abort_task =
            Task.async(fn ->
              send(parent, {:ready, self()})
              receive do: (:go -> :ok)

              :ok = RunOrchestrator.register_abort(orchestrator_pid, run_id, :hard_stop)
              :ok = LemonRouter.SessionCoordinator.abort_run(run_id, :hard_stop)
            end)

          assert_receive {:ready, submit_pid}
          assert_receive {:ready, abort_pid}
          send(submit_pid, :go)
          send(abort_pid, :go)

          assert Task.await(abort_task, 2_000) == :ok

          assert Task.await(submit_task, 2_000) in [
                   {:ok, run_id},
                   {:error, {:run_aborted, :hard_stop}}
                 ]

          assert eventually(fn ->
                   LemonRouter.SessionCoordinator.active_run({:session, session_key}) == :none
                 end)

          run_id
        end

      on_exit(fn ->
        Enum.each(run_ids, &LemonControlPlane.EventBridge.unsubscribe_run/1)
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
      end)
    end

    test "returns :run_capacity_reached when bounded run supervisor is saturated" do
      run_supervisor =
        start_supervised!({DynamicSupervisor, strategy: :one_for_one, max_children: 1})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: BlockingRunProcess
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
      end)

      params_1 = %{
        origin: :control_plane,
        session_key: "agent:cap:test:1",
        agent_id: "test",
        prompt: "first"
      }

      params_2 = %{
        origin: :control_plane,
        session_key: "agent:cap:test:2",
        agent_id: "test",
        prompt: "second"
      }

      assert {:ok, _run_id} = RunOrchestrator.submit(orchestrator_pid, request(params_1))

      assert {:error, :run_capacity_reached} =
               RunOrchestrator.submit(orchestrator_pid, request(params_2))
    end

    test "idle start failure unsubscribes exactly once" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: RunOrchestratorFailingRunProcess
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
      end)

      params = %{
        origin: :control_plane,
        session_key: "agent:idle-fail:test:#{System.unique_integer([:positive])}",
        agent_id: "test",
        prompt: "fail immediately"
      }

      assert {:error, :run_failed_to_start} =
               RunOrchestrator.submit(orchestrator_pid, request(params))

      assert_receive {:bridge_subscribed, run_id}
      assert_receive {:bridge_unsubscribed, ^run_id}
      refute_receive {:bridge_unsubscribed, ^run_id}, 100

      assert {:ok,
              %{
                summary: %{
                  completed: %{
                    ok: false,
                    error: %{type: :run_start_failed, reason: :run_failed_to_start}
                  }
                }
              }} =
               LemonCore.RunStore.fetch(run_id)

      assert {:ok, ^run_id} =
               RunOrchestrator.submit(orchestrator_pid, request(Map.put(params, :run_id, run_id)))

      refute_receive {:bridge_subscribed, ^run_id}, 100
    end

    test "failed channel submission preserves its pending compaction marker" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: RunOrchestratorFailingRunProcess
        )

      session_key = "agent:compaction-fail:test:#{System.unique_integer([:positive])}"

      marker = %{
        reason: "near_limit",
        session_key: session_key,
        set_at_ms: System.system_time(:millisecond)
      }

      LemonCore.RunHistoryStore.put(
        session_key,
        System.system_time(:millisecond),
        "run-before-failure",
        %{summary: %{prompt: "prior question", answer: "prior answer"}}
      )

      PendingCompactionStore.put(session_key, marker)

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
        LemonCore.RunHistoryStore.delete_session(session_key)
        PendingCompactionStore.delete(session_key)
      end)

      assert {:error, :run_failed_to_start} =
               RunOrchestrator.submit(
                 orchestrator_pid,
                 request(%{
                   origin: :channel,
                   session_key: session_key,
                   agent_id: "test",
                   prompt: "continue"
                 })
               )

      assert PendingCompactionStore.get(session_key) == marker
    end

    test "accepted channel submission consumes its pending compaction marker" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      session_key = "agent:compaction-ok:test:#{System.unique_integer([:positive])}"

      marker = %{
        reason: "near_limit",
        session_key: session_key,
        set_at_ms: System.system_time(:millisecond)
      }

      LemonCore.RunHistoryStore.put(
        session_key,
        System.system_time(:millisecond),
        "run-before-success",
        %{summary: %{prompt: "prior question", answer: "prior answer"}}
      )

      PendingCompactionStore.put(session_key, marker)

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
        LemonCore.RunHistoryStore.delete_session(session_key)
        PendingCompactionStore.delete(session_key)
      end)

      assert {:ok, _run_id} =
               RunOrchestrator.submit(
                 orchestrator_pid,
                 request(%{
                   origin: :channel,
                   session_key: session_key,
                   agent_id: "test",
                   prompt: "continue"
                 })
               )

      assert_receive {:captured_job, execution_request}
      assert execution_request.prompt =~ "prior question"
      assert PendingCompactionStore.get(session_key) == nil
    end
  end

  describe "start_run_process/4" do
    test "merges orchestrator defaults before normalizing the submission" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self(), custom: :value}
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
      end)

      run_id = "run_#{System.unique_integer([:positive])}"
      session_key = "agent:start-run:test:#{System.unique_integer([:positive])}"
      conversation_key = {:session, session_key}

      submission = %{
        run_id: run_id,
        session_key: session_key,
        conversation_key: conversation_key,
        queue_mode: :collect,
        execution_request: %LemonCore.ExecutionCommand{
          run_id: run_id,
          session_key: session_key,
          prompt: "start directly",
          conversation_key: conversation_key,
          meta: %{}
        }
      }

      assert {:ok, pid} =
               RunOrchestrator.start_run_process(
                 orchestrator_pid,
                 submission,
                 self(),
                 conversation_key
               )

      assert is_pid(pid)
      assert_receive {:captured_run_opts, opts}
      assert opts[:run_id] == run_id
      assert opts[:session_key] == session_key
      assert opts[:conversation_key] == conversation_key
      assert opts[:coordinator_pid] == self()
      assert opts[:custom] == :value
      assert opts[:execution_request].run_id == run_id
    end

    test "preserves caller-provided start fields instead of overwriting them with orchestrator defaults" do
      orchestrator_run_supervisor =
        start_supervised!(%{
          id: :orchestrator_run_supervisor,
          start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one]]}
        })

      caller_run_supervisor =
        start_supervised!(%{
          id: :caller_run_supervisor,
          start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one]]}
        })

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: orchestrator_run_supervisor,
          run_process_module: BlockingRunProcess,
          run_process_opts: %{notify_pid: self(), custom: :default}
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
      end)

      run_id = "run_#{System.unique_integer([:positive])}"
      session_key = "agent:start-run:override:#{System.unique_integer([:positive])}"
      conversation_key = {:session, session_key}

      submission = %{
        run_id: run_id,
        session_key: session_key,
        conversation_key: conversation_key,
        queue_mode: :collect,
        execution_request: %LemonCore.ExecutionCommand{
          run_id: run_id,
          session_key: session_key,
          prompt: "start directly",
          conversation_key: conversation_key,
          meta: %{}
        },
        run_supervisor: caller_run_supervisor,
        run_process_module: PersistentCapturingRunProcess,
        run_process_opts: %{notify_pid: self(), custom: :caller}
      }

      assert {:ok, pid} =
               RunOrchestrator.start_run_process(
                 orchestrator_pid,
                 submission,
                 self(),
                 conversation_key
               )

      assert is_pid(pid)
      assert_receive {:captured_run_opts, opts}
      assert opts[:custom] == :caller
      assert opts[:conversation_key] == conversation_key
      assert %{active: 1} = DynamicSupervisor.count_children(caller_run_supervisor)
      assert %{active: 0} = DynamicSupervisor.count_children(orchestrator_run_supervisor)
    end
  end

  describe "cwd override handling" do
    test "cwd from meta is used when no override provided" do
      params = %{
        origin: :control_plane,
        session_key: "agent:test:main",
        agent_id: "test",
        prompt: "Hello",
        meta: %{cwd: "/meta/working/dir"}
      }

      {_run_id, command} = capture_submission(request(params))
      assert command.cwd == "/meta/working/dir"
    end

    test "cwd override takes precedence over meta cwd" do
      params = %{
        origin: :control_plane,
        session_key: "agent:test:main",
        agent_id: "test",
        prompt: "Hello",
        cwd: "/override/dir",
        meta: %{cwd: "/meta/dir"}
      }

      {_run_id, command} = capture_submission(request(params))
      assert command.cwd == "/override/dir"
    end
  end

  describe "tool_policy override handling" do
    test "tool_policy override is merged with resolved policy" do
      params = %{
        origin: :control_plane,
        session_key: "agent:test:main",
        agent_id: "test",
        prompt: "Hello",
        tool_policy: %{blocked_tools: ["bash"]}
      }

      {_run_id, command} = capture_submission(request(params))
      assert "bash" in command.tool_policy.blocked_tools
    end

    test "empty tool_policy override does not change resolved policy" do
      params = %{
        origin: :control_plane,
        session_key: "agent:test:main",
        agent_id: "test",
        prompt: "Hello",
        tool_policy: %{}
      }

      {_run_id, command} = capture_submission(request(params))

      assert {:ok, expected} =
               LemonRouter.Policy.resolve_validated_for_run(%{
                 agent_id: "test",
                 session_key: command.session_key,
                 origin: :control_plane
               })

      assert command.tool_policy == expected
    end
  end

  describe "native-only routing" do
    setup do
      original_state = :sys.get_state(LemonRouter.AgentProfiles)

      on_exit(fn ->
        :sys.replace_state(LemonRouter.AgentProfiles, fn _ -> original_state end)
      end)

      :ok
    end

    test "applies model and profile policy" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      session_key = unique_oracle_session_key()

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
        LemonCore.PolicyStore.delete_session(session_key)
      end)

      :sys.replace_state(LemonRouter.AgentProfiles, fn state ->
        %{state | profiles: profile_map_with_oracle()}
      end)

      assert {:ok, _run_id} =
               RunOrchestrator.submit(
                 orchestrator_pid,
                 request(%{
                   origin: :control_plane,
                   session_key: session_key,
                   agent_id: "oracle",
                   prompt: "Hello oracle",
                   tool_policy: %{blocked_tools: ["rm"]}
                 })
               )

      assert_receive {:captured_job, job}
      assert job.meta[:model] == "openai-codex:gpt-5.3-codex"
      assert job.meta[:system_prompt] == "You are the oracle."
      assert "bash" in job.tool_policy.blocked_tools
      assert "rm" in job.tool_policy.blocked_tools
      assert %LemonCore.ExecutionContext{} = job.execution_context
      assert job.execution_context.run_id == job.run_id
      assert job.execution_context.tool_policy == job.tool_policy
    end

    test "keeps structured resume provenance while executing through lemon" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      session_key = unique_oracle_session_key()

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
      end)

      # Channel chats only resume native sessions bound to their own key.
      resume = %ResumeToken{
        engine: "lemon",
        value: "session_abc#{System.unique_integer([:positive])}"
      }

      assert :ok = LemonCore.NativeSessionOwner.bind(resume, session_key)
      on_exit(fn -> LemonCore.Store.delete(:native_session_owners, {"lemon", resume.value}) end)

      assert {:ok, _run_id} =
               RunOrchestrator.submit(
                 orchestrator_pid,
                 request(%{
                   origin: :channel,
                   session_key: session_key,
                   agent_id: "test",
                   prompt: "Please continue with this task.",
                   resume: resume
                 })
               )

      assert_receive {:captured_job, job}
      assert job.resume == resume
      assert job.meta[:resume_source] == :explicit
    end

    test "request model takes precedence over session and profile models" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      session_key = unique_oracle_session_key()
      LemonCore.PolicyStore.put_session(session_key, %{model: "session-model"})

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
        LemonCore.PolicyStore.delete_session(session_key)
      end)

      :sys.replace_state(LemonRouter.AgentProfiles, fn state ->
        %{state | profiles: profile_map_with_oracle("profile-model")}
      end)

      assert {:ok, _run_id} =
               RunOrchestrator.submit(
                 orchestrator_pid,
                 request(%{
                   origin: :control_plane,
                   session_key: session_key,
                   agent_id: "oracle",
                   prompt: "Hello oracle",
                   model: "request-model"
                 })
               )

      assert_receive {:captured_job, job}
      assert job.meta[:model] == "request-model"
    end

    test "does not mutate the session policy during submission" do
      run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      session_key = unique_oracle_session_key()
      session_policy = %{model: "session-model"}
      LemonCore.PolicyStore.put_session(session_key, session_policy)

      {:ok, orchestrator_pid} =
        GenServer.start_link(
          RunOrchestrator,
          run_supervisor: run_supervisor,
          run_process_module: CapturingRunProcess,
          run_process_opts: %{notify_pid: self()}
        )

      on_exit(fn ->
        if Process.alive?(orchestrator_pid), do: GenServer.stop(orchestrator_pid)
        LemonCore.PolicyStore.delete_session(session_key)
      end)

      assert {:ok, _run_id} =
               RunOrchestrator.submit(
                 orchestrator_pid,
                 request(%{
                   origin: :control_plane,
                   session_key: session_key,
                   agent_id: "test",
                   prompt: "Hello"
                 })
               )

      assert_receive {:captured_job, _job}
      assert LemonCore.PolicyStore.fetch_session(session_key) == {:ok, session_policy}
    end
  end

  # Submission-shape tests must not launch real gateway work that can finish
  # during a later test's global active/completion count assertions.
  defp capture_submission(input) do
    run_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    orchestrator =
      start_supervised!(
        {RunOrchestrator,
         name: nil,
         run_supervisor: run_supervisor,
         run_process_module: CapturingRunProcess,
         run_process_opts: %{notify_pid: self()}}
      )

    session_key = "agent:test:main:sub:#{System.unique_integer([:positive])}"

    assert {:ok, run_id} =
             RunOrchestrator.submit(orchestrator, Map.put(input, :session_key, session_key))

    assert_receive {:captured_job, command}
    {run_id, command}
  end

  # Channel-origin requests carry transport provenance (see
  # `LemonChannels.RunRequestBuilder`); admission refuses them otherwise.
  defp request(%{origin: :channel} = attrs) do
    provenance = %{
      channel_context: %{channel_id: "test", peer_kind: :dm, peer_id: "1"},
      channel_identity: %{
        channel_id: "test",
        sender_id: "1",
        is_bot: false,
        owner?: false,
        verified?: true
      }
    }

    attrs
    |> Map.update(:meta, provenance, &Map.merge(provenance, &1))
    |> RunRequest.new()
  end

  defp request(attrs), do: RunRequest.new(attrs)

  defp eventually(fun, timeout_ms \\ 5_000) when is_function(fun, 0) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(10)
        do_eventually(fun, deadline)
      end
    end
  end

  defp unique_oracle_session_key do
    "agent:oracle:main:#{System.unique_integer([:positive])}"
  end

  defp test_profile do
    %{
      id: "test",
      name: "Test Agent",
      description: nil,
      avatar: nil,
      tool_policy: nil,
      system_prompt: nil,
      model: nil,
      rate_limit: nil
    }
  end

  defp profile_map_with_oracle(model \\ "openai-codex:gpt-5.3-codex") do
    %{
      "default" => %{
        id: "default",
        name: "Default Agent",
        tool_policy: nil,
        system_prompt: nil,
        model: nil
      },
      "oracle" => %{
        id: "oracle",
        name: "Oracle",
        tool_policy: %{blocked_tools: ["bash"]},
        system_prompt: "You are the oracle.",
        model: model
      }
    }
  end

  defp ensure_pubsub do
    if Process.whereis(LemonCore.PubSub) == nil do
      start_supervised!({Phoenix.PubSub, name: LemonCore.PubSub})
    end
  end

  defp restore_event_bridge_impl(nil) do
    Application.delete_env(:lemon_control_plane, :event_bridge_impl)
  end

  defp restore_event_bridge_impl(value) do
    Application.put_env(:lemon_control_plane, :event_bridge_impl, value)
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  describe "counts/0 non-placeholder behavior" do
    test "active reflects DynamicSupervisor children" do
      before = RunOrchestrator.counts().active

      {:ok, pid} =
        DynamicSupervisor.start_child(
          LemonRouter.RunSupervisor,
          {Task, fn -> receive do: (:stop -> :ok) end}
        )

      on_exit(fn -> DynamicSupervisor.terminate_child(LemonRouter.RunSupervisor, pid) end)

      assert RunOrchestrator.counts().active == before + 1
      assert :ok = DynamicSupervisor.terminate_child(LemonRouter.RunSupervisor, pid)
      assert RunOrchestrator.counts().active == before
    end

    test "completed_today is driven by telemetry, not hardcoded to 0" do
      before = RunOrchestrator.counts().completed_today

      :telemetry.execute([:lemon, :run, :stop], %{duration_ms: 50, ok: true}, %{
        run_id: "run_counts_test"
      })

      after_stop = RunOrchestrator.counts().completed_today
      assert after_stop == before + 1
    end
  end
end
