defmodule LemonCli.Setup.DeviceLoginSqliteTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias LemonCli.Setup.DeviceLogin
  alias LemonRuntime.DB

  @filter_bytes 1_048_576
  @db __MODULE__.PersistentDB
  @service __MODULE__.Service

  setup do
    root =
      Path.join(System.tmp_dir!(), "device_login_sqlite_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    opts = start_runtime(root)
    {:ok, root: root, opts: opts}
  end

  test "high-bit positions persist and replay stays spent after the full runtime restarts", ctx do
    params = login_binding(high_bit_id("started"))
    assert {:ok, %{status: "starting"}} = DeviceLogin.start(params, ctx.opts)
    assert_receive {:mock_sqlite_provider_started, worker}
    monitor = Process.monitor(worker)
    assert_guard(params["loginId"], 1)
    opts = restart_runtime(ctx.root)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}

    assert {:ok, %{status: "lost"}} = DeviceLogin.poll(params, opts)
    assert {:ok, %{status: "lost"}} = DeviceLogin.start(params, opts)
    assert {:ok, %{status: "lost"}} = DeviceLogin.cancel(params, opts)
    refute_receive {:mock_sqlite_provider_started, _}, 20
    assert_guard(params["loginId"], 1)

    # Loading an existing guard must still allow a genuinely fresh intent.
    fresh = login_binding(high_bit_id("fresh"))
    assert {:ok, %{status: "starting"}} = DeviceLogin.start(fresh, opts)
    assert_receive {:mock_sqlite_provider_started, _}
    assert_guard(fresh["loginId"], 2)
  end

  test "cancel before start survives DB and lifecycle restart without contacting provider",
       ctx do
    params = login_binding(high_bit_id("cancelled-before-start"))
    assert {:ok, %{status: "cancelled"}} = DeviceLogin.cancel(params, ctx.opts)
    assert_guard(params["loginId"], 1)
    opts = restart_runtime(ctx.root)
    assert {:ok, %{status: "lost"}} = DeviceLogin.start(params, opts)
    assert {:ok, %{status: "lost"}} = DeviceLogin.cancel(params, opts)
    refute_receive {:mock_sqlite_provider_started, _}, 20
    assert_guard(params["loginId"], 1)
  end

  test "non-writing completion settlement remains single-use after full SQLite restart", ctx do
    params = login_binding(high_bit_id("settlement-login"))
    assert {:ok, %{status: "starting"}} = DeviceLogin.start(params, ctx.opts)
    assert_receive {:mock_sqlite_provider_started, worker}
    monitor = Process.monitor(worker)
    spent_id = high_bit_id("completion:restart")

    completion =
      Map.merge(params, %{
        "completionId" => String.replace_prefix(spent_id, "completion:", ""),
        "challengeNonce" => "",
        "commit" => false
      })

    assert {:ok, %{status: "cancelled"}} = DeviceLogin.complete(completion, ctx.opts)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    assert_guard(spent_id, 2)
    opts = restart_runtime(ctx.root)
    assert_guard(spent_id, 2)

    replay =
      completion
      |> Map.put("commit", true)
      |> Map.put("challengeNonce", String.duplicate("A", 43))

    assert {:ok, %{status: "lost"}} = DeviceLogin.complete(replay, opts)

    assert {:ok, %{status: "lost"}} = DeviceLogin.start(params, opts)
    assert_guard(spent_id, 2)
    refute_receive {:mock_sqlite_provider_started, _}, 20
  end

  test "malformed persisted filters fail closed after SQLite reload", ctx do
    zeros = :binary.copy(<<0>>, @filter_bytes)

    invalid = [
      {1, :binary.copy(<<0>>, @filter_bytes - 1)},
      {1, :binary.copy(<<0>>, @filter_bytes + 1)},
      {1, "not-1mib-blob"},
      {-1, zeros},
      {100_001, zeros}
    ]

    for {{count, blob}, index} <- Enum.with_index(invalid) do
      assert :ok =
               DB.exec(
                 @db,
                 """
                 INSERT INTO provider_device_login_filters (guard_key, starts_count, filter_blob, updated_at_ms)
                 VALUES ('spent_ids_v1', ?1, ?2, 1)
                 ON CONFLICT(guard_key) DO UPDATE SET
                   starts_count = excluded.starts_count,
                   filter_blob = excluded.filter_blob,
                   updated_at_ms = excluded.updated_at_ms
                 """,
                 [count, blob]
               )

      assert :ok = DB.sync(@db)
      opts = restart_runtime(ctx.root)
      params = login_binding("invalid-guard-#{index}")
      assert {:error, :unavailable} = DeviceLogin.start(params, opts)
      assert {:error, :unavailable} = DeviceLogin.cancel(params, opts)

      assert {:ok, [^count, ^blob]} =
               DB.query_one(
                 @db,
                 "SELECT starts_count, filter_blob FROM provider_device_login_filters WHERE guard_key = 'spent_ids_v1'",
                 []
               )

      refute_receive {:mock_sqlite_provider_started, _}, 20
    end
  end

  defp start_runtime(root) do
    start_supervised!({DB, name: @db, path: root, sweep: false})
    server = start_supervised!({DeviceLogin, name: @service, device_store: @db})
    parent = self()

    [
      target: %{id: "controller:sqlite-mock", nodeId: nil, hostname: "sqlite-mock"},
      device_server: server,
      device_login_fun: fn _opts ->
        send(parent, {:mock_sqlite_provider_started, self()})

        receive do
          :deny -> {:error, :access_denied}
        end
      end
    ]
  end

  defp restart_runtime(root) do
    assert :ok = stop_supervised(DeviceLogin)
    assert :ok = stop_supervised(@db)
    start_runtime(root)
  end

  defp login_binding(id) do
    %{
      "targetId" => "controller:sqlite-mock",
      "providerId" => "openai_codex",
      "loginId" => id,
      "ownerId" => "sqlite-mock-owner",
      "sessionId" => "sqlite-mock-session"
    }
  end

  defp high_bit_id(prefix) do
    Enum.find_value(1..1_000, fn index ->
      id = "#{prefix}-#{index}"
      if Enum.any?(positions(id), &(rem(&1, 8) == 7)), do: id
    end) || flunk("could not find deterministic high-bit hash position")
  end

  defp positions(id) do
    for <<position::unsigned-32 <- binary_part(:crypto.hash(:sha256, id), 0, 28)>>,
      do: rem(position, @filter_bytes * 8)
  end

  defp assert_guard(id, count) do
    assert {:ok, [^count, bits]} =
             DB.query_one(
               @db,
               "SELECT starts_count, filter_blob FROM provider_device_login_filters WHERE guard_key = 'spent_ids_v1'",
               []
             )

    assert is_binary(bits)
    assert byte_size(bits) == @filter_bytes
    assert Enum.any?(positions(id), &(rem(&1, 8) == 7))

    for position <- positions(id) do
      assert band(:binary.at(bits, div(position, 8)), 1 <<< rem(position, 8)) != 0
    end
  end
end
