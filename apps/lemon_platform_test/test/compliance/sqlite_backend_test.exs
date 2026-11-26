if Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule LemonPlatformTest.SqliteBackendComplianceTest do
    @moduledoc """
    The kit's `BackendCase` run against the platform's durable backend in
    standalone `[path: ...]` mode.

    `:exqlite` is an optional dependency of `lemon_core`, so this module only
    exists when it is available — the same guard a third-party backend built on
    an optional driver would need.
    """

    use LemonPlatformTest.BackendCase,
      async: true,
      backend: LemonCore.Store.SqliteBackend,
      backend_opts: {__MODULE__, :backend_opts},
      persistent: true

    def backend_opts(context), do: [path: Path.join(context.tmp_dir, "compliance.sqlite3")]
  end

  defmodule LemonPlatformTest.SqliteBackendSharedDbComplianceTest do
    @moduledoc """
    The kit's `BackendCase` run against `LemonCore.Store.SqliteBackend` in
    shared-DB (`[db: LemonCore.Sqlite.Server]`) mode.
    """

    use LemonPlatformTest.BackendCase,
      async: true,
      backend: LemonCore.Store.SqliteBackend,
      backend_opts: {__MODULE__, :backend_opts},
      persistent: true

    def backend_opts(context) do
      path = Path.join(context.tmp_dir, "shared_compliance.sqlite3")
      name = :"shared_compliance_db_#{:erlang.phash2(path)}"

      server =
        case Process.whereis(name) do
          pid when is_pid(pid) ->
            pid

          nil ->
            {:ok, pid} =
              ExUnit.Callbacks.start_supervised(
                {LemonCore.Sqlite.Server, name: name, path: path, sweep: false},
                id: name
              )

            pid
        end

      [db: server]
    end
  end
end
