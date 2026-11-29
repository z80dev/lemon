defmodule LemonChannels.ChannelAdmissionFailClosedTest do
  # Swaps the default Store's backend, so it cannot run beside other tests.
  use ExUnit.Case, async: false

  alias LemonChannels.Adapters.Discord.Transport
  alias LemonChannels.Adapters.Discord.TriggerMode, as: DiscordTriggerMode

  alias LemonChannels.Adapters.Telegram.Transport.{
    ChatPreferences,
    InboundActions,
    ResumeSelection
  }

  alias LemonChannels.Telegram.StateStore
  alias LemonChannels.Telegram.TriggerMode, as: TelegramTriggerMode
  alias LemonCore.{ChatScope, ResumeToken}
  alias LemonCore.Dedupe.Ets
  alias LemonRuntime.DB

  @bot_user_id 1_476_753_643_834_183_690
  @channel_id 1_475_727_417_372_049_419
  @gateway_config_key :gateway_test_config

  defp with_table_unavailable(table, fun) when is_binary(table) and is_function(fun, 0) do
    backup = "#{table}_fault_bak"
    :ok = DB.exec("ALTER TABLE #{table} RENAME TO #{backup}", [])

    try do
      fun.()
    after
      _ = DB.exec("ALTER TABLE #{backup} RENAME TO #{table}", [])
    end
  end

  defp put_discord_selected_resume(key, %ResumeToken{} = token) do
    now = System.system_time(:millisecond)

    json =
      DB.encode_json!(%{
        "__type__" => "resume_token",
        "engine" => token.engine,
        "value" => token.value
      })

    DB.exec(
      """
      INSERT INTO channel_selected_resumes (channel, scope_key, resume_json, updated_at_ms)
      VALUES ('discord', ?1, ?2, ?3)
      ON CONFLICT(channel, scope_key) DO UPDATE SET
        resume_json = excluded.resume_json,
        updated_at_ms = excluded.updated_at_ms
      """,
      [key, json, now]
    )
  end

  defp get_discord_selected_resume(key) do
    case DB.query_one(
           "SELECT resume_json FROM channel_selected_resumes WHERE channel = 'discord' AND scope_key = ?1",
           [key]
         ) do
      {:ok, [json]} ->
        {:ok, %{"engine" => engine, "value" => value}} = DB.decode_json(json)
        {:ok, %ResumeToken{engine: engine, value: value}}

      {:ok, nil} ->
        {:ok, nil}
    end
  end

  defp delete_discord_selected_resume(key) do
    DB.exec(
      "DELETE FROM channel_selected_resumes WHERE channel = 'discord' AND scope_key = ?1",
      [key]
    )
  end

  defmodule FakeRouter do
    def submit(run_request) do
      send(:persistent_term.get({__MODULE__, :test_pid}), {:submit_run, run_request})
      {:ok, "run_fail_closed_#{System.unique_integer([:positive])}"}
    end

    def abort_run(_run_id, _reason), do: :ok
    def keep_run_alive(_run_id, _decision), do: :ok
  end

  defmodule FakeDiscordApi do
    def create(channel_id, params) do
      send(self(), {:discord_create, channel_id, params})
      {:ok, %{id: 4444}}
    end

    def edit(_channel_id, message_id, _params), do: {:ok, %{id: message_id}}
    def delete(_channel_id, _message_id), do: {:ok, %{}}
    def react(_channel_id, _message_id, _emoji), do: {:ok}
    def unreact(_channel_id, _message_id, _emoji), do: {:ok}
    def start_typing(_channel_id), do: {:ok}
  end

  defmodule FakeTelegramApi do
    def set_message_reaction(_token, _chat_id, _message_id, _emoji, _opts),
      do: {:ok, %{"ok" => true}}

    def send_chat_action(_token, _chat_id, _thread_id, _action), do: {:ok, %{"ok" => true}}
  end

  setup do
    start_supervised!({Task.Supervisor, name: LemonChannels.Adapters.Discord.AsyncSupervisor})

    previous_bridge = LemonRouter.TestHelper.snapshot()
    previous_gateway = Application.get_env(:lemon_core, @gateway_config_key)
    previous_test_mode = Application.get_env(:lemon_core, :config_test_mode)

    :persistent_term.put({FakeRouter, :test_pid}, self())
    :ok = LemonRouter.TestHelper.configure(router: FakeRouter, run_orchestrator: FakeRouter)
    Application.put_env(:lemon_core, :config_test_mode, true)

    Application.put_env(:lemon_core, @gateway_config_key, %{
      enable_discord: true,
      discord: %{api_mod: FakeDiscordApi}
    })

    :ok = Ets.init(:lemon_channels_discord_dedupe)
    _ = :ets.delete_all_objects(:lemon_channels_discord_dedupe)

    on_exit(fn ->
      :persistent_term.erase({FakeRouter, :test_pid})
      LemonRouter.TestHelper.restore(previous_bridge)
      restore_env(:lemon_core, @gateway_config_key, previous_gateway)
      restore_env(:lemon_core, :config_test_mode, previous_test_mode)
    end)

    :ok
  end

  describe "Discord persistent ingress dedupe" do
    test "a replay whose receipt cannot be read is never submitted or overwritten" do
      before = discord_receipts()
      message = discord_message(unique_id(), "<@#{@bot_user_id}> exactly once")
      state = submit_and_flush(message)
      assert_receive {:submit_run, _run_request}

      receipts = discord_receipts()
      assert map_size(receipts) == map_size(before) + 1

      # The in-memory dedupe state is lost (restart) and the persistent read fails.
      _ = :ets.delete_all_objects(:lemon_channels_discord_dedupe)

      replayed =
        with_table_unavailable("discord_dedupe", fn ->
          assert {:noreply, next} =
                   Transport.process_event(
                     {:discord_event, {:MESSAGE_CREATE, message, nil}},
                     state
                   )

          next
        end)

      assert replayed.buffers == %{}
      refute_receive {:submit_run, _}, 100
      assert discord_receipts() == receipts
    end
  end

  describe "Discord selected resume" do
    test "an unreadable selection rejects the submission and stays stored" do
      # Selections are keyed by the sender's full session key.
      key =
        LemonCore.SessionKey.channel_peer(%{
          agent_id: "default",
          channel_id: "discord",
          account_id: "default",
          peer_kind: :group,
          peer_id: Integer.to_string(@channel_id),
          thread_id: nil,
          sub_id: "1476753643834183691"
        })

      selection = %ResumeToken{engine: "lemon", value: "selected-#{unique_id()}"}
      :ok = put_discord_selected_resume(key, selection)
      on_exit(fn -> delete_discord_selected_resume(key) end)

      with_table_unavailable("channel_selected_resumes", fn ->
        _state = submit_and_flush(discord_message(unique_id(), "<@#{@bot_user_id}> continue"))
      end)

      refute_receive {:submit_run, _}, 100
      assert get_discord_selected_resume(key) == {:ok, selection}

      # Once readable, the next message resumes the selected session.
      _state = submit_and_flush(discord_message(unique_id(), "<@#{@bot_user_id}> continue"))
      assert_receive {:submit_run, run_request}
      assert run_request.meta.resume == selection
    end
  end

  describe "Discord trigger policy" do
    test "an unreadable thread override never falls through to the channel's all mode" do
      thread_id = 1_505_676_123_466_502_334 + System.unique_integer([:positive])
      channel_scope = %ChatScope{transport: :discord, chat_id: @channel_id, topic_id: nil}
      thread_scope = %ChatScope{transport: :discord, chat_id: @channel_id, topic_id: thread_id}
      :ok = DiscordTriggerMode.set(channel_scope, "default", :all)
      :ok = DiscordTriggerMode.set(thread_scope, "default", :mentions)

      on_exit(fn ->
        DB.exec(
          "DELETE FROM channel_trigger_modes WHERE channel = 'discord' AND scope_kind = 'chat' AND scope_key = ?1",
          ["default:#{@channel_id}"]
        )

        DiscordTriggerMode.clear_topic("default", @channel_id, thread_id)
      end)

      with_table_unavailable("channel_trigger_modes", fn ->
        assert %{mode: :mentions} = DiscordTriggerMode.resolve("default", @channel_id, thread_id)

        message =
          discord_message(unique_id(), "unaddressed chatter")
          |> Map.put("channel_id", Integer.to_string(thread_id))

        :ok =
          LemonChannels.Adapters.Discord.ThreadResolver.observe_event(:THREAD_CREATE, %{
            id: thread_id,
            parent_id: @channel_id,
            type: 11
          })

        assert {:noreply, state} =
                 Transport.process_event(
                   {:discord_event, {:MESSAGE_CREATE, message, nil}},
                   discord_state()
                 )

        assert state.buffers == %{}
      end)
    end
  end

  describe "Telegram selected resume" do
    test "an unreadable selection rejects the submission and stays stored" do
      chat_id = 777_000 + System.unique_integer([:positive])
      key = {"default", chat_id, nil}
      selection = %ResumeToken{engine: "lemon", value: "selected-#{chat_id}"}
      :ok = StateStore.put_selected_resume(key, selection)
      on_exit(fn -> StateStore.delete_selected_resume(key) end)

      with_table_unavailable("channel_selected_resumes", fn ->
        submit_telegram(chat_id, "keep going")
      end)

      refute_receive {:submit_run, _}, 100
      assert_receive {:telegram_failure, text}
      assert text =~ "couldn't queue"
      assert StateStore.fetch_selected_resume(key) == {:ok, selection}

      submit_telegram(chat_id, "keep going")
      assert_receive {:submit_run, run_request}
      assert run_request.meta.resume == selection
    end
  end

  describe "Telegram trigger policy" do
    test "an unreadable topic override never falls through to the chat's all mode" do
      chat_id = -1_000_000 - System.unique_integer([:positive])
      topic_id = 42

      :ok =
        TelegramTriggerMode.set(
          %ChatScope{transport: :telegram, chat_id: chat_id},
          "default",
          :all
        )

      :ok =
        TelegramTriggerMode.set(
          %ChatScope{transport: :telegram, chat_id: chat_id, topic_id: topic_id},
          "default",
          :mentions
        )

      on_exit(fn ->
        DB.exec(
          "DELETE FROM channel_trigger_modes WHERE channel = 'telegram' AND scope_kind = 'chat' AND scope_key = ?1",
          ["default:#{chat_id}"]
        )

        TelegramTriggerMode.clear_topic("default", chat_id, topic_id)
      end)

      with_table_unavailable("channel_trigger_modes", fn ->
        assert %{mode: :mentions} = TelegramTriggerMode.resolve("default", chat_id, topic_id)

        inbound = %{
          peer: %{
            kind: :group,
            id: Integer.to_string(chat_id),
            thread_id: Integer.to_string(topic_id)
          },
          raw: %{"message" => %{"text" => "unaddressed chatter", "message_thread_id" => topic_id}},
          message: %{text: "unaddressed chatter"},
          meta: %{chat_id: chat_id, topic_id: topic_id}
        }

        state = %{account_id: "default", bot_username: "lemon_bot", bot_id: 99}
        callbacks = %{extract_chat_ids: fn _ -> {chat_id, topic_id} end}

        assert ChatPreferences.should_ignore_for_trigger?(
                 state,
                 inbound,
                 "unaddressed chatter",
                 callbacks
               )
      end)
    end
  end

  # -- Discord helpers ----------------------------------------------------------

  defp submit_and_flush(message) do
    assert {:noreply, routed} =
             Transport.process_event(
               {:discord_event, {:MESSAGE_CREATE, message, nil}},
               discord_state()
             )

    case Map.to_list(routed.buffers) do
      [{scope_key, buffer}] ->
        assert {:noreply, flushed} =
                 Transport.process_event(
                   {:debounce_flush, scope_key, buffer.debounce_ref},
                   routed
                 )

        flushed

      [] ->
        routed
    end
  end

  defp discord_receipts do
    {:ok, rows} = DB.query_all("SELECT dedupe_key, expires_at_ms FROM discord_dedupe", [])
    Map.new(rows, fn [k, v] -> {k, v} end)
  end

  defp discord_state do
    %{
      account_id: "default",
      bot_user_id: @bot_user_id,
      allowed_guild_ids: nil,
      allowed_channel_ids: nil,
      deny_unbound_channels: false,
      model_pickers: %{},
      buffers: %{},
      reaction_runs: %{},
      pending_new: %{},
      debounce_ms: 10_000,
      dedupe_ttl_ms: 600_000,
      files: %{}
    }
  end

  # A Nostrum %Message{} has no channel object; the gateway fed the cache.
  defp discord_message(id, content) do
    :ok = LemonChannels.Adapters.Discord.ThreadResolver.observe(%{id: @channel_id, type: 0})

    %{
      "id" => id,
      "channel_id" => Integer.to_string(@channel_id),
      "guild_id" => "1475727416549969980",
      "content" => content,
      "author" => %{"id" => "1476753643834183691", "bot" => false}
    }
  end

  defp unique_id,
    do: Integer.to_string(1_503_803_470_493_400_000 + System.unique_integer([:positive]))

  # -- Telegram helpers ---------------------------------------------------------

  defp submit_telegram(chat_id, text) do
    parent = self()
    msg_id = System.unique_integer([:positive])

    inbound = %LemonCore.InboundMessage{
      channel_id: "telegram",
      account_id: "default",
      peer: %{kind: :dm, id: Integer.to_string(chat_id), thread_id: nil},
      sender: %{id: Integer.to_string(chat_id), username: "operator", display_name: "Operator"},
      message: %{id: Integer.to_string(msg_id), text: text, timestamp: nil, reply_to_id: nil},
      raw: %{},
      meta: %{chat_id: chat_id, user_msg_id: msg_id}
    }

    inbound = ResumeSelection.maybe_apply_selected_resume("default", inbound, text)

    callbacks = %{
      extract_explicit_resume_and_strip: &ResumeSelection.extract_explicit_resume_and_strip/1,
      extract_message_ids: fn _ -> {chat_id, nil, msg_id} end,
      current_thread_generation: fn _state, _chat_id, _thread_id -> 0 end,
      maybe_index_telegram_msg_session: fn _state, _scope, _session_key, _ids -> :ok end,
      maybe_subscribe_to_session: fn _session_key -> :ok end,
      resolve_session_key: fn _state, _inbound, _scope, _meta ->
        {"agent:default:telegram:default:dm:#{chat_id}", false}
      end,
      send_submission_failure: fn _state, _chat_id, _thread_id, _msg_id, failure ->
        send(parent, {:telegram_failure, failure})
      end,
      send_system_message: fn _state, _chat_id, _thread_id, _msg_id, message ->
        send(parent, {:telegram_system, message})
      end
    }

    state = %{account_id: "default", api_mod: FakeTelegramApi, token: "token", reaction_runs: %{}}
    InboundActions.execute_inbound_message(state, inbound, callbacks)
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)
end
