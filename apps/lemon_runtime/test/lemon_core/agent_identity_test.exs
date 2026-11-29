defmodule LemonCore.AgentIdentityTest do
  use ExUnit.Case, async: false

  alias LemonCore.{AgentIdentity, RunStore, Store}
  alias LemonCore.Store.SqliteBackend

  defmodule FailingBackend do
    @behaviour LemonCore.Store.Backend

    def init(_opts), do: {:ok, %{}}
    def put(_state, _table, _key, _value), do: {:error, :sqlite_busy}
    def put_new(_state, _table, _key, _value), do: {:error, :sqlite_busy}
    def compare_and_swap(_state, _table, _key, _expected, _value), do: {:error, :sqlite_busy}
    def delete(_state, _table, _key), do: {:error, :sqlite_busy}
    def list(_state, _table), do: {:error, :sqlite_busy}

    def get(%{mode: :read}, _table, _key), do: {:error, :sqlite_busy}

    def get(state, table, key) do
      case state.backend.get(state.backend_state, table, key) do
        {:ok, value, backend_state} -> {:ok, value, %{state | backend_state: backend_state}}
        {:error, _} = error -> error
      end
    end
  end

  # Inject one concurrent backend mutation at the exact CAS boundary. The real
  # public operation must handle the resulting mismatch/retry itself.
  defmodule RacingBackend do
    @behaviour LemonCore.Store.Backend

    defdelegate init(opts), to: SqliteBackend
    defdelegate get(state, table, key), to: SqliteBackend
    defdelegate put_new(state, table, key, value), to: SqliteBackend
    defdelegate delete(state, table, key), to: SqliteBackend
    defdelegate list(state, table), to: SqliteBackend
    defdelegate sync(state), to: SqliteBackend

    def put(state, :identity_test_control, :race, race) do
      Process.put({__MODULE__, :race}, race)
      {:ok, state}
    end

    def put(state, table, key, value), do: SqliteBackend.put(state, table, key, value)

    def compare_and_swap(state, table, key, expected, replacement) do
      case Process.get({__MODULE__, :race}) do
        {^table, ^key, mutate} ->
          Process.delete({__MODULE__, :race})
          {:ok, state} = mutate.(state)
          {:error, :mismatch, state}

        _ ->
          with {:ok, current, state} <- SqliteBackend.get(state, table, key) do
            if current === expected,
              do: SqliteBackend.put(state, table, key, replacement),
              else: {:error, :mismatch, state}
          end
      end
    end
  end

  setup do
    assert {:ok, _} = Application.ensure_all_started(:lemon_core)
    suffix = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    scope = "bot:identity-test:#{suffix}"
    on_exit(fn -> Store.delete(:agent_identities_v1, scope) end)
    {:ok, scope: scope, suffix: suffix}
  end

  test "concurrent duplicate claims have exactly one winner", %{scope: scope} do
    parent = self()

    tasks =
      for number <- 1..32 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :claim -> AgentIdentity.register(scope, "bot://concurrent/#{number}", %{name: "@BoB"})
          end
        end)
      end

    Enum.each(tasks, fn task -> assert_receive {:ready, pid} when pid == task.pid end)
    Enum.each(tasks, fn task -> send(task.pid, :claim) end)
    results = Enum.map(tasks, &Task.await/1)

    assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &(&1 == {:error, :name_taken})) == 31
    assert winner.name == "bob"
    assert {:ok, ^winner} = AgentIdentity.resolve(scope, "@BOB")
    assert {:ok, [^winner]} = AgentIdentity.list(scope)
  end

  test "rename is atomic, preserves stable IDs and releases only its own binding", %{scope: scope} do
    first = "bot://rename/first"
    second = "bot://rename/second"
    assert {:ok, _} = AgentIdentity.register(scope, first, %{name: "bob", label: "First"})
    assert {:ok, _} = AgentIdentity.register(scope, second, %{name: "alice"})

    assert {:error, :name_taken} = AgentIdentity.rename(scope, first, "@ALICE")
    assert {:ok, %{id: ^first, name: "bob"}} = AgentIdentity.resolve(scope, "bob")

    assert {:ok, renamed} = AgentIdentity.rename(scope, first, "@Robert")
    assert renamed.id == first
    assert renamed.name == "robert"
    assert renamed.label == "First"
    assert {:ok, ^renamed} = AgentIdentity.rename(scope, first, "ROBERT")
    assert {:ok, ^renamed} = AgentIdentity.resolve(scope, first)
    assert {:error, :not_found} = AgentIdentity.resolve(scope, "bob")

    assert {:ok, %{name: "bob"}} = AgentIdentity.rename(scope, second, "bob")
    assert :ok = AgentIdentity.remove(scope, first)
    assert {:ok, %{id: ^second}} = AgentIdentity.resolve(scope, "bob")
    assert {:error, :not_found} = AgentIdentity.resolve(scope, "robert")
  end

  test "clearing and deleting handles never leave a stale name target", %{scope: scope} do
    id = "bot://clear/first"
    assert {:ok, _} = AgentIdentity.register(scope, id, %{name: "bob"})
    assert {:ok, %{id: ^id, name: nil}} = AgentIdentity.rename(scope, id, nil)
    assert {:error, :not_found} = AgentIdentity.resolve(scope, "@bob")
    assert {:ok, %{id: ^id, name: nil}} = AgentIdentity.resolve(scope, id)
    assert {:ok, _} = AgentIdentity.register(scope, "bot://clear/second", %{name: "bob"})
    assert :ok = AgentIdentity.remove(scope, id)
    assert {:error, :not_found} = AgentIdentity.resolve(scope, id)
    assert {:ok, %{id: "bot://clear/second"}} = AgentIdentity.resolve(scope, "bob")
  end

  test "private scopes never resolve or enumerate another scope", %{scope: scope, suffix: suffix} do
    other = "bot:identity-other:#{suffix}"
    operator_id = "bot://scope/operator-#{suffix}"

    on_exit(fn ->
      Store.delete(:agent_identities_v1, other)
      AgentIdentity.remove("operator", operator_id)
    end)

    assert {:ok, _} =
             AgentIdentity.register("operator", operator_id, %{name: "operator_#{suffix}"})

    assert {:ok, _} = AgentIdentity.register(scope, "bot://scope/first", %{name: "bob"})
    assert {:ok, _} = AgentIdentity.register(other, "bot://scope/second", %{name: "bob"})
    assert {:ok, [%{id: "bot://scope/first"}]} = AgentIdentity.list(scope)
    assert {:ok, %{id: "bot://scope/first"}} = AgentIdentity.resolve(scope, "bob")
    assert {:ok, %{id: "bot://scope/second"}} = AgentIdentity.resolve(other, "bob")
    assert {:error, :not_found} = AgentIdentity.resolve(scope, "bot://scope/second")
    assert {:error, :not_found} = AgentIdentity.resolve(scope, operator_id)
    assert {:error, :not_found} = AgentIdentity.resolve("operator", "bot://scope/first")
  end

  test "native registration requires a canonical existing session and stale sessions stop resolving",
       %{scope: scope, suffix: suffix} do
    key = "agent:identity_#{suffix}:main"
    id = "session://" <> key
    name = "native_#{suffix}"

    on_exit(fn ->
      AgentIdentity.remove("operator", id)
      RunStore.delete_session_index(key)
    end)

    assert {:error, :not_found} = AgentIdentity.register("operator", id, %{name: name})

    assert {:error, :invalid_id} =
             AgentIdentity.register("operator", "session://agent::main", %{})

    assert :ok = RunStore.create_session_index(key, "identity_#{suffix}", :control_plane)
    assert {:error, :invalid_scope} = AgentIdentity.register(scope, id, %{name: name})
    assert {:ok, entry} = AgentIdentity.register("operator", id, %{name: name})
    assert entry.session_key == key
    assert entry.kind == :session
    assert :ok = RunStore.delete_session_index(key)
    assert {:error, :not_found} = AgentIdentity.resolve("operator", id)
    assert {:error, :not_found} = AgentIdentity.resolve("operator", name)
    assert {:error, :not_found} = AgentIdentity.rename("operator", id, "changed")
    assert {:ok, []} = AgentIdentity.list("operator", query: name)
  end

  test "a generated hash-bearing channel key is a valid session address", %{suffix: suffix} do
    key =
      LemonCore.SessionKey.channel_peer(%{
        agent_id: "identity_#{suffix}",
        channel_id: "email",
        account_id: "acct:1",
        peer_kind: :dm,
        peer_id: "alice@example.test",
        thread_id: "root:a:b@x.test"
      })

    id = "session://" <> key

    on_exit(fn ->
      AgentIdentity.remove("operator", id)
      RunStore.delete_session_index(key)
    end)

    assert :ok = RunStore.create_session_index(key, "identity_#{suffix}", :channel)
    assert {:ok, entry} = AgentIdentity.register("operator", id, %{name: "hashed_#{suffix}"})
    assert entry.session_key == key
    assert {:ok, %{session_key: ^key}} = AgentIdentity.resolve("operator", id)

    assert {:error, :invalid_id} =
             AgentIdentity.register("operator", "session://agent:a:email:~sha256-x:dm:p", %{})
  end

  test "deletion fences a pending claim and its retries cannot claim a replacement",
       %{suffix: suffix} do
    alias LemonRuntime.CoreDB
    alias LemonCore.Sqlite

    key = "agent:identity_fence_#{suffix}:main"
    id = "session://" <> key

    on_exit(fn ->
      CoreDB.clear_test_hook()
      AgentIdentity.remove("operator", id)
      RunStore.delete_session_index(key)
    end)

    assert :ok = RunStore.create_session_index(key, "identity_fence_#{suffix}", :control_plane)
    assert {:ok, original} = RunStore.ensure_session_incarnation(key)
    armed = :atomics.new(1, [])
    :atomics.put(armed, 1, 1)

    CoreDB.put_test_hook(fn
      :transaction, %{table: :agent_identities, scope: "operator"} ->
        if :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
          {:before_db,
           fn conn ->
             # Another writer deleted the session and fenced the identity scope,
             # then recreated the same key/timestamp with a new incarnation.
             replacement = %{original | incarnation: fresh_token()}
             now = System.system_time(:millisecond)

             :ok =
               Sqlite.exec(
                 conn,
                 """
                 UPDATE sessions_index
                 SET incarnation = ?1, data_json = ?2, version = version + 1, updated_at_ms = ?3
                 WHERE session_key = ?4
                 """,
                 [replacement.incarnation, CoreDB.encode_json!(replacement), now, key]
               )

             fenced = %{version: 1, revision: fresh_token(), entries: %{}, names: %{}}

             :ok =
               Sqlite.exec(
                 conn,
                 """
                 INSERT INTO agent_identities (scope_key, state_json, version, updated_at_ms)
                 VALUES (?1, ?2, 1, ?3)
                 ON CONFLICT(scope_key) DO UPDATE SET
                   state_json = excluded.state_json,
                   version = agent_identities.version + 1,
                   updated_at_ms = excluded.updated_at_ms
                 """,
                 ["operator", CoreDB.encode_json!(fenced), now]
               )
           end}
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)

    assert {:error, :not_found} = AgentIdentity.register("operator", id, %{name: "bob"})
    assert {:error, :not_found} = AgentIdentity.resolve("operator", "bob")
    assert {:ok, replacement} = RunStore.ensure_session_incarnation(key)
    refute replacement.incarnation == original.incarnation
    assert replacement.created_at_ms == original.created_at_ms
    assert {:ok, %{name: nil, incarnation: token}} = AgentIdentity.register("operator", id, %{})
    assert token == replacement.incarnation
  end

  test "lifecycle deletion fences an absent scope even without an identity entry",
       %{suffix: suffix} do
    alias LemonRuntime.DB

    key = "agent:identity_absent_#{suffix}:main"
    :ok = DB.exec("DELETE FROM agent_identities WHERE scope_key = 'operator'")
    assert :ok = RunStore.create_session_index(key, "identity_absent_#{suffix}", :control_plane)
    assert {:ok, {nil, nil}} = AgentIdentity.fetch_scope_for_test("operator")
    assert {:ok, %{verified: true}} = LemonCore.TestSupport.SessionCleanup.delete(key)

    assert {:ok, {%{revision: revision}, version}} =
             AgentIdentity.fetch_scope_for_test("operator")

    assert is_binary(revision) and is_integer(version) and version >= 1
  end

  test "recreated sessions neither resolve nor inherit stale handles", %{suffix: suffix} do
    key = "agent:identity_recreated_#{suffix}:main"
    id = "session://" <> key
    name = "stale_#{suffix}"
    other = "bot://stale/reclaimer-#{suffix}"

    on_exit(fn ->
      AgentIdentity.remove("operator", id)
      AgentIdentity.remove("operator", other)
      RunStore.delete_session_index(key)
    end)

    assert :ok =
             RunStore.create_session_index(key, "identity_recreated_#{suffix}", :control_plane)

    assert {:ok, original} = AgentIdentity.register("operator", id, %{name: name, label: "Old"})
    assert :ok = RunStore.delete_session_index(key)

    assert :ok =
             RunStore.create_session_index(key, "identity_recreated_#{suffix}", :control_plane)

    assert {:error, :not_found} = AgentIdentity.resolve("operator", name)
    assert {:error, :not_found} = AgentIdentity.resolve("operator", id)
    assert {:error, :not_found} = AgentIdentity.rename("operator", id, "renamed")
    assert {:ok, []} = AgentIdentity.list("operator", query: name)
    assert {:ok, %{name: ^name}} = AgentIdentity.register("operator", other, %{name: name})

    assert {:ok, %{name: nil, label: "", incarnation: incarnation}} =
             AgentIdentity.register("operator", id, %{})

    refute incarnation == original.incarnation
    assert {:ok, %{id: ^other}} = AgentIdentity.resolve("operator", name)
  end

  test "legacy backfill racing deletion never resurrects the missing index", %{suffix: suffix} do
    alias LemonRuntime.CoreDB
    alias LemonCore.Sqlite

    key = "agent:identity_backfill_#{suffix}:main"
    on_exit(fn -> CoreDB.clear_test_hook() end)
    assert :ok = RunStore.put_session_index_for_test(key, %{session_key: key, created_at_ms: 1})
    armed = :atomics.new(1, [])
    :atomics.put(armed, 1, 1)

    CoreDB.put_test_hook(fn
      :transaction, %{table: :sessions_index, key: ^key} ->
        if :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
          {:before_db,
           fn conn ->
             Sqlite.exec(conn, "DELETE FROM sessions_index WHERE session_key = ?1", [key])
           end}
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)

    assert {:error, :not_found} = RunStore.ensure_session_incarnation(key)
    assert {:ok, nil} = RunStore.fetch_session_index(key)
  end

  test "legacy backfill retries updates once and persists its native binding across reopen",
       %{suffix: suffix} do
    alias LemonRuntime.CoreDB
    alias LemonCore.Sqlite

    key = "agent:identity_durable_#{suffix}:main"
    id = "session://" <> key

    on_exit(fn ->
      CoreDB.clear_test_hook()
      AgentIdentity.remove("operator", id)
      RunStore.delete_session_index(key)
    end)

    legacy = %{session_key: key, created_at_ms: 1, run_count: 0}
    assert :ok = RunStore.put_session_index_for_test(key, legacy)
    armed = :atomics.new(1, [])
    :atomics.put(armed, 1, 1)

    CoreDB.put_test_hook(fn
      :transaction, %{table: :sessions_index, key: ^key} ->
        if :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
          {:before_db,
           fn conn ->
             updated = %{legacy | run_count: 1}

             :ok =
               Sqlite.exec(
                 conn,
                 """
                 UPDATE sessions_index
                 SET run_count = 1, data_json = ?1, version = version + 1
                 WHERE session_key = ?2
                 """,
                 [CoreDB.encode_json!(updated), key]
               )
           end}
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)

    assert {:ok, %{run_count: 1} = index} = RunStore.ensure_session_incarnation(key)
    assert byte_size(index.incarnation) == 22
    assert {:ok, ^index} = RunStore.ensure_session_incarnation(key)
    assert {:ok, entry} = AgentIdentity.register("operator", id, %{name: "durable_#{suffix}"})
    assert entry.incarnation == index.incarnation
    assert :ok = CoreDB.sync()

    assert {:ok, ^index} = RunStore.ensure_session_incarnation(key)
    assert {:ok, ^entry} = AgentIdentity.resolve("operator", entry.name)
    assert {:ok, ^entry} = AgentIdentity.rename("operator", id, entry.name)
  end

  test "a pending rename cannot rename a replacement after its CAS retries", %{suffix: suffix} do
    alias LemonRuntime.CoreDB
    alias LemonCore.Sqlite

    key = "agent:identity_rename_race_#{suffix}:main"
    id = "session://" <> key

    on_exit(fn ->
      CoreDB.clear_test_hook()
      AgentIdentity.remove("operator", id)
      RunStore.delete_session_index(key)
    end)

    assert :ok = RunStore.create_session_index(key, "identity_rename_race_#{suffix}", :tui)
    assert {:ok, index} = RunStore.ensure_session_incarnation(key)
    assert {:ok, original} = AgentIdentity.register("operator", id, %{name: "original"})
    assert {:ok, {scope_state, _version}} = AgentIdentity.fetch_scope_for_test("operator")
    replacement = %{original | incarnation: fresh_token(), name: "replacement"}
    armed = :atomics.new(1, [])
    :atomics.put(armed, 1, 1)

    CoreDB.put_test_hook(fn
      :transaction, %{table: :agent_identities, scope: "operator"} ->
        if :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
          {:before_db,
           fn conn ->
             next_index = %{index | incarnation: replacement.incarnation}
             now = System.system_time(:millisecond)

             :ok =
               Sqlite.exec(
                 conn,
                 """
                 UPDATE sessions_index
                 SET incarnation = ?1, data_json = ?2, version = version + 1, updated_at_ms = ?3
                 WHERE session_key = ?4
                 """,
                 [replacement.incarnation, CoreDB.encode_json!(next_index), now, key]
               )

             next_scope = %{
               scope_state
               | revision: fresh_token(),
                 entries: Map.put(scope_state.entries, id, replacement),
                 names:
                   scope_state.names
                   |> Map.delete("original")
                   |> Map.put("replacement", id)
             }

             :ok =
               Sqlite.exec(
                 conn,
                 """
                 UPDATE agent_identities
                 SET state_json = ?1, version = version + 1, updated_at_ms = ?2
                 WHERE scope_key = 'operator'
                 """,
                 [CoreDB.encode_json!(next_scope), now]
               )
           end}
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)

    assert {:error, :not_found} = AgentIdentity.rename("operator", id, "stale_rename")
    assert {:ok, ^replacement} = AgentIdentity.resolve("operator", "replacement")
    assert {:error, :not_found} = AgentIdentity.resolve("operator", "stale_rename")
  end

  test "incarnation backfill fails closed on read, write and malformed index failures",
       %{suffix: suffix} do
    alias LemonRuntime.CoreDB

    key = "agent:identity_incarnation_failure_#{suffix}:main"

    on_exit(fn ->
      CoreDB.clear_test_hook()
      RunStore.delete_session_index(key)
    end)

    legacy = %{session_key: key, created_at_ms: 1}
    assert :ok = RunStore.put_session_index_for_test(key, legacy)

    CoreDB.put_test_hook(fn
      :transaction, %{table: :sessions_index, key: ^key} -> {:error, :write_failed}
      _op, _meta -> :passthrough
    end)

    assert {:error, :store_unavailable} = RunStore.ensure_session_incarnation(key)
    CoreDB.clear_test_hook()
    assert {:ok, ^legacy} = RunStore.fetch_session_index(key)

    CoreDB.put_test_hook(fn
      :query_one, %{sql: sql} ->
        if String.contains?(sql, "FROM sessions_index"),
          do: {:error, :read_failed},
          else: :passthrough

      _op, _meta ->
        :passthrough
    end)

    assert {:error, :store_unavailable} = RunStore.ensure_session_incarnation(key)
    CoreDB.clear_test_hook()

    assert :ok =
             RunStore.put_session_index_for_test(
               key,
               %{legacy | created_at_ms: 2} |> Map.put(:incarnation, nil)
             )

    assert {:error, :invalid_session} = RunStore.ensure_session_incarnation(key)
    assert :ok = RunStore.delete_session_index(key)
    assert {:error, :not_found} = RunStore.ensure_session_incarnation(key)
  end

  test "partial registration preserves a handle while explicit nil clears it", %{scope: scope} do
    id = "bot://register/first"

    assert {:ok, _} =
             AgentIdentity.register(scope, id, %{name: "bob", metadata: %{bot_id: "first"}})

    assert {:ok, %{name: "bob", label: "Renamed", metadata: %{bot_id: "first"}}} =
             AgentIdentity.register(scope, id, %{label: "Renamed"})

    assert {:ok, %{name: nil}} = AgentIdentity.register(scope, id, %{name: nil})
    assert {:error, :not_found} = AgentIdentity.resolve(scope, "bob")
  end

  test "external identity and renamed name survive reopening the durable backend", %{
    scope: scope,
    suffix: suffix
  } do
    path = Path.join(System.tmp_dir!(), "agent_identity_#{suffix}")
    on_exit(fn -> File.rm_rf!(path) end)
    assert {:ok, backend_state} = SqliteBackend.init(path: path)

    with_backend(SqliteBackend, backend_state, fn ->
      id = "bot://durable/first"

      assert {:ok, _} =
               AgentIdentity.register(scope, id, %{name: "bob", metadata: %{bot_id: "first"}})

      assert {:ok, renamed} = AgentIdentity.rename(scope, id, "robert")
      assert :ok = Store.sync()

      :sys.replace_state(Store, fn state ->
        :ok = SqliteBackend.close(state.backend_state)
        assert {:ok, reopened} = SqliteBackend.init(path: path)
        %{state | backend_state: reopened}
      end)

      assert {:ok, ^renamed} = AgentIdentity.resolve(scope, "@Robert")
      assert {:ok, ^renamed} = AgentIdentity.resolve(scope, id)
      assert {:ok, [^renamed]} = AgentIdentity.list(scope)
      assert {:error, :not_found} = AgentIdentity.resolve(scope, "bob")
    end)
  end

  test "strict read and CAS write failures stay unavailable and preserve previous binding", %{
    scope: scope
  } do
    alias LemonRuntime.CoreDB

    id = "bot://failure/first"
    assert {:ok, original} = AgentIdentity.register(scope, id, %{name: "bob"})
    on_exit(fn -> CoreDB.clear_test_hook() end)

    for mode <- [:read, :write] do
      CoreDB.put_test_hook(fn op, meta ->
        cond do
          mode == :read and op in [:query_one, :query_all] and
              String.contains?(Map.get(meta, :sql, ""), "agent_identities") ->
            {:error, :boom}

          mode == :write and op == :transaction and Map.get(meta, :table) == :agent_identities ->
            {:error, :boom}

          true ->
            :passthrough
        end
      end)

      if mode == :read do
        assert {:error, :store_unavailable} = AgentIdentity.resolve(scope, "bob")
        assert {:error, :store_unavailable} = AgentIdentity.list(scope)
      end

      assert {:error, :store_unavailable} = AgentIdentity.rename(scope, id, "robert")
      assert {:error, :store_unavailable} = AgentIdentity.remove(scope, id)

      assert {:error, :store_unavailable} =
               AgentIdentity.register(scope, "bot://failure/second", %{name: "alice"})

      CoreDB.clear_test_hook()
    end

    assert {:ok, ^original} = AgentIdentity.resolve(scope, "bob")
    assert {:error, :not_found} = AgentIdentity.resolve(scope, "robert")
  end

  test "invalid names and oversized records do not mutate an existing identity", %{scope: scope} do
    id = "bot://validation/first"
    assert {:ok, entry} = AgentIdentity.register(scope, id, %{name: "bob"})

    for name <- ["", "@@bob", "1bob", " bob", "bób", String.duplicate("b", 65)] do
      assert {:error, :invalid_name} = AgentIdentity.rename(scope, id, name)
    end

    assert {:error, :invalid_label} =
             AgentIdentity.register(scope, id, %{label: String.duplicate("l", 257)})

    assert {:error, :invalid_metadata} =
             AgentIdentity.register(scope, id, %{metadata: %{bot_id: String.duplicate("b", 257)}})

    assert {:ok, ^entry} = AgentIdentity.resolve(scope, id)
  end

  defp fresh_token, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp with_backend(backend, backend_state, fun) do
    previous = :sys.get_state(Store)

    :sys.replace_state(Store, fn state ->
      Process.delete({RacingBackend, :race})
      %{state | backend: backend, backend_state: backend_state}
    end)

    try do
      fun.()
    after
      :sys.replace_state(Store, fn state ->
        if backend in [RacingBackend, SqliteBackend] do
          :ok = SqliteBackend.close(state.backend_state)
        end

        Process.delete({RacingBackend, :race})
        previous
      end)
    end
  end
end
