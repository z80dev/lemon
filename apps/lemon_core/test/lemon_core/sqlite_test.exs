defmodule LemonCore.SqliteTest do
  use ExUnit.Case, async: true

  alias LemonCore.Sqlite
  alias LemonCore.Sqlite.Migrator
  alias LemonCore.Sqlite.Server
  alias LemonCore.Store
  alias LemonCore.Store.SqliteBackend

  @moduletag :tmp_dir

  defmodule SampleMigration do
    def version, do: 2
    def name, do: "add_items_notes"
    def sql, do: "ALTER TABLE items ADD COLUMN note TEXT;"
  end

  describe "LemonCore.Sqlite primitives" do
    test "open/2 applies canonical PRAGMAs on file-backed DB", %{tmp_dir: tmp_dir} do
      path = Path.join([tmp_dir, "nested", "test.sqlite3"])
      assert {:ok, conn} = Sqlite.open(path)
      on_exit(fn -> Sqlite.close(conn) end)

      assert {:ok, ["wal"]} = Sqlite.query_one(conn, "PRAGMA journal_mode")
      assert {:ok, [1]} = Sqlite.query_one(conn, "PRAGMA synchronous")
      assert {:ok, [1]} = Sqlite.query_one(conn, "PRAGMA checkpoint_fullfsync")
      assert {:ok, [1]} = Sqlite.query_one(conn, "PRAGMA foreign_keys")
      assert {:ok, [2]} = Sqlite.query_one(conn, "PRAGMA temp_store")
      assert {:ok, [5000]} = Sqlite.query_one(conn, "PRAGMA busy_timeout")
    end

    test "exec, exec_changes, query_all, query_one, and transactions", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "crud.sqlite3")
      assert {:ok, conn} = Sqlite.open(path)
      on_exit(fn -> Sqlite.close(conn) end)

      assert :ok =
               Sqlite.exec(conn, """
               CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT NOT NULL);
               """)

      assert :ok = Sqlite.exec(conn, "INSERT INTO kv (k, v) VALUES (?1, ?2)", ["a", "1"])
      assert {:ok, 1} = Sqlite.exec_changes(conn, "UPDATE kv SET v = ?1 WHERE k = ?2", ["2", "a"])
      assert {:ok, ["2"]} = Sqlite.query_one(conn, "SELECT v FROM kv WHERE k = ?1", ["a"])
      assert {:ok, nil} = Sqlite.query_one(conn, "SELECT v FROM kv WHERE k = ?1", ["missing"])
      assert {:ok, [["a", "2"]]} = Sqlite.query_all(conn, "SELECT k, v FROM kv ORDER BY k")

      # Rollback on error tuple
      assert {:error, :abort} =
               Sqlite.transaction(conn, fn tx ->
                 :ok = Sqlite.exec(tx, "INSERT INTO kv (k, v) VALUES (?1, ?2)", ["b", "3"])
                 {:error, :abort}
               end)

      assert {:ok, nil} = Sqlite.query_one(conn, "SELECT v FROM kv WHERE k = ?1", ["b"])

      # Rollback on exception
      assert_raise RuntimeError, "boom", fn ->
        Sqlite.transaction(conn, fn tx ->
          :ok = Sqlite.exec(tx, "INSERT INTO kv (k, v) VALUES (?1, ?2)", ["c", "4"])
          raise "boom"
        end)
      end

      assert {:ok, nil} = Sqlite.query_one(conn, "SELECT v FROM kv WHERE k = ?1", ["c"])

      # Commit on success
      assert {:ok, :saved} =
               Sqlite.transaction(conn, fn tx ->
                 :ok = Sqlite.exec(tx, "INSERT INTO kv (k, v) VALUES (?1, ?2)", ["b", "3"])
                 {:ok, :saved}
               end)

      assert {:ok, ["3"]} = Sqlite.query_one(conn, "SELECT v FROM kv WHERE k = ?1", ["b"])
    end

    test "with_durability/2 elevates synchronous=FULL and always restores NORMAL", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "durable.sqlite3")
      assert {:ok, conn} = Sqlite.open(path)
      on_exit(fn -> Sqlite.close(conn) end)

      assert {:ok, 2} =
               Sqlite.with_durability(conn, fn c ->
                 {:ok, [sync_level]} = Sqlite.query_one(c, "PRAGMA synchronous")
                 {:ok, sync_level}
               end)

      assert {:ok, [1]} = Sqlite.query_one(conn, "PRAGMA synchronous")
      assert {:ok, [0]} = Sqlite.query_one(conn, "PRAGMA fullfsync")

      assert_raise RuntimeError, "fail durable", fn ->
        Sqlite.with_durability(conn, fn _c -> raise "fail durable" end)
      end

      assert {:ok, [1]} = Sqlite.query_one(conn, "PRAGMA synchronous")
      assert {:ok, [0]} = Sqlite.query_one(conn, "PRAGMA fullfsync")
    end

    test "checkpoint/1 and with_readonly/2 work cleanly on WAL database", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "wal.sqlite3")
      assert {:ok, conn} = Sqlite.open(path)
      on_exit(fn -> Sqlite.close(conn) end)

      assert :ok = Sqlite.exec(conn, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
      assert :ok = Sqlite.exec(conn, "INSERT INTO t (id, name) VALUES (1, 'hello')")

      assert {:ok, [["hello"]]} =
               Sqlite.with_readonly(path, fn ro ->
                 Sqlite.query_all(ro, "SELECT name FROM t")
               end)

      assert :ok = Sqlite.checkpoint(conn)
    end

    test "normalize_path/2 handles memory, dirs, trailing slashes, and explicit files", %{
      tmp_dir: tmp_dir
    } do
      assert Sqlite.normalize_path(:memory) == :memory
      assert Sqlite.normalize_path(":memory:") == :memory
      assert Sqlite.normalize_path(tmp_dir) == Path.join(tmp_dir, "lemon.sqlite3")
      assert Sqlite.normalize_path(tmp_dir <> "/") == Path.join(tmp_dir, "lemon.sqlite3")
      explicit = Path.join(tmp_dir, "custom.sqlite3")
      assert Sqlite.normalize_path(explicit) == explicit
    end
  end

  describe "LemonCore.Sqlite.Migrator" do
    test "applies SQL, function, and module migrations idempotently in order", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "migrate.sqlite3")
      assert {:ok, conn} = Sqlite.open(path)
      on_exit(fn -> Sqlite.close(conn) end)

      migrations = [
        SampleMigration,
        {1, "create_items", "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL);"},
        {3, "seed_item",
         fn tx ->
           Sqlite.exec(tx, "INSERT INTO items (id, name, note) VALUES (?1, ?2, ?3)", [
             1,
             "first",
             "seeded"
           ])
         end}
      ]

      assert {:ok, [1, 2, 3]} = Migrator.migrate(conn, migrations)
      assert {:ok, []} = Migrator.migrate(conn, migrations)
      assert {:ok, [1, 2, 3]} = Migrator.applied_versions(conn)

      assert {:ok, [[1, "first", "seeded"]]} =
               Sqlite.query_all(conn, "SELECT id, name, note FROM items")
    end

    test "rolls back failed migration without recording its version" do
      assert {:ok, conn} = Sqlite.open(:memory)
      on_exit(fn -> Sqlite.close(conn) end)

      migrations = [
        {1, "ok_table", "CREATE TABLE t1 (id INTEGER PRIMARY KEY);"},
        {2, "bad_sql", "CREATE TABLE t2 (id INTEGER PRIMARY KEY); INVALID SQL HERE;"}
      ]

      assert {:error, {:migration_failed, 2, "bad_sql", _reason}} =
               Migrator.migrate(conn, migrations)

      assert {:ok, [1]} = Migrator.applied_versions(conn)

      assert {:ok, nil} =
               Sqlite.query_one(
                 conn,
                 "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 't2'"
               )
    end

    test "rejects duplicate migration versions" do
      assert {:ok, conn} = Sqlite.open(:memory)
      on_exit(fn -> Sqlite.close(conn) end)

      assert_raise ArgumentError, ~r/duplicate SQLite migration versions/, fn ->
        Migrator.migrate(conn, [
          {1, "a", "SELECT 1"},
          {1, "b", "SELECT 1"}
        ])
      end
    end
  end

  describe "LemonCore.Sqlite.Server" do
    test "supports file-backed concurrent WAL reads while writer holds a transaction", %{
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "server.sqlite3")
      migrations = [{1, "init", "CREATE TABLE docs (id TEXT PRIMARY KEY, body TEXT NOT NULL);"}]

      server =
        start_supervised!({Server, path: path, migrations: migrations, sweep: false},
          id: :wal_server
        )

      assert Server.location(server) == path
      assert :ok = Server.ping(server)

      assert :ok =
               Server.exec(server, "INSERT INTO docs (id, body) VALUES (?1, ?2)", ["d1", "v1"])

      test_pid = self()

      writer =
        Task.async(fn ->
          Server.transaction(server, fn conn ->
            :ok = Sqlite.exec(conn, "INSERT INTO docs (id, body) VALUES (?1, ?2)", ["d2", "v2"])
            send(test_pid, {:writer_in_tx, self()})

            receive do
              :release_writer -> :ok
            after
              2_000 -> {:error, :timed_out}
            end
          end)
        end)

      assert_receive {:writer_in_tx, tx_pid}, 1_000

      # Concurrent WAL read in caller process must succeed immediately without
      # blocking on the writer GenServer and sees committed snapshot (`d1`).
      assert {:ok, [["d1", "v1"]]} = Server.query_all(server, "SELECT id, body FROM docs")

      send(tx_pid, :release_writer)
      assert :ok = Task.await(writer)

      assert {:ok, [["d1", "v1"], ["d2", "v2"]]} =
               Server.query_all(server, "SELECT id, body FROM docs ORDER BY id")

      assert :ok = Server.sync(server)
    end

    test "supports :memory: mode with serialized reads, write_durable, and sweeps" do
      migrations = [
        {1, "init", "CREATE TABLE entries (id TEXT PRIMARY KEY, expires_at_ms INTEGER NOT NULL);"}
      ]

      server =
        start_supervised!({Server, path: :memory, migrations: migrations, sweep: false},
          id: :mem_server
        )

      assert Server.location(server) == nil

      assert :ok =
               Server.write_durable(server, fn conn ->
                 :ok =
                   Sqlite.exec(
                     conn,
                     "INSERT INTO entries (id, expires_at_ms) VALUES (?1, ?2)",
                     ["old", 10]
                   )

                 Sqlite.exec(
                   conn,
                   "INSERT INTO entries (id, expires_at_ms) VALUES (?1, ?2)",
                   ["fresh", System.system_time(:millisecond) + 60_000]
                 )
               end)

      assert :ok =
               Server.register_sweep(server, :entries_ttl, fn conn, now_ms ->
                 Sqlite.exec_changes(conn, "DELETE FROM entries WHERE expires_at_ms < ?1", [
                   now_ms
                 ])
               end)

      assert :ok = Server.run_sweeps(server)
      assert {:ok, [["fresh"]]} = Server.query_all(server, "SELECT id FROM entries")
    end

    test "enforces read_only and defer_to_runtime + claim_writes lifecycle", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "gated.sqlite3")
      migrations = [{1, "init", "CREATE TABLE items (id TEXT PRIMARY KEY);"}]

      # Read-only server never creates file and refuses writes
      ro =
        start_supervised!(
          {Server, path: path, migrations: migrations, read_only: true, sweep: false},
          id: :ro_server
        )

      assert {:error, :read_only} = Server.write_access(ro)
      assert {:error, :read_only} = Server.exec(ro, "INSERT INTO items (id) VALUES ('a')")
      refute File.exists?(path)

      # Deferred client server starts runtime_owned, grants on claim_writes, reverts on exit
      deferred =
        start_supervised!(
          {Server, path: path, migrations: migrations, defer_to_runtime: true, sweep: false},
          id: :deferred_server
        )

      assert {:error, :runtime_owned} = Server.write_access(deferred)

      assert {:error, :runtime_owned} =
               Server.exec(deferred, "INSERT INTO items (id) VALUES ('a')")

      parent = self()

      claimer =
        spawn(fn ->
          assert :ok = Server.claim_writes(deferred)
          send(parent, :claimed)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :claimed, 1_000
      assert :ok = Server.write_access(deferred)
      assert :ok = Server.exec(deferred, "INSERT INTO items (id) VALUES ('a')")
      assert {:ok, [["a"]]} = Server.query_all(deferred, "SELECT id FROM items")

      ref = Process.monitor(claimer)
      send(claimer, :stop)
      assert_receive {:DOWN, ^ref, :process, ^claimer, :normal}, 1_000

      assert {:error, :runtime_owned} = Server.write_access(deferred)

      assert {:error, :runtime_owned} =
               Server.exec(deferred, "INSERT INTO items (id) VALUES ('b')")

      assert {:ok, [["a"]]} = Server.query_all(deferred, "SELECT id FROM items")
    end
  end

  describe "SqliteBackend shared-DB mode ([db: server])" do
    test "runs LemonCore.Store over a shared LemonCore.Sqlite.Server", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "shared_store.sqlite3")

      db =
        start_supervised!({Server, path: path, sweep: false}, id: :shared_store_db)

      store_name = :"shared_store_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Store, name: store_name, backend: SqliteBackend, backend_opts: [db: db], sweep: false},
        id: :shared_store
      )

      assert {SqliteBackend, ^path} = Store.location(store_name)
      assert :ok = Store.ping(store_name)

      assert :ok = Store.put(store_name, :secrets_v1, "api_key", %{cipher: <<1, 2, 3>>})
      assert {:ok, %{cipher: <<1, 2, 3>>}} = Store.fetch(store_name, :secrets_v1, "api_key")

      assert :ok =
               Store.put(store_name, :secrets_v1, "durable_key", %{v: 1}, durable: true)

      assert :ok =
               Store.compare_and_swap(
                 store_name,
                 :secrets_v1,
                 "durable_key",
                 %{v: 1},
                 %{v: 2},
                 durable: true
               )

      assert {:ok, %{v: 2}} = Store.fetch(store_name, :secrets_v1, "durable_key")
      assert :ok = Store.sync(store_name)

      # Verify rows live in lemon_kv on the shared SQLite server
      assert {:ok, [[2]]} =
               Server.query_all(
                 db,
                 "SELECT COUNT(*) FROM lemon_kv WHERE table_name = 'secrets_v1'"
               )

      # Stopping the Store must NOT stop the shared Sqlite.Server
      :ok = stop_supervised!(:shared_store)
      assert Process.alive?(db)
      assert :ok = Server.ping(db)
    end
  end
end
