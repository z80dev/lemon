defmodule LemonChannels.Adapters.Discord.Transport do
  @moduledoc """
  Discord transport that routes inbound events to LemonRouter through LemonRouter.
  Feature-complete with model picker, thinking, resume, cancel, trigger, cwd, and reactions.

  Events run in temporary supervised tasks, in arrival order, so slow platform I/O
  never occupies the transport mailbox. Failed events are not replayed.
  """

  use GenServer

  require Logger

  alias LemonChannels.Adapters.Discord.{
    Approval,
    AsyncSupervisor,
    Outbound,
    SlashCommands,
    ThreadResolver
  }

  alias LemonChannels.Adapters.Discord.Transport.{
    Api,
    CommandArgs,
    Formatting,
    Helpers,
    Interactions,
    MessagePipeline,
    Persistence
  }

  alias LemonChannels.{Pairing, Registry}
  alias LemonCore.{Bus, ChatScope, ChatStateStore, Event, GatewayConfig, InboundMessage}
  alias LemonCore.TaskSupervisor, as: CoreTaskSupervisor
  alias Nostrum.Api.Thread

  @debounce_ms 1_000
  @default_dedupe_ttl 600_000

  # Slash-command schemas live in SlashCommands; re-export the public surface the
  # adapter registration and tests depend on.
  defdelegate slash_commands, to: SlashCommands
  defdelegate redirect_command_schema, to: SlashCommands
  defdelegate kanban_command_schema, to: SlashCommands
  defdelegate checkpoint_command_schema, to: SlashCommands
  defdelegate rollback_command_schema, to: SlashCommands
  defdelegate media_command_schema, to: SlashCommands
  defdelegate slash_command_args_for_interaction(interaction), to: CommandArgs

  @doc false
  defdelegate parse_allowed_channel_ids(value), to: Helpers

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # ============================================================================
  # GenServer Init
  # ============================================================================

  @impl true
  def init(opts) do
    Registry.record_status("discord", :configured)
    base = GatewayConfig.get(:discord, %{}) || %{}

    config =
      base
      |> Helpers.merge_config(Keyword.get(opts, :config))
      |> Helpers.merge_config(Keyword.drop(opts, [:config]))

    maybe_subscribe_exec_approvals()
    :ok = Persistence.init_dedupe_table()
    :ok = ThreadResolver.init()

    data = %{
      transport_pid: self(),
      account_id: Helpers.cfg_get(config, :account_id, "default"),
      allowed_guild_ids: Helpers.parse_allowed_ids(Helpers.cfg_get(config, :allowed_guild_ids)),
      allowed_channel_ids:
        Helpers.parse_allowed_channel_ids(Helpers.cfg_get(config, :allowed_channel_ids)),
      unauthorized_dm_behavior: Helpers.cfg_get(config, :unauthorized_dm_behavior, "ignore"),
      deny_unbound_channels: Helpers.cfg_get(config, :deny_unbound_channels, false),
      bot_user_id: nil,
      model_pickers: %{},
      buffers: %{},
      reaction_runs: %{},
      pending_new: %{},
      debounce_ms: Helpers.cfg_get(config, :debounce_ms, @debounce_ms),
      dedupe_ttl_ms: Helpers.cfg_get(config, :dedupe_ttl_ms, @default_dedupe_ttl),
      files: Helpers.cfg_get(config, :files, %{})
    }

    {:ok, %{data: data, queue: :queue.new(), task: nil}}
  end

  # ============================================================================
  # GenServer Handlers
  # ============================================================================

  @impl true
  def handle_call({:update_allowlist, op, channel_id}, _from, state)
      when op in [:add, :remove] and is_integer(channel_id) do
    data = Pairing.put_allowlist("discord", state.data, channel_id, op)
    {:reply, :ok, %{state | data: data}}
  end

  @impl true
  def handle_info({ref, {:noreply, data}}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    # Pairing changes may arrive while I/O is in flight; never overwrite them.
    data = %{data | allowed_channel_ids: state.data.allowed_channel_ids}
    {:noreply, dispatch_next(%{state | data: data, task: nil})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %{ref: ref}} = state) do
    Registry.record_status("discord", {:error, :event_failed})
    Logger.warning("discord event task failed; event will not be replayed")
    {:noreply, dispatch_next(%{state | task: nil})}
  end

  def handle_info({:discord_subscription, action, topic}, state) do
    case action do
      :subscribe -> Bus.subscribe(topic)
      :unsubscribe -> Bus.unsubscribe(topic)
    end

    {:noreply, state}
  end

  # Discord drops an interaction not acknowledged within 3 s, so the ack is
  # sent from its own task on arrival rather than behind queued events. The
  # acknowledged interaction then joins the queue; its replies become edits
  # and follow-ups.
  def handle_info({:discord_event, {:INTERACTION_CREATE, interaction, ws}} = event, state) do
    case defer_kind(interaction) do
      nil -> {:noreply, dispatch_next(%{state | queue: :queue.in(event, state.queue)})}
      kind -> {:noreply, start_ack(state, interaction, ws, kind)}
    end
  end

  def handle_info({:discord_interaction_acked, interaction, ws}, state) do
    event = {:discord_event, {:INTERACTION_CREATE, interaction, ws}}
    {:noreply, dispatch_next(%{state | queue: :queue.in(event, state.queue)})}
  end

  def handle_info(event, state) do
    {:noreply, dispatch_next(%{state | queue: :queue.in(event, state.queue)})}
  end

  @impl true
  def terminate(_reason, %{task: %{pid: pid}}) do
    Task.Supervisor.terminate_child(AsyncSupervisor, pid)
  end

  def terminate(_reason, _state), do: :ok

  # ============================================================================
  # Event Processing
  # ============================================================================

  @doc false
  def process_event({:discord_event, {:READY, payload, _ws_state}}, state) do
    _ = Api.register_slash_commands()

    bot_user_id =
      payload
      |> Helpers.map_get(:user)
      |> Helpers.map_get(:id)
      |> Helpers.parse_id()

    {:noreply, %{state | bot_user_id: bot_user_id}}
  end

  def process_event({:discord_event, {:MESSAGE_CREATE, message, _ws_state}}, state) do
    {:noreply, MessagePipeline.maybe_handle_message(message, state)}
  end

  def process_event({:discord_event, {:INTERACTION_CREATE, interaction, _ws_state}}, state) do
    {:noreply, Interactions.maybe_handle_interaction(interaction, state)}
  end

  # Debounce flush for buffered messages
  def process_event({:debounce_flush, scope_key, debounce_ref}, state) do
    {:noreply, MessagePipeline.flush_debounce(scope_key, debounce_ref, state)}
  end

  # Run completion events for reaction updates and /new cleanup
  def process_event(%Event{type: :run_completed, meta: meta} = event, state) do
    {:noreply, handle_run_completed(event, meta, state)}
  end

  # Approval requests
  def process_event(%Event{type: :approval_requested, payload: payload}, state) do
    _ = Approval.send(state, payload)
    {:noreply, state}
  end

  def process_event(%Event{type: :approval_resolved}, state), do: {:noreply, state}

  def process_event({:discord_event, {:THREAD_CREATE, thread, _ws_state}}, state) do
    {:noreply, maybe_handle_thread_create(thread, state)}
  end

  def process_event({:discord_prepared_message, %InboundMessage{} = inbound}, state) do
    {:noreply, MessagePipeline.continue_message(state, inbound)}
  rescue
    error ->
      Logger.warning("discord inbound message handling failed: #{inspect(error.__struct__)}")
      {:noreply, state}
  end

  def process_event(_msg, state), do: {:noreply, state}

  # ============================================================================
  # Task Dispatch & Deferred Interaction Ack
  # ============================================================================

  defp defer_kind(interaction) do
    case Helpers.map_get(interaction, :type) do
      2 -> :command
      3 -> :component
      _ -> nil
    end
  end

  defp start_ack(state, interaction, ws, kind) do
    owner = self()
    ack = if kind == :command, do: %{type: 5, data: %{flags: 64}}, else: %{type: 6}

    case CoreTaskSupervisor.start_child(
           AsyncSupervisor,
           fn ->
             case Api.safe_interaction_response(interaction, ack) do
               result when result in [:ok, {:ok}] or elem(result, 0) == :ok ->
                 deferred = %{kind: kind, claim: :atomics.new(1, [])}

                 send(
                   owner,
                   {:discord_interaction_acked, Map.put(interaction, :lemon_deferred, deferred),
                    ws}
                 )

               _error ->
                 Registry.record_status("discord", {:error, :interaction_ack_failed})
                 Logger.warning("discord interaction acknowledgement failed; not handled")
             end
           end
         ) do
      {:ok, _pid} ->
        state

      {:error, _reason} ->
        Registry.record_status("discord", {:error, :event_failed})
        Logger.warning("discord interaction ack admission failed; not handled")
        state
    end
  end

  defp dispatch_next(%{task: nil} = state) do
    case :queue.out(state.queue) do
      {{:value, event}, queue} ->
        owner = self()
        data = state.data

        case CoreTaskSupervisor.async_nolink(
               AsyncSupervisor,
               fn ->
                 Process.put(:discord_transport, owner)
                 process_event(event, data)
               end
             ) do
          {:ok, task} ->
            %{state | task: task, queue: queue}

          {:error, _reason} ->
            Registry.record_status("discord", {:error, :event_failed})
            Logger.warning("discord event task admission failed; event will not be replayed")
            dispatch_next(%{state | queue: queue})
        end

      {:empty, _queue} ->
        state
    end
  end

  defp dispatch_next(state), do: state

  # ============================================================================
  # Run Completion & Thread Lifecycle Helpers
  # ============================================================================

  defp handle_run_completed(event, meta, state) do
    run_id = (meta || %{})[:run_id] || (meta || %{})["run_id"]
    session_key = (meta || %{})[:session_key] || (meta || %{})["session_key"]

    # Handle /new command completion
    state =
      case run_id && Map.get(state.pending_new, run_id) do
        %{session_key: sk, channel_id: channel_id, thread_id: thread_id} = pending ->
          _ = ChatStateStore.delete(sk)

          ok? = run_completed_ok?(event)

          msg0 =
            if ok?,
              do: "Started a new session.",
              else: "Started a new session (memory recording failed)."

          scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}

          msg =
            Formatting.started_new_session_message(state, scope, sk, pending[:project], msg0)

          _ = Api.send_channel_message(thread_id || channel_id, msg)

          topic = Bus.run_topic(run_id)
          _ = Helpers.subscription(:unsubscribe, topic)

          %{state | pending_new: Map.delete(state.pending_new, run_id)}

        _ ->
          state
      end

    # Handle reaction updates for regular runs.
    # Note: session_key may be nil in event.meta since the engine event doesn't always include it.
    # Fall back to finding the matching reaction_run by iterating tracked sessions.
    matched_sk =
      cond do
        is_binary(session_key) and Map.has_key?(state.reaction_runs, session_key) ->
          session_key

        # If session_key not in event meta, find first tracked reaction_run
        # (we receive this event because we subscribed to the session topic)
        map_size(state.reaction_runs) > 0 ->
          state.reaction_runs |> Map.keys() |> List.first()

        true ->
          nil
      end

    case matched_sk && Map.get(state.reaction_runs, matched_sk) do
      %{channel_id: channel_id, user_msg_id: user_msg_id} ->
        ok? = run_completed_ok?(event)
        reaction_emoji = if ok?, do: "✅", else: "❌"

        _ =
          Helpers.start_task(fn ->
            # Remove 👀 and add result reaction
            _ = Outbound.delete_own_reaction(channel_id, user_msg_id, "👀")
            _ = Outbound.create_reaction(channel_id, user_msg_id, reaction_emoji)
          end)

        topic = Bus.session_topic(matched_sk)
        _ = Helpers.subscription(:unsubscribe, topic)

        %{state | reaction_runs: Map.delete(state.reaction_runs, matched_sk)}

      _ ->
        state
    end
  end

  defp maybe_handle_thread_create(thread, state) do
    # Auto-join forum threads in allowed guilds so we can receive messages
    thread_id = Helpers.map_get(thread, :id) |> Helpers.parse_id()
    guild_id = Helpers.map_get(thread, :guild_id) |> Helpers.parse_id()

    # Check if this is in an allowed guild
    guild_allowed? =
      case state.allowed_guild_ids do
        nil -> true
        set -> is_integer(guild_id) and MapSet.member?(set, guild_id)
      end

    if guild_allowed? and is_integer(thread_id) do
      # Auto-join the thread so we receive MESSAGE_CREATE events in it
      _ =
        Helpers.start_task(fn ->
          _ = Thread.join(thread_id)
        end)
    end

    state
  end

  defp maybe_subscribe_exec_approvals do
    _ = Bus.subscribe("exec_approvals")
    :ok
  end

  defp run_completed_ok?(event) do
    case event.payload do
      %{completed: %{ok: ok}} when is_boolean(ok) -> ok
      %{ok: ok} when is_boolean(ok) -> ok
      _ -> true
    end
  end
end
