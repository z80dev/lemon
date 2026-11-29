defmodule LemonChannels.Adapters.Discord.Transport.Commands do
  @moduledoc """
  Slash-command authorization, dispatch, and command handlers for
  `LemonChannels.Adapters.Discord.Transport`.
  """

  require Logger

  alias LemonAutomation.ChatCommands
  alias LemonChannels.Adapters.Discord.{Approval, FileOperations, TriggerMode}

  alias LemonChannels.Adapters.Discord.Transport.{
    Api,
    CommandArgs,
    Formatting,
    Helpers,
    MessagePipeline,
    Session,
    SessionControls
  }

  alias LemonChannels.{
    BindingResolver,
    CheckpointStatusMessage,
    CommandAuthority,
    MediaStatusMessage,
    PortableCommand,
    Runtime,
    SubmissionOutcome
  }

  alias LemonCore.ChatScope

  def handle_slash_command(interaction, state) do
    name = interaction |> Helpers.map_get(:data) |> Helpers.map_get(:name)
    inbound = Session.interaction_to_inbound(interaction, "/#{name || "unknown"}", state)

    cond do
      not (Session.allowed_inbound?(inbound, state) and Session.binding_allowed?(inbound, state)) ->
        Api.respond_ephemeral(
          interaction,
          "This command is not available in this Discord location."
        )

        state

      CommandAuthority.authorize(name, CommandAuthority.discord_admin?(interaction)) != :ok ->
        Api.respond_ephemeral(interaction, CommandAuthority.refusal_message())
        state

      true ->
        dispatch_slash_command(name, interaction, state)
    end
  end

  defp dispatch_slash_command(name, interaction, state) do
    case name do
      "lemon" ->
        handle_lemon_interaction(interaction, state)

      "session" ->
        SessionControls.handle_session_interaction(interaction, state)

      "model" ->
        SessionControls.handle_model_interaction(interaction, state)

      "thinking" ->
        SessionControls.handle_thinking_interaction(interaction, state)

      "reasoning" ->
        SessionControls.handle_thinking_interaction(interaction, state)

      "resume" ->
        SessionControls.handle_resume_interaction(interaction, state)

      "redirect" ->
        handle_redirect_interaction(interaction, state)

      "queue" ->
        handle_queue_interaction(interaction, state, :followup)

      "q" ->
        handle_queue_interaction(interaction, state, :followup)

      "steer" ->
        handle_queue_interaction(interaction, state, :steer)

      "cancel" ->
        handle_cancel_interaction(interaction, state)

      "stop" ->
        handle_cancel_interaction(interaction, state)

      "reset" ->
        SessionControls.handle_new_session(
          interaction,
          state,
          Helpers.option_value(interaction, "project")
        )

      command
      when command in ~w(status usage agents tasks compress commands help bg btw approve deny) ->
        handle_portable_interaction(interaction, state, command)

      "checkpoint" ->
        handle_checkpoint_interaction(interaction, state)

      "rollback" ->
        handle_rollback_interaction(interaction, state)

      "goal" ->
        handle_goal_interaction(interaction, state)

      "kanban" ->
        handle_kanban_interaction(interaction, state)

      "media" ->
        handle_media_interaction(interaction, state)

      "trigger" ->
        handle_trigger_interaction(interaction, state)

      "cwd" ->
        handle_cwd_interaction(interaction, state)

      "topic" ->
        handle_topic_interaction(interaction, state)

      "file" ->
        handle_file_interaction(interaction, state)

      _ ->
        Api.respond_ephemeral(interaction, "Unknown command")
        state
    end
  end

  # ============================================================================
  # /lemon, /redirect, /queue, /q, /steer Commands
  # ============================================================================

  defp handle_lemon_interaction(interaction, state) do
    prompt = Helpers.option_value(interaction, "prompt")

    if is_binary(prompt) and String.trim(prompt) != "" do
      inbound = Session.interaction_to_inbound(interaction, prompt, state)

      if Session.allowed_inbound?(inbound, state) and Session.binding_allowed?(inbound, state) do
        respond_to_submission(
          interaction,
          MessagePipeline.submit_inbound_now_with_result(state, inbound),
          "Queued"
        )
      else
        state
      end
    else
      Api.respond_ephemeral(interaction, "Prompt cannot be empty.")
      state
    end
  end

  defp handle_redirect_interaction(interaction, state) do
    correction = Helpers.option_value(interaction, "correction")

    if is_binary(correction) and String.trim(correction) != "" do
      inbound = Session.interaction_to_inbound(interaction, correction, state)
      inbound = %{inbound | meta: Map.put(inbound.meta, :queue_mode, :redirect)}

      if Session.allowed_inbound?(inbound, state) and Session.binding_allowed?(inbound, state) do
        respond_to_submission(
          interaction,
          MessagePipeline.submit_inbound_now_with_result(state, inbound),
          "Redirecting…"
        )
      else
        state
      end
    else
      Api.respond_ephemeral(interaction, "Correction cannot be empty.")
      state
    end
  end

  defp handle_queue_interaction(interaction, state, queue_mode)
       when queue_mode in [:followup, :steer] do
    prompt = Helpers.option_value(interaction, "prompt")

    if is_binary(prompt) and String.trim(prompt) != "" do
      response = if(queue_mode == :steer, do: "Steering…", else: "Queued as follow-up")

      inbound = Session.interaction_to_inbound(interaction, prompt, state)
      inbound = %{inbound | meta: Map.put(inbound.meta, :queue_mode, queue_mode)}

      if Session.allowed_inbound?(inbound, state) and Session.binding_allowed?(inbound, state) do
        respond_to_submission(
          interaction,
          MessagePipeline.submit_inbound_now_with_result(state, inbound),
          response
        )
      else
        state
      end
    else
      Api.respond_ephemeral(interaction, "Prompt cannot be empty.")
      state
    end
  end

  defp respond_to_submission(interaction, {outcome, state}, success_message) do
    message =
      if outcome == :ok, do: success_message, else: Formatting.submission_failure_message(outcome)

    _ = Api.respond_ephemeral(interaction, message)
    state
  end

  # ============================================================================
  # Portable Commands
  # ============================================================================

  defp handle_portable_interaction(interaction, state, command) do
    args =
      case command do
        "help" -> Helpers.option_value(interaction, "filter")
        "bg" -> Helpers.option_value(interaction, "prompt")
        "btw" -> Helpers.option_value(interaction, "question")
        name when name in ["approve", "deny"] -> Helpers.option_value(interaction, "id")
        _ -> ""
      end

    inbound = Session.interaction_to_inbound(interaction, "/#{command} #{args}", state)

    if Session.allowed_inbound?(inbound, state) and Session.binding_allowed?(inbound, state) do
      session_key = inbound.meta[:session_key]
      channel_id = inbound.meta[:channel_id]
      thread_id = inbound.meta[:thread_id]
      scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}

      context = %{
        surface: "discord",
        account_id: state.account_id,
        approval_authorize: Approval.text_authorizer(state, interaction),
        session_key: session_key,
        cwd: BindingResolver.resolve_cwd(scope)
      }

      run = fn ->
        case PortableCommand.handle(command, args, context) do
          {:ok, result} -> result
          {:error, message} -> message
        end
      end

      if command == "btw" do
        case Helpers.start_task(fn ->
               Api.respond_ephemeral(interaction, "Answering side question…")
               Api.send_followup(interaction, run.())
             end) do
          {:ok, _pid} ->
            :ok

          {:error, _reason} ->
            Api.respond_ephemeral(interaction, "Side question could not be started.")
        end
      else
        Api.respond_ephemeral(interaction, run.())
      end
    else
      Api.respond_ephemeral(
        interaction,
        "This command is not available in this Discord location."
      )
    end

    state
  end

  # ============================================================================
  # /cancel, /checkpoint, /rollback, /goal, /kanban, /media Commands
  # ============================================================================

  defp handle_cancel_interaction(interaction, state) do
    session_key = Session.interaction_session_key(interaction, state)

    case LemonRouter.active_run(session_key) do
      {:ok, run_id} ->
        case Runtime.cancel_by_run_id(run_id, :user_requested) do
          :ok ->
            _ = Api.respond_ephemeral(interaction, "Cancelling run...")

          {:error, _} = error ->
            Logger.warning("discord cancel failed: reason=#{SubmissionOutcome.log_label(error)}")

            _ =
              Api.respond_ephemeral(interaction, Formatting.cancellation_failure_message(error))
        end

      :none ->
        _ = Api.respond_ephemeral(interaction, "No active run to cancel.")

      {:error, reason} ->
        Logger.warning(
          "discord cancel unavailable: reason=#{SubmissionOutcome.log_label({:error, reason})}"
        )

        _ =
          Api.respond_ephemeral(interaction, "Cancel not available: the router is unavailable.")
    end

    state
  end

  defp handle_checkpoint_interaction(interaction, state) do
    Api.respond_ephemeral(
      interaction,
      CheckpointStatusMessage.handle(
        CommandArgs.checkpoint_interaction_args(interaction),
        checkpoint_opts(interaction, state)
      )
    )

    state
  end

  defp handle_rollback_interaction(interaction, state) do
    Api.respond_ephemeral(
      interaction,
      CheckpointStatusMessage.handle_rollback(
        CommandArgs.checkpoint_interaction_args(interaction),
        checkpoint_opts(interaction, state)
      )
    )

    state
  end

  defp checkpoint_opts(interaction, state) do
    scope = %ChatScope{
      transport: :discord,
      chat_id: Helpers.interaction_channel_id(interaction),
      topic_id: Helpers.interaction_thread_id(interaction)
    }

    session_key = Session.interaction_session_key(interaction, state)

    [
      agent_id: BindingResolver.resolve_agent_id(scope),
      session_key: session_key,
      sender_id: Helpers.interaction_user_id(interaction),
      checkpoint_owner: CheckpointStatusMessage.owner_for_session_key(session_key)
    ]
  end

  defp handle_goal_interaction(interaction, state) do
    session_key = Session.interaction_session_key(interaction, state)
    args = CommandArgs.goal_interaction_args(interaction)

    scope = %ChatScope{
      transport: :discord,
      chat_id: Helpers.interaction_channel_id(interaction),
      topic_id: Helpers.interaction_thread_id(interaction)
    }

    # Goal work runs later under this channel's channel-run authority; with no
    # peer kind the router applies the group approval floor. Judge ticks and
    # continuations run off this process and post their result as a follow-up.
    # A goal service that does not answer yields an outcome-unknown reply.
    text =
      ChatCommands.handle(:goal, args,
        session_key: session_key,
        agent_id: BindingResolver.resolve_agent_id(scope),
        workspace: BindingResolver.resolve_cwd(scope),
        channel_context: %{
          channel_id: "discord",
          peer_id: interaction |> Helpers.interaction_channel_id() |> Helpers.maybe_to_string()
        },
        meta: %{transport: "discord"},
        start_task: &Helpers.start_task/1,
        deliver: &Api.send_followup(interaction, &1)
      )

    Api.respond_ephemeral(interaction, text)
    state
  end

  defp handle_kanban_interaction(interaction, state) do
    args = CommandArgs.kanban_interaction_args(interaction)

    scope = %ChatScope{
      transport: :discord,
      chat_id: Helpers.interaction_channel_id(interaction),
      topic_id: Helpers.interaction_thread_id(interaction)
    }

    channel_id = interaction |> Helpers.interaction_channel_id() |> Helpers.maybe_to_string()

    # Discord interactions carry no operator attestation, so kanban changes are
    # refused here; reads stay scoped to this channel's own session principal.
    Api.respond_ephemeral(
      interaction,
      ChatCommands.handle(:kanban, args,
        agent_id: BindingResolver.resolve_agent_id(scope),
        session_key: Session.interaction_session_key(interaction, state),
        workspace: BindingResolver.resolve_cwd(scope),
        operator?: false,
        channel_context: %{channel_id: "discord", peer_id: channel_id},
        meta: %{
          "notificationSessionKey" => Session.interaction_session_key(interaction, state),
          transport: "discord"
        }
      )
    )

    state
  end

  defp handle_media_interaction(interaction, state) do
    args = CommandArgs.media_interaction_args(interaction)

    Api.respond_ephemeral(interaction, MediaStatusMessage.handle(args))

    state
  end

  # ============================================================================
  # /trigger, /cwd, /file, /topic Commands
  # ============================================================================

  defp handle_trigger_interaction(interaction, state) do
    channel_id = Helpers.interaction_channel_id(interaction)
    thread_id = Helpers.interaction_thread_id(interaction)
    account_id = state.account_id || "default"
    mode_arg = Helpers.option_value(interaction, "mode") || "status"
    scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}

    case mode_arg do
      "status" ->
        current = TriggerMode.resolve(account_id, channel_id, thread_id)
        Api.respond_ephemeral(interaction, Formatting.render_trigger_status(current))

      mode when mode in ~w(mentions all) ->
        :ok = TriggerMode.set(scope, account_id, String.to_existing_atom(mode))
        Api.respond_ephemeral(interaction, Formatting.render_trigger_set(mode, scope))

      "clear" ->
        if is_integer(thread_id) do
          :ok = TriggerMode.clear_topic(account_id, channel_id, thread_id)
          Api.respond_ephemeral(interaction, "Cleared thread trigger override.")
        else
          Api.respond_ephemeral(interaction, "No thread override to clear.")
        end

      _ ->
        Api.respond_ephemeral(interaction, "Usage: /trigger [mentions|all|clear|status]")
    end

    state
  end

  defp handle_cwd_interaction(interaction, state) do
    channel_id = Helpers.interaction_channel_id(interaction)
    thread_id = Helpers.interaction_thread_id(interaction)
    path_arg = Helpers.option_value(interaction, "path")
    scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}

    cond do
      is_nil(path_arg) or path_arg == "" ->
        Api.respond_ephemeral(interaction, Formatting.render_cwd_status(scope))

      String.downcase(path_arg) == "clear" ->
        had? = Session.scope_has_cwd_override?(scope)
        Session.clear_cwd_override(scope)
        Api.respond_ephemeral(interaction, Formatting.render_cwd_cleared(scope, had?))

      true ->
        case Session.maybe_select_project_for_scope(scope, path_arg) do
          {:ok, %{root: root}} ->
            Api.respond_ephemeral(interaction, Formatting.render_cwd_set(scope, root))

          {:error, msg} ->
            Api.respond_ephemeral(interaction, msg)

          _ ->
            Api.respond_ephemeral(interaction, "Usage: /cwd [project_id|path|clear]")
        end
    end

    state
  end

  defp handle_file_interaction(interaction, state) do
    sub = Helpers.subcommand(interaction)

    case sub do
      "put" ->
        handle_file_put_interaction(interaction, state)

      "get" ->
        handle_file_get_interaction(interaction, state)

      _ ->
        Api.respond_ephemeral(
          interaction,
          "Usage: /file put <attachment> [path] or /file get <path>"
        )
    end

    state
  end

  defp handle_file_put_interaction(interaction, state) do
    attachment = FileOperations.extract_resolved_attachment(interaction, "put", "attachment")
    dest_path = Helpers.nested_option_value(interaction, "put", "path")
    force = Helpers.nested_option_value(interaction, "put", "force") == true

    if is_nil(attachment) do
      Api.respond_ephemeral(interaction, "Please attach a file to upload.")
    else
      run_file_transfer(interaction, fn ->
        FileOperations.handle_file_put(state, interaction, attachment, dest_path, force)
      end)
    end
  end

  defp handle_file_get_interaction(interaction, state) do
    file_path = Helpers.nested_option_value(interaction, "get", "path")

    if is_nil(file_path) or file_path == "" do
      Api.respond_ephemeral(interaction, "Please specify a file path.")
    else
      run_file_transfer(interaction, fn ->
        FileOperations.handle_file_get(state, interaction, file_path)
      end)
    end
  end

  # Downloads, archives and uploads can take minutes; they run beside the
  # serial event queue so other chats and interactions keep moving.
  defp run_file_transfer(interaction, transfer) do
    case Helpers.start_task(fn ->
           {_status, msg} = transfer.()
           Api.respond_ephemeral(interaction, msg)
         end) do
      {:ok, _pid} ->
        :ok

      {:error, _reason} ->
        Api.respond_ephemeral(
          interaction,
          "Lemon is busy right now. Try the file transfer again."
        )
    end
  end

  defp handle_topic_interaction(interaction, state) do
    topic_name = Helpers.option_value(interaction, "name")
    initial_msg = Helpers.option_value(interaction, "message") || "Thread started."
    channel_id = interaction |> Helpers.map_get(:channel_id) |> Helpers.parse_id()

    if not is_binary(topic_name) or String.trim(topic_name) == "" do
      Api.respond_ephemeral(interaction, "Thread name cannot be empty.")
      state
    else
      Api.respond_ephemeral(interaction, "Creating thread...")

      # Thread creation is platform I/O: run it beside the serial event queue.
      _ =
        Helpers.start_task(fn ->
          # Try forum post first, fall back to regular thread
          case Api.create_thread_or_forum_post(channel_id, topic_name, initial_msg) do
            {:ok, thread} ->
              thread_id = Helpers.map_get(thread, :id)
              Api.send_followup(interaction, "Created: <##{thread_id}>")

            {:error, reason} ->
              Logger.warning("Discord thread creation failed: #{inspect(reason)}")

              Api.send_followup(
                interaction,
                "Failed to create thread. Check that the bot can create threads in this channel, then try again."
              )
          end
        end)

      state
    end
  end
end
