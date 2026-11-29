# Lemon testing lanes

`scripts/test` is the repo-level test runner. CI calls the same lanes, so a
lane that passes locally runs the same commands in CI.

BEAM test lanes require Elixir **1.20.5+** and OTP **29.1.2+**. The runner checks
Elixir before compilation or test setup and fails immediately on older versions
(including 1.20.4, whose regex engine can produce unrelated redaction failures).
The JavaScript-only `clients` and `lemon_bot` lanes do not require Elixir.
`./bin/lemon doctor` reports the Elixir minimum as `runtime.elixir`.
For runner regression tests only, `LEMON_TEST_ELIXIR_VERSION` overrides the
detected version string; it does not select or install a runtime.

## Quick usage

```bash
scripts/test help
scripts/test premerge    # diff format/credo/guards, then affected app tests
scripts/test changed     # affected app tests plus relevant clients/docs checks
scripts/test changed --focused  # quick matching-file pre-check only
scripts/test fast        # what CI's `test` job runs
scripts/test quality     # what CI's `check` job runs
scripts/test clients     # what CI's `clients` job runs
scripts/test lemon_bot   # backend tests, web build and isolated web tests
scripts/test coverage    # nightly coverage lane
scripts/test eval-fast
scripts/test live-eval
scripts/test smoke
scripts/test all
scripts/test path apps/lemon_runtime/test/lemon_core/quality --seed 1
```

## Lanes

| Lane | Runs |
| --- | --- |
| `fast` | `mix compile --warnings-as-errors`, then `mix test --exclude integration` (no coverage). |
| `changed` | Selects the merge-base-to-working-tree diff (including untracked non-ignored files), compiles with warnings as errors, then runs affected apps and reverse dependencies excluding integration; full scope falls back to `fast`. Runs client, Lemon Bot and docs checks when selected. |
| `premerge` | Changed-file format check, changed-file `mix credo` with quality's default configuration, skip-tag guard, changed changelog validation, then `changed --narrow`; stops at the first failure and prints step timings. |
| `quality` | `mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix credo`, the skip-tag guard, `scripts/check_changelog`, `python3 scripts/test_changed_tests.py`, the crash-model mutation-anchor check (`python3 scripts/check_crash_model_mutations.py --anchors`), the docs source-reference check (`scripts/check_docs_source_refs.mjs` and its tests), `shellcheck` on the test/install/update/launcher scripts, the launcher and container self-tests (`scripts/test_lemon_tui_auth.sh`, `test_lemon_launcher_reuse.sh`, `test_lemon_launcher_master_key.sh`, `test_lemon_launcher_cookie.sh`, `test_launcher_dotenv.sh`, `test_bind_loopback_launchers.sh`, `test_lemon_cli_stdio.sh`, `test_lemonup.sh`), the node-join, tunnel and release-verifier self-tests (`scripts/test_join_node.py`, `test_lemon_tunnel.py`, `test_verify_apple_release.py`, `test_verify_release_artifacts.py`), `mix lemon.skill.lint`, `mix lemon.quality`, and the quality/eval-harness tests, including the check that every umbrella module named by `scripts/*.exs` exists. |
| `clients` | `clients/tui`: `bun install --frozen-lockfile`, `bun run check`, `bun run lint`, `bun test`. `clients/lemon-browser-node`: `npm ci`, `typecheck`, `lint`, `build`, `npm test`. |
| `lemon_bot` | Frozen Bun installs in `products/lemon_bot/backend` and `web`; backend `bun test`, then web `bun run build` and `bun run test`. |
| `coverage` | `mix compile --warnings-as-errors`, then `mix test --exclude integration --cover` in a separate VM per app (paths select apps; other arguments go to every run), each with its app's `test_coverage` threshold; the lane fails if any app fails. A shared VM would re-cover-compile apps under already-running processes and fail only under `--cover`. |
| `eval-fast` | `mix lemon.eval --iterations ${LEMON_EVAL_ITERATIONS:-3}` (deterministic eval harness). |
| `live-eval` | `mix lemon.eval --live-model`; needs a live credential (see below). |
| `smoke` | Prints how to run `scripts/product_smoke_local` (`--release` for release-boot parity). |
| `all` | `fast`, `quality`, `eval-fast`, `smoke`. Run `clients` separately when client code changes. |
| `path` | Pass-through to `mix test`, e.g. `scripts/test path apps/coding_agent/test --only some_tag`. |

`mix lemon.quality` checks that local markdown links in tracked
`docs/**/*.md` files resolve, that the generated dependency table in
`docs/architecture_boundaries.md` is current, that the umbrella graph and every
cross-app reference follow `LemonCore.Quality.ArchitecturePolicy`, that no tracked `apps/*/test` file
contains an assertion that cannot fail (see [Tags](#tags)), and that no test
module name is duplicated or layered `_edge_cases`/`_comprehensive`-style test
file sits beside its canonical test (see [Behavior-focused coverage](#behavior-focused-coverage)).
Add `--validate-config` to also validate the runtime config.

`quality` needs `shellcheck`, `python3` and `node` on `PATH`. Client lanes reinstall
dependencies; set `LEMON_TEST_REUSE_NODE_MODULES=1` to reuse existing
`node_modules` in local loops.

Lemon Bot uses the Bun version pinned in `products/lemon_bot/.bun-version`.
Run its entire lane with `scripts/test lemon_bot`, or use `bun test` in
`products/lemon_bot/backend` and **`bun run test`** in `products/lemon_bot/web`.
The web script discovers every `test/**/*.test.ts` and `test/**/*.test.tsx`
and runs each in its own Bun process, stopping on failure. Bun's `mock.restore()`
does not undo `mock.module()` replacements or cached component imports; suites
also install different DOM globals. A single shared-process `bun test` is therefore
not the web suite entrypoint. To run one file, use `bun test ./test/<name>.test.tsx`.

When Bun is installed, `fast` also exercises the production TUI through the
control plane. Install its locked dependencies in a fresh worktree first:
`(cd clients/tui && bun install --frozen-lockfile)`. Release BEAM setup performs
the same install before its deterministic gates.

SVG tests use injected rasterizers by default. The real `rsvg-convert` case carries
the `:rsvg_convert` tag, which the coding-agent helper explicitly excludes when
librsvg is not installed. Install librsvg to include that host-backed coverage.

The real LLDB/DAP integration carries `:lldb_dap`. The coding-agent helper
compiles a trivial program and launches it with batch LLDB once per suite, with
bounded subprocess probes. It excludes the tag if the adapter/compiler is
missing or the host cannot launch the debuggee (including macOS debug permission
denied in a non-interactive session); finding `lldb-dap` alone is not sufficient.

Product and packaged-boot smokes isolate their home/store directories and use
valid, test-only 32-byte secrets keys; no live provider credential is needed.
For packaged CLI coverage, run `scripts/verify_release_runtime_boot` in
`--single TARBALL --profile PROFILE` mode against both locally assembled
`lemon_runtime_min` and `lemon_runtime_full` tarballs.

## Which checks for my diff

Run `scripts/test premerge` before merging a small change. It checks changed
Elixir/HEEx formatting, changed Elixir files with the same Credo settings as
`quality`, skip tags, changed changelogs, and then runs `changed --narrow`, in
that order. Each step reports elapsed time and stops on failure. Both `premerge` and
`changed` accept `--base REF` (default `origin/main`); selection compares the
merge base with the working tree, including untracked non-ignored files.

`--narrow` keeps the changed apps (and data readers) whole but limits every other
affected downstream app to the test files that name a module defined in a
changed lib file (its current or merge-base version). It falls back to whole
apps when shared test support names such a module or a changed lib file defines
no module. A behaviour change that reaches a downstream app only through an
intermediate module is left to PR CI, which still runs affected apps whole.
BEAM lanes install `clients/tui` (`bun install --frozen-lockfile`) when it has no
`node_modules` and lemon_control_plane's TUI wire tests are selected.

Use `scripts/test changed [--base REF] [mix test args...]` to repeat just the
affected work. App changes include transitive reverse dependencies, including
test-only/conditional umbrella dependencies. Shared build/config/tooling inputs
and unknown paths conservatively select the full fast suite, clients and Lemon Bot.
Documentation/client/product/showcase data changes select apps whose lib, test
or priv files reference the exact path or an ancestor of at least two segments;
these data readers do not pull in reverse dependencies. Client changes also run
`clients`; docs changes run `scripts/verify_docs_site` (Node and Python required).
Changes under `products/lemon_bot/` outside `apple/` select `lemon_bot`,
including backend, web, SDK, contracts, lockfiles and the Bun version pin.
Apple-only changes select the separate `apple` CI lane. Both `changed` and
`premerge` run the selected Lemon Bot lane, even when no ExUnit apps are affected.

For an inner loop, `scripts/test changed --focused` runs only existing changed
`*_test.exs` files and conventional `lib/a/b.ex` → `test/a/b_test.exs` matches.
This is a **quick pre-check, not a substitute for the affected-app run**; it can
find no matching tests. Selected client/Lemon Bot/docs checks still run.
Preview the selection with `scripts/changed_tests --focused`; `--format json`
is machine-readable. `--format github` appends `scope`, `apps`, `test_paths`,
`clients`, `docs`, `apple`, and `lemon_bot` to `$GITHUB_OUTPUT`, and a selection
summary to `$GITHUB_STEP_SUMMARY` when set. The `apple` flag selects CI's
dedicated Apple lane; `changed` does not invoke it.

Keep `quality` for repository-wide checks. `scripts/check_changelog` checks
root/app/installer changelogs by default, or named files; Unreleased must be the
first version section, and its bullets must sit under unique Keep a Changelog
subsections. Published release bodies are frozen and retain historical headings.
Version headings must consistently include or omit dates within each file.

Diff checks do not replace the full suite on main after merge, nightly coverage
and repeated regression/eval runs, or release assembly/boot/package checks.
Dialyzer and install verification remain CI responsibilities.
No live provider calls are needed for `premerge` or `changed`.

## CI mapping

| Workflow | Trigger | What it runs |
| --- | --- | --- |
| `ci.yml` | every PR and push to `main`; called by `release.yml` and `nightly.yml`; dispatch | `changes` → `scripts/changed_tests` (PRs: `--base origin/<base>`; other events: `--all`); `check` → `scripts/test quality` + `eval-fast` (PRs: `quality --base origin/<base>`, which formats and credo-checks only changed files unless the diff is full scope; Credo's cross-file checks are authoritative on `main`'s full run); `test (n/N)` → `scripts/test fast --partitions N [selected app test dirs]`; `dialyzer` (advisory full run plus the `scripts/dialyzer_gate.sh` allowlist gate); `install` → `scripts/verify_source_install` + `scripts/verify_install_script`; `clients` → `scripts/test clients`; `history` (PRs only); `CI result` (the one status to require; summarizes failures) |
| `nightly.yml` | daily + dispatch | the full `ci.yml`; `scripts/test coverage` over every app; the prompt/skill/overflow regression files with `--repeat-until-failure 5`; `scripts/test eval-fast` with 20 iterations; the offline latency distribution plus the `:slow` latency-lane test; the credential-free `:integration` cases (`--only provider:error_handling` in `lemon_ai`); the `nightly-red` issue |
| `product-smoke.yml` | PRs touching `apps/**`, weekly, dispatch | Boots a `lemon_runtime_full` release against a local deterministic provider |
| `release-smoke.yml` | release paths, weekly, dispatch | Release assembly and boot matrix |
| `osv-scanner.yml` | lockfile changes, weekly | The only dependency-vulnerability scan (Mix, npm, Bun, SwiftPM lockfiles). Blocking: any finding not accepted (reason + expiry) in `osv-scanner.toml` fails it; `scripts/test_ci_gates.py` (quality lane) pins that every shipped lockfile is scanned and filtered. |
| `docs-site.yml` | `docs/**` changes | VitePress build and link check |
| `release.yml` | tag / dispatch | Skips the gates when `scripts/ci_verified_commit` finds (or waits up to 30 minutes for) a green `ci.yml` push run on the release commit or on an ancestor it differs from only by version fields and changelogs; otherwise calls `ci.yml` itself, so the release runs the same sharded jobs. Then builds and publishes artifacts. |
| `live-eval.yml` | dispatch | `scripts/test live-eval` with repository secrets |
| `packaging.yml` | PRs touching the five Hex packages, `lemon_channels`, `installer/` or the packaging scripts; nightly; dispatch | `scripts/verify_packages` (consumer project, packaged doctor and generated projects built from the unpacked Hex tarballs; required on Elixir 1.20.5 / OTP 29.1.2 and on the declared 1.17.3 / OTP 26.2 floor) and `scripts/verify_generator` (both generator shapes against the checkout) |
| `publish.yml` | `<package>-v<version>` tag / dispatch | `scripts/release_package --verify`, then `--publish-tagged` when `HEX_API_KEY` is set |

In `ci.yml`, pull requests run only what their diff can affect, chosen by
`scripts/changed_tests --base origin/<base>` (see above): the `test` job runs the
selected apps' test directories (one shard for small selections, four when
`coding_agent` or more than six apps are selected, or for full scope); no
selected app skips `test`, `dialyzer` and `install`; `clients`, `lemon_bot`, and `apple` follow their lanes.
`check` always runs. Every other event (pushes to `main`, release preflight,
nightly, dispatch) runs every job over every app, which is what
lets a release reuse a main commit's green run. Cross-app effects that only
appear in the shared umbrella BEAM (an app registering into another's runtime
registry) are therefore caught by `main`'s full run, not by the pull request.
The `lemon_bot` job uses `products/lemon_bot/.bun-version` and calls
`scripts/test lemon_bot`; backend test, web build or web test failures fail the
required `CI result` gate. Main pushes and release/nightly preflights run it
unconditionally.

Pushes to `main` are serialized: one run plus the newest pending one, so a
burst of merges coalesces into a run of the latest commit. When a `main` run
fails, `CI result` opens (or comments on) the `main-red` issue with the failing
jobs and ExUnit tests (`scripts/ci_failure_report`); the next green run closes
it. Check `gh issue list --label main-red` before merging and fix forward first.
Nightly failures do the same with `nightly-red`.

One `deps`/`_build` cache entry per `MIX_ENV` family (`test`, `dev`, `install`) is
saved per main commit by `.github/actions/beam-setup` callers; pull requests
restore main's newest entry and compile incrementally. To reproduce one test
shard locally: `MIX_TEST_PARTITION=2 scripts/test fast --partitions 4`.

## Hermetic test environment

BEAM lanes default to `MIX_ENV=test`, create a per-invocation
`LEMON_TEST_TMPDIR` and `LEMON_STORE_PATH` when unset, and unset ambient
provider, OAuth, cloud, and chat-platform credentials (the list is
`SCRUB_CREDENTIAL_ENV_VARS` in `scripts/test`). `config/test.exs` also points
the store at ETS, starts no channel adapters unless a test opts in, and
disables Honcho and background automation workers.

Every app's `test_helper.exs` starts ExUnit with `capture_log: true`: log
output is printed only for failing tests. Assert on logs with
`ExUnit.CaptureLog.capture_log/2`.

The `coding_agent` helper disables `[features] session_search` in its isolated
home: mocking a session's stream does not mock background project-fact extraction.
Memory fixtures opt in with project config and control extraction explicitly.
Recall-only fixtures omit the capture session key; capacity fixtures monitor their
admitted workers through exit before asserting reuse of stale registry entries.
Recall ingest fixtures also give their supervised ingest worker an explicit
project-config loader and use a server barrier before querying persisted facts,
rather than polling for global ingest to pick up changed feature flags.

Session fixtures pass a per-test `workspace_dir` as well as a temporary working
directory: the isolated test HOME is still shared by concurrent modules.
For an isolated session tree, start a `CodingAgent.SessionSupervisor` (with
`name:`) and a unique `Registry` under the test supervisor, and pass them as
`supervisor:` and `registry:` to `start_session/1` and to `stop_session/2`,
`lookup/2` and `list_sessions/1`. Query and stop only that tree rather than
enumerating or clearing the application's global sessions; test the real
module this way, never an in-file copy of it.

Session/branch/lifecycle fixtures inject `extension_inventory: {[], []}` and
`mcp_tools: []` when discovery is not under test, avoiding shared extension
loader/cache state and configured MCP services. Their ordinary sessions use
explicit tools; the default-tool assertions still request the real built-in
toolset. Temporary working roots live outside the checkout so session discovery
does not inherit repository-local resources.
The two approval-event broadcast cases remain in the small synchronous
`SessionApprovalEventsTest` module because they publish to a shared Bus topic.

Ambient provider/platform credentials are scrubbed before the BEAM starts, from
the single `SCRUB_CREDENTIAL_ENV_VARS` list in `scripts/test`; no Elixir copy
of that list exists. `LemonPlatformTest.Testing.HermeticEnv.with_restored_env/2`
snapshots and restores env vars around synchronous tests that mutate
process-wide env.

Umbrella suites load the shared `LemonPlatformTest.Testing` helpers from
`apps/lemon_platform_test/test_support.exs` in `test_helper.exs`. This avoids
a Mix dependency back to the contract-test kit, which itself depends on the
apps whose contracts it tests.

Tests that call `System.put_env/2` or `System.delete_env/1` should be
`async: false` and restore their changes.

Application environment is shared across umbrella app suites too. Tests that
replace a runtime executor or dispatcher must snapshot it with
`Application.fetch_env/2` and restore the exact value (or absence) on exit.
Cross-app wire tests should explicitly configure the real source-side runtime;
replace only the destination executor when probing remote execution.

Register restoration callbacks before the first mutation or fallible setup
assertion, not at the end of setup: ExUnit cannot run a callback that a failed
setup never registered. Keep restoration separate from fallible resource cleanup.
The synchronous native-followup fixture also scopes its recorder to its own
profile because background tasks can outlive another test. Its setup-failure
regression lets ExUnit restore the override before exercising an unrelated
`cron.abort`, so restoration is checked at the same boundary as the next suite.

Provider-registry fixtures must restore the exact API-to-module mappings they
found, rather than leave the registry empty after extension tests. Provider
stream fixtures use `LemonAi.Types.AssistantMessage` terminal payloads and call
`EventStream.error/2` for errors, not a raw error followed by successful completion.

Controlled provider-outage fixtures own their circuit-breaker and rate-limiter
processes and await terminal health accounting before teardown; injected failures
must not poison another case or a repeated run.

Approval fixtures read pending requests through `LemonCore.ExecApprovalStore`;
the underlying table also retains terminal resolution receipts.

Terminal-event fixtures supply empty tools, extension inventory and MCP tools;
they exercise event handling rather than unrelated resource discovery.
Delegated completion fixtures finalize the durable run summary before publishing
the Bus event, including late reconciliation and store-only poll recovery.
Environment cap/ordering fixtures keep the full filesystem traversal but inject
its probe execution; they must not mistake the valid production deadline result
for deterministic rendering. Large file fixtures run synchronously and use raw
writes to avoid contending with async tests through the shared file server.

LSP owner-lifecycle fixtures monitor the scoped client through exit, then assert
that its exact managed server ID is gone. Unrelated idle-server cleanup can change
the shared manager's active count concurrently; global count deltas are not an
ownership assertion.

Recency/deduplication fixtures use explicit ingestion timestamps, not consecutive
wall-clock reads. Exercise reversed input and equal-timestamp ID tie-breaking
separately so crossing a millisecond cannot change the expected winner.

Submission-shape fixtures use per-test run supervisors and capturing run processes,
not real gateway work that can finish during another test's global count assertions.
Fixtures that deliberately submit real router work run synchronously, abort their
exact run IDs on exit, and await `RunRegistry` removal before teardown completes.
Own database fixtures with `start_supervised!` so shutdown finishes before directory
cleanup; checking `Process.alive?` before stopping a test-linked process is a race.
Atom-safety tests check that each generated untrusted token still fails
`String.to_existing_atom/1`, rather than attributing VM-wide atom growth to one call.

Tests that stop or kill an application-supervised process run a replacement under
the test supervisor (for example `LemonAutomation.TestCronManager.isolate!/0`);
repeated restarts otherwise exhaust the application supervisor's default intensity
and stop the app for every later test. Restore application/system environment in
its own `on_exit` callback, registered before cleanup that calls a service, so a
`:noproc` cleanup failure cannot leak test configuration into other apps.

Aggregation/property and per-delta cost tests should use the semantic dispatcher
seam rather than synchronously rendering every accumulated snapshot through an
adapter/outbox. Own their coalescers with the test supervisor so pending idle
flushes cannot outlive the test's dispatcher configuration. Keep adapter delivery
and live remote-stream assertions in their behavioral suites.

## Crash-model invariants

The `:crash_model` tests are ordinary **fast-lane** ExUnit tests: no integration
tag, provider, network, sleeps or retry timers. StreamData generates 24 traces per
test from fixed seeds (`555001`–`555003`, with a separate replay seed `555003`).
Trace lengths, retries, crash counts and byte selectors are explicitly bounded;
the ExUnit invocation seed does not change the generated sweep.

Focused commands, from the umbrella root:

```bash
mix test apps/lemon_runtime/test/coding_agent/coding_agent/session/crash_model_test.exs \
  apps/lemon_runtime/test/lemon_router/lemon_router/crash_model_test.exs \
  apps/lemon_runtime/test/lemon_channels/lemon_channels/outbox_crash_model_test.exs --seed 1
python3 scripts/check_crash_model_mutations.py
```

The mutation script patches production files one at a time, so run it only in an
idle worktree. `scripts/test quality` runs its `--anchors` mode, which only checks
that each mutation anchor still matches exactly once in its source file.

The coding-agent model writes the real JSONL journal in a disposable writer,
kills its owner, cuts at a generated byte offset and reopens with
`SessionManager.load_from_file/1` and `Persistence.restore_messages_from_session/1`.
It also discards the entire unsynced result suffix after a synced external
intent, including an intent outside the selected navigation branch. The oracle
decodes the surviving bytes independently: a valid but silently truncated
transcript is not sufficient.

The Store-backed models use the test-only
`apps/lemon_platform_test/test/support/crash_model.exs` backend. Its length-framed journal
records a stable byte fence only on Store sync. A crash kills the isolated Store,
retains an arbitrary prefix **at or after that fence**, drops the unsynced suffix,
and reopens through the real Store/domain APIs. Partial final frames are ignored
and removed before subsequent writes. This models the durability contract; it
does not claim to simulate SQLite page/WAL corruption or prove hardware fsync.
SQLite durability and outbox-worker integration retain their own regression tests.

| Invariant | Oracle | Deliberate production-source mutation |
| --- | --- | --- |
| `JournalPrefix` | Every complete journal entry survives exactly once; torn final JSON is ignored. | Reject a torn last line instead of retaining the preceding entries. |
| `TranscriptValid` | Restored calls retain their order and have exactly one result; validator succeeds. | Disable missing-result repair, silently truncating surviving calls. |
| `IntentTruth` | Missing result means `:unknown` with intent, `:not_started` without it; navigation cannot erase intent. | Invert the persisted-intent membership test. |
| `FinishOnce` | `SessionTransitions.active_down/4` removes completed ownership; late events cannot revive it or alter a successor, and Store retains the first terminal summary after reopening. | Retain the old active owner on its matching DOWN. |
| `ReplayOnce` | `RestartCarryover.replay/1` preserves one fixed ID across lost bookkeeping; an idempotent external submission sink starts it once. | Allocate a fresh ID at each replay submission. |
| `OutboxKeys` | Acknowledged items retain their key, payload, FIFO sequence and retry budget; receipts restore confirmed-key dedupe, including nil-key items. | Change the durable-ID-derived fallback delivery key. |

`SessionTransitions` owns active-process termination, not a finalized-run set:
durable summary finality belongs to Store, and fixed-ID admission belongs to the
submission boundary. The replay model supplies that boundary as a test-scoped
idempotent sink; it does not run real executors.

### Mutation evidence

Run the mutation script in an **idle worktree**, never alongside compilation or
other edits. It first requires a green baseline, then patches one exact source
anchor at a time and runs its focused test file. A nonzero exit alone is not
evidence: the script requires an ExUnit failure containing the named invariant's
assertion marker. Compile/setup failures and surviving mutants fail the script.
It restores source bytes in `finally` (including SIGINT/SIGTERM), refuses to
overwrite concurrent edits, and runs the restored baseline again to replace
mutated BEAM files. Six `KILLED <invariant>` lines followed by `PASS` are the
machine-checked evidence; record that output, the exact tested revision and the
focused command/results in the PR. Do not describe unexecuted sweeps as measured.

### Adding an invariant

1. Put the model beside its owning app's tests and reuse `CrashModel` for the
   isolated Store/crash boundary. Declare `stream_data` as `only: :test` in any
   app that uses it directly.
2. Define a small operation generator, a fixed seed and finite trace/sample
   bounds. Include a mandatory minimal witness so mutation detection cannot
   depend on generator luck.
3. Track expected state independently of the production reducer. Assert after
   every operation and after reopening; never cut below an acknowledged sync
   fence when claiming power-loss durability. Arbitrary pre-fence cuts test
   parsing/recovery only, not acknowledged-write retention.
4. Add a named assertion marker (`InvariantName:`) and a compiling, behaviorally
   broken source mutation to `scripts/check_crash_model_mutations.py`. Mutate the
   production behavior, not the oracle, and ensure the same sweep kills it.
5. Extend the table above and the script's focused paths if necessary. Run the
   baseline and mutation script, retain all kill evidence, and keep the test in
   `scripts/test fast`.

## Behavior-focused coverage

Keep one canonical test for each consumer-visible contract. Prefer observable
results, failure boundaries, precedence, state transitions, and concurrency
invariants over module-existence checks, source/documentation string matching,
copied defaults, or assertions that only repeat a mock's reply.

When consolidating overlapping test families, move unique scenarios into the
remaining suite before deleting a file. Provider request snapshots belong beside
their protocol tests; keep omission, authentication, streaming, and error cases
that exercise different branches. Stream and loop coverage must retain terminal
ordering, cancellation, monitoring, and tool-result accounting—not just a
successful return or a nonempty event list.

Each module has one canonical test file, `foo_test.exs` for `Foo`. A separate
file is for a genuinely separate concern (`foo_concurrency_test.exs`), not a
layer of extra cases: `mix lemon.check_duplicate_tests` (run by
`mix lemon.quality`) fails when a `_edge_cases`, `_additional_edge_cases`,
`_comprehensive`, `_extended` or `_consolidation` test file sits beside its
canonical `foo_test.exs`, or declares `FooEdgeCasesTest` (and so on) while
`FooTest` exists. Fold such cases into the canonical file and table-drive the
variants. A facade keeps only tests of what it adds: `LemonAgent.EventStream`
tests its abort-signal, `:agent` event format and cancel-grace options, while
queue, drop-strategy, ownership and cancellation behaviour is tested once
against `LemonAi.EventStream`. Do not keep tests that only check OTP, Jason or
a property test's own generators.

For pruning measurements, distinguish literal source test definitions from
executed tests: parameterized cases, properties, doctests, tags, and moved cases
make those counts differ. Record the baseline revision, exact lane command,
failures, and whether slowest-test reporting serialized the run. Compare timings
only under the same options; a smaller source diff alone does not establish
faster or green CI.

Do not replace an elapsed-time regression with an assertion on its configured
timeout: that no longer exercises waiting past the failure boundary. Likewise,
an immediate mailbox check is not a barrier for work sent by another process.
Keep unique stress, restart, queue-race, and UTF-8 boundary scenarios even when
they are slow; shorten them only when the same observable invariant is retained.

Channel chunking tests assert the payloads delivered to the adapter: content and
ordering, continuation metadata, and first-chunk-only reply, idempotency and
notification identity. A successful enqueue or a live outbox process alone does
not prove these contracts. Keep formatting boundary coverage (UTF-16 entities,
table cells, Unicode splits and resume lines) and cold-start/restart regressions
when trimming slower channel suites.

## Tags

- `:integration` is excluded by default. It marks live provider suites and the
  nightly loopback provider HTTP checks; do not use it to quarantine flaky
  tests or for ordinary deterministic unit tests. A selected live integration
  test whose credential is missing must fail, never pass.
- `:slow` (`lemon_evals`) marks the offline latency-lane test, which boots the
  native runtime; it is excluded by default and runs in nightly's `latency` job.
- `:python3` (`coding_agent`) marks tests that need a `python3` interpreter.
  The app's `test_helper.exs` excludes the tag only when `python3` is missing.
- `:lldb_dap` (`coding_agent`) marks the real debugger smoke. The app excludes
  it when `lldb-dap`, a C compiler, or host debuggee launch is unavailable (see above).
- `:rsvg_convert` (`coding_agent`) marks the real `rsvg-convert` SVG case; excluded
  when librsvg is not installed.
- `:ast_grep` (`coding_agent`) marks tests that need the optional ast-grep CLI.
  The app excludes the tag only when backend discovery fails; set
  `LEMON_AST_GREP_EXECUTABLE` to select an installed release binary.
- `:browser_driver` (`coding_agent`) marks the real-browser smoke in
  `browser_test.exs`. It needs `node`, the built driver
  (`cd clients/lemon-browser-node && npm ci && npm run build`; `dist/` is
  ignored) and Chrome/Chromium on `PATH` or in `LEMON_BROWSER_EXECUTABLE`. The
  helper excludes the tag when one is missing, unless
  `LEMON_TEST_REQUIRE_BROWSER_DRIVER=1` (set by CI's `test` job, which builds
  the driver), where a missing prerequisite fails the run. The smoke serves its
  page from loopback only. On macOS, set `LEMON_BROWSER_EXECUTABLE` to
  `/Applications/Google Chrome.app/Contents/MacOS/Google Chrome`; under the
  suite's isolated `HOME` the test launches it with `--use-mock-keychain`,
  because Chrome without a login keychain stalls every network request.
- `:node` (`lemon_channels`) marks bridge tests that spawn Node; excluded when
  `node` is missing.
- Skip tags (`@tag :skip`, `@tag skip: ...`, `@moduletag :skip`,
  `@describetag :skip`) fail the `quality` lane. Fix the test or give it a
  named tag with a conditional exclude.
- Assertions that cannot fail (`assert true`, `else assert true`,
  `assert :ok`, `refute false`) fail `mix lemon.quality`. Replace an
  `if available? … else assert true` guard with a named conditional-exclude tag.

See [`testing/deterministic-test-patterns.md`](testing/deterministic-test-patterns.md)
for synchronization patterns that replace `Process.sleep/1`.

## Live and manual lanes

Live runs must opt in to real credentials explicitly:

```bash
LEMON_TEST_ALLOW_LIVE_CREDENTIALS=1 scripts/test path apps/<app>/test --include integration
scripts/test live-eval
```

`live-eval` fails before app startup unless one of `LEMON_EVAL_API_KEY`,
`LEMON_EVAL_API_KEY_SECRET`, `INTEGRATION_API_KEY`,
`INTEGRATION_API_KEY_SECRET`, or `ANTHROPIC_API_KEY` is set. The `*_SECRET`
variables name a Lemon secret, so local runs can use the encrypted store:

```bash
./bin/lemon secrets set release_eval_api_key <token>
LEMON_EVAL_API_KEY_SECRET=release_eval_api_key scripts/test live-eval
```

Choose the model with `LEMON_EVAL_PROVIDER`, `LEMON_EVAL_MODEL`,
`LEMON_EVAL_BASE_URL`, and `LEMON_EVAL_API_TYPE`. In CI, dispatch
`live-eval.yml` (`gh workflow run live-eval.yml -f iterations=3`) with the
`LEMON_EVAL_API_KEY` repository secret configured.

`scripts/test path` isolates `LEMON_STORE_PATH`, so resolve secret-store-backed
provider keys into their env var before running live integration tests.

Live provider suites never pass unconfigured: a selected test whose credential
is missing fails in setup. Select only configured providers, for example
`LEMON_TEST_ALLOW_LIVE_CREDENTIALS=1 scripts/test path apps/lemon_ai/test/integration_test.exs --only provider:anthropic`
(also `openai`, `google`, `kimi`, and `all` for two or more providers);
`apps/lemon_ai/test/provider_integration_test.exs` and
`apps/lemon_runtime/test/coding_agent/coding_agent/agent_loop_integration_test.exs` need the
`INTEGRATION_*` variables of `LemonAi.Test.IntegrationConfig`. The
`provider:error_handling` cases use a loopback provider fixture (no external
network or credentials) and run nightly.

The provider-backed automation proofs (`:automation_live`, `lemon_automation`)
and the omp smoke (`:omp_live`) have no CI runner; they need operator
credentials and run only on demand. Each fails, rather than passes, when its
configuration is missing:
`LEMON_TEST_ALLOW_LIVE_CREDENTIALS=1 LEMON_GOAL_JUDGE_MODEL=<provider/model> scripts/test path apps/lemon_runtime/test/lemon_automation/lemon_automation/goal_judge_router_live_test.exs --include integration`
(the kanban proof reads its variables from `kanban_dispatcher_live_test.exs`).

The omp real-binary smoke (lifecycle, approvals bridge, parallel workers) is opt-in:
`LEMON_OMP_LIVE=1 scripts/test path apps/lemon_runtime/test/lemon_omp/lemon_omp/live_smoke_test.exs`.
It uses omp's own credentials and a zero-cost model, not Lemon provider keys.
Every throwaway workspace pins auxiliary model roles to that same `:free` model
and disables model fallback. Required-tool steps allow at most two attempts,
re-prompting only after a completed text-only/nonmatching-tool response, never
after a tool error or an uncertain command acknowledgement. Cancellation,
redirect and SIGKILL wait for a bash-created marker **and** an active bash call;
approval denial must observe a real shared approval request. Required-action
failures include attempt snapshots and an 8 KiB read-only tail of that smoke
session's transcript. Treat these diagnostics as local test output, not an
artifact to commit. Run the complete live file twice consecutively when changing
this smoke, followed by `scripts/test path apps/lemon_omp/test`.
See [omp verification](../apps/lemon_runtime/docs/lemon_omp/AGENTS.md#verification) for overrides.

The remaining manual smoke scripts are not run by CI:
`scripts/live_telegram_matrix.py` (with `scripts/telegram_driver.py`),
`scripts/live_discord_matrix.py`, `scripts/live_provider_fallback_smoke.exs`,
`scripts/live_provider_ownership_smoke.exs`, and
`scripts/live_cron_runtime_restart_smoke.exs`. Despite its name,
`live_provider_ownership_smoke.exs` uses fixture credentials and loopback HTTP
only: it needs no provider login, approval or network call, and
`apps/lemon_runtime/test/coding_agent/coding_agent/session/live_provider_ownership_test.exs`
runs the same probe in the fast lane. MCP has no live smoke script: its
client, transports and fixture server are covered by the deterministic
`apps/lemon_runtime/test/lemon_skills/lemon_mcp` suite (`scripts/test path apps/lemon_runtime/test/lemon_skills/lemon_mcp`).

## Umbrella gotchas

- `mix test apps/<app>` from the umbrella root runs zero tests and reports
  success. Pass test paths (`mix test apps/<app>/test/...`) or run from inside
  the app directory.
- `lemon_channels`, `lemon_gateway`, `lemon_router`, and `lemon_automation`
  suites only run from the umbrella root: their `test_helper.exs` starts apps
  that are not in their own `deps`.
- `lemon_ai` `Auth.*OAuth` tests need `lemon_core` services and fail when run
  from `apps/lemon_ai`; run them from the umbrella root.
