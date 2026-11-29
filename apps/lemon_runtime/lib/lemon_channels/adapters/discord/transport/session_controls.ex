defmodule LemonChannels.Adapters.Discord.Transport.SessionControls do
  @moduledoc """
  Session, model, thinking, and resume interaction handlers for
  `LemonChannels.Adapters.Discord.Transport`.
  """

  alias LemonChannels.Adapters.Discord.{ModelCatalog, ModelPicker, ModelPolicyAdapter}

  alias LemonChannels.Adapters.Discord.Transport.{
    Api,
    Formatting,
    Helpers,
    Persistence,
    Session
  }

  alias LemonChannels.Adapters.Telegram.Transport.{MemoryReflection, ResumeSelection}
  alias LemonChannels.BindingResolver
  alias LemonCore.{ChatScope, ChatStateStore, InboundMessage, ResumeToken}

  def handle_session_interaction(interaction, state) do
    sub = Helpers.subcommand(interaction)

    case sub do
      "new" ->
        project_selector = Helpers.nested_option_value(interaction, "new", "project")
        handle_new_session(interaction, state, project_selector)

      "info" ->
        session_key = Session.interaction_session_key(interaction, state)
        channel_id = Helpers.interaction_channel_id(interaction)
        thread_id = Helpers.interaction_thread_id(interaction)
        scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}

        {model_hint, model_scope} =
          Formatting.resolve_model_hint(state, session_key, channel_id, thread_id)

        {thinking_hint, thinking_scope} =
          Formatting.resolve_thinking_hint(state, channel_id, thread_id)

        model_line = Formatting.format_model_line(model_hint, model_scope)
        thinking_line = ModelPolicyAdapter.format_thinking_line(thinking_hint, thinking_scope)
        cwd_line = Formatting.resolve_cwd_display(scope)

        info =
          [
            "**Session Info**",
            "Session: `#{session_key}`",
            "Model: #{model_line}",
            "Thinking: #{thinking_line}",
            "CWD: #{cwd_line}",
            "Account: #{state.account_id || "default"}"
          ]
          |> Enum.join("\n")

        _ = Api.respond_ephemeral(interaction, info)
        state

      _ ->
        _ = Api.respond_ephemeral(interaction, "Unknown /session subcommand")
        state
    end
  end

  def handle_new_session(interaction, state, project_selector) do
    channel_id = Helpers.interaction_channel_id(interaction)
    thread_id = Helpers.interaction_thread_id(interaction)
    user_id = Helpers.interaction_user_id(interaction)
    guild_id = interaction |> Helpers.map_get(:guild_id) |> Helpers.parse_id()
    peer_kind = if is_integer(guild_id), do: :group, else: :dm

    scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}
    agent_id = BindingResolver.resolve_agent_id(scope)

    session_key =
      Session.session_key_for(
        agent_id,
        state.account_id,
        peer_kind,
        channel_id,
        user_id,
        thread_id,
        guild_id
      )

    # Handle project selection
    project_result =
      case Helpers.normalize_blank(project_selector) do
        nil -> :noop
        sel -> Session.maybe_select_project_for_scope(scope, sel)
      end

    case project_result do
      {:error, msg} ->
        _ = Api.respond_ephemeral(interaction, msg)

      _ ->
        # Fire-and-forget memory reflection before clearing the session
        _ =
          spawn_memory_reflection_before_new(
            state,
            scope,
            session_key,
            interaction,
            channel_id,
            thread_id,
            user_id,
            peer_kind,
            agent_id
          )

        # Clear state
        _ = ChatStateStore.delete(session_key)
        _ = Persistence.delete_selected_resume(session_key)
        _ = ModelPolicyAdapter.delete_session_model_override(session_key)

        project = Session.extract_project_info(project_result)

        msg =
          Formatting.started_new_session_message(
            state,
            scope,
            session_key,
            project,
            "Started a new session."
          )

        _ = Api.respond_ephemeral(interaction, msg)
    end

    state
  end

  def handle_model_interaction(interaction, state) do
    channel_id = Helpers.interaction_channel_id(interaction)
    thread_id = Helpers.interaction_thread_id(interaction)
    user_id = Helpers.interaction_user_id(interaction)
    guild_id = interaction |> Helpers.map_get(:guild_id) |> Helpers.parse_id()
    peer_kind = if is_integer(guild_id), do: :group, else: :dm

    session_key =
      Session.session_key_for(
        BindingResolver.resolve_agent_id(%ChatScope{
          transport: :discord,
          chat_id: channel_id,
          topic_id: thread_id
        }),
        state.account_id,
        peer_kind,
        channel_id,
        user_id,
        thread_id,
        guild_id
      )

    current_session_model = ModelPolicyAdapter.session_model_override(session_key)

    current_future_model =
      ModelPolicyAdapter.default_model_preference(state.account_id, channel_id, thread_id)

    providers = ModelCatalog.available_model_providers()

    if providers == [] do
      Api.respond_ephemeral(interaction, "No models available.")
    else
      text = Formatting.render_model_picker_text(current_session_model, current_future_model)
      components = ModelPicker.model_provider_components(providers, 0)

      Api.respond_with_components(interaction, text, components, ephemeral: true)
    end

    state
  end

  def handle_model_component(interaction, state, custom_id, values) do
    channel_id = Helpers.interaction_channel_id(interaction)
    thread_id = Helpers.interaction_thread_id(interaction)
    user_id = Helpers.interaction_user_id(interaction)
    guild_id = interaction |> Helpers.map_get(:guild_id) |> Helpers.parse_id()
    peer_kind = if is_integer(guild_id), do: :group, else: :dm

    session_key =
      Session.session_key_for(
        BindingResolver.resolve_agent_id(%ChatScope{
          transport: :discord,
          chat_id: channel_id,
          topic_id: thread_id
        }),
        state.account_id,
        peer_kind,
        channel_id,
        user_id,
        thread_id,
        guild_id
      )

    case ModelPicker.parse_model_callback(custom_id, values) do
      {:select_provider, provider} ->
        models = ModelCatalog.models_for_provider(provider)

        if models == [] do
          Api.update_interaction(
            interaction,
            "No models available for #{provider}.",
            ModelPicker.model_provider_components(ModelCatalog.available_model_providers(), 0)
          )
        else
          Api.update_interaction(
            interaction,
            "Provider: **#{provider}**\nChoose a model:",
            ModelPicker.model_list_components(provider, models, 0)
          )
        end

      {:providers, page} ->
        providers = ModelCatalog.available_model_providers()

        current_future_model =
          ModelPolicyAdapter.default_model_preference(state.account_id, channel_id, thread_id)

        text = Formatting.render_model_picker_text(nil, current_future_model)

        Api.update_interaction(
          interaction,
          text,
          ModelPicker.model_provider_components(providers, page)
        )

      {:provider, provider, page} ->
        models = ModelCatalog.models_for_provider(provider)

        Api.update_interaction(
          interaction,
          "Provider: **#{provider}**\nChoose a model:",
          ModelPicker.model_list_components(provider, models, page)
        )

      {:choose, provider, index} ->
        case ModelCatalog.model_at_index(provider, index) do
          nil ->
            Api.acknowledge_interaction(interaction)

          model ->
            Api.update_interaction(
              interaction,
              "Selected: **#{ModelCatalog.model_label(model)}**\nApply to:",
              ModelPicker.model_scope_components(provider, index)
            )
        end

      {:set, scope_type, provider, index} ->
        case ModelCatalog.model_at_index(provider, index) do
          nil ->
            Api.acknowledge_interaction(interaction)

          model ->
            model_value = ModelCatalog.model_spec(model)
            _ = ModelPolicyAdapter.put_session_model_override(session_key, model_value)

            if scope_type == :future do
              _ =
                ModelPolicyAdapter.put_default_model_preference(
                  state.account_id,
                  channel_id,
                  thread_id,
                  model_value
                )
            end

            text =
              if scope_type == :future,
                do:
                  "Default model set to **#{ModelCatalog.model_label(model)}** for all future sessions.",
                else: "Model set to **#{ModelCatalog.model_label(model)}** for this session."

            Api.update_interaction(interaction, text, [])
        end

      :close ->
        Api.update_interaction(interaction, "Model picker closed.", [])

      _ ->
        Api.acknowledge_interaction(interaction)
    end

    state
  end

  def handle_thinking_interaction(interaction, state) do
    channel_id = Helpers.interaction_channel_id(interaction)
    thread_id = Helpers.interaction_thread_id(interaction)
    account_id = state.account_id || "default"
    level_arg = Helpers.option_value(interaction, "level") || "status"
    scope = %ChatScope{transport: :discord, chat_id: channel_id, topic_id: thread_id}

    case Formatting.normalize_thinking_arg(level_arg) do
      :status ->
        Api.respond_ephemeral(interaction, Formatting.render_thinking_status(state, scope))

      :clear ->
        had? =
          ModelPolicyAdapter.clear_default_thinking_preference(account_id, channel_id, thread_id)

        Api.respond_ephemeral(interaction, Formatting.render_thinking_cleared(scope, had?))

      {:set, level} ->
        :ok =
          ModelPolicyAdapter.put_default_thinking_preference(
            account_id,
            channel_id,
            thread_id,
            level
          )

        Api.respond_ephemeral(interaction, Formatting.render_thinking_set(scope, level))

      :invalid ->
        Api.respond_ephemeral(interaction, Formatting.thinking_usage())
    end

    state
  end

  def handle_resume_interaction(interaction, state) do
    selector = Helpers.option_value(interaction, "selector")
    session_key = Session.interaction_session_key(interaction, state)

    sessions = ResumeSelection.list_recent_sessions(session_key, limit: 20)

    if is_nil(selector) or selector == "" do
      # List recent sessions
      if sessions == [] do
        Api.respond_ephemeral(interaction, "No recent sessions found.")
      else
        lines =
          sessions
          |> Enum.with_index(1)
          |> Enum.map(fn {session, idx} ->
            ref = ResumeSelection.format_session_ref(session.resume)
            "#{idx}. #{ref}"
          end)

        text = ["**Recent sessions:**", "" | lines] |> Enum.join("\n")
        Api.respond_ephemeral(interaction, text <> "\n\nUse `/resume <number>` to switch.")
      end
    else
      # Try to select a session
      case Integer.parse(String.trim(selector)) do
        {n, _} when n >= 1 and n <= length(sessions) ->
          case Enum.at(sessions, n - 1).resume do
            %ResumeToken{engine: "lemon"} = resume ->
              _ = Persistence.put_selected_resume(session_key, resume)

              Api.respond_ephemeral(
                interaction,
                "Switched to session: #{ResumeSelection.format_session_ref(resume)}\nNext message will resume this session."
              )

            %ResumeToken{engine: engine} ->
              Api.respond_ephemeral(interaction, Formatting.unsupported_resume_message(engine))

            _ ->
              Api.respond_ephemeral(
                interaction,
                "Invalid selector. Use a number (1-#{length(sessions)})."
              )
          end

        _ ->
          case ResumeSelection.extract_explicit_resume_and_strip(selector) do
            {:unsupported, engine} ->
              Api.respond_ephemeral(interaction, Formatting.unsupported_resume_message(engine))

            _ ->
              case ResumeSelection.resolve_resume_selector(selector, sessions) do
                %ResumeToken{engine: "lemon"} = resume ->
                  _ = Persistence.put_selected_resume(session_key, resume)

                  Api.respond_ephemeral(
                    interaction,
                    "Switched to session: #{ResumeSelection.format_session_ref(resume)}"
                  )

                _ ->
                  Api.respond_ephemeral(
                    interaction,
                    "Invalid selector. Use a number (1-#{length(sessions)})."
                  )
              end
          end
      end
    end

    state
  end

  defp spawn_memory_reflection_before_new(
         state,
         scope,
         session_key,
         interaction,
         channel_id,
         thread_id,
         _user_id,
         peer_kind,
         agent_id
       ) do
    inbound = %InboundMessage{
      channel_id: "discord",
      account_id: state.account_id,
      peer: %{
        kind: peer_kind,
        id: Integer.to_string(channel_id),
        thread_id: Helpers.maybe_to_string(thread_id)
      },
      sender: %{
        id: Helpers.maybe_to_string(Helpers.interaction_user_id(interaction)),
        username: nil,
        display_name: nil
      },
      message: %{id: nil, text: nil, timestamp: System.system_time(:second), reply_to_id: nil},
      raw: interaction,
      meta: %{
        session_key: session_key,
        agent_id: agent_id,
        channel_id: channel_id,
        thread_id: thread_id
      }
    }

    Helpers.start_task(fn ->
      MemoryReflection.submit_before_new(
        state,
        inbound,
        scope,
        session_key,
        channel_id,
        thread_id,
        nil,
        %{
          maybe_subscribe_to_run: fn _run_id -> :ok end,
          current_thread_generation: fn _state, _chat_id, _thread_id -> 0 end
        }
      )
    end)
  end
end
