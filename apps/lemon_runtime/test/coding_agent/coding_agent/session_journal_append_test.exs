defmodule CodingAgent.SessionJournalAppendTest do
  use ExUnit.Case, async: false

  alias CodingAgent.SessionManager, as: Journal

  @moduletag :tmp_dir

  test "stopped navigation checkpoints the path and invalidates a pre-admission snapshot", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "stopped.jsonl")
    File.cp!(Path.join(__DIR__, "fixtures/journal_header_only.jsonl"), path)
    assert {:ok, before} = Journal.load_from_file(path)
    assert Journal.current_snapshot?(before, path)
    bytes = File.read!(path)
    inode = File.stat!(path).inode

    stopped = Journal.set_leaf_id(before, nil)

    assert stopped.append_device == nil
    assert File.stat!(path).inode == inode
    assert String.starts_with?(File.read!(path), bytes)
    refute Journal.current_snapshot?(before, path)
    assert {:ok, restored} = Journal.load_from_file(path)
    assert restored.leaf_id == nil

    assert {:ok, options} =
             CodingAgent.Session.validate_execution_options(
               cwd: dir,
               session_file: path,
               loaded_session: before
             )

    assert options[:loaded_session].leaf_id == nil
  end

  test "resuming parses the journal once across validation and initialization", %{tmp_dir: dir} do
    path = Path.join(dir, "resume.jsonl")
    assert :ok = Journal.save_to_file(path, Journal.new(dir))
    parent = self()

    worker =
      spawn(fn ->
        receive do
          :resume ->
            result =
              CodingAgent.Session.start_link(
                cwd: dir,
                session_file: path,
                model: LemonAgent.Test.Mocks.mock_model(),
                stream_fn:
                  LemonAgent.Test.Mocks.mock_stream_fn_single(
                    LemonAgent.Test.Mocks.assistant_message("ack")
                  ),
                system_prompt: "journal regression",
                mcp_tools: [],
                extension_inventory: {[], []}
              )

            send(parent, {:resumed, result})

            receive do
              :stop ->
                case result do
                  {:ok, session} -> GenServer.stop(session)
                  _ -> :ok
                end
            end
        end
      end)

    monitor = Process.monitor(worker)
    mfa = {Journal, :load_from_file, 1}
    {:match_spec, previous_pattern} = :erlang.trace_info(mfa, :match_spec)
    :erlang.trace_pattern(mfa, true, [:local])
    :erlang.trace(worker, true, [:call, :set_on_spawn])

    try do
      send(worker, :resume)
      assert_receive {:resumed, {:ok, _session}}, 30_000
      ref = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^ref}
      assert count_parses(0) == 1
    after
      :erlang.trace_pattern(mfa, previous_pattern, [:local])
      send(worker, :stop)

      receive do
        {:DOWN, ^monitor, :process, ^worker, _} -> :ok
      after
        30_000 -> Process.exit(worker, :kill)
      end
    end
  end

  defp count_parses(count) do
    receive do
      {:trace, _, :call, {Journal, :load_from_file, [_]}} -> count_parses(count + 1)
    after
      0 -> count
    end
  end

  test "turn checkpoints append without replacing history and latest navigation wins", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "session.jsonl")
    session = Journal.new(dir) |> Journal.persist(path)

    try do
      session = Journal.append_message(session, %{"role" => "user", "content" => "first"})
      first = session.leaf_id
      session = Journal.append_message(session, %{"role" => "assistant", "content" => "second"})
      before = File.read!(path)
      inode = File.stat!(path).inode
      assert :ok = Journal.checkpoint(session)
      assert File.stat!(path).inode == inode
      assert String.starts_with?(File.read!(path), before)
      assert byte_size(File.read!(path)) > byte_size(before)
      session = Journal.set_leaf_id(session, first)
      assert :ok = Journal.checkpoint(session)
      assert {:ok, restored} = Journal.load_from_file(path)
      assert restored.leaf_id == first
      assert restored.header.checkpoint_entry_count == 2
      assert Journal.entry_count(restored) == 2
    after
      Journal.close(session)
    end
  end

  test "legacy header-only fixture retains its selected branch", %{tmp_dir: dir} do
    path = Path.join(dir, "legacy.jsonl")
    File.cp!(Path.join(__DIR__, "fixtures/journal_header_only.jsonl"), path)
    assert {:ok, session} = Journal.load_from_file(path)
    assert session.leaf_id == "11111111"
    assert Journal.entry_count(session) == 2
    inode = File.stat!(path).inode
    live = Journal.persist(session, path)
    assert File.stat!(path).inode == inode
    assert :ok = Journal.close(live)
  end

  test "torn final checkpoint repairs before subsequent appends", %{tmp_dir: dir} do
    path = Path.join(dir, "torn.jsonl")
    File.cp!(Path.join(__DIR__, "fixtures/journal_header_only.jsonl"), path)
    File.write!(path, "{\"type\":\"checkpoint\",", [:append])
    assert {:ok, session} = Journal.load_from_file(path)
    live = Journal.persist(session, path)

    try do
      live = Journal.append_message(live, %{"role" => "user", "content" => "after repair"})
      assert :ok = Journal.checkpoint(live)
      assert {:ok, restored} = Journal.load_from_file(path)
      assert Journal.entry_count(restored) == 3
      assert restored.leaf_id == live.leaf_id
    after
      Journal.close(live)
    end
  end

  test "append hot path does not enumerate the id map" do
    source = File.read!(Path.expand("../../../lib/coding_agent/session_manager.ex", __DIR__))

    [_, append] =
      String.split(source, "def append_entry(%Session{} = session, %SessionEntry{} = entry) do",
        parts: 2
      )

    [body | _] = String.split(append, "\n  @doc", parts: 2)
    refute body =~ "Map.keys"
    refute body =~ "MapSet"
    assert body =~ "generate_unique_id(session.by_id)"
    assert source =~ "Map.has_key?(existing_set, id)"
  end

  test "append, checkpoint and save paths take no :global transaction and write no index", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "unlocked.jsonl")
    session = Journal.new(dir) |> Journal.persist(path)
    :erlang.trace_pattern({:global, :_, :_}, true, [])
    :erlang.trace(self(), true, [:call])

    session =
      try do
        session = Journal.append_message(session, %{"role" => "user", "content" => "append"})
        assert :ok = Journal.checkpoint(session)

        assert :ok =
                 Journal.append_to_file(
                   path,
                   Journal.SessionEntry.custom("lemon.test", %{}, id: "direct", parent_id: nil)
                 )

        assert :ok = Journal.save_to_file(Path.join(dir, "rewrite.jsonl"), session)
        session
      after
        :erlang.trace(self(), false, [:call])
        :erlang.trace_pattern({:global, :_, :_}, false, [])
        Journal.close(session)
      end

    ref = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _, ^ref}
    assert global_calls([]) == []
    assert Journal.entry_count(session) == 1
    assert File.ls!(dir) |> Enum.sort() == ["rewrite.jsonl", "unlocked.jsonl"]
  end

  test "a maintenance run holding its locks neither blocks nor crashes a live session append", %{
    tmp_dir: dir
  } do
    {:ok, session} =
      CodingAgent.Session.start_link(
        cwd: dir,
        model: LemonAgent.Test.Mocks.mock_model(),
        stream_fn:
          LemonAgent.Test.Mocks.mock_stream_fn_single(
            LemonAgent.Test.Mocks.assistant_message("appended while maintenance held locks")
          ),
        system_prompt: "journal regression",
        mcp_tools: [],
        extension_inventory: {[], []}
      )

    Process.unlink(session)
    on_exit(fn -> if Process.alive?(session), do: GenServer.stop(session) end)
    path = CodingAgent.Session.get_state(session).session_file
    parent = self()

    # Everything SessionMaintenance.execute/1 holds while it mutates: the
    # exclusive session-root lock and file admission for every journal.
    maintenance =
      spawn(fn ->
        CodingAgent.SessionMaintenance.with_root_lock(
          fn ->
            CodingAgent.Session.Ownership.with_file(path, fn ->
              send(parent, :maintenance_holding)

              receive do
                :release -> :ok
              end
            end)
          end,
          :exclusive
        )
      end)

    on_exit(fn -> Process.exit(maintenance, :kill) end)
    assert_receive :maintenance_holding, 10_000

    CodingAgent.Session.subscribe(session)
    assert :ok = CodingAgent.Session.prompt(session, "append during maintenance")
    assert_receive {:session_event, _, {:agent_end, _}, _}, 10_000
    assert :ok = CodingAgent.Session.save(session)
    assert Process.alive?(session)
    send(maintenance, :release)

    assert {:ok, journal} = Journal.load_from_file(path)

    assert Enum.any?(Journal.entries(journal), fn entry ->
             entry.type == :message and
               entry.message["content"] |> inspect() =~ "appended while maintenance held locks"
           end)
  end

  defp global_calls(acc) do
    receive do
      {:trace, _, :call, {:global, function, _args}} -> global_calls([function | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
