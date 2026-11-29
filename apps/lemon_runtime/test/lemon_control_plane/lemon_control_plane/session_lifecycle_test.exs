defmodule LemonControlPlane.SessionLifecycleTest do
  use ExUnit.Case, async: false

  alias LemonCore.{
    AgentIdentity,
    ChatStateStore,
    LifecycleFenceStore,
    PolicyStore,
    RunStore,
    SessionMetadataStore,
    Store
  }

  alias LemonControlPlane.SessionLifecycle
  alias LemonSkills.Context

  setup do
    clear_metadata()
    :ok
  end

  defmodule FailingRunStore do
    def list_sessions, do: raise("private store failure /tmp/not-for-users")
    def history(_session_key, _opts), do: []
  end

  # Fails exactly one backend read of one row, then behaves like EtsBackend.
  defmodule OneShotReadFault do
    @behaviour LemonCore.Store.Backend
    alias LemonCore.Store.EtsBackend

    def fail_next_get(table, key), do: :persistent_term.put({__MODULE__, table, key}, true)

    def get(state, table, key) do
      if :persistent_term.get({__MODULE__, table, key}, false) do
        :persistent_term.erase({__MODULE__, table, key})
        {:error, :transient_read_failure}
      else
        EtsBackend.get(state, table, key)
      end
    end

    defdelegate init(opts), to: EtsBackend
    defdelegate put(state, table, key, value), to: EtsBackend
    defdelegate put_new(state, table, key, value), to: EtsBackend
    defdelegate delete(state, table, key), to: EtsBackend
    defdelegate list(state, table), to: EtsBackend
    defdelegate sync(state), to: EtsBackend
    defdelegate sweep(state, table, predicate), to: EtsBackend
    defdelegate compare_and_delete_many(state, entries), to: EtsBackend
  end

  @tag :tmp_dir
  test "session references use the canonical redacted lifecycle export", %{tmp_dir: root} do
    suffix = unique_suffix()
    session_key = "agent:context_session_#{suffix}:main"
    run_id = "context-session-run-#{suffix}"
    secret = "context-session-secret-#{suffix}"
    on_exit(fn -> cleanup_sessions([session_key]) end)

    :ok =
      RunStore.finalize(run_id, %{
        session_key: session_key,
        agent_id: "context_session_#{suffix}",
        origin: :cli,
        prompt: "api_key=#{secret}",
        completed: %{ok: true, answer: "Bearer #{secret}"}
      })

    assert eventually(fn -> SessionLifecycle.get(session_key) != nil end)

    assert {:ok, result} = Context.resolve("@session:#{session_key}", root: root)
    assert result.selected_text =~ "Redacted export: yes"
    refute result.selected_text =~ secret
    refute inspect(result) =~ session_key
  end

  test "history preserves action identity across newest-first tool phases" do
    suffix = unique_suffix()
    key = "agent:lifecycle_action_#{suffix}:main"
    run_id = "run-action-#{suffix}"
    on_exit(fn -> cleanup_sessions([key]) end)

    events =
      for phase <- [:started, :updated, :completed] do
        %{
          __event__: :action_event,
          action: %{
            id: "same-action",
            title: "Inspect source",
            kind: :tool,
            detail: %{name: "read"}
          },
          phase: phase,
          ok: phase == :completed
        }
      end

    seed_session(key, run_id, "Inspect source", "Finished", events)
    assert [history] = SessionLifecycle.history(key)

    assert Enum.map(history.tools, &{&1.action_id, &1.phase}) ==
             [
               {"same-action", "completed"},
               {"same-action", "updated"},
               {"same-action", "started"}
             ]

    assert Enum.map(history.tools, & &1.id) == List.duplicate("same-action", 3)
  end

  test "history preserves native tool-call identity independently of event action identity" do
    suffix = unique_suffix()
    key = "agent:lifecycle_native_tool_#{suffix}:main"
    run_id = "run-native-tool-#{suffix}"
    on_exit(fn -> cleanup_sessions([key]) end)

    events =
      for phase <- [:started, :updated, :completed] do
        %{
          __event__: :action_event,
          action: %{
            id: "logical-#{phase}",
            title: "Run consumer",
            kind: :tool,
            detail: %{"name" => "bash", "tool_call_id" => "native-tool"}
          },
          phase: phase,
          ok: phase == :completed
        }
      end

    seed_session(key, run_id, "Run consumer", "Finished", events)
    assert [history] = SessionLifecycle.history(key)

    assert Enum.map(history.tools, &{&1.id, &1.action_id, &1.phase}) ==
             [
               {"native-tool", "logical-completed", "completed"},
               {"native-tool", "logical-updated", "updated"},
               {"native-tool", "logical-started", "started"}
             ]
  end

  test "lists, filters, pins, archives, and searches metadata plus redacted history" do
    suffix = unique_suffix()
    first = "agent:lifecycle_#{suffix}:web:browser:unknown:first"
    second = "agent:lifecycle_#{suffix}:web:browser:unknown:second"

    on_exit(fn -> cleanup_sessions([first, second]) end)

    seed_session(first, "run-first-#{suffix}", "Plan lunar launch", "Checklist complete")
    seed_session(second, "run-second-#{suffix}", "Review citrus budget", "Budget ready")

    assert {:ok, first_row} =
             SessionLifecycle.patch(first, %{title: "Launch room", pinned: true, archived: false})

    assert first_row.title == "Launch room"
    assert first_row.pinned == true

    assert {:ok, second_row} =
             SessionLifecycle.patch(second, %{title: "Budget room", archived: true})

    assert second_row.archived == true

    result = SessionLifecycle.list(agent_id: "lifecycle_#{suffix}", archived: false)
    assert Enum.map(result.sessions, & &1.session_key) == [first]

    result = SessionLifecycle.list(query: "citrus budget")
    assert Enum.map(result.sessions, & &1.session_key) == [second]

    result = SessionLifecycle.list(query: "launch room", pinned: true)
    assert Enum.map(result.sessions, & &1.session_key) == [first]
  end

  test "ignores malformed legacy session-index rows without hiding valid sessions" do
    suffix = unique_suffix()
    session_key = "agent:lifecycle_malformed_#{suffix}:main"
    malformed_key = "malformed-session-row-#{suffix}"

    on_exit(fn ->
      cleanup_sessions([session_key])
      Store.delete(:sessions_index, malformed_key)
    end)

    seed_session(session_key, "run-malformed-#{suffix}", "valid prompt", "valid answer")
    assert :ok = Store.put(:sessions_index, malformed_key, %{session_key: nil, run_count: 1})

    result = SessionLifecycle.list(query: "lifecycle_malformed_#{suffix}")

    assert Enum.map(result.sessions, & &1.session_key) == [session_key]
  end

  test "statistics are exact for matched rows, bounded, stable, redacted, and filter-consistent" do
    suffix = unique_suffix()
    prefix = "stats_#{suffix}"
    malformed_key = "malformed-stats-row-#{suffix}"

    rows = [
      {"agent:#{prefix}:one", "alpha", :cli, 3, false, false},
      {"agent:#{prefix}:two", "alpha", :cli, 2, true, false},
      {"agent:#{prefix}:three", "beta", :web, 5, false, true},
      {"agent:#{prefix}:four", "gamma", :web, 7, false, false},
      {"agent:#{prefix}:five", "/Users/private/token=planted-secret", :api, 11, false, false}
    ]

    on_exit(fn ->
      cleanup_sessions(Enum.map(rows, &elem(&1, 0)))
      RunStore.delete_session_index(malformed_key)
    end)

    rows
    |> Enum.with_index()
    |> Enum.each(fn {{session_key, agent_id, origin, run_count, pinned, archived}, i} ->
      timestamp = 1_700_000_000_000 + i

      :ok =
        RunStore.put_session_index_for_test(session_key, %{
          session_key: session_key,
          agent_id: agent_id,
          origin: origin,
          created_at_ms: timestamp,
          updated_at_ms: timestamp,
          run_count: run_count
        })

      if pinned or archived do
        assert {:ok, _} =
                 SessionLifecycle.patch(session_key, %{pinned: pinned, archived: archived})
      end
    end)

    assert :ok =
             RunStore.put_session_index_for_test(malformed_key, %{
               session_key: nil,
               run_count: 999
             })

    assert {:ok, report} = SessionLifecycle.stats(query: prefix, group_limit: 2)
    listed = SessionLifecycle.list(query: prefix, limit: 100)

    assert report.version == 1
    assert report.redacted
    assert report.totals.matched_sessions == listed.matched
    assert report.totals.matched_sessions == 5
    assert report.totals.active_sessions == 4
    assert report.totals.archived_sessions == 1
    assert report.totals.pinned_sessions == 1
    assert report.totals.runs == 28
    assert report.totals.oldest_updated_at_ms == 1_700_000_000_000
    assert report.totals.newest_updated_at_ms == 1_700_000_000_004

    assert report.breakdowns.agents.entries == [
             %{value: "alpha", count: 2},
             %{value: "beta", count: 1}
           ]

    assert report.breakdowns.agents.distinct == 4
    assert report.breakdowns.agents.omitted == 2

    # The deterministic tie-breaker is ascending value.
    assert report.breakdowns.origins.entries == [
             %{value: "cli", count: 2},
             %{value: "web", count: 2}
           ]

    assert {:ok, expanded} = SessionLifecycle.stats(query: prefix, group_limit: 50)
    serialized = inspect(expanded)
    refute serialized =~ "/Users/private"
    refute serialized =~ "planted-secret"
    refute serialized =~ "agent:#{prefix}"
    assert serialized =~ "redacted:"
    assert report.cleanup.max_dimension_entries == 2
    assert report.cleanup.includes_prompts == false
  end

  test "statistics expose stable empty and unavailable results without leaking errors" do
    assert {:ok, empty} =
             SessionLifecycle.stats(agent_id: "definitely_missing_#{unique_suffix()}")

    assert empty.totals.matched_sessions == 0
    assert empty.totals.runs == 0
    assert empty.totals.oldest_updated_at_ms == nil
    assert empty.breakdowns.agents.entries == []
    assert empty.breakdowns.origins.entries == []

    assert {:error, :session_store_unavailable} =
             SessionLifecycle.stats([], FailingRunStore)
  end

  test "returns full resumable history only when callers explicitly disable redaction" do
    suffix = unique_suffix()
    session_key = "agent:resume_#{suffix}:main"
    secret = "resume-secret-#{suffix}"

    on_exit(fn -> cleanup_sessions([session_key]) end)

    seed_session(
      session_key,
      "run-resume-#{suffix}",
      "token=#{secret}",
      "Bearer #{secret}",
      [
        %{
          __event__: :action_event,
          action: %{title: "exec", kind: :tool, detail: %{token: secret}},
          ok: true
        }
      ]
    )

    [safe] = SessionLifecycle.history(session_key)
    refute inspect(safe) =~ secret
    assert [%{kind: "tool", title: "exec"}] = Enum.map(safe.tools, &Map.take(&1, [:kind, :title]))

    [full] = SessionLifecycle.history(session_key, redact: false)
    assert full.prompt =~ secret
    assert full.answer =~ secret
    assert inspect(full.tools) =~ secret
  end

  test "exports deterministic selected fields with redaction and omission metadata" do
    suffix = unique_suffix()
    session_key = "agent:export_#{suffix}:main"
    secret = "export-secret-#{suffix}"

    on_exit(fn -> cleanup_sessions([session_key]) end)

    seed_session(
      session_key,
      "run-export-#{suffix}",
      "api_key=#{secret}",
      "Bearer #{secret}",
      [
        %{
          __event__: :action_event,
          action: %{
            title: "request",
            kind: :http,
            detail: %{api_key: secret, body: "Bearer #{secret}"}
          },
          ok: false,
          message: "token=#{secret}"
        }
      ]
    )

    assert {:ok, json} = SessionLifecycle.export(session_key, format: :json)
    assert json.redacted == true
    assert json.run_count == 1
    assert byte_size(json.sha256) == 64
    assert json.filename =~ ".json"
    refute json.content =~ secret

    decoded = Jason.decode!(json.content)
    assert decoded["redacted"] == true
    refute Map.has_key?(hd(decoded["runs"]), "rawEvents")
    refute Map.has_key?(hd(decoded["runs"]), "runRecord")

    assert {:ok, markdown} = SessionLifecycle.export(session_key, format: :markdown)
    assert markdown.filename =~ ".md"
    assert markdown.content =~ "Redacted export: yes"
    refute markdown.content =~ secret

    assert {:error, :unsupported_format} = SessionLifecycle.export(session_key, format: :pdf)
  end

  test "markdown export backslash-escapes special characters without backreference corruption" do
    suffix = unique_suffix()
    session_key = "agent:md_export_#{suffix}:main"
    secret = "md-secret-#{suffix}"
    on_exit(fn -> cleanup_sessions([session_key]) end)

    seed_session(
      session_key,
      "run-md-#{suffix}",
      "prompt api_key=#{secret}",
      "answer",
      [
        %{
          __event__: :action_event,
          action: %{title: "read_file [a] <b> #1 *x* `c`", kind: :my_tool},
          ok: true,
          message: "done"
        }
      ]
    )

    assert {:ok, %{content: content}} = SessionLifecycle.export(session_key, format: :markdown)

    assert content =~ "my\\_tool"
    assert content =~ "read\\_file \\[a\\] \\<b\\> \\#1 \\*x\\* \\`c\\`"
    assert content =~ "md\\_export\\_#{suffix}"
    refute content =~ "\\1"
    refute content =~ secret
  end

  test "html export is self-contained and escapes every interpolated value" do
    suffix = unique_suffix()
    session_key = "agent:export_html_#{suffix}:main"
    on_exit(fn -> cleanup_sessions([session_key]) end)

    seed_session(
      session_key,
      "run-html-#{suffix}",
      "<script>alert('x')</script> & \"quoted\"",
      "<img src=x onerror=alert(1)>",
      [
        %{
          __event__: :action_event,
          action: %{title: "<b>tool</b>", kind: :http},
          ok: true,
          message: "done"
        }
      ]
    )

    assert {:ok, html} = SessionLifecycle.export(session_key, format: "html")
    assert html.format == :html
    refute html.content =~ "<script"
    refute html.content =~ "<img"
    refute html.content =~ "<b>tool"

    assert html.content =~
             "&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt; &amp; &quot;quoted&quot;"

    assert html.content =~ "&lt;img src=x onerror=alert(1)&gt;"
    assert html.content =~ "&lt;b&gt;tool&lt;/b&gt;"
  end

  test "jsonl export emits a session record then one compact run record per line" do
    suffix = unique_suffix()
    session_key = "agent:export_jsonl_#{suffix}:main"
    secret = "jsonl-secret-#{suffix}"
    on_exit(fn -> cleanup_sessions([session_key]) end)

    seed_session(session_key, "run-jsonl-#{suffix}", "api_key=#{secret}", "answer", [])

    assert {:ok, jsonl} = SessionLifecycle.export(session_key, format: :jsonl)
    refute jsonl.content =~ secret

    lines = String.split(jsonl.content, "\n", trim: true)
    assert length(lines) == 1 + jsonl.run_count
    records = Enum.map(lines, &Jason.decode!/1)

    assert [%{"type" => "session", "redacted" => true}, %{"type" => "run", "answer" => "answer"}] =
             records
  end

  test "guarded prune binds parameters and exact candidates, excludes pins, and verifies deletion" do
    suffix = unique_suffix()
    stale = "agent:prune_#{suffix}:main:stale"
    pinned = "agent:prune_#{suffix}:main:pinned"
    fresh = "agent:prune_#{suffix}:main:fresh"
    now = System.system_time(:millisecond)
    threshold = now - 10_000

    on_exit(fn -> cleanup_sessions([stale, pinned, fresh]) end)

    seed_session(stale, "run-prune-stale-#{suffix}", "old", "done", [], now - 20_000)
    seed_session(pinned, "run-prune-pinned-#{suffix}", "old pin", "done", [], now - 20_000)
    seed_session(fresh, "run-prune-fresh-#{suffix}", "new", "done", [], now)

    assert {:ok, _} = SessionLifecycle.patch(stale, %{archived: true})
    assert {:ok, _} = SessionLifecycle.patch(pinned, %{archived: true, pinned: true})
    assert {:ok, _} = SessionLifecycle.patch(fresh, %{archived: true})
    assert :ok = ChatStateStore.put(stale, %{messages: ["private"]})
    assert :ok = PolicyStore.put_session(stale, %{model: "private"})

    assert {:ok, preview} = SessionLifecycle.prune(older_than_ms: threshold)
    assert preview.dry_run == true
    assert preview.archived_only == true
    assert preview.include_pinned == false
    assert preview.candidate_session_keys == [stale]
    assert SessionLifecycle.get(stale)

    assert {:error, :confirmation_required} =
             SessionLifecycle.prune(older_than_ms: threshold, dry_run: false)

    assert {:ok, _} = SessionLifecycle.patch(stale, %{title: "candidate changed"})

    assert {:error, :confirmation_mismatch} =
             SessionLifecycle.prune(
               older_than_ms: threshold,
               dry_run: false,
               confirm_token: preview.confirmation_token
             )

    assert {:ok, refreshed} = SessionLifecycle.prune(older_than_ms: threshold)

    # Without a fenced delete, no deletion can hold the session's fence.
    assert {:error, {:partial_failure, %{deleted_count: 0, failures: [failure]}}} =
             SessionLifecycle.prune(
               older_than_ms: threshold,
               dry_run: false,
               confirm_token: refreshed.confirmation_token
             )

    assert failure.reason == :fence_generation_required
    assert SessionLifecycle.get(stale)

    assert {:ok, executed} =
             SessionLifecycle.prune(
               older_than_ms: threshold,
               dry_run: false,
               confirm_token: refreshed.confirmation_token,
               fenced_delete: &LemonCore.TestSupport.SessionCleanup.delete/2
             )

    assert executed.verified == true
    assert executed.deleted_session_keys == [stale]
    assert SessionLifecycle.get(stale) == nil
    assert RunStore.history(stale, limit: 1) == []
    assert ChatStateStore.get(stale) == nil
    assert PolicyStore.fetch_session(stale) == {:ok, nil}
    assert SessionMetadataStore.get(stale).archived == false
    assert SessionLifecycle.get(pinned)
    assert SessionLifecycle.get(fresh)
  end

  test "prune never deletes a session pinned after preview when a candidate read fails" do
    suffix = unique_suffix()
    key = "agent:prune_pin_race_#{suffix}:main"
    on_exit(fn -> cleanup_sessions([key]) end)

    # Older than every other session in the shared Store, so it is the only candidate.
    seed_session(key, "run-prune-pin-race-#{suffix}", "old", "done", [], 1_000)
    threshold = 2_000

    assert {:ok, preview} = SessionLifecycle.prune(older_than_ms: threshold, archived_only: false)
    assert preview.candidate_session_keys == [key]

    assert {:ok, _} = SessionLifecycle.patch(key, %{pinned: true})

    armed = :atomics.new(1, [])
    :atomics.put(armed, 1, 1)

    LemonRuntime.CoreDB.put_test_hook(fn
      :query_one, %{sql: sql, params: [^key]} ->
        if String.contains?(sql, "session_metadata") and
             :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
          {:error, :injected_read_fault}
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)

    result =
      try do
        SessionLifecycle.prune(
          older_than_ms: threshold,
          archived_only: false,
          dry_run: false,
          confirm_token: preview.confirmation_token,
          fenced_delete: &LemonCore.TestSupport.SessionCleanup.delete/2
        )
      after
        LemonRuntime.CoreDB.clear_test_hook()
      end

    assert {:error, _reason} = result
    assert SessionLifecycle.get(key)
    assert SessionMetadataStore.get(key).pinned
    assert RunStore.history(key, limit: 1) != []
  end

  test "restores ancillary state and preserves runs when the final canonical delete fails" do
    suffix = unique_suffix()
    session_key = "agent:delete_failure_#{suffix}:main"

    on_exit(fn -> cleanup_sessions([session_key]) end)
    seed_session(session_key, "run-delete-failure-#{suffix}", "keep me", "still here")
    assert {:ok, _} = SessionLifecycle.patch(session_key, %{title: "Keep", pinned: true})
    assert :ok = ChatStateStore.put(session_key, %{messages: ["keep"]})
    assert :ok = PolicyStore.put_session(session_key, %{model: "keep-model"})
    identity_id = "session://" <> session_key
    old_name = "failure_old_#{suffix}"
    new_name = "failure_new_#{suffix}"
    assert {:ok, _} = AgentIdentity.register("operator", identity_id, %{name: old_name})

    assert {:error, :injected_commit_failure} =
             LemonCore.TestSupport.SessionCleanup.delete(session_key,
               run_delete_fun: fn ^session_key ->
                 assert {:ok, _} = AgentIdentity.rename("operator", identity_id, new_name)
                 {:error, :injected_commit_failure}
               end
             )

    assert SessionLifecycle.get(session_key)
    assert RunStore.history(session_key, limit: 1) != []
    assert ChatStateStore.get(session_key).messages == ["keep"]
    assert PolicyStore.fetch_session(session_key) == {:ok, %{model: "keep-model"}}
    assert SessionMetadataStore.get(session_key).title == "Keep"
    assert SessionMetadataStore.get(session_key).pinned == true

    assert {:ok, %{id: ^identity_id, name: ^new_name}} =
             AgentIdentity.resolve("operator", identity_id)

    assert {:error, :not_found} = AgentIdentity.resolve("operator", old_name)
  end

  test "verified deletion releases the identity without deleting a reused old handle" do
    suffix = unique_suffix()
    first = "agent:identity_delete_first_#{suffix}:main"
    second = "agent:identity_delete_second_#{suffix}:main"
    first_id = "session://" <> first
    second_id = "session://" <> second
    old_name = "delete_old_#{suffix}"
    new_name = "delete_new_#{suffix}"
    on_exit(fn -> cleanup_sessions([first, second]) end)

    seed_session(first, "run-identity-first-#{suffix}", "first", "first answer")
    seed_session(second, "run-identity-second-#{suffix}", "second", "second answer")
    assert {:ok, _} = AgentIdentity.register("operator", first_id, %{name: old_name})
    assert {:ok, _} = AgentIdentity.rename("operator", first_id, new_name)
    assert {:ok, _} = AgentIdentity.register("operator", second_id, %{name: old_name})

    assert {:ok, %{verified: true}} = LemonCore.TestSupport.SessionCleanup.delete(first)
    assert {:error, :not_found} = AgentIdentity.resolve("operator", first_id)
    assert {:error, :not_found} = AgentIdentity.resolve("operator", new_name)
    assert {:ok, %{id: ^second_id}} = AgentIdentity.resolve("operator", old_name)
    assert {:ok, _} = AgentIdentity.rename("operator", second_id, new_name)
  end

  test "recreation in the verified-delete gap preserves the replacement identity and handle" do
    suffix = unique_suffix()
    key = "agent:identity_delete_gap_#{suffix}:main"
    id = "session://" <> key
    old_name = "gap_old_#{suffix}"
    new_name = "gap_new_#{suffix}"

    on_exit(fn ->
      AgentIdentity.remove("operator", id)
      cleanup_sessions([key])
    end)

    seed_session(key, "run-delete-gap-#{suffix}", "original", "original answer")
    assert {:ok, original} = RunStore.ensure_session_incarnation(key)
    assert {:ok, _} = AgentIdentity.register("operator", id, %{name: old_name})
    test = self()

    deleter =
      Task.async(fn ->
        receive do: (:delete -> LemonCore.TestSupport.SessionCleanup.delete(key))
      end)

    barrier = make_ref()

    # Suspend only the deleter after its strict missing-index verification,
    # right before it reads the identity snapshot. Other callers remain runnable.
    armed = :atomics.new(1, [])
    :atomics.put(armed, 1, 1)

    LemonRuntime.CoreDB.put_test_hook(fn
      :query_one, %{sql: sql, params: ["operator"]} ->
        if self() == deleter.pid and String.contains?(sql, "agent_identities") and
             :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
          send(test, :identity_release_paused)
          receive do: (:serve_identity_snapshot -> :ok)
          :passthrough
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)

    try do
      send(deleter.pid, :delete)
      assert_receive :identity_release_paused, 5_000
      Process.put(barrier, :paused)
      LemonRuntime.CoreDB.clear_test_hook()
      assert {:ok, nil} = RunStore.fetch_session_index(key)
      assert :ok = RunStore.create_session_index(key, "identity_delete_gap_#{suffix}", :web)
      assert {:ok, replacement} = RunStore.ensure_session_incarnation(key)
      refute replacement.incarnation == original.incarnation

      assert :ok =
               RunStore.update_session_index_for_test(key, fn entry ->
                 %{entry | created_at_ms: original.created_at_ms}
               end)

      assert {:ok, _} = AgentIdentity.register("operator", id, %{name: new_name})
      send(deleter.pid, :serve_identity_snapshot)
      Process.put(barrier, :released)
      assert {:ok, %{verified: true}} = Task.await(deleter, 5_000)

      assert {:ok, %{id: ^id, name: ^new_name, incarnation: incarnation}} =
               AgentIdentity.resolve("operator", new_name)

      refute incarnation == original.incarnation
      assert {:error, :not_found} = AgentIdentity.resolve("operator", old_name)
      assert {:ok, %{incarnation: ^incarnation}} = RunStore.ensure_session_incarnation(key)
    after
      LemonRuntime.CoreDB.clear_test_hook()

      if Process.delete(barrier) == :paused and Process.alive?(deleter.pid),
        do: send(deleter.pid, :serve_identity_snapshot)

      if Process.alive?(deleter.pid) do
        Task.shutdown(deleter, :brutal_kill)
      end
    end
  end

  test "reset previews by default without mutating and requires a matching single-use token" do
    key = "agent:reset_unit_#{unique_suffix()}:main"
    seed_session(key, "run-reset-1", "hello", "world")
    :ok = ChatStateStore.put(key, %{last_engine: "lemon", last_resume_token: "tok-1"})
    :ok = PolicyStore.put_session(key, %{model: "test-model"})
    on_exit(fn -> cleanup_sessions([key]) end)

    assert {:ok, 1} = RunStore.fetch_history_count(key)

    assert {:ok, preview} = SessionLifecycle.reset(key)
    assert preview.dry_run == true
    assert preview.verified == false
    assert preview.run_history_count == 1
    assert preview.has_chat_state == true
    assert preview.has_session_policy == true
    assert is_binary(preview.confirm_token) and preview.confirm_token != ""
    assert is_binary(preview.digest) and preview.digest != ""

    # Preview mutates nothing.
    assert {:ok, 1} = RunStore.fetch_history_count(key)
    assert ChatStateStore.get(key) != nil
    assert {:ok, %{model: "test-model"}} = PolicyStore.fetch_session(key)

    # Confirming without a token is refused.
    assert {:error, :confirmation_required} =
             SessionLifecycle.reset(key, dry_run: false, fence_generation: "unused")

    # Confirming with a valid token under a fence resets and consumes the token.
    assert {:ok, %{verified: true, dry_run: false}} =
             LemonCore.TestSupport.SessionCleanup.reset(key)

    assert {:ok, 0} = RunStore.fetch_history_count(key)
    assert ChatStateStore.get(key) == nil
    assert {:ok, nil} = PolicyStore.fetch_session(key)

    # Replaying the earlier preview token fails with :confirmation_mismatch.
    assert {:ok, %{generation: gen}} =
             LemonCore.LifecycleFenceStore.acquire(key, self(), :reset, "replay-check")

    try do
      assert {:error, :confirmation_mismatch} =
               SessionLifecycle.reset(key,
                 dry_run: false,
                 confirm_token: preview.confirm_token,
                 fence_generation: gen
               )
    after
      LemonCore.LifecycleFenceStore.release(key, gen)
    end
  end

  test "reset fails closed on an unreadable row: no preview, and a confirmation mutates nothing" do
    key = "agent:reset_unreadable_#{unique_suffix()}:main"
    seed_session(key, "run-reset-unreadable-#{unique_suffix()}", "hello", "world")
    :ok = ChatStateStore.put(key, %{last_engine: "lemon", last_resume_token: "kept"})
    :ok = PolicyStore.put_session(key, %{model: "kept-model"})
    on_exit(fn -> cleanup_sessions([key]) end)

    fail_next = :atomics.new(1, [])

    LemonRuntime.CoreDB.put_test_hook(fn
      :query_one, %{sql: sql, params: [^key]} ->
        if String.contains?(sql, "session_metadata") and
             :atomics.compare_exchange(fail_next, 1, 1, 0) == :ok do
          {:error, :injected_read_fault}
        else
          :passthrough
        end

      _op, _meta ->
        :passthrough
    end)

    try do
      # An unreadable row is never previewed as absent state.
      :atomics.put(fail_next, 1, 1)
      assert {:error, :session_store_unavailable} = SessionLifecycle.reset(key)

      assert {:ok, %{confirm_token: token}} = SessionLifecycle.reset(key)
      assert {:ok, %{generation: gen}} = LifecycleFenceStore.acquire(key, self(), :reset, "read")

      try do
        # The confirmation stops before consuming its token or mutating anything.
        :atomics.put(fail_next, 1, 1)

        assert {:error, :session_store_unavailable} =
                 SessionLifecycle.reset(key,
                   dry_run: false,
                   confirm_token: token,
                   fence_generation: gen
                 )

        assert {:ok, 1} = RunStore.fetch_history_count(key)
        assert %{last_resume_token: "kept"} = ChatStateStore.get(key)
        assert {:ok, %{model: "kept-model"}} = PolicyStore.fetch_session(key)

        # The unconsumed token still confirms once the row reads again.
        assert {:ok, %{verified: true}} =
                 SessionLifecycle.reset(key,
                   dry_run: false,
                   confirm_token: token,
                   fence_generation: gen
                 )
      after
        LifecycleFenceStore.release(key, gen)
      end
    after
      LemonRuntime.CoreDB.clear_test_hook()
    end

    assert {:ok, 0} = RunStore.fetch_history_count(key)
    assert ChatStateStore.get(key) == nil
    assert {:ok, nil} = PolicyStore.fetch_session(key)
  end

  defp seed_session(session_key, run_id, prompt, answer, events \\ [], updated_at_ms \\ nil) do
    Enum.each(events, &RunStore.append_event(run_id, &1))

    :ok =
      RunStore.finalize(run_id, %{
        session_key: session_key,
        agent_id: agent_id(session_key),
        origin: :web,
        prompt: prompt,
        completed: %{ok: true, answer: answer}
      })

    assert eventually(fn -> RunStore.history(session_key, limit: 1) != [] end)
    assert eventually(fn -> SessionLifecycle.get(session_key) != nil end)

    if is_integer(updated_at_ms) do
      row = SessionLifecycle.get(session_key)

      RunStore.put_session_index_for_test(session_key, %{
        session_key: session_key,
        agent_id: row.agent_id,
        origin: row.origin,
        created_at_ms: updated_at_ms,
        updated_at_ms: updated_at_ms,
        run_count: row.run_count
      })
    end
  end

  defp cleanup_sessions(session_keys) do
    Enum.each(session_keys, fn session_key ->
      LemonCore.TestSupport.SessionCleanup.delete(session_key)
    end)
  end

  defp clear_metadata do
    SessionMetadataStore.list()
    |> Enum.each(fn {key, _value} -> SessionMetadataStore.delete(key) end)
  end

  defp agent_id(session_key) do
    session_key |> String.split(":") |> Enum.at(1)
  end

  defp unique_suffix, do: System.unique_integer([:positive, :monotonic])

  defp eventually(fun, attempts \\ 100)

  defp eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end

  defp eventually(_fun, 0), do: false
end
