defmodule CodingAgent.StatePathsTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias CodingAgent.StatePaths

  setup do
    root = Path.join(System.tmp_dir!(), "state-paths-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    old_state_dir = Application.fetch_env(:coding_agent, :state_dir)
    old_agent_dir = Application.fetch_env(:lemon_core, :agent_dir)
    Application.delete_env(:coding_agent, :state_dir)
    Application.put_env(:lemon_core, :agent_dir, root)

    on_exit(fn ->
      restore = fn
        app, key, {:ok, value} -> Application.put_env(app, key, value)
        app, key, :error -> Application.delete_env(app, key)
      end

      restore.(:coding_agent, :state_dir, old_state_dir)
      restore.(:lemon_core, :agent_dir, old_agent_dir)

      File.rm_rf!(root)
    end)

    %{root: root}
  end

  test "trimmed local names select a digest, not a path" do
    digest = :crypto.hash(:sha256, "a/b") |> Base.encode16(case: :lower)

    assert StatePaths.worker_root(" a/b ") ==
             Path.join([System.user_home!(), ".lemon", "nodes", "state", digest])

    assert StatePaths.worker_root(" a/b ") == LemonCore.WorkerStatus.root(" a/b ")
    assert StatePaths.status_path(" a/b ") == LemonCore.WorkerStatus.path(" a/b ")

    assert_raise ArgumentError, fn -> StatePaths.worker_root(" ") end
  end

  test "state path override leaves agent resources shared", %{root: root} do
    worker_dir = Path.join(root, "worker")
    Application.put_env(:coding_agent, :state_dir, worker_dir)
    assert StatePaths.state_dir() == worker_dir
    assert CodingAgent.Config.agent_dir() == root
  end

  test "CLI configures state before starting application" do
    parent = self()

    assert {:error, _} =
             CodingAgent.ExecutionNode.CLI.run(
               ["--name", "test", "--controller", "ws://localhost:12345/ws"],
               configure_state: fn name ->
                 send(parent, {:configured, name})
                 :ok
               end,
               ensure_all_started: fn :lemon_runtime ->
                 assert_received {:configured, "test"}
                 {:error, :deliberately_not_started}
               end
             )

    assert capture_io(fn ->
             assert {:error, "no worker status recorded for this name"} =
                      CodingAgent.ExecutionNode.CLI.run([
                        "status",
                        "--name",
                        "missing-#{System.unique_integer([:positive])}",
                        "--json"
                      ])
           end) == ""
  end

  @tag :subprocess
  test "status is private, redacted and readable as human or JSON without a network", %{
    root: root
  } do
    {:ok, peer, _} =
      :peer.start(%{
        connection: :standard_io,
        args: [~c"-env", ~c"HOME", String.to_charlist(root), ~c"-pa" | :code.get_path()]
      })

    on_exit(fn -> :peer.stop(peer) end)

    for app <- [:elixir, :logger, :crypto],
        do: :peer.call(peer, Application, :ensure_all_started, [app])

    :ok = :peer.call(peer, ExUnit, :start, [[autorun: false]])

    status = %{
      "state" => "needs_enrollment",
      "reason" => "credential_missing",
      "nodeId" => nil,
      "changedAtMs" => 0
    }

    assert :ok = :peer.call(peer, StatePaths, :write_status, ["fixture", status])
    assert {:ok, saved} = :peer.call(peer, StatePaths, :read_status, ["fixture"])
    assert saved["version"] == 1
    assert saved["localName"] == "fixture"
    assert saved["osPid"] > 0
    assert saved["osPid"] != String.to_integer(System.pid())

    {output, _} =
      :peer.call(peer, Code, :eval_string, [
        """
        ExUnit.CaptureIO.capture_io(fn ->
          :ok = CodingAgent.ExecutionNode.CLI.run(["status", "--name", "fixture", "--json"])
        end)
        """
      ])

    assert Jason.decode!(output) == saved

    {human, _} =
      :peer.call(peer, Code, :eval_string, [
        """
        ExUnit.CaptureIO.capture_io(fn ->
          :ok = CodingAgent.ExecutionNode.CLI.run(["status", "--name", "fixture"])
        end)
        """
      ])

    assert human =~ "fixture: needs_enrollment (credential_missing) since 1970-01-01"
    path = :peer.call(peer, StatePaths, :status_path, ["fixture"])
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    File.write!(path, "{}")
    assert {:error, :invalid} = :peer.call(peer, StatePaths, :read_status, ["fixture"])
  end
end
