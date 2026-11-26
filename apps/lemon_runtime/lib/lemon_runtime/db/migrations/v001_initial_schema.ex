defmodule LemonRuntime.DB.Migrations.V001InitialSchema do
  @moduledoc """
  Initial unified SQLite schema for `lemon.sqlite3`.

  Defines the slim `lemon_kv` table for Hex-package `LemonCore.Store` callers
  and all relational tables for CodingAgent, core runtime/session lifecycle,
  Router, RoutingFeedback, Web, Automation (Cron/Goals/Kanban/Synthesis),
  ControlPlane, Auth, Nodes, A2A, Channels, Gateway, and CLI device login.
  """

  @version 1
  @name "initial_schema"

  @tables [
    "lemon_kv",
    "coding_tasks",
    "coding_processes",
    "coding_run_graph",
    "coding_parent_questions",
    "node_process_receipts",
    "node_process_generations",
    "session_rewinds",
    "sessions_index",
    "run_terminals",
    "run_terminal_pending",
    "run_history",
    "chat_states",
    "policies",
    "project_overrides",
    "exec_approval_policies",
    "exec_approvals_pending",
    "exec_approval_session_owners",
    "idempotency_entries",
    "introspection_events",
    "session_lifecycle_fences",
    "session_metadata",
    "session_reset_previews",
    "agent_identities",
    "native_session_owners",
    "session_activity_unresolved",
    "provider_management_identities",
    "router_run_admissions",
    "router_abort_tombstones",
    "run_receipts",
    "router_restart_carryover",
    "router_crash_recovery",
    "pending_compactions",
    "native_followup_admissions",
    "agent_message_receipts",
    "agent_messaging_sessions",
    "native_resume_contexts",
    "routing_feedback",
    "web_session_cwds",
    "cron_jobs",
    "cron_runs",
    "cron_audit_events",
    "cron_job_states",
    "cron_failure_notices",
    "cron_settings",
    "goals",
    "kanban_boards",
    "kanban_tasks",
    "synthesis_metrics",
    "synthesis_runner_state",
    "session_tokens",
    "session_token_heads",
    "nodes_registry",
    "nodes_pairing",
    "node_challenges",
    "node_pair_invites",
    "session_maintenance_previews",
    "control_memory_transfers",
    "a2a_contexts",
    "a2a_tasks",
    "a2a_messages",
    "a2a_session_default_contexts",
    "channels_outbox_pending",
    "channels_outbox_receipts",
    "channels_supervision_bindings",
    "channels_supervision_notices",
    "channel_pairing_requests",
    "channel_known_targets",
    "channel_trigger_modes",
    "channel_selected_resumes",
    "telegram_offsets",
    "telegram_message_links",
    "telegram_thread_generations",
    "discord_dedupe",
    "email_message_threads",
    "email_thread_states",
    "email_inbound_idempotency",
    "xmtp_inbound_cursors",
    "sms_inbox",
    "sms_inbox_reservations",
    "webhook_idempotency",
    "webhook_idempotency_responses",
    "provider_device_login_filters"
  ]

  @sql """
  -- 0. Slim KV table (Hex-package tables: secrets_v1, secrets_lock, usage_*, checkpoint_restore_confirmations, plugins)
  CREATE TABLE IF NOT EXISTS lemon_kv (
    table_name TEXT NOT NULL,
    key_blob BLOB NOT NULL,
    value_blob BLOB NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER,
    at_ms INTEGER,
    PRIMARY KEY (table_name, key_blob)
  );
  CREATE INDEX IF NOT EXISTS idx_lemon_kv_expires ON lemon_kv (table_name, expires_at_ms) WHERE expires_at_ms IS NOT NULL;
  CREATE INDEX IF NOT EXISTS idx_lemon_kv_at_ms   ON lemon_kv (table_name, at_ms);

  -- 1. CodingAgent (Replaces 4 DETS files + node_process_receipts/generations + session_rewinds)
  CREATE TABLE IF NOT EXISTS coding_tasks (
    task_id TEXT PRIMARY KEY,
    session_key TEXT,
    parent_run_id TEXT,
    status TEXT NOT NULL,
    record_json TEXT NOT NULL,
    events_json TEXT NOT NULL DEFAULT '[]',
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER
  );
  CREATE INDEX IF NOT EXISTS idx_coding_tasks_session ON coding_tasks (session_key) WHERE session_key IS NOT NULL;
  CREATE INDEX IF NOT EXISTS idx_coding_tasks_parent  ON coding_tasks (parent_run_id) WHERE parent_run_id IS NOT NULL;
  CREATE INDEX IF NOT EXISTS idx_coding_tasks_expires ON coding_tasks (expires_at_ms) WHERE expires_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS coding_processes (
    process_id TEXT PRIMARY KEY,
    owner_key TEXT,
    status TEXT NOT NULL,
    record_json TEXT NOT NULL,
    logs_json TEXT NOT NULL DEFAULT '[]',
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER
  );
  CREATE INDEX IF NOT EXISTS idx_coding_processes_owner   ON coding_processes (owner_key) WHERE owner_key IS NOT NULL;
  CREATE INDEX IF NOT EXISTS idx_coding_processes_expires ON coding_processes (expires_at_ms) WHERE expires_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS coding_run_graph (
    run_id TEXT PRIMARY KEY,
    parent_run_id TEXT,
    status TEXT NOT NULL,
    record_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER
  );
  CREATE INDEX IF NOT EXISTS idx_coding_run_graph_parent  ON coding_run_graph (parent_run_id) WHERE parent_run_id IS NOT NULL;
  CREATE INDEX IF NOT EXISTS idx_coding_run_graph_status  ON coding_run_graph (status, updated_at_ms);
  CREATE INDEX IF NOT EXISTS idx_coding_run_graph_expires ON coding_run_graph (expires_at_ms) WHERE expires_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS coding_parent_questions (
    request_id TEXT PRIMARY KEY,
    child_scope_id TEXT NOT NULL,
    child_run_id TEXT,
    status TEXT NOT NULL,
    record_json TEXT NOT NULL,
    events_json TEXT NOT NULL DEFAULT '[]',
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER
  );
  CREATE UNIQUE INDEX IF NOT EXISTS idx_coding_pq_waiting_scope ON coding_parent_questions (child_scope_id) WHERE status = 'waiting';
  CREATE INDEX IF NOT EXISTS idx_coding_pq_expires              ON coding_parent_questions (expires_at_ms) WHERE expires_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS node_process_receipts (
    receipt_key TEXT PRIMARY KEY,
    node_id TEXT NOT NULL,
    receipt_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_node_proc_receipts_node ON node_process_receipts (node_id);

  CREATE TABLE IF NOT EXISTS node_process_generations (
    node_id TEXT PRIMARY KEY,
    generation INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS session_rewinds (
    token TEXT PRIMARY KEY,
    session_key TEXT NOT NULL,
    record_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_session_rewinds_expires ON session_rewinds (expires_at_ms);

  -- 2. Core / Sessions / Runs / History / Approvals / Router / Routing Feedback / Web
  CREATE TABLE IF NOT EXISTS sessions_index (
    session_key TEXT PRIMARY KEY,
    incarnation TEXT,
    run_count INTEGER NOT NULL DEFAULT 0,
    last_run_id TEXT,
    data_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS run_terminals (
    run_id TEXT PRIMARY KEY,
    session_key TEXT,
    digest TEXT NOT NULL,
    decision_json TEXT NOT NULL,
    finalized_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_run_terminals_session ON run_terminals (session_key) WHERE session_key IS NOT NULL;

  CREATE TABLE IF NOT EXISTS run_terminal_pending (
    run_id TEXT PRIMARY KEY,
    session_key TEXT,
    notification TEXT NOT NULL,
    projections TEXT NOT NULL,
    presentation TEXT NOT NULL,
    failures INTEGER NOT NULL DEFAULT 0,
    payload_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_run_terminal_pending_session ON run_terminal_pending (session_key) WHERE session_key IS NOT NULL;

  CREATE TABLE IF NOT EXISTS run_history (
    session_key TEXT NOT NULL,
    started_at_ms INTEGER NOT NULL,
    run_id TEXT NOT NULL,
    summary_json TEXT NOT NULL,
    events_json TEXT NOT NULL,
    PRIMARY KEY (session_key, started_at_ms, run_id)
  );
  CREATE INDEX IF NOT EXISTS idx_run_history_recent  ON run_history (session_key, started_at_ms DESC);
  CREATE INDEX IF NOT EXISTS idx_run_history_started ON run_history (started_at_ms);

  CREATE TABLE IF NOT EXISTS chat_states (
    scope_key TEXT PRIMARY KEY,
    state_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER
  );
  CREATE INDEX IF NOT EXISTS idx_chat_states_expires ON chat_states (expires_at_ms) WHERE expires_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS policies (
    scope_kind TEXT NOT NULL,
    scope_key TEXT NOT NULL,
    policy_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (scope_kind, scope_key)
  );

  CREATE TABLE IF NOT EXISTS project_overrides (
    scope_key TEXT PRIMARY KEY,
    project_id TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS exec_approval_policies (
    scope_kind TEXT NOT NULL,
    scope_id TEXT NOT NULL,
    tool TEXT NOT NULL,
    action_hash TEXT NOT NULL,
    grant_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (scope_kind, scope_id, tool, action_hash)
  );
  CREATE INDEX IF NOT EXISTS idx_exec_approval_policies_session ON exec_approval_policies (scope_id) WHERE scope_kind = 'session';

  CREATE TABLE IF NOT EXISTS exec_approvals_pending (
    approval_id TEXT PRIMARY KEY,
    owner_key TEXT,
    session_key TEXT,
    status TEXT NOT NULL,
    record_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER
  );
  CREATE INDEX IF NOT EXISTS idx_exec_approvals_owner   ON exec_approvals_pending (owner_key) WHERE owner_key IS NOT NULL;
  CREATE INDEX IF NOT EXISTS idx_exec_approvals_expires ON exec_approvals_pending (expires_at_ms) WHERE expires_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS exec_approval_session_owners (
    session_id TEXT PRIMARY KEY,
    owner_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS idempotency_entries (
    scope TEXT NOT NULL,
    key TEXT NOT NULL,
    value_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    inserted_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER NOT NULL,
    PRIMARY KEY (scope, key)
  );
  CREATE INDEX IF NOT EXISTS idx_idempotency_expires ON idempotency_entries (expires_at_ms);

  CREATE TABLE IF NOT EXISTS introspection_events (
    event_id TEXT PRIMARY KEY,
    ts_ms INTEGER NOT NULL,
    event_type TEXT NOT NULL,
    session_key TEXT,
    run_id TEXT,
    event_json TEXT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_introspection_ts      ON introspection_events (ts_ms DESC);
  CREATE INDEX IF NOT EXISTS idx_introspection_type_ts ON introspection_events (event_type, ts_ms);
  CREATE INDEX IF NOT EXISTS idx_introspection_session ON introspection_events (session_key) WHERE session_key IS NOT NULL;

  CREATE TABLE IF NOT EXISTS session_lifecycle_fences (
    session_key TEXT PRIMARY KEY,
    fence_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS session_metadata (
    session_key TEXT PRIMARY KEY,
    metadata_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS session_reset_previews (
    token TEXT PRIMARY KEY,
    session_key TEXT NOT NULL,
    preview_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_session_reset_previews_expires ON session_reset_previews (expires_at_ms);

  CREATE TABLE IF NOT EXISTS agent_identities (
    scope_key TEXT PRIMARY KEY,
    state_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS native_session_owners (
    resume_key TEXT PRIMARY KEY,
    session_key TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_native_session_owners_session ON native_session_owners (session_key);

  CREATE TABLE IF NOT EXISTS session_activity_unresolved (
    activity_key TEXT PRIMARY KEY,
    session_key TEXT,
    record_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS provider_management_identities (
    role TEXT PRIMARY KEY,
    identity_id TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS router_run_admissions (
    run_id TEXT PRIMARY KEY,
    session_key TEXT,
    state TEXT NOT NULL,
    terminal INTEGER NOT NULL DEFAULT 0,
    entry_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_router_admissions_session ON router_run_admissions (session_key) WHERE session_key IS NOT NULL;

  CREATE TABLE IF NOT EXISTS router_abort_tombstones (
    run_id TEXT PRIMARY KEY,
    tombstone_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER
  );
  CREATE INDEX IF NOT EXISTS idx_router_abort_expires ON router_abort_tombstones (expires_at_ms) WHERE expires_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS run_receipts (
    run_id TEXT PRIMARY KEY,
    session_key TEXT NOT NULL,
    state TEXT NOT NULL,
    effective_mode TEXT,
    target_run_id TEXT,
    terminal INTEGER NOT NULL DEFAULT 0,
    receipt_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_run_receipts_session ON run_receipts (session_key);

  CREATE TABLE IF NOT EXISTS router_restart_carryover (
    recorded_at_ms INTEGER NOT NULL,
    seq_index INTEGER NOT NULL,
    record_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (recorded_at_ms, seq_index)
  );

  CREATE TABLE IF NOT EXISTS router_crash_recovery (
    run_id TEXT PRIMARY KEY,
    descriptor_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS pending_compactions (
    session_key TEXT PRIMARY KEY,
    marker_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS native_followup_admissions (
    profile_id TEXT PRIMARY KEY,
    config_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS agent_message_receipts (
    message_id TEXT PRIMARY KEY,
    row_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS agent_messaging_sessions (
    pair_key TEXT PRIMARY KEY,
    session_key TEXT NOT NULL,
    record_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS native_resume_contexts (
    context_key TEXT PRIMARY KEY,
    digest TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS routing_feedback (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    fingerprint_key TEXT NOT NULL,
    outcome TEXT NOT NULL,
    duration_ms INTEGER,
    recorded_at_ms INTEGER NOT NULL,
    run_id TEXT UNIQUE
  );
  CREATE INDEX IF NOT EXISTS idx_routing_feedback_fp  ON routing_feedback (fingerprint_key, recorded_at_ms DESC);
  CREATE INDEX IF NOT EXISTS idx_routing_feedback_rec ON routing_feedback (recorded_at_ms);

  CREATE TABLE IF NOT EXISTS web_session_cwds (
    session_key TEXT PRIMARY KEY,
    cwd TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  -- 3. Automation (Cron, Goals, Kanban, Synthesis)
  CREATE TABLE IF NOT EXISTS cron_jobs (
    job_id TEXT PRIMARY KEY,
    enabled INTEGER NOT NULL DEFAULT 1,
    next_run_at_ms INTEGER,
    job_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS cron_runs (
    run_id TEXT PRIMARY KEY,
    job_id TEXT NOT NULL,
    status TEXT NOT NULL,
    started_at_ms INTEGER NOT NULL,
    retry_due_at_ms INTEGER,
    run_json TEXT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_cron_runs_job_started ON cron_runs (job_id, started_at_ms DESC);
  CREATE INDEX IF NOT EXISTS idx_cron_runs_retry_due   ON cron_runs (retry_due_at_ms) WHERE retry_due_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS cron_audit_events (
    event_id TEXT PRIMARY KEY,
    job_id TEXT,
    ts_ms INTEGER NOT NULL,
    event_json TEXT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_cron_audit_ts ON cron_audit_events (ts_ms DESC);

  CREATE TABLE IF NOT EXISTS cron_job_states (
    job_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    state_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (job_id, kind)
  );

  CREATE TABLE IF NOT EXISTS cron_failure_notices (
    notice_id TEXT PRIMARY KEY,
    job_id TEXT NOT NULL,
    notice_json TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_cron_notices_job ON cron_failure_notices (job_id, created_at_ms DESC);

  CREATE TABLE IF NOT EXISTS cron_settings (
    setting_key TEXT PRIMARY KEY,
    value_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS goals (
    session_key TEXT PRIMARY KEY,
    status TEXT NOT NULL,
    goal_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_goals_status ON goals (status);

  CREATE TABLE IF NOT EXISTS kanban_boards (
    board_id TEXT PRIMARY KEY,
    board_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS kanban_tasks (
    task_id TEXT PRIMARY KEY,
    board_id TEXT NOT NULL,
    status TEXT NOT NULL,
    task_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_kanban_tasks_board ON kanban_tasks (board_id, status);

  CREATE TABLE IF NOT EXISTS synthesis_metrics (
    metric_key TEXT PRIMARY KEY,
    metric_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS synthesis_runner_state (
    state_key TEXT PRIMARY KEY,
    state_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  -- 4. ControlPlane, Auth, Nodes, A2A, Channels, Gateway, CLI
  CREATE TABLE IF NOT EXISTS session_tokens (
    token TEXT PRIMARY KEY,
    identity_type TEXT NOT NULL,
    identity_id TEXT,
    token_json TEXT NOT NULL,
    issued_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_session_tokens_identity ON session_tokens (identity_type, identity_id);
  CREATE INDEX IF NOT EXISTS idx_session_tokens_expires  ON session_tokens (expires_at_ms);

  CREATE TABLE IF NOT EXISTS session_token_heads (
    identity_key TEXT PRIMARY KEY,
    head_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS nodes_registry (
    node_id TEXT PRIMARY KEY,
    node_name TEXT UNIQUE,
    node_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS nodes_pairing (
    pairing_id TEXT PRIMARY KEY,
    code TEXT UNIQUE,
    pairing_json TEXT NOT NULL,
    expires_at_ms INTEGER,
    updated_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_nodes_pairing_expires ON nodes_pairing (expires_at_ms) WHERE expires_at_ms IS NOT NULL;

  CREATE TABLE IF NOT EXISTS node_challenges (
    challenge_id TEXT PRIMARY KEY,
    challenge_json TEXT NOT NULL,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_node_challenges_expires ON node_challenges (expires_at_ms);

  CREATE TABLE IF NOT EXISTS node_pair_invites (
    invite_id TEXT PRIMARY KEY,
    invite_json TEXT NOT NULL,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_node_pair_invites_expires ON node_pair_invites (expires_at_ms);

  CREATE TABLE IF NOT EXISTS session_maintenance_previews (
    token TEXT PRIMARY KEY,
    session_key TEXT NOT NULL,
    preview_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_sess_maint_session ON session_maintenance_previews (session_key);
  CREATE INDEX IF NOT EXISTS idx_sess_maint_expires ON session_maintenance_previews (expires_at_ms);

  CREATE TABLE IF NOT EXISTS control_memory_transfers (
    transfer_id TEXT PRIMARY KEY,
    transfer_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER
  );

  CREATE TABLE IF NOT EXISTS a2a_contexts (
    direction TEXT NOT NULL,
    peer_id TEXT NOT NULL,
    context_id TEXT NOT NULL,
    agent_id TEXT NOT NULL,
    session_key TEXT,
    turn_count INTEGER NOT NULL DEFAULT 0,
    context_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (direction, peer_id, context_id)
  );

  CREATE TABLE IF NOT EXISTS a2a_tasks (
    task_id TEXT PRIMARY KEY,
    direction TEXT NOT NULL,
    peer_id TEXT NOT NULL,
    owner_agent_id TEXT,
    owner_session_key TEXT,
    task_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_a2a_tasks_peer_dir ON a2a_tasks (direction, peer_id, updated_at_ms DESC);

  CREATE TABLE IF NOT EXISTS a2a_messages (
    peer_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    task_id TEXT NOT NULL,
    message_json TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    PRIMARY KEY (peer_id, message_id)
  );

  CREATE TABLE IF NOT EXISTS a2a_session_default_contexts (
    peer_id TEXT NOT NULL,
    agent_id TEXT NOT NULL,
    session_key TEXT NOT NULL,
    context_id TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (peer_id, agent_id, session_key)
  );

  CREATE TABLE IF NOT EXISTS channels_outbox_pending (
    durable_id TEXT PRIMARY KEY,
    sequence INTEGER NOT NULL,
    entry_json TEXT NOT NULL,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_outbox_pending_seq     ON channels_outbox_pending (sequence ASC);
  CREATE INDEX IF NOT EXISTS idx_outbox_pending_expires ON channels_outbox_pending (expires_at_ms);

  CREATE TABLE IF NOT EXISTS channels_outbox_receipts (
    receipt_id TEXT PRIMARY KEY,
    sequence INTEGER NOT NULL,
    receipt_json TEXT NOT NULL,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_outbox_receipts_expires ON channels_outbox_receipts (expires_at_ms, sequence);

  CREATE TABLE IF NOT EXISTS channels_supervision_bindings (
    run_id_hash TEXT PRIMARY KEY,
    binding_json TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS channels_supervision_notices (
    identity_hash TEXT PRIMARY KEY,
    notice_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS channel_pairing_requests (
    request_key TEXT PRIMARY KEY,
    request_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_channel_pairing_expires ON channel_pairing_requests (expires_at_ms);

  CREATE TABLE IF NOT EXISTS channel_known_targets (
    channel TEXT NOT NULL,
    target_key TEXT NOT NULL,
    target_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (channel, target_key)
  );

  CREATE TABLE IF NOT EXISTS channel_trigger_modes (
    channel TEXT NOT NULL,
    scope_kind TEXT NOT NULL,
    scope_key TEXT NOT NULL,
    mode_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (channel, scope_kind, scope_key)
  );

  CREATE TABLE IF NOT EXISTS channel_selected_resumes (
    channel TEXT NOT NULL,
    scope_key TEXT NOT NULL,
    resume_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (channel, scope_key)
  );

  CREATE TABLE IF NOT EXISTS telegram_offsets (
    account_id TEXT PRIMARY KEY,
    offset_val INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS telegram_message_links (
    link_kind TEXT NOT NULL,
    msg_key TEXT NOT NULL,
    value_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (link_kind, msg_key)
  );

  CREATE TABLE IF NOT EXISTS telegram_thread_generations (
    thread_key TEXT PRIMARY KEY,
    generation INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS discord_dedupe (
    dedupe_key TEXT PRIMARY KEY,
    value_json TEXT NOT NULL,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_discord_dedupe_expires ON discord_dedupe (expires_at_ms);

  CREATE TABLE IF NOT EXISTS email_message_threads (
    message_id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS email_thread_states (
    thread_id TEXT PRIMARY KEY,
    state_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS email_inbound_idempotency (
    event_key TEXT PRIMARY KEY,
    record_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_email_idemp_expires ON email_inbound_idempotency (expires_at_ms);

  CREATE TABLE IF NOT EXISTS xmtp_inbound_cursors (
    cursor_key TEXT PRIMARY KEY,
    cursor_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS sms_inbox (
    message_sid TEXT PRIMARY KEY,
    record_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS sms_inbox_reservations (
    lease_key TEXT PRIMARY KEY,
    lease_json TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS webhook_idempotency (
    idempotency_key TEXT PRIMARY KEY,
    record_json TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_webhook_idemp_expires ON webhook_idempotency (expires_at_ms);

  CREATE TABLE IF NOT EXISTS webhook_idempotency_responses (
    idempotency_key TEXT PRIMARY KEY,
    response_json TEXT NOT NULL,
    expires_at_ms INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_webhook_idemp_resp_expires ON webhook_idempotency_responses (expires_at_ms);

  CREATE TABLE IF NOT EXISTS provider_device_login_filters (
    guard_key TEXT PRIMARY KEY,
    starts_count INTEGER NOT NULL,
    filter_blob BLOB NOT NULL,
    updated_at_ms INTEGER NOT NULL
  );
  """

  @doc "Migration version."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "Migration name."
  @spec name() :: String.t()
  def name, do: @name

  @doc "Full DDL SQL for the initial schema."
  @spec sql() :: String.t()
  def sql, do: @sql

  @doc "All table names created by this migration."
  @spec tables() :: [String.t()]
  def tables, do: @tables
end
