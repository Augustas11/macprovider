package sqlite

import (
	"strings"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

// usageEventsTableDDL is the canonical CREATE TABLE for usage_events
// in its post-#196 composite-PK shape. Used both inside schemaSQL
// (fresh installs) and inside ensureUsageEventsCompositePK
// (in-place upgrades) so the sqlite_master.sql entry for the table
// is byte-for-byte identical across paths. ISS-196 R2 architect
// MEDIUM finding.
const usageEventsTableDDL = `CREATE TABLE IF NOT EXISTS usage_events (
	request_id TEXT NOT NULL,
	account_id TEXT NOT NULL,
	demo_identity TEXT NOT NULL DEFAULT '',
	window_date TEXT NOT NULL,
	prompt_tokens INTEGER NOT NULL CHECK (prompt_tokens >= 0),
	completion_tokens INTEGER NOT NULL CHECK (completion_tokens >= 0),
	total_tokens INTEGER NOT NULL CHECK (total_tokens >= 0),
	token_source TEXT NOT NULL CHECK (token_source IN ('provider_reported', 'gateway_estimated', 'manual_fixture', 'coordinator_observed', 'pool_operator_attested')),
	outcome TEXT NOT NULL,
	requested_privacy_mode TEXT NOT NULL DEFAULT '',
	effective_privacy_outcome TEXT NOT NULL DEFAULT '',
	relay_blind_envelope_digest TEXT NOT NULL DEFAULT '',
	relay_blind_key_record_digest TEXT NOT NULL DEFAULT '',
	relay_blind_kid TEXT NOT NULL DEFAULT '',
	relay_blind_provider_binding_digest TEXT NOT NULL DEFAULT '',
	input_token_upper_bound INTEGER NOT NULL DEFAULT 0 CHECK (input_token_upper_bound >= 0),
	max_output_tokens INTEGER NOT NULL DEFAULT 0 CHECK (max_output_tokens >= 0),
	created_at TEXT NOT NULL,
	PRIMARY KEY (account_id, request_id)
)`

// usageEventsAuxiliaryDDL is the canonical text for the usage_events
// secondary indexes and append-only triggers. Used both inside
// schemaSQL (for fresh installs) and by ensureUsageEventsCompositePK
// (for in-place upgrades from the pre-issue-#196 single-column PK
// shape) so the post-migration sqlite_master entries are byte-for-byte
// identical to a fresh install. Architect R1 MEDIUM finding.
// demoUsageEventsTableDDL is the canonical CREATE TABLE for
// demo_usage_events in its post-#210 composite-PK shape. The PK
// `(demo_token_hash, request_id)` closes the cross-demo collision
// where two demo identities could share a buyer-controlled
// X-Request-ID and have the second settlement silently drop the
// audit row.
const demoUsageEventsTableDDL = `CREATE TABLE IF NOT EXISTS demo_usage_events (
	request_id TEXT NOT NULL,
	client_ip TEXT NOT NULL,
	demo_token_hash TEXT NOT NULL,
	window_date TEXT NOT NULL,
	total_tokens INTEGER NOT NULL CHECK (total_tokens >= 0),
	created_at TEXT NOT NULL,
	PRIMARY KEY (demo_token_hash, request_id)
)`

const quotaReservationsTableDDL = `CREATE TABLE IF NOT EXISTS quota_reservations (
	account_id TEXT NOT NULL,
	request_id TEXT NOT NULL,
	window_date TEXT NOT NULL,
	reserved_tokens INTEGER NOT NULL CHECK (reserved_tokens >= 0),
	settled_tokens INTEGER NOT NULL DEFAULT 0 CHECK (settled_tokens >= 0),
	status TEXT NOT NULL CHECK (status IN ('active', 'settled', 'refunded', 'expired', 'stale_held')),
	settlement_hold INTEGER NOT NULL DEFAULT 0 CHECK (settlement_hold IN (0, 1)),
	expires_at TEXT NOT NULL,
	created_at TEXT NOT NULL,
	settled_at TEXT NOT NULL DEFAULT '',
	requested_privacy_mode TEXT NOT NULL DEFAULT '',
	effective_privacy_outcome TEXT NOT NULL DEFAULT '',
	relay_blind_envelope_digest TEXT NOT NULL DEFAULT '',
	relay_blind_key_record_digest TEXT NOT NULL DEFAULT '',
	relay_blind_kid TEXT NOT NULL DEFAULT '',
	relay_blind_provider_binding_digest TEXT NOT NULL DEFAULT '',
	input_token_upper_bound INTEGER NOT NULL DEFAULT 0 CHECK (input_token_upper_bound >= 0),
	max_output_tokens INTEGER NOT NULL DEFAULT 0 CHECK (max_output_tokens >= 0),
	funding_source TEXT NOT NULL DEFAULT 'quota' CHECK (funding_source IN ('quota', 'allowance')),
	PRIMARY KEY (account_id, request_id)
)`

const quotaReservationsAuxiliaryDDL = `
CREATE INDEX IF NOT EXISTS idx_quota_active_account_date ON quota_reservations(account_id, window_date, status);
CREATE INDEX IF NOT EXISTS idx_quota_expires_at ON quota_reservations(expires_at);
-- #231 R3 SEC MEDIUM closure: request_id-leading index so the
-- §6.4 explorerAccountIDsForRequest ambiguity probe uses an index
-- lookup instead of a full table scan on quota_reservations.
-- Composite PK is (account_id, request_id); without this auxiliary
-- index the ambiguity SELECT goes to SCAN under EXPLAIN QUERY PLAN.
CREATE INDEX IF NOT EXISTS idx_quota_request ON quota_reservations(request_id);
`

const walletSessionDDL = `
CREATE TABLE IF NOT EXISTS wallet_session_challenges (
	nonce_hash BLOB PRIMARY KEY,
	account_id TEXT NOT NULL REFERENCES accounts(account_id),
	wallet_namespace TEXT NOT NULL,
	wallet_fingerprint TEXT NOT NULL,
	purpose TEXT NOT NULL,
	audience TEXT NOT NULL,
	requested_expires_at TEXT NOT NULL,
	per_request_token_cap INTEGER NOT NULL CHECK (per_request_token_cap > 0),
	total_token_cap INTEGER NOT NULL CHECK (total_token_cap > 0),
	model_allowlist_json TEXT NOT NULL,
	session_public_key BLOB NOT NULL,
	created_at TEXT NOT NULL,
	expires_at TEXT NOT NULL,
	consumed_at TEXT NOT NULL DEFAULT '',
	consumed_session_id TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS idx_wallet_challenges_account ON wallet_session_challenges(account_id, expires_at);
CREATE INDEX IF NOT EXISTS idx_wallet_challenges_wallet ON wallet_session_challenges(wallet_namespace, wallet_fingerprint, expires_at);

CREATE TABLE IF NOT EXISTS wallet_identities (
	wallet_namespace TEXT NOT NULL,
	wallet_fingerprint TEXT NOT NULL,
	account_id TEXT NOT NULL REFERENCES accounts(account_id),
	status TEXT NOT NULL CHECK (status IN ('active', 'revoked')),
	verification_public_key BLOB NOT NULL,
	created_at TEXT NOT NULL,
	revoked_at TEXT NOT NULL DEFAULT '',
	PRIMARY KEY (wallet_namespace, wallet_fingerprint)
);

CREATE INDEX IF NOT EXISTS idx_wallet_identities_account ON wallet_identities(account_id, status);

CREATE TABLE IF NOT EXISTS wallet_sessions (
	session_id TEXT PRIMARY KEY,
	account_id TEXT NOT NULL REFERENCES accounts(account_id),
	wallet_namespace TEXT NOT NULL,
	wallet_fingerprint TEXT NOT NULL,
	status TEXT NOT NULL CHECK (status IN ('active', 'revoked', 'expired', 'exhausted')),
	expires_at TEXT NOT NULL,
	total_token_cap INTEGER NOT NULL CHECK (total_token_cap > 0),
	per_request_token_cap INTEGER NOT NULL CHECK (per_request_token_cap > 0),
	model_allowlist_json TEXT NOT NULL,
	bearer_hash BLOB NOT NULL UNIQUE,
	bearer_key_id TEXT NOT NULL,
	verification_public_key BLOB NOT NULL,
	session_public_key BLOB NOT NULL,
	created_at TEXT NOT NULL,
	revoked_at TEXT NOT NULL DEFAULT '',
	revoked_by TEXT NOT NULL DEFAULT '',
	revoked_reason TEXT NOT NULL DEFAULT '',
	FOREIGN KEY (wallet_namespace, wallet_fingerprint) REFERENCES wallet_identities(wallet_namespace, wallet_fingerprint)
);

CREATE INDEX IF NOT EXISTS idx_wallet_sessions_account_status ON wallet_sessions(account_id, status, expires_at);
CREATE INDEX IF NOT EXISTS idx_wallet_sessions_wallet_status ON wallet_sessions(wallet_namespace, wallet_fingerprint, status, expires_at);
CREATE INDEX IF NOT EXISTS idx_wallet_sessions_bearer_hash ON wallet_sessions(bearer_hash);

CREATE TABLE IF NOT EXISTS wallet_session_replays (
	session_id TEXT NOT NULL REFERENCES wallet_sessions(session_id),
	account_id TEXT NOT NULL DEFAULT '',
	request_id TEXT NOT NULL,
	method TEXT NOT NULL,
	canonical_route TEXT NOT NULL,
	semantic_headers_hash BLOB NOT NULL,
	raw_body_hash BLOB NOT NULL,
	body_bytes INTEGER NOT NULL DEFAULT 0 CHECK (body_bytes >= 0),
	metadata_client_ip TEXT NOT NULL DEFAULT '',
	state TEXT NOT NULL CHECK (state IN ('claimed', 'dispatch_armed', 'dispatched', 'metadata_only', 'finalized', 'refunded', 'held', 'quarantined', 'stale_held')),
	account_reservation_id TEXT NOT NULL DEFAULT '',
	session_reservation_id TEXT NOT NULL DEFAULT '',
	dispatch_armed_at TEXT NOT NULL DEFAULT '',
	dispatched_at TEXT NOT NULL DEFAULT '',
	recovery_policy TEXT NOT NULL DEFAULT '',
	intended_effect TEXT NOT NULL DEFAULT '',
	reserved_tokens INTEGER NOT NULL DEFAULT 0 CHECK (reserved_tokens >= 0),
	terminal_state TEXT NOT NULL DEFAULT '',
	created_at TEXT NOT NULL,
	updated_at TEXT NOT NULL,
	PRIMARY KEY (session_id, request_id)
);

CREATE INDEX IF NOT EXISTS idx_wallet_replays_session_created ON wallet_session_replays(session_id, created_at);
CREATE INDEX IF NOT EXISTS idx_wallet_replays_metadata_ip_created ON wallet_session_replays(metadata_client_ip, created_at);
CREATE INDEX IF NOT EXISTS idx_wallet_replays_state ON wallet_session_replays(state, updated_at);

CREATE TABLE IF NOT EXISTS wallet_session_reservations (
	session_id TEXT NOT NULL REFERENCES wallet_sessions(session_id),
	request_id TEXT NOT NULL,
	account_id TEXT NOT NULL REFERENCES accounts(account_id),
	reserved_tokens INTEGER NOT NULL CHECK (reserved_tokens >= 0),
	settled_tokens INTEGER NOT NULL DEFAULT 0 CHECK (settled_tokens >= 0),
	status TEXT NOT NULL CHECK (status IN ('active', 'settled', 'refunded', 'held', 'quarantined', 'stale_held')),
	expires_at TEXT NOT NULL,
	created_at TEXT NOT NULL,
	settled_at TEXT NOT NULL DEFAULT '',
	PRIMARY KEY (session_id, request_id)
);

CREATE INDEX IF NOT EXISTS idx_wallet_reservations_session_status ON wallet_session_reservations(session_id, status);
CREATE INDEX IF NOT EXISTS idx_wallet_reservations_account_request ON wallet_session_reservations(account_id, request_id);

CREATE TABLE IF NOT EXISTS wallet_session_request_map (
	account_id TEXT NOT NULL,
	request_id TEXT NOT NULL,
	session_id TEXT NOT NULL REFERENCES wallet_sessions(session_id),
	session_reservation_id TEXT NOT NULL,
	canonical_route TEXT NOT NULL,
	model_id TEXT NOT NULL DEFAULT '',
	created_at TEXT NOT NULL,
	PRIMARY KEY (account_id, request_id),
	FOREIGN KEY (account_id, request_id) REFERENCES quota_reservations(account_id, request_id)
);

CREATE INDEX IF NOT EXISTS idx_wallet_request_map_session ON wallet_session_request_map(session_id, request_id);
`

const accountContentHashKeysDDL = `
CREATE TABLE IF NOT EXISTS account_content_hash_keys (
	account_id TEXT PRIMARY KEY,
	key_bytes BLOB NOT NULL CHECK (length(key_bytes) = 32),
	created_at TEXT NOT NULL
);
`

const relayBlindReplayDDL = `
CREATE TABLE IF NOT EXISTS relay_blind_replays (
	account_id TEXT NOT NULL,
	wallet_session_id TEXT NOT NULL DEFAULT '',
	request_id TEXT NOT NULL,
	request_replay_nonce_digest BLOB NOT NULL,
	buyer_ephemeral_public_key_digest BLOB NOT NULL,
	provider_binding_digest BLOB NOT NULL,
	kid_digest BLOB NOT NULL,
	envelope_digest BLOB NOT NULL,
	envelope_bytes INTEGER NOT NULL DEFAULT 0 CHECK (envelope_bytes >= 0),
	retention_expires_at TEXT NOT NULL,
	created_at TEXT NOT NULL,
	PRIMARY KEY (account_id, wallet_session_id, request_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_relay_blind_replay_nonce ON relay_blind_replays(account_id, wallet_session_id, request_replay_nonce_digest);
CREATE UNIQUE INDEX IF NOT EXISTS idx_relay_blind_replay_buyer_key ON relay_blind_replays(account_id, wallet_session_id, buyer_ephemeral_public_key_digest);
CREATE UNIQUE INDEX IF NOT EXISTS idx_relay_blind_replay_digest ON relay_blind_replays(account_id, wallet_session_id, envelope_digest);
CREATE INDEX IF NOT EXISTS idx_relay_blind_replay_expires ON relay_blind_replays(retention_expires_at);
`

// demoUsageEventsAuxiliaryDDL covers the secondary index + append-only
// triggers for demo_usage_events. Mirrors usageEventsAuxiliaryDDL.
const demoUsageEventsAuxiliaryDDL = `
CREATE INDEX IF NOT EXISTS idx_demo_usage_ip_token_date ON demo_usage_events(client_ip, demo_token_hash, window_date);
-- request_id-leading index keeps unscoped audit-trail lookups indexed
-- (explorer activity view, future reconciliation tooling).
CREATE INDEX IF NOT EXISTS idx_demo_usage_request ON demo_usage_events(request_id);

CREATE TRIGGER IF NOT EXISTS demo_usage_events_no_update BEFORE UPDATE ON demo_usage_events
BEGIN
	SELECT RAISE(ABORT, 'demo_usage_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS demo_usage_events_no_delete BEFORE DELETE ON demo_usage_events
BEGIN
	SELECT RAISE(ABORT, 'demo_usage_events are append-only');
END;
`

const usageEventsAuxiliaryDDL = `
CREATE INDEX IF NOT EXISTS idx_usage_account_date ON usage_events(account_id, window_date);
CREATE INDEX IF NOT EXISTS idx_usage_created_at ON usage_events(created_at);
-- request_id-leading index restored after issue #196 made the PK
-- composite (account_id, request_id). Without this, the explorer
-- "find request by id" path (explorerAccountIDsForRequest, the
-- ambiguity probe, and SPEC-007 session-detail unscoped lookups)
-- would full-scan the table.
CREATE INDEX IF NOT EXISTS idx_usage_request ON usage_events(request_id);

CREATE TRIGGER IF NOT EXISTS usage_events_no_update BEFORE UPDATE ON usage_events
BEGIN
	SELECT RAISE(ABORT, 'usage_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS usage_events_no_delete BEFORE DELETE ON usage_events
BEGIN
	SELECT RAISE(ABORT, 'usage_events are append-only');
END;
`

const demandEventsDDL = `
CREATE TABLE IF NOT EXISTS demand_events (
	event_id INTEGER PRIMARY KEY AUTOINCREMENT,
	request_id TEXT NOT NULL,
	buyer_hash TEXT NOT NULL DEFAULT '',
	traffic_class TEXT NOT NULL CHECK (traffic_class IN ('paid', 'free', 'promotional', 'test', 'unknown')),
	requested_model TEXT NOT NULL CHECK (length(requested_model) <= 128),
	routed_model TEXT NOT NULL DEFAULT '' CHECK (length(routed_model) <= 128),
	provider_id TEXT NOT NULL DEFAULT '' CHECK (length(provider_id) <= 64),
	pool_id TEXT NOT NULL DEFAULT '',
	engine_class TEXT NOT NULL DEFAULT '',
	stream INTEGER NOT NULL CHECK (stream IN (0, 1)),
	structured_output INTEGER NOT NULL CHECK (structured_output IN (0, 1)),
	tools_requested INTEGER NOT NULL CHECK (tools_requested IN (0, 1)),
	max_output_tokens INTEGER NOT NULL DEFAULT 0 CHECK (max_output_tokens >= 0),
	requested_prompt_tokens INTEGER NOT NULL DEFAULT 0 CHECK (requested_prompt_tokens >= 0),
	requested_output_tokens INTEGER NOT NULL DEFAULT 0 CHECK (requested_output_tokens >= 0),
	requested_total_tokens INTEGER NOT NULL DEFAULT 0 CHECK (requested_total_tokens >= 0),
	prompt_tokens INTEGER NOT NULL DEFAULT 0 CHECK (prompt_tokens >= 0),
	cached_prompt_tokens INTEGER NOT NULL DEFAULT 0 CHECK (cached_prompt_tokens >= 0),
	completion_tokens INTEGER NOT NULL DEFAULT 0 CHECK (completion_tokens >= 0),
	reasoning_tokens INTEGER NOT NULL DEFAULT 0 CHECK (reasoning_tokens >= 0 AND reasoning_tokens <= completion_tokens),
	total_tokens INTEGER NOT NULL DEFAULT 0 CHECK (total_tokens >= 0),
	terminal_result TEXT NOT NULL CHECK (terminal_result IN ('success', 'failure', 'cancellation', 'timeout')),
	failure_reason TEXT NOT NULL DEFAULT '' CHECK (failure_reason IN ('', 'no_provider', 'all_providers_busy', 'quota_exhausted', 'tenant_concurrency_limited', 'gateway_rejection', 'unsupported_context', 'unsupported_tools', 'trust_routing_rejection', 'upstream_provider_failure', 'buyer_cancelled')),
	eligible_provider_exists INTEGER NOT NULL CHECK (eligible_provider_exists IN (0, 1)),
	substituted INTEGER NOT NULL CHECK (substituted IN (0, 1)),
	queue_latency_ms INTEGER NOT NULL DEFAULT 0 CHECK (queue_latency_ms >= 0),
	time_to_first_token_ms INTEGER NOT NULL DEFAULT 0 CHECK (time_to_first_token_ms >= 0),
	provider_prefill_ms INTEGER NOT NULL DEFAULT 0 CHECK (provider_prefill_ms >= 0),
	provider_decode_ms INTEGER NOT NULL DEFAULT 0 CHECK (provider_decode_ms >= 0),
	output_tps_millitokens INTEGER NOT NULL DEFAULT 0 CHECK (output_tps_millitokens >= 0),
	total_latency_ms INTEGER NOT NULL DEFAULT 0 CHECK (total_latency_ms >= 0),
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_demand_created_model ON demand_events(created_at, requested_model);
CREATE INDEX IF NOT EXISTS idx_demand_model_created ON demand_events(requested_model, created_at);
CREATE INDEX IF NOT EXISTS idx_demand_buyer_model_created ON demand_events(buyer_hash, requested_model, created_at);
-- /v1/usage (#2536) reads one buyer's newest rows and window by time.
CREATE INDEX IF NOT EXISTS idx_demand_buyer_created ON demand_events(buyer_hash, created_at);
` + demandEventsUpdateTriggerDDL

// demandEventsServingTelemetryColumns are the SPEC-006-R028 columns.
// ensureDemandEventsServingTelemetryColumns adds them to fresh and existing
// tables alike, so both have one shape. NULL means absent, never zero.
var demandEventsServingTelemetryColumns = []struct {
	name string
	ddl  string
}{
	{"gw_first_reasoning_ms", "INTEGER CHECK (gw_first_reasoning_ms IS NULL OR gw_first_reasoning_ms >= 0)"},
	{"gw_first_answer_ms", "INTEGER CHECK (gw_first_answer_ms IS NULL OR gw_first_answer_ms >= 0)"},
	{"gw_output_tps_millitokens", "INTEGER CHECK (gw_output_tps_millitokens IS NULL OR gw_output_tps_millitokens >= 0)"},
	{"streaming_mode", "TEXT NOT NULL DEFAULT '' CHECK (streaming_mode IN (" + sqlStringList(append([]string{""}, storage.DemandStreamingModes...)) + "))"},
	{"serving_engine", "TEXT NOT NULL DEFAULT 'unknown' CHECK (serving_engine IN (" + sqlStringList(storage.DemandServingEngines) + "))"},
	{"provider_reported_queue_ms", "INTEGER CHECK (provider_reported_queue_ms IS NULL OR provider_reported_queue_ms BETWEEN 0 AND 3600000)"},
	{"provider_reported_first_token_ms", "INTEGER CHECK (provider_reported_first_token_ms IS NULL OR provider_reported_first_token_ms BETWEEN 0 AND 3600000)"},
	{"provider_reported_first_answer_ms", "INTEGER CHECK (provider_reported_first_answer_ms IS NULL OR provider_reported_first_answer_ms BETWEEN 0 AND 3600000)"},
	{"provider_reported_decode_ms", "INTEGER CHECK (provider_reported_decode_ms IS NULL OR provider_reported_decode_ms BETWEEN 0 AND 3600000)"},
	// served_path's vocabulary is enforced by the gateway at insert, not by
	// the column: a CHECK cannot be changed on an already migrated table.
	{"served_path", "TEXT CHECK (served_path IS NULL OR length(served_path) <= 32)"},
	{"served_rows", "INTEGER CHECK (served_rows IS NULL OR served_rows BETWEEN 1 AND 256)"},
}

// sqlStringList renders fixed vocabulary values as a SQL IN list. The values
// are compile-time constants without quotes.
func sqlStringList(values []string) string {
	quoted := make([]string, len(values))
	for i, v := range values {
		quoted[i] = "'" + v + "'"
	}
	return strings.Join(quoted, ", ")
}

const demandEventsUpdateTriggerDDL = `

CREATE TRIGGER IF NOT EXISTS demand_events_no_update BEFORE UPDATE ON demand_events
BEGIN
	SELECT RAISE(ABORT, 'demand_events are append-only');
END;
`

const settlementFallbackCandidatesDDL = `
CREATE TABLE IF NOT EXISTS settlement_reconcile_attempts (
	attempt_sequence INTEGER PRIMARY KEY AUTOINCREMENT,
	account_id TEXT NOT NULL,
	request_id TEXT NOT NULL,
	reservation_created_at TEXT NOT NULL,
	attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
	first_attempt_at TEXT NOT NULL DEFAULT '',
	last_attempt_at TEXT NOT NULL DEFAULT '',
	first_not_found_at TEXT NOT NULL DEFAULT '',
	last_result TEXT NOT NULL DEFAULT '',
	next_attempt_after TEXT NOT NULL DEFAULT '',
	operator_review INTEGER NOT NULL DEFAULT 0 CHECK (operator_review IN (0, 1)),
	operator_review_reason TEXT NOT NULL DEFAULT '',
	UNIQUE (account_id, request_id),
	FOREIGN KEY (account_id, request_id) REFERENCES quota_reservations(account_id, request_id) ON DELETE CASCADE
);
-- idx_settlement_reconcile_next_attempt is created by
-- ensureSettlementReconcileBacklogColumns after it adds operator_review:
-- on a pre-v15 database the CREATE TABLE above is a no-op, so an index on
-- the new columns here fails with "no such column" and blocks Open.
CREATE TABLE IF NOT EXISTS settlement_fallback_candidates (
	account_id TEXT NOT NULL,
	request_id TEXT NOT NULL,
	required_internal_request_id TEXT NOT NULL CHECK (length(required_internal_request_id) <= 128),
	reservation_created_at TEXT NOT NULL,
	wallet_session_id TEXT NOT NULL DEFAULT '',
	demo_identity TEXT NOT NULL DEFAULT '',
	demo_token_hash TEXT NOT NULL DEFAULT '',
	window_date TEXT NOT NULL,
	prompt_tokens INTEGER NOT NULL CHECK (prompt_tokens >= 0),
	completion_tokens INTEGER NOT NULL CHECK (completion_tokens >= 0),
	max_total_tokens INTEGER NOT NULL CHECK (max_total_tokens > 0),
	token_source TEXT NOT NULL CHECK (token_source IN ('provider_reported', 'gateway_estimated')),
	outcome TEXT NOT NULL,
	requested_privacy_mode TEXT NOT NULL DEFAULT '',
	effective_privacy_outcome TEXT NOT NULL DEFAULT '',
	relay_blind_envelope_digest TEXT NOT NULL DEFAULT '',
	relay_blind_key_record_digest TEXT NOT NULL DEFAULT '',
	relay_blind_kid TEXT NOT NULL DEFAULT '',
	relay_blind_provider_binding_digest TEXT NOT NULL DEFAULT '',
	input_token_upper_bound INTEGER NOT NULL DEFAULT 0 CHECK (input_token_upper_bound >= 0),
	max_output_tokens INTEGER NOT NULL DEFAULT 0 CHECK (max_output_tokens >= 0),
	PRIMARY KEY (account_id, request_id, reservation_created_at),
	FOREIGN KEY (account_id, request_id) REFERENCES quota_reservations(account_id, request_id) ON DELETE CASCADE
);
`

const oauthHandoffsTableDDL = `
CREATE TABLE IF NOT EXISTS oauth_handoffs (
	token_hash BLOB PRIMARY KEY,
	account_id TEXT NOT NULL REFERENCES accounts(account_id),
	action TEXT NOT NULL DEFAULT '' CHECK (action IN ('', 'mint')),
	created_at TEXT NOT NULL,
	expires_at TEXT NOT NULL,
	consumed_at TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_oauth_handoffs_expires ON oauth_handoffs(expires_at);
`

const schemaSQL = `
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS schema_migrations (
	version INTEGER PRIMARY KEY,
	applied_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS accounts (
	account_id TEXT PRIMARY KEY,
	status TEXT NOT NULL CHECK (status IN ('active', 'blocked')),
	quota_class TEXT NOT NULL,
	concurrency_class TEXT NOT NULL,
	privacy_required INTEGER NOT NULL DEFAULT 0 CHECK (privacy_required IN (0, 1)),
	created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS account_identities (
	account_id TEXT NOT NULL REFERENCES accounts(account_id),
	provider TEXT NOT NULL,
	provider_user_id TEXT NOT NULL,
	email TEXT NOT NULL DEFAULT '',
	created_at TEXT NOT NULL,
	PRIMARY KEY (provider, provider_user_id)
);

CREATE INDEX IF NOT EXISTS idx_account_identities_account ON account_identities(account_id);

CREATE TABLE IF NOT EXISTS oauth_states (
	state_hash BLOB PRIMARY KEY,
	session_id TEXT NOT NULL,
	redirect_uri TEXT NOT NULL,
	return_to TEXT NOT NULL DEFAULT '',
	client_ip TEXT NOT NULL,
	created_at TEXT NOT NULL,
	expires_at TEXT NOT NULL,
	consumed_at TEXT NOT NULL DEFAULT '',
	action TEXT NOT NULL DEFAULT ''
);

` + oauthHandoffsTableDDL + `
CREATE TABLE IF NOT EXISTS public_issuance_events (
	event_id INTEGER PRIMARY KEY AUTOINCREMENT,
	surface TEXT NOT NULL,
	client_ip TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_public_issuance_surface_ip_created ON public_issuance_events(surface, client_ip, created_at);

CREATE TABLE IF NOT EXISTS api_keys (
	key_id TEXT PRIMARY KEY,
	account_id TEXT NOT NULL REFERENCES accounts(account_id),
	key_hash BLOB NOT NULL UNIQUE,
	key_hash_prefix TEXT NOT NULL,
	status TEXT NOT NULL CHECK (status IN ('active', 'revoked')),
	created_at TEXT NOT NULL,
	revoked_at TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS idx_api_keys_hash ON api_keys(key_hash);
CREATE INDEX IF NOT EXISTS idx_api_keys_account ON api_keys(account_id);

CREATE TABLE IF NOT EXISTS api_key_events (
	event_id INTEGER PRIMARY KEY AUTOINCREMENT,
	key_id TEXT NOT NULL,
	account_id TEXT NOT NULL,
	request_id TEXT NOT NULL,
	event_type TEXT NOT NULL,
	actor TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_api_key_events_key ON api_key_events(key_id);

-- usage_events table: see usageEventsTableDDL constant for the canonical
-- shape. Executed alongside schemaSQL in Migrate() so both paths share
-- one source of truth post-#196.

CREATE TABLE IF NOT EXISTS concurrency_reservations (
	account_id TEXT NOT NULL,
	request_id TEXT NOT NULL,
	status TEXT NOT NULL CHECK (status IN ('active', 'released', 'expired')),
	expires_at TEXT NOT NULL,
	created_at TEXT NOT NULL,
	released_at TEXT NOT NULL DEFAULT '',
	PRIMARY KEY (account_id, request_id)
);

CREATE INDEX IF NOT EXISTS idx_concurrency_active_account ON concurrency_reservations(account_id, status, expires_at);
-- #231 R3 SEC MEDIUM closure: matches idx_quota_request — covers the
-- §6.4 ambiguity probe's concurrency_reservations branch.
CREATE INDEX IF NOT EXISTS idx_concurrency_request ON concurrency_reservations(request_id);

CREATE TABLE IF NOT EXISTS feedback_events (
	event_id TEXT PRIMARY KEY,
	request_id TEXT NOT NULL,
	account_id TEXT NOT NULL,
	scope TEXT NOT NULL,
	rating INTEGER NOT NULL CHECK (rating BETWEEN 1 AND 4),
	comment TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_feedback_request ON feedback_events(request_id);
CREATE INDEX IF NOT EXISTS idx_feedback_created_at ON feedback_events(created_at);

CREATE TABLE IF NOT EXISTS signup_events (
	event_id TEXT PRIMARY KEY,
	account_id TEXT NOT NULL,
	client_ip TEXT NOT NULL,
	provider TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_signup_ip_created ON signup_events(client_ip, created_at);

CREATE TABLE IF NOT EXISTS demo_session_events (
	event_id TEXT PRIMARY KEY,
	client_ip TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_demo_session_ip_created ON demo_session_events(client_ip, created_at);

-- demo_usage_events table: see demoUsageEventsTableDDL constant.
-- See [[usageEventsTableDDL]] for the parallel pattern on usage_events
-- (#196). Both fresh installs and in-place upgrades execute the same
-- DDL constants so sqlite_master entries are byte-equal.

CREATE TABLE IF NOT EXISTS audit_events (
	event_id TEXT PRIMARY KEY,
	request_id TEXT NOT NULL,
	account_id TEXT NOT NULL DEFAULT '',
	actor TEXT NOT NULL,
	event_type TEXT NOT NULL,
	payload_json TEXT NOT NULL,
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_audit_request ON audit_events(request_id);
CREATE INDEX IF NOT EXISTS idx_audit_created_at ON audit_events(created_at);

CREATE TABLE IF NOT EXISTS capacity_signal_events (
	event_id TEXT PRIMARY KEY,
	signal TEXT NOT NULL,
	value REAL NOT NULL,
	threshold REAL NOT NULL,
	firing INTEGER NOT NULL CHECK (firing IN (0, 1)),
	created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_capacity_signal_created ON capacity_signal_events(signal, created_at);

CREATE TABLE IF NOT EXISTS runtime_config (
	key TEXT PRIMARY KEY,
	value TEXT NOT NULL,
	updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS swarm_usage_events (
	account_id TEXT NOT NULL,
	request_id TEXT NOT NULL,
	swarm_id TEXT NOT NULL,
	seat_id TEXT NOT NULL,
	model TEXT NOT NULL DEFAULT '',
	provider_id TEXT NOT NULL DEFAULT '',
	receipt_id TEXT NOT NULL DEFAULT '',
	outcome TEXT NOT NULL DEFAULT '',
	usage_complete INTEGER NOT NULL DEFAULT 0 CHECK (usage_complete IN (0, 1)),
	prompt_tokens INTEGER NOT NULL DEFAULT 0 CHECK (prompt_tokens >= 0),
	cached_prompt_tokens INTEGER NOT NULL DEFAULT 0 CHECK (cached_prompt_tokens >= 0 AND cached_prompt_tokens <= prompt_tokens),
	completion_tokens INTEGER NOT NULL DEFAULT 0 CHECK (completion_tokens >= 0),
	total_tokens INTEGER NOT NULL DEFAULT 0 CHECK (total_tokens >= 0),
	created_at TEXT NOT NULL,
	PRIMARY KEY (account_id, request_id)
);

CREATE INDEX IF NOT EXISTS idx_swarm_usage_account_swarm ON swarm_usage_events(account_id, swarm_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_swarm_usage_created_at ON swarm_usage_events(created_at);
CREATE TRIGGER IF NOT EXISTS swarm_usage_events_no_update BEFORE UPDATE ON swarm_usage_events
BEGIN
	SELECT RAISE(ABORT, 'swarm_usage_events are append-only');
END;

CREATE TRIGGER IF NOT EXISTS feedback_events_no_update BEFORE UPDATE ON feedback_events
BEGIN
	SELECT RAISE(ABORT, 'feedback_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS feedback_events_no_delete BEFORE DELETE ON feedback_events
BEGIN
	SELECT RAISE(ABORT, 'feedback_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS audit_events_no_update BEFORE UPDATE ON audit_events
BEGIN
	SELECT RAISE(ABORT, 'audit_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS audit_events_no_delete BEFORE DELETE ON audit_events
BEGIN
	SELECT RAISE(ABORT, 'audit_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS api_key_events_no_update BEFORE UPDATE ON api_key_events
BEGIN
	SELECT RAISE(ABORT, 'api_key_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS api_key_events_no_delete BEFORE DELETE ON api_key_events
BEGIN
	SELECT RAISE(ABORT, 'api_key_events are append-only');
END;
-- demo_usage_events auxiliary DDL (index + triggers) lives in
-- demoUsageEventsAuxiliaryDDL, mirroring the #196 usage_events pattern.
CREATE TRIGGER IF NOT EXISTS capacity_signal_events_no_update BEFORE UPDATE ON capacity_signal_events
BEGIN
	SELECT RAISE(ABORT, 'capacity_signal_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS capacity_signal_events_no_delete BEFORE DELETE ON capacity_signal_events
BEGIN
	SELECT RAISE(ABORT, 'capacity_signal_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS signup_events_no_update BEFORE UPDATE ON signup_events
BEGIN
	SELECT RAISE(ABORT, 'signup_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS signup_events_no_delete BEFORE DELETE ON signup_events
BEGIN
	SELECT RAISE(ABORT, 'signup_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS demo_session_events_no_update BEFORE UPDATE ON demo_session_events
BEGIN
	SELECT RAISE(ABORT, 'demo_session_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS demo_session_events_no_delete BEFORE DELETE ON demo_session_events
BEGIN
	SELECT RAISE(ABORT, 'demo_session_events are append-only');
END;
CREATE TRIGGER IF NOT EXISTS concurrency_reservations_no_delete BEFORE DELETE ON concurrency_reservations
BEGIN
	SELECT RAISE(ABORT, 'concurrency_reservations cannot be deleted');
END;
	`
