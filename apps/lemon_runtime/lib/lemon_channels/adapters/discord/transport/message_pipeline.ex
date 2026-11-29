defmodule LemonChannels.Adapters.Discord.Transport.MessagePipeline do
  @moduledoc """
  Inbound Discord message pipeline: admission, dedupe, async media preparation,
  debounce buffering, queue prefix parsing, resume selection, router submission,
  and reaction tracking.
  """

  require Logger

  alias LemonChannels.Adapters.Discord.{
    Approval,
    FileOperations,
    Inbound,
    Outbound,
    ThreadResolver,
    VoiceHandler
  }

  alias LemonChannels.Adapters.Discord.Transport.{
    Api,
    Formatting,
    Helpers,
    Persistence,
    Session
  }

  alias LemonChannels.Adapters.Telegram.Transport.ResumeSelection

  alias LemonChannels.{
    ImageDownload,
    PortableCommand,
    Registry,
    Runtime,
    SubmissionOutcome,
    UserPromptSurface
  }

  alias LemonCore.{Bus, ChatScope, InboundMessage, ResumeToken}

  def maybe_handle_message(message, state) do
    with true <- Session.not_self_message?(message, state),
         {:ok, inbound} <- Session.normalize_message_inbound(message, state),
         :ok <- Session.authorize_message(inbound, state),
         true <- Session.binding_allowed?(inbound, state),
         {:new, dedupe_ref} <- Persistence.check_dedupe(inbound, state) do
      inbound = Persistence.put_submission_dedupe_ref(inbound, dedupe_ref)

      if (inbound.meta[:attachments] || []) == [] do
        continue_message(state, inbound)
      else
        prepare_media(inbound)
        state
      end
    else
      {:unauthorized, inbound} ->
        Session.maybe_reply_pairing(inbound, state)
        state

      :seen ->
        Logger.debug("discord: dropping duplicate message")
        state

      {:error, :channel_unresolved} ->
        # Routing under a guessed key would split the thread's session.
        Registry.record_status("discord", {:error, :channel_unresolved})
        Logger.warning("discord message channel could not be resolved; message not routed")
        state

      _ ->
        state
    end
  rescue
    error ->
      Logger.warning("discord inbound message handling failed: #{inspect(error)}")
      state
  end

  def continue_message(state, inbound) do
    _ = Persistence.maybe_index_known_target(state, inbound)

    if UserPromptSurface.capture(inbound) == true,
      do: state,
      else: handle_inbound_message(state, inbound)
  end

  def flush_debounce(scope_key, debounce_ref, state) do
    {buffer, buffers} = Map.pop(state.buffers, scope_key)

    cond do
      buffer && buffer.debounce_ref == debounce_ref ->
        updated_state = submit_buffer(buffer, state)
        %{updated_state | buffers: buffers}

      buffer ->
        %{state | buffers: Map.put(state.buffers, scope_key, buffer)}

      true ->
        state
    end
  end

  def submit_inbound_now(state, inbound) do
    {_outcome, state} = submit_inbound_now_with_result(state, inbound)
    state
  end

  def submit_inbound_now_with_result(state, inbound) do
    {queue_override, inbound} = apply_queue_prefix(inbound)
    {dedupe_refs, inbound} = Persistence.pop_submission_dedupe_refs(inbound)

    channel_id = inbound.meta[:channel_id]
    thread_id = inbound.meta[:thread_id]
    user_msg_id = inbound.meta[:user_msg_id]

    # The message itself is the progress target. The reaction is added only
    # after the router accepts the run, so a rejected submission never looks
    # queued to the user.
    progress_msg_id =
      if is_integer(channel_id) and is_integer(user_msg_id), do: user_msg_id, else: nil

    scope =
      if is_integer(channel_id),
        do: %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id},
        else: nil

    session_key = Session.build_session_key(state, inbound, scope)

    # Model and thinking level come from the router (`PolicyStore` session and
    # chat rows), never from channel meta.
    meta =
      inbound.meta
      |> Map.put(:session_key, session_key)
      |> Map.put(:progress_msg_id, progress_msg_id)
      |> Map.put(:user_msg_id, user_msg_id)
      |> Map.put(:status_msg_id, nil)
      |> Map.put(:topic_id, thread_id)
      |> Helpers.maybe_put(:queue_mode, queue_override)

    meta =
      case meta[:resume] do
        %ResumeToken{engine: "lemon"} = resume -> Map.put(meta, :resume, resume)
        _ -> Map.delete(meta, :resume)
      end

    # Apply a native resume selected by /resume. Selections are keyed by the
    # sender's full session key, so one user's choice never resumes another
    # user's prompt in the same channel or thread. Stale vendor selections
    # remain stored for rollback, but never affect a native channel run. An
    # unreadable selection is kept and the submission rejected, never dropped.
    meta =
      if is_nil(meta[:resume]) do
        case Persistence.fetch_selected_resume(session_key) do
          {:ok, %ResumeToken{engine: "lemon"} = resume} ->
            _ = Persistence.delete_selected_resume(session_key)
            Map.put(meta, :resume, resume)

          {:ok, _none_or_vendor} ->
            meta

          {:error, _reason} ->
            Map.put(meta, :selected_resume_unavailable, true)
        end
      else
        meta
      end

    case ResumeSelection.extract_explicit_resume_and_strip(inbound.message.text) do
      {:unsupported, engine} ->
        _ =
          Api.send_channel_message(
            thread_id || channel_id,
            Formatting.unsupported_resume_message(engine)
          )

        {:handled, state}

      {%ResumeToken{engine: "lemon"} = explicit_resume, stripped_prompt} ->
        inbound =
          %{
            inbound
            | meta:
                if(is_nil(meta[:resume]), do: Map.put(meta, :resume, explicit_resume), else: meta),
              message: Map.put(inbound.message, :text, stripped_prompt)
          }

        finish_submission(state, inbound, dedupe_refs)

      {%ResumeToken{engine: engine}, _stripped_prompt} ->
        _ =
          Api.send_channel_message(
            thread_id || channel_id,
            Formatting.unsupported_resume_message(engine)
          )

        {:handled, state}

      {_explicit_resume, stripped_prompt} ->
        inbound = %{
          inbound
          | meta: meta,
            message: Map.put(inbound.message, :text, stripped_prompt)
        }

        finish_submission(state, inbound, dedupe_refs)
    end
  end

  # Transcription and image downloads run beside the serial event queue; the
  # prepared message comes back as its own event.
  defp prepare_media(inbound) do
    owner = Process.get(:discord_transport, self())

    case Helpers.start_task(fn ->
           {inbound, voice_errors} = VoiceHandler.transcribe(inbound)

           Enum.each(voice_errors, fn text ->
             Outbound.send_with_components(
               inbound.meta[:thread_id] || inbound.meta[:channel_id],
               text,
               [],
               []
             )
           end)

           send(owner, {:discord_prepared_message, Inbound.attach_images(inbound)})
         end) do
      {:ok, _pid} ->
        :ok

      {:error, _reason} ->
        Registry.record_status("discord", {:error, :event_failed})
        :ok
    end
  end

  defp handle_inbound_message(state, inbound) do
    text = inbound.message.text || ""

    # Auto-put attachments if enabled (before any other processing)
    _ =
      if FileOperations.should_auto_put?(state, inbound) do
        Helpers.start_task(fn -> FileOperations.handle_attachment_auto_put(state, inbound) end)
      end

    case Regex.run(~r/^\/(approve|deny)(?:\s+(.*))?$/s, String.trim(text)) do
      [_, command | rest] ->
        handle_approval_message(state, inbound, command, List.first(rest) || "")

      _ ->
        if Session.should_ignore_for_trigger?(state, inbound, text) do
          state
        else
          enqueue_buffer(state, inbound)
        end
    end
  end

  defp handle_approval_message(state, inbound, command, args) do
    meta = inbound.meta

    interaction =
      ThreadResolver.with_location(%{guild_id: meta[:guild_id]}, %{
        channel_id: meta[:channel_id],
        thread_id: meta[:thread_id]
      })

    context = %{
      surface: "discord",
      account_id: state.account_id,
      approval_authorize: Approval.text_authorizer(state, interaction)
    }

    {_, text} = PortableCommand.handle(command, args, context)
    _ = Outbound.send_with_components(meta[:thread_id] || meta[:channel_id], text, [], [])
    state
  end

  defp submit_buffer(buffer, state) do
    messages = Enum.reverse(buffer.messages)
    joined_text = messages |> Enum.map(& &1.text) |> Enum.join("\n\n")
    last = List.last(messages) || %{}

    inbound = %{
      buffer.inbound
      | message: Map.put(buffer.inbound.message || %{}, :text, joined_text)
    }

    inbound =
      if last[:reply_to_id],
        do: put_in(inbound, [Access.key(:message), :reply_to_id], last[:reply_to_id]),
        else: inbound

    submit_inbound_now(state, inbound)
  end

  defp enqueue_buffer(state, inbound) do
    scope_key = buffer_scope_key(inbound)
    existing = Map.get(state.buffers, scope_key)
    inbound = if existing, do: ImageDownload.merge(inbound, existing.inbound), else: inbound
    msg_entry = %{text: inbound.message.text || "", reply_to_id: inbound.message.reply_to_id}

    debounce_ref = make_ref()
    owner = Map.get(state, :transport_pid, self())
    Process.send_after(owner, {:debounce_flush, scope_key, debounce_ref}, state.debounce_ms)

    buffer =
      if existing do
        inbound = Persistence.merge_submission_dedupe_refs(inbound, existing.inbound)

        %{
          existing
          | messages: [msg_entry | existing.messages],
            debounce_ref: debounce_ref,
            inbound: inbound
        }
      else
        %{
          messages: [msg_entry],
          debounce_ref: debounce_ref,
          inbound: inbound
        }
      end

    %{state | buffers: Map.put(state.buffers, scope_key, buffer)}
  end

  defp buffer_scope_key(inbound) do
    channel_id = inbound.meta[:channel_id]
    thread_id = inbound.meta[:thread_id]

    session_key =
      inbound.meta[:session_key] || inbound.meta[:user_id] || get_in(inbound, [:sender, :id])

    {channel_id, thread_id, session_key}
  end

  defp finish_submission(state, inbound, dedupe_refs) do
    result =
      if inbound.meta[:selected_resume_unavailable],
        do: {:error, :resume_unavailable},
        else: route_to_router(state, inbound)

    case result do
      :ok ->
        {:ok, track_accepted_submission(state, inbound)}

      {:error, _} = error ->
        if SubmissionOutcome.retry_safe?(error),
          do: Persistence.forget_submission_dedupe(dedupe_refs)

        maybe_report_submission_failure(inbound, error)
        {error, state}
    end
  end

  defp track_accepted_submission(state, inbound) do
    meta = inbound.meta || %{}
    channel_id = meta[:channel_id]
    thread_id = meta[:thread_id]
    user_msg_id = meta[:user_msg_id]
    session_key = meta[:session_key]
    # Reactions address the message where it was posted: the thread, if any.
    message_channel_id = thread_id || channel_id

    reaction_added? =
      if is_integer(message_channel_id) and is_integer(user_msg_id) do
        match?({:ok, _}, Outbound.create_reaction(message_channel_id, user_msg_id, "👀"))
      else
        false
      end

    if reaction_added? and is_binary(session_key) do
      maybe_subscribe_to_session(session_key)

      reaction_run = %{
        channel_id: message_channel_id,
        thread_id: thread_id,
        user_msg_id: user_msg_id,
        session_key: session_key
      }

      %{state | reaction_runs: Map.put(state.reaction_runs, session_key, reaction_run)}
    else
      state
    end
  end

  defp maybe_report_submission_failure(inbound, error) do
    meta = inbound.meta || %{}

    if meta[:source] != :slash and is_integer(meta[:channel_id]) do
      _ =
        Outbound.send_with_components(
          meta[:channel_id],
          Formatting.submission_failure_message(error),
          [],
          []
        )
    end

    :ok
  end

  # Text-prefix forms of the portable queue commands. A bare prefix carries no
  # prompt and is left alone for the command surface to explain. Discord has no
  # `allow_queue_override` gate, matching its existing /redirect behavior.
  defp apply_queue_prefix(inbound) do
    case parse_queue_prefix(inbound.message && Map.get(inbound.message, :text)) do
      {queue_mode, rest} ->
        {queue_mode, %{inbound | message: Map.put(inbound.message, :text, rest)}}

      :none ->
        {nil, inbound}
    end
  end

  defp parse_queue_prefix(text) when is_binary(text) do
    trimmed = String.trim_leading(text)

    case Regex.run(~r/^(?:(!redirect)|\/(redirect|steer|queue|q))(?:\s+(.*))?$/is, trimmed) do
      [_, bang_redirect, slash_command, rest] ->
        case String.trim_leading(rest) do
          "" -> :none
          prompt -> {queue_mode_for_prefix(bang_redirect, slash_command), prompt}
        end

      _ ->
        :none
    end
  end

  defp parse_queue_prefix(_text), do: :none

  defp queue_mode_for_prefix(bang_redirect, _slash_command)
       when is_binary(bang_redirect) and bang_redirect != "",
       do: :redirect

  defp queue_mode_for_prefix(_bang_redirect, slash_command) do
    case String.downcase(slash_command || "") do
      "redirect" -> :redirect
      "steer" -> :steer
      command when command in ["queue", "q"] -> :followup
    end
  end

  defp route_to_router(state, %InboundMessage{} = inbound) do
    meta = inbound.meta || %{}
    channel_id = meta[:channel_id]
    thread_id = meta[:thread_id]

    typing = [
      target: {:discord, state.account_id, thread_id || channel_id},
      session_key: meta[:session_key],
      interval_ms: 8_000,
      send: fn -> Outbound.start_typing(thread_id || channel_id) end
    ]

    case Runtime.submit_inbound(inbound, typing: typing) do
      :ok ->
        :ok

      {:error, _} = error ->
        Logger.warning(
          "discord inbound routing failed: reason=#{SubmissionOutcome.log_label(error)}"
        )

        error
    end
  end

  defp maybe_subscribe_to_session(session_key) when is_binary(session_key) do
    topic = Bus.session_topic(session_key)
    _ = Helpers.subscription(:subscribe, topic)
  end
end
