defmodule LemonRuntime.DBTest do
  use ExUnit.Case, async: false

  alias LemonCore.RuntimeOwner
  alias LemonCore.Store.SqliteBackend
  alias LemonRuntime.DB
  alias LemonRuntime.DB.Migrations

  @moduletag :tmp_dir

  describe "default supervised LemonRuntime.DB" do
    test "boots and migrates every v001 schema table" do
      assert :ok = DB.ping()
      assert :ok = DB.write_access()

      case System.get_env("LEMON_STORE_PATH") do
        nil ->
          assert DB.location() == nil

        "" ->
          assert DB.location() == nil

        _configured ->
          assert is_binary(DB.location()) and String.ends_with?(DB.location(), ".sqlite3")
      end

      assert {:ok, rows} =
               DB.query_all(
                 "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
               )

      actual_tables = rows |> Enum.map(fn [name] -> name end) |> MapSet.new()
      assert MapSet.member?(actual_tables, "schema_migrations")

      for expected <- Migrations.tables() do
        assert MapSet.member?(actual_tables, expected),
               "expected v001 table #{expected} to exist in LemonRuntime.DB"
      end

      assert {:ok, [[1, "initial_schema"]]} =
               DB.query_all("SELECT version, name FROM schema_migrations ORDER BY version")
    end

    test "enforces partial unique index on coding_parent_questions and unique node constraints" do
      token = System.unique_integer([:positive, :monotonic])
      req1 = "req-1-#{token}"
      req2 = "req-2-#{token}"
      scope = "scope-1-#{token}"
      node1 = "n1-#{token}"
      node2 = "n2-#{token}"
      node_name = "alpha-#{token}"
      now = System.system_time(:millisecond)

      on_exit(fn ->
        _ =
          DB.exec("DELETE FROM coding_parent_questions WHERE request_id IN (?1, ?2)", [req1, req2])

        _ = DB.exec("DELETE FROM nodes_registry WHERE node_id IN (?1, ?2)", [node1, node2])
      end)

      assert :ok =
               DB.exec(
                 """
                 INSERT INTO coding_parent_questions
                   (request_id, child_scope_id, status, record_json, updated_at_ms)
                 VALUES (?1, ?2, 'waiting', '{}', ?3)
                 """,
                 [req1, scope, now]
               )

      # Second waiting question for same child_scope_id must fail unique constraint
      assert {:error, _reason} =
               DB.exec(
                 """
                 INSERT INTO coding_parent_questions
                   (request_id, child_scope_id, status, record_json, updated_at_ms)
                 VALUES (?1, ?2, 'waiting', '{}', ?3)
                 """,
                 [req2, scope, now]
               )

      # Non-waiting status for same scope is allowed
      assert :ok =
               DB.exec(
                 """
                 INSERT INTO coding_parent_questions
                   (request_id, child_scope_id, status, record_json, updated_at_ms)
                 VALUES (?1, ?2, 'answered', '{}', ?3)
                 """,
                 [req2, scope, now]
               )

      # nodes_registry.node_name UNIQUE
      assert :ok =
               DB.exec(
                 "INSERT INTO nodes_registry (node_id, node_name, node_json, updated_at_ms) VALUES (?1, ?2, '{}', ?3)",
                 [node1, node_name, now]
               )

      assert {:error, _reason} =
               DB.exec(
                 "INSERT INTO nodes_registry (node_id, node_name, node_json, updated_at_ms) VALUES (?1, ?2, '{}', ?3)",
                 [node2, node_name, now]
               )
    end

    test "JSON helpers, sweep_expired, reset_for_test!, and truncate_tables! work cleanly" do
      now = System.system_time(:millisecond)
      payload = %{"hello" => "world", "count" => 3}
      encoded = DB.encode_json!(payload)
      assert {:ok, ^encoded} = DB.encode_json(payload)
      assert ^payload = DB.decode_json!(encoded)
      assert {:ok, ^payload} = DB.decode_json(encoded)

      name = :"test_runtime_db_helpers_#{System.unique_integer([:positive])}"
      start_supervised!({DB, name: name, path: :memory, sweep: false}, id: name)

      assert :ok =
               DB.exec(
                 name,
                 "INSERT INTO chat_states (scope_key, state_json, updated_at_ms, expires_at_ms) VALUES (?1, ?2, ?3, ?4)",
                 ["chat:expired", encoded, now, now - 1_000]
               )

      assert :ok =
               DB.exec(
                 name,
                 "INSERT INTO chat_states (scope_key, state_json, updated_at_ms, expires_at_ms) VALUES (?1, ?2, ?3, ?4)",
                 ["chat:live", encoded, now, now + 60_000]
               )

      assert {:ok, 1} =
               DB.write(name, fn conn ->
                 DB.sweep_expired(conn, "chat_states", now)
               end)

      assert {:ok, [["chat:live"]]} = DB.query_all(name, "SELECT scope_key FROM chat_states", [])

      assert :ok = DB.truncate_tables!(name, ["chat_states"])
      assert {:ok, []} = DB.query_all(name, "SELECT scope_key FROM chat_states", [])

      assert :ok =
               DB.exec(
                 name,
                 "INSERT INTO chat_states (scope_key, state_json, updated_at_ms, expires_at_ms) VALUES (?1, ?2, ?3, ?4)",
                 ["chat:reset", encoded, now, now + 60_000]
               )

      assert :ok = DB.reset_for_test!(name)
      assert {:ok, []} = DB.query_all(name, "SELECT scope_key FROM chat_states", [])
      assert {:ok, [[1]]} = DB.query_all(name, "SELECT COUNT(*) FROM schema_migrations", [])
    end
  end

  describe "LemonRuntime.DB file-backed lifecycle and shared SqliteBackend" do
    test "supports file-backed DB, path resolution, and shared SqliteBackend", %{tmp_dir: tmp_dir} do
      db_path = Path.join(tmp_dir, "lemon.sqlite3")
      name = :"test_runtime_db_#{System.unique_integer([:positive])}"

      start_supervised!({DB, name: name, path: tmp_dir, sweep: false}, id: :file_runtime_db)
      assert DB.location(name) == db_path
      assert File.exists?(db_path)

      assert {:ok, state} = SqliteBackend.init(db: name)
      assert state.path == db_path
      assert {:ok, state} = SqliteBackend.put(state, :secrets_v1, "k1", %{v: "secret"})
      assert {:ok, %{v: "secret"}, _state} = SqliteBackend.get(state, :secrets_v1, "k1")

      assert {:ok, [[1]]} =
               DB.query_all(
                 name,
                 "SELECT COUNT(*) FROM lemon_kv WHERE table_name = 'secrets_v1'",
                 []
               )

      assert :ok = DB.sync(name)
    end

    test "resolve_path/1 maps directories and legacy store.sqlite3 to lemon.sqlite3", %{
      tmp_dir: tmp_dir
    } do
      assert DB.resolve_path(path: :memory) == :memory
      assert DB.resolve_path(path: ":memory:") == :memory
      assert DB.resolve_path(path: tmp_dir) == Path.join(tmp_dir, "lemon.sqlite3")

      assert DB.resolve_path(path: Path.join(tmp_dir, "store.sqlite3")) ==
               Path.join(tmp_dir, "lemon.sqlite3")

      custom = Path.join(tmp_dir, "custom.sqlite3")
      assert DB.resolve_path(path: custom) == custom

      previous_env = System.get_env("LEMON_STORE_PATH")

      on_exit(fn ->
        if is_nil(previous_env),
          do: System.delete_env("LEMON_STORE_PATH"),
          else: System.put_env("LEMON_STORE_PATH", previous_env)
      end)

      System.delete_env("LEMON_STORE_PATH")
      assert DB.resolve_path([]) == :memory

      System.put_env("LEMON_STORE_PATH", tmp_dir)
      assert DB.resolve_path([]) == Path.join(tmp_dir, "lemon.sqlite3")
    end
  end

  describe "supervision order and RuntimeOwner integration" do
    test "LemonRuntime.DB is the first child in every boot mode with matching access flags" do
      assert [LemonRuntime.DB | _] = LemonRuntime.Application.children(:runtime)

      assert [{LemonRuntime.DB, [sweep: false, defer_to_runtime: true]} | _] =
               LemonRuntime.Application.children(:client)

      assert [{LemonRuntime.DB, [sweep: false, read_only: true]} | _] =
               LemonRuntime.Application.children(:read_only_client)
    end

    test "RuntimeOwner locks lemon.sqlite3 and claims writes on deferred LemonRuntime.DB", %{
      tmp_dir: tmp_dir
    } do
      db_path = Path.join(tmp_dir, "lemon.sqlite3")
      db_name = :"owner_test_db_#{System.unique_integer([:positive])}"

      start_supervised!(
        {DB, name: db_name, path: db_path, sweep: false, defer_to_runtime: true},
        id: :deferred_runtime_db
      )

      assert {:error, :runtime_owned} = DB.write_access(db_name)

      {:ok, client_owner} =
        GenServer.start(RuntimeOwner, client: true, database: db_path, db: db_name, store: nil)

      assert :ok = DB.write_access(db_name)

      assert :ok =
               DB.exec(
                 db_name,
                 "INSERT INTO web_session_cwds (session_key, cwd, updated_at_ms) VALUES (?1, ?2, ?3)",
                 ["s1", "/tmp", 1]
               )

      assert {:ok, [["/tmp"]]} =
               DB.query_all(db_name, "SELECT cwd FROM web_session_cwds WHERE session_key = ?1", [
                 "s1"
               ])

      # A runtime booting while client holds lemon.sqlite3 refuses to start
      assert {:error, :store_held_by_client} =
               GenServer.start(RuntimeOwner, database: db_path)

      # Stopping client_owner revokes write access on db_name
      GenServer.stop(client_owner)
      assert {:error, :runtime_owned} = DB.write_access(db_name)

      # Now runtime can own lemon.sqlite3
      {:ok, runtime_owner} = GenServer.start(RuntimeOwner, database: db_path)
      on_exit(fn -> if Process.alive?(runtime_owner), do: GenServer.stop(runtime_owner) end)
      assert GenServer.call(runtime_owner, :owner?)
    end
  end
end
