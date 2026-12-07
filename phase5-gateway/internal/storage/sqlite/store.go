package sqlite

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"database/sql/driver"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
	"github.com/augstar/macprovider-gateway/internal/storage"
	_ "modernc.org/sqlite"
)

type Store struct {
	db            *sql.DB
	demandPruneMu sync.Mutex
}

const (
	demandPruneBatchLimit = 1000
	demandUnknownModelID  = "unknown_model_id"
	demandInvalidModelID  = "invalid_model_id"
)

var (
	_ storage.AuthStore            = (*Store)(nil)
	_ storage.AccountStore         = (*Store)(nil)
	_ storage.KeyStore             = (*Store)(nil)
	_ storage.UsageStore           = (*Store)(nil)
	_ storage.WalletSessionStore   = (*Store)(nil)
	_ storage.RelayBlindStore      = (*Store)(nil)
	_ storage.FeedbackStore        = (*Store)(nil)
	_ storage.AuditStore           = (*Store)(nil)
	_ storage.CapacityStore        = (*Store)(nil)
	_ storage.DemandTelemetryStore = (*Store)(nil)
)

func Open(ctx context.Context, path string) (*Store, error) {
	if path == "" {
		return nil, fmt.Errorf("sqlite db path must be set")
	}
	db, err := sql.Open("sqlite", sqliteDSN(path))
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if _, err := db.ExecContext(ctx, "PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA secure_delete = ON;"); err != nil {
		_ = db.Close()
		return nil, err
	}
	store := &Store{db: db}
	if err := store.Migrate(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return store, nil
}

// OpenReadOnly opens a SECOND handle to the same database file in
// read-only mode. M2-4 / PERF-4: the primary handle is capped at
// MaxOpenConns=1 to serialize BEGIN IMMEDIATE writes, which means a
// slow explorer query (e.g. `EXPLAIN`-unfriendly aggregate over
// usage_events) blocks ReserveQuota on the money path. A separate
// read-only handle with conn cap 4 leverages SQLite WAL's concurrent
// reader semantics so explorer/status/usage GETs no longer share a
// connection with writes.
//
// The caller is responsible for opening the writable Store first and
// running Migrate(): the read-only DSN cannot create or evolve schema.
func OpenReadOnly(ctx context.Context, path string) (*Store, error) {
	if path == "" {
		return nil, fmt.Errorf("sqlite db path must be set")
	}
	db, err := sql.Open("sqlite", sqliteReadOnlyDSN(path))
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(4)
	db.SetMaxIdleConns(2)
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return &Store{db: db}, nil
}

func (s *Store) Close() error {
	return s.db.Close()
}

func (s *Store) Ping(ctx context.Context) error {
	return s.db.PingContext(ctx)
}

// maxKnownSchemaVersion is the highest schema_migrations.version this
// binary understands. Version history:
//
//	v1 — original schema.
//	v2 — issue #196: usage_events PK (account_id, request_id).
//	v3 — issue #210: demo_usage_events PK (demo_token_hash, request_id).
//	v4 — issue #231: idx_quota_request + idx_concurrency_request so
//	     the §6.4 ambiguity probe stops full-scanning those tables.
//	v5 — SPEC-022: usage_events accepts coordinator_observed settlement
//	     rows after coordinator receipt finality verifies canonical usage.
//	v6 — SPEC-022 D12: quota_reservations marks receipt-finality holds so
//	     admin reconciliation does not scan ordinary in-flight reservations.
//	v7 — SPEC-022 D13: quota_reservations accepts stale_held terminal holds
//	     for coordinator-missing ambiguity that must release active quota.
//	v8 — public issuance reservation events for atomic per-IP signup/demo/
//	     feedback ceilings.
//	v9 — oauth return_to + oauth_handoffs support.
//	v10 — SPEC-040 wallet-native buyer session tables.
//	v11 — SPEC-041 relay-blind replay ledger.
//	v12 — OAuth issuance intent and reservation-bound observe recovery candidates.
//	v13 — SPEC-041 relay-blind accounting metadata and independent clear caps.
//	v14 — SPEC-022 v0.2.0 (#1690): usage_events accepts pool_operator_attested
//	     rows from coordinator finality for SPEC-042 Trusted Pool attempts.
//	v15 — SPEC-022 long-held settlement backlog state: due/backoff,
//	     first-not-found, and operator-review metadata for attempts.
//	v16 — issue #1807: append-only demand telemetry for attempted, served,
//	     unmet, capacity-constrained, and substituted model demand.
//	v17 — issue #1807: demand rows persist reasoning-token and phase-timing
//	     fields needed for allocation reporting.
//	v18 — SPEC-022 R-14 (#1851): quota_reservations record the relay-blind
//	     settlement dispatch hint and coordinator internal request id; an
//	     older gateway would settle a relay-blind hold without coordinator
//	     finality, so it must refuse this database.
//	v19 — SPEC-050 (#1062): quota_reservations.funding_source and
//	     allowance_active_days; an older gateway would count allowance-funded
//	     usage against the paid daily quota, so it must refuse this database.
//
// At Open time the store reads the current applied version; if it
// exceeds this constant the binary is older than the DB and refuses
// to start, preventing silent data hazards on rollback (e.g., a
// legacy `WHERE request_id = ?` lookup returning a wrong-identity
// row once cross-identity collisions exist).
//
// Operators rolling back the gateway binary on a DB at a higher
// version must restore /var/lib/macprovider/gateway.db from the
// pre-deploy snapshot (deploy-pearl-vps.sh step 5b writes one).
const maxKnownSchemaVersion = 19

func (s *Store) Migrate(ctx context.Context) error {
	if err := s.checkSchemaVersionGate(ctx); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, schemaSQL); err != nil {
		return err
	}
	if err := s.ensureAccountsPrivacyRequiredColumn(ctx); err != nil {
		return err
	}
	if err := s.ensureSwarmUsageLatencyColumn(ctx); err != nil {
		return err
	}
	// usage_events table + auxiliary DDL (indexes + append-only
	// triggers) are kept in shared constants so the in-place upgrade
	// path (ensureUsageEventsCompositePK) creates them with identical
	// text, preserving sqlite_master byte-equality across fresh
	// installs and migrated DBs.
	if _, err := s.db.ExecContext(ctx, usageEventsTableDDL); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, usageEventsAuxiliaryDDL); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, quotaReservationsTableDDL); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, quotaReservationsAuxiliaryDDL); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, demoUsageEventsTableDDL); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, demoUsageEventsAuxiliaryDDL); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, demandEventsDDL); err != nil {
		return err
	}
	if err := s.ensureDemandEventsObservationColumns(ctx); err != nil {
		return err
	}
	if err := s.ensureDemandEventsPrivacyBuckets(ctx); err != nil {
		return err
	}
	if err := s.ensureDemandEventsServingTelemetryColumns(ctx); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, walletSessionDDL); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, accountContentHashKeysDDL); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, relayBlindReplayDDL); err != nil {
		return err
	}
	if err := s.ensureWalletSessionRequestMapModelIDColumn(ctx); err != nil {
		return err
	}
	if err := s.ensureWalletSessionReplayDispatchColumns(ctx); err != nil {
		return err
	}
	if err := s.ensureOAuthStateExpiresAtColumn(ctx); err != nil {
		return err
	}
	if err := s.ensureOAuthStateActionColumn(ctx); err != nil {
		return err
	}
	if err := s.ensureOAuthStateReturnToColumn(ctx); err != nil {
		return err
	}
	if err := s.ensureOAuthHandoffsTable(ctx); err != nil {
		return err
	}
	if err := s.ensureUsageEventsCompositePK(ctx); err != nil {
		return err
	}
	if err := s.ensureDemoUsageEventsCompositePK(ctx); err != nil {
		return err
	}
	if err := s.ensureUsageEventsCoordinatorObservedSource(ctx); err != nil {
		return err
	}
	if err := s.ensureQuotaSettlementHoldColumn(ctx); err != nil {
		return err
	}
	if err := s.ensureQuotaReservationStaleHeldStatus(ctx); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, settlementFallbackCandidatesDDL); err != nil {
		return err
	}
	if err := s.ensureSettlementReconcileBacklogColumns(ctx); err != nil {
		return err
	}
	if err := s.ensureRelayBlindAccountingColumns(ctx); err != nil {
		return err
	}
	if err := s.ensureQuotaReservationFundingSource(ctx); err != nil {
		return err
	}
	if err := s.ensureRelayBlindSettlementDispatchColumns(ctx); err != nil {
		return err
	}
	if err := s.ensureUsageEventsPoolOperatorAttestedSource(ctx); err != nil {
		return err
	}
	// Stamp the schema version. We always insert v1 (preserves
	// historical behavior for any tooling that checked exactly that
	// row) AND the post-#196 marker v2. INSERT OR IGNORE keeps it
	// idempotent on re-run.
	//
	// Note: ensureUsageEventsCompositePK ALSO stamps v2 inside its
	// rebuild transaction so the shape change and the version marker
	// commit atomically (ISS-196 R4 architect HIGH). The outer v2
	// insert here is the no-op repair path for new installs and for
	// DBs that came through Migrate without needing a rebuild.
	now := encodeTime(time.Now().UTC())
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(1, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(2, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(3, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(4, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(5, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(6, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(7, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(8, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(9, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(10, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(11, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(12, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(13, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(14, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(15, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(16, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(17, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(18, ?)", now); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(19, ?)", now); err != nil {
		return err
	}
	return nil
}

func (s *Store) ensureDemandEventsObservationColumns(ctx context.Context) error {
	columns := []struct {
		name string
		ddl  string
	}{
		{"reasoning_tokens", "INTEGER NOT NULL DEFAULT 0 CHECK (reasoning_tokens >= 0)"},
		{"requested_prompt_tokens", "INTEGER NOT NULL DEFAULT 0 CHECK (requested_prompt_tokens >= 0)"},
		{"requested_output_tokens", "INTEGER NOT NULL DEFAULT 0 CHECK (requested_output_tokens >= 0)"},
		{"requested_total_tokens", "INTEGER NOT NULL DEFAULT 0 CHECK (requested_total_tokens >= 0)"},
		{"queue_latency_ms", "INTEGER NOT NULL DEFAULT 0 CHECK (queue_latency_ms >= 0)"},
		{"time_to_first_token_ms", "INTEGER NOT NULL DEFAULT 0 CHECK (time_to_first_token_ms >= 0)"},
		{"provider_prefill_ms", "INTEGER NOT NULL DEFAULT 0 CHECK (provider_prefill_ms >= 0)"},
		{"provider_decode_ms", "INTEGER NOT NULL DEFAULT 0 CHECK (provider_decode_ms >= 0)"},
		{"output_tps_millitokens", "INTEGER NOT NULL DEFAULT 0 CHECK (output_tps_millitokens >= 0)"},
	}
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(demand_events)`)
	if err != nil {
		return err
	}
	existing := map[string]bool{}
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			rows.Close()
			return err
		}
		existing[name] = true
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	if err := rows.Close(); err != nil {
		return err
	}
	for _, column := range columns {
		if existing[column.name] {
			continue
		}
		if _, err := s.db.ExecContext(ctx, "ALTER TABLE demand_events ADD COLUMN "+column.name+" "+column.ddl); err != nil {
			return fmt.Errorf("add demand_events.%s: %w", column.name, err)
		}
	}
	return nil
}

// ensureDemandEventsServingTelemetryColumns adds the nullable SPEC-006-R028
// columns. Existing rows read NULL; nothing is updated, so the append-only
// trigger is not involved. Rollback-safe: an older binary inserts by column
// name and never reads them, so the schema version is unchanged.
func (s *Store) ensureDemandEventsServingTelemetryColumns(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(demand_events)`)
	if err != nil {
		return err
	}
	existing := map[string]bool{}
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			rows.Close()
			return err
		}
		existing[name] = true
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	if err := rows.Close(); err != nil {
		return err
	}
	for _, column := range demandEventsServingTelemetryColumns {
		if existing[column.name] {
			continue
		}
		if _, err := s.db.ExecContext(ctx, "ALTER TABLE demand_events ADD COLUMN "+column.name+" "+column.ddl); err != nil {
			// A second gateway migrating the same database at cold start can
			// add the column between our probe and this ALTER; that column is
			// the one we wanted.
			if strings.Contains(err.Error(), "duplicate column name: "+column.name) {
				continue
			}
			return fmt.Errorf("add demand_events.%s: %w", column.name, err)
		}
	}
	return nil
}

func (s *Store) ensureDemandEventsPrivacyBuckets(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `SELECT event_id, requested_model, routed_model, provider_id, failure_reason FROM demand_events`)
	if err != nil {
		return err
	}
	type scrub struct {
		eventID        int64
		requestedModel string
		routedModel    string
		providerID     string
		failureReason  string
	}
	var updates []scrub
	for rows.Next() {
		var eventID int64
		var requestedModel, routedModel, providerID, failureReason string
		if err := rows.Scan(&eventID, &requestedModel, &routedModel, &providerID, &failureReason); err != nil {
			rows.Close()
			return err
		}
		cleanRequested := sanitizeStoredDemandModelID(requestedModel, true)
		cleanRouted := sanitizeStoredDemandModelID(routedModel, false)
		cleanProvider := strings.TrimSpace(providerID)
		if cleanProvider != "" && !validDemandProviderID(cleanProvider) {
			cleanProvider = ""
		}
		cleanFailure := strings.TrimSpace(failureReason)
		if !validDemandFailureReason(cleanFailure) {
			cleanFailure = "upstream_provider_failure"
		}
		if cleanRequested != requestedModel || cleanRouted != routedModel || cleanProvider != providerID || cleanFailure != failureReason {
			updates = append(updates, scrub{
				eventID:        eventID,
				requestedModel: cleanRequested,
				routedModel:    cleanRouted,
				providerID:     cleanProvider,
				failureReason:  cleanFailure,
			})
		}
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if len(updates) == 0 {
		return nil
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `DROP TRIGGER IF EXISTS demand_events_no_update`); err != nil {
		return fmt.Errorf("drop demand_events update trigger for privacy scrub: %w", err)
	}
	for _, update := range updates {
		if _, err := tx.ExecContext(ctx, `
			UPDATE demand_events
			SET requested_model = ?, routed_model = ?, provider_id = ?, failure_reason = ?
			WHERE event_id = ?`,
			update.requestedModel, update.routedModel, update.providerID, update.failureReason, update.eventID); err != nil {
			return fmt.Errorf("scrub legacy demand_events row %d: %w", update.eventID, err)
		}
	}
	if _, err := tx.ExecContext(ctx, demandEventsUpdateTriggerDDL); err != nil {
		return fmt.Errorf("recreate demand_events update trigger after privacy scrub: %w", err)
	}
	return tx.Commit()
}

// ensureUsageEventsPoolOperatorAttestedSource rebuilds a v13 usage_events
// table whose token_source CHECK predates SPEC-022 v0.2.0, so coordinator
// finality for a Trusted Pool attempt (token_source pool_operator_attested)
// can settle instead of rolling back. It runs after every column migration,
// copies every column, and stamps v14 in the same transaction; an older
// gateway then refuses the database through maxKnownSchemaVersion.
func (s *Store) ensureUsageEventsPoolOperatorAttestedSource(ctx context.Context) error {
	var sqlText string
	err := s.db.QueryRowContext(ctx, `
		SELECT sql FROM sqlite_master
		WHERE type = 'table' AND name = 'usage_events'`).Scan(&sqlText)
	if err != nil {
		return err
	}
	if strings.Contains(sqlText, "pool_operator_attested") {
		return nil
	}
	if _, err := s.db.ExecContext(ctx, `PRAGMA foreign_keys = OFF`); err != nil {
		return err
	}
	defer func() {
		_, _ = s.db.ExecContext(ctx, `PRAGMA foreign_keys = ON`)
	}()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	const columns = `request_id, account_id, demo_identity, window_date,
			 prompt_tokens, completion_tokens, total_tokens,
			 token_source, outcome, requested_privacy_mode, effective_privacy_outcome,
			 relay_blind_envelope_digest, relay_blind_key_record_digest, relay_blind_kid,
			 relay_blind_provider_binding_digest, input_token_upper_bound, max_output_tokens,
			 created_at`
	if _, err := tx.ExecContext(ctx, `ALTER TABLE usage_events RENAME TO usage_events_legacy`); err != nil {
		return fmt.Errorf("rename usage_events for pool_operator_attested migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, usageEventsTableDDL); err != nil {
		return fmt.Errorf("create usage_events with pool_operator_attested source: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO usage_events (`+columns+`) SELECT `+columns+` FROM usage_events_legacy`); err != nil {
		return fmt.Errorf("copy usage_events rows for pool_operator_attested migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `DROP TABLE usage_events_legacy`); err != nil {
		return fmt.Errorf("drop legacy usage_events after pool_operator_attested migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, usageEventsAuxiliaryDDL); err != nil {
		return fmt.Errorf("recreate usage_events index/trigger after pool_operator_attested migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(14, ?)`,
		encodeTime(time.Now().UTC())); err != nil {
		return fmt.Errorf("stamp schema_migrations v14 inside pool_operator_attested migration tx: %w", err)
	}
	return tx.Commit()
}

func (s *Store) ensureRelayBlindAccountingColumns(ctx context.Context) error {
	columns := []struct {
		name string
		ddl  string
	}{
		{"requested_privacy_mode", "TEXT NOT NULL DEFAULT ''"},
		{"effective_privacy_outcome", "TEXT NOT NULL DEFAULT ''"},
		{"relay_blind_envelope_digest", "TEXT NOT NULL DEFAULT ''"},
		{"relay_blind_key_record_digest", "TEXT NOT NULL DEFAULT ''"},
		{"relay_blind_kid", "TEXT NOT NULL DEFAULT ''"},
		{"relay_blind_provider_binding_digest", "TEXT NOT NULL DEFAULT ''"},
		{"input_token_upper_bound", "INTEGER NOT NULL DEFAULT 0 CHECK (input_token_upper_bound >= 0)"},
		{"max_output_tokens", "INTEGER NOT NULL DEFAULT 0 CHECK (max_output_tokens >= 0)"},
	}
	for _, table := range []string{"quota_reservations", "usage_events", "settlement_fallback_candidates"} {
		rows, err := s.db.QueryContext(ctx, "PRAGMA table_info("+table+")")
		if err != nil {
			return err
		}
		existing := map[string]bool{}
		for rows.Next() {
			var cid int
			var name, typ string
			var notNull int
			var defaultValue sql.NullString
			var pk int
			if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
				rows.Close()
				return err
			}
			existing[name] = true
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return err
		}
		if err := rows.Close(); err != nil {
			return err
		}
		for _, column := range columns {
			if existing[column.name] {
				continue
			}
			if _, err := s.db.ExecContext(ctx, "ALTER TABLE "+table+" ADD COLUMN "+column.name+" "+column.ddl); err != nil {
				return fmt.Errorf("add %s.%s: %w", table, column.name, err)
			}
		}
	}
	return nil
}

func (s *Store) ensureSettlementReconcileBacklogColumns(ctx context.Context) error {
	if _, err := s.db.ExecContext(ctx, `CREATE INDEX IF NOT EXISTS idx_quota_active_settlement_hold_created
		ON quota_reservations(created_at)
		WHERE status = 'active' AND settlement_hold = 1`); err != nil {
		return fmt.Errorf("create active settlement hold backlog index: %w", err)
	}
	columns := []struct {
		name string
		ddl  string
	}{
		{"attempt_count", "INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count >= 0)"},
		{"first_attempt_at", "TEXT NOT NULL DEFAULT ''"},
		{"last_attempt_at", "TEXT NOT NULL DEFAULT ''"},
		{"first_not_found_at", "TEXT NOT NULL DEFAULT ''"},
		{"last_result", "TEXT NOT NULL DEFAULT ''"},
		{"next_attempt_after", "TEXT NOT NULL DEFAULT ''"},
		{"operator_review", "INTEGER NOT NULL DEFAULT 0 CHECK (operator_review IN (0, 1))"},
		{"operator_review_reason", "TEXT NOT NULL DEFAULT ''"},
	}
	rows, err := s.db.QueryContext(ctx, "PRAGMA table_info(settlement_reconcile_attempts)")
	if err != nil {
		return err
	}
	existing := map[string]bool{}
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			rows.Close()
			return err
		}
		existing[name] = true
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	if err := rows.Close(); err != nil {
		return err
	}
	for _, column := range columns {
		if existing[column.name] {
			continue
		}
		if _, err := s.db.ExecContext(ctx, "ALTER TABLE settlement_reconcile_attempts ADD COLUMN "+column.name+" "+column.ddl); err != nil {
			return fmt.Errorf("add settlement_reconcile_attempts.%s: %w", column.name, err)
		}
	}
	if _, err := s.db.ExecContext(ctx, `CREATE INDEX IF NOT EXISTS idx_settlement_reconcile_next_attempt
		ON settlement_reconcile_attempts(operator_review, next_attempt_after)`); err != nil {
		return fmt.Errorf("create settlement_reconcile_attempts next-attempt index: %w", err)
	}
	if _, err := s.db.ExecContext(ctx,
		`INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(15, ?)`,
		encodeTime(time.Now().UTC())); err != nil {
		return fmt.Errorf("stamp schema_migrations v15 with settlement reconcile backlog metadata: %w", err)
	}
	return nil
}

func (s *Store) ensureOAuthStateExpiresAtColumn(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(oauth_states)`)
	if err != nil {
		return err
	}
	defer rows.Close()
	hasExpiresAt := false
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			return err
		}
		if name == "expires_at" {
			hasExpiresAt = true
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if !hasExpiresAt {
		if _, err := s.db.ExecContext(ctx, `ALTER TABLE oauth_states ADD COLUMN expires_at TEXT NOT NULL DEFAULT ''`); err != nil {
			return err
		}
		if _, err := s.db.ExecContext(ctx, `UPDATE oauth_states SET expires_at = strftime('%Y-%m-%dT%H:%M:%SZ', created_at, '+10 minutes') WHERE expires_at = ''`); err != nil {
			return err
		}
	}
	_, err = s.db.ExecContext(ctx, `
		CREATE INDEX IF NOT EXISTS idx_oauth_states_session ON oauth_states(session_id, expires_at);
		CREATE INDEX IF NOT EXISTS idx_oauth_states_client_ip_expires ON oauth_states(client_ip, expires_at);
	`)
	return err
}

// checkSchemaVersionGate refuses to run Migrate when the DB carries
// a schema version higher than this binary knows about. Protects
// against the silent-corruption rollback scenario flagged in the
// ISS-196 R1 architect HIGH finding: an older binary opening a
// DB that has already been migrated to a composite-PK shape would
// run the legacy `WHERE request_id = ?` query and risk returning
// a wrong-account row once cross-account request_id duplicates
// exist. Failing closed at Open is the safe choice.
func (s *Store) checkSchemaVersionGate(ctx context.Context) error {
	return s.checkSchemaVersionGateAt(ctx, maxKnownSchemaVersion)
}

// checkSchemaVersionGateAt is checkSchemaVersionGate for a binary whose
// max-known version is maxKnown; tests use it to stand in for an older binary.
func (s *Store) checkSchemaVersionGateAt(ctx context.Context, maxKnown int64) error {
	// schema_migrations may not exist yet on a brand-new DB; the
	// follow-up schemaSQL run creates it. Tolerate the missing-table
	// case here.
	var current sql.NullInt64
	err := s.db.QueryRowContext(ctx, `SELECT MAX(version) FROM schema_migrations`).Scan(&current)
	if err != nil {
		if strings.Contains(err.Error(), "no such table") {
			return nil
		}
		return err
	}
	if !current.Valid {
		return nil
	}
	if current.Int64 > maxKnown {
		return fmt.Errorf("gateway DB schema_migrations.version=%d exceeds this binary's max-known version %d — refusing to open (issue #196 rollback safety). Restore from pre-deploy snapshot.",
			current.Int64, maxKnown)
	}
	return nil
}

// ensureOAuthStateActionColumn handles upgrade-in-place for pre-existing
// gateway.db files that were created before `oauth_states.action` was added
// to schemaSQL. Mirrors phase4-coordinator/internal/auth/tokens.go's
// ensureProviderIDColumn — check PRAGMA table_info, ALTER TABLE if missing.
func (s *Store) ensureOAuthStateActionColumn(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(oauth_states)`)
	if err != nil {
		return err
	}
	defer rows.Close()
	hasAction := false
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			return err
		}
		if name == "action" {
			hasAction = true
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if hasAction {
		return nil
	}
	_, err = s.db.ExecContext(ctx, `ALTER TABLE oauth_states ADD COLUMN action TEXT NOT NULL DEFAULT ''`)
	return err
}

func (s *Store) ensureOAuthStateReturnToColumn(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(oauth_states)`)
	if err != nil {
		return err
	}
	defer rows.Close()
	hasReturnTo := false
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			return err
		}
		if name == "return_to" {
			hasReturnTo = true
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if hasReturnTo {
		return nil
	}
	_, err = s.db.ExecContext(ctx, `ALTER TABLE oauth_states ADD COLUMN return_to TEXT NOT NULL DEFAULT ''`)
	return err
}

func (s *Store) ensureOAuthHandoffsTable(ctx context.Context) error {
	var legacyColumns int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM pragma_table_info('oauth_handoffs') WHERE name = 'api_key'`).Scan(&legacyColumns); err != nil {
		return err
	}
	if legacyColumns == 0 {
		return nil
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	// Legacy tokens cannot be converted into issuance intent safely. Expire
	// every old handoff and remove its plaintext column atomically with the
	// version fence. Historical WAL/backups still need operator remediation.
	if _, err := tx.ExecContext(ctx, `DROP TABLE oauth_handoffs`); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, oauthHandoffsTableDDL); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(12, ?)`, encodeTime(time.Now().UTC())); err != nil {
		return err
	}
	return tx.Commit()
}

// ensureUsageEventsCompositePK upgrades pre-issue-#196 gateway.db files
// whose `usage_events` table has PRIMARY KEY (request_id) — a global
// uniqueness constraint that lets a buyer with two accounts collide on
// the same X-Request-ID after streaming has flushed, escaping
// settlement. The fix is composite PK (account_id, request_id).
//
// New installs land on the composite PK directly via schemaSQL. Old
// installs need a table rebuild because SQLite cannot ALTER PRIMARY
// KEY in place. Detection: PRAGMA table_info pk-column count and
// names.
//
// The rebuild runs inside a single deferred-FK transaction so partial
// state cannot leak. The append-only DELETE/UPDATE triggers and the
// two secondary indexes ride along with the renamed table per SQLite
// ALTER TABLE RENAME semantics (verified against the SQLite docs);
// no manual recreate is needed.
func (s *Store) ensureUsageEventsCompositePK(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(usage_events)`)
	if err != nil {
		return err
	}
	type col struct {
		name string
		pk   int
	}
	var pkCols []col
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			_ = rows.Close()
			return err
		}
		if pk > 0 {
			pkCols = append(pkCols, col{name: name, pk: pk})
		}
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	if err := rows.Close(); err != nil {
		return err
	}
	// Composite (account_id, request_id) — already migrated.
	if len(pkCols) == 2 &&
		((pkCols[0].name == "account_id" && pkCols[1].name == "request_id") ||
			(pkCols[0].name == "request_id" && pkCols[1].name == "account_id")) {
		return nil
	}
	// Anything other than the legacy single-column (request_id) PK is
	// an unrecognized shape — bail loudly rather than corrupt data.
	if !(len(pkCols) == 1 && pkCols[0].name == "request_id") {
		return fmt.Errorf("usage_events PK shape unrecognized: %+v", pkCols)
	}
	// Rebuild. PRAGMA foreign_keys is OFF for the duration so the
	// drop+rename does not trip cascading FK checks (usage_events is
	// not a FK target today, but defensive). Restored on exit.
	if _, err := s.db.ExecContext(ctx, `PRAGMA foreign_keys = OFF`); err != nil {
		return err
	}
	defer func() {
		_, _ = s.db.ExecContext(ctx, `PRAGMA foreign_keys = ON`)
	}()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	// Sequence: legacy → legacy_old (rename), then create the
	// canonical usage_events with the new PK using its REAL name
	// from the start. This keeps sqlite_master.sql for usage_events
	// byte-equal between fresh installs and migrated DBs (an
	// ALTER...RENAME would store `CREATE TABLE "usage_events"` with
	// quotes — caught by ISS-196 R2 architect MEDIUM).
	if _, err := tx.ExecContext(ctx, `ALTER TABLE usage_events RENAME TO usage_events_legacy`); err != nil {
		return fmt.Errorf("rename legacy usage_events aside: %w", err)
	}
	// Use the SAME usageEventsTableDDL the fresh-install path runs so
	// sqlite_master.sql for usage_events is byte-equal across paths.
	if _, err := tx.ExecContext(ctx, usageEventsTableDDL); err != nil {
		return fmt.Errorf("create new usage_events: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO usage_events
			(request_id, account_id, demo_identity, window_date,
			 prompt_tokens, completion_tokens, total_tokens,
			 token_source, outcome, created_at)
		SELECT request_id, account_id, demo_identity, window_date,
		       prompt_tokens, completion_tokens, total_tokens,
		       token_source, outcome, created_at
		FROM usage_events_legacy`); err != nil {
		return fmt.Errorf("copy usage_events rows: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `DROP TABLE usage_events_legacy`); err != nil {
		return fmt.Errorf("drop legacy usage_events table: %w", err)
	}
	// Recreate the secondary indexes and append-only triggers. DROP
	// TABLE removed them. The shared usageEventsAuxiliaryDDL constant
	// is the SAME text Migrate() executes on a fresh install, so the
	// post-migration sqlite_master entries are byte-for-byte identical
	// — addresses architect R1 MEDIUM finding.
	if _, err := tx.ExecContext(ctx, usageEventsAuxiliaryDDL); err != nil {
		return fmt.Errorf("recreate usage_events index/trigger: %w", err)
	}
	// Stamp schema_migrations version 2 inside the SAME transaction as
	// the rebuild. Without this atomicity, the rebuild could commit but
	// the version stamp could fail — leaving a composite-PK DB with no
	// v2 marker, which the next open (or an old binary) would treat as
	// v1 and proceed against a shape it doesn't understand. ISS-196 R4
	// architect HIGH.
	if _, err := tx.ExecContext(ctx,
		`INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(2, ?)`,
		encodeTime(time.Now().UTC())); err != nil {
		return fmt.Errorf("stamp schema_migrations v2 inside rebuild tx: %w", err)
	}
	return tx.Commit()
}

// ensureDemoUsageEventsCompositePK is the issue #210 sibling of
// ensureUsageEventsCompositePK. Migrates `demo_usage_events` from
// PRIMARY KEY (request_id) — pre-existing global uniqueness across
// all demo identities, exploitable when two demo_token_hash values
// collide on the same buyer-supplied X-Request-ID — to composite
// PRIMARY KEY (demo_token_hash, request_id).
//
// Same rebuild pattern as the v2 migration: detect legacy shape,
// rename-aside + create-canonical + copy + drop, stamp v3 inside
// the same transaction so the shape change and the version marker
// commit atomically.
func (s *Store) ensureDemoUsageEventsCompositePK(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(demo_usage_events)`)
	if err != nil {
		return err
	}
	type col struct {
		name string
		pk   int
	}
	var pkCols []col
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			_ = rows.Close()
			return err
		}
		if pk > 0 {
			pkCols = append(pkCols, col{name: name, pk: pk})
		}
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	if err := rows.Close(); err != nil {
		return err
	}
	// Composite (demo_token_hash, request_id) — already migrated.
	if len(pkCols) == 2 &&
		((pkCols[0].name == "demo_token_hash" && pkCols[1].name == "request_id") ||
			(pkCols[0].name == "request_id" && pkCols[1].name == "demo_token_hash")) {
		return nil
	}
	if !(len(pkCols) == 1 && pkCols[0].name == "request_id") {
		return fmt.Errorf("demo_usage_events PK shape unrecognized: %+v", pkCols)
	}
	if _, err := s.db.ExecContext(ctx, `PRAGMA foreign_keys = OFF`); err != nil {
		return err
	}
	defer func() {
		_, _ = s.db.ExecContext(ctx, `PRAGMA foreign_keys = ON`)
	}()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `ALTER TABLE demo_usage_events RENAME TO demo_usage_events_legacy`); err != nil {
		return fmt.Errorf("rename legacy demo_usage_events aside: %w", err)
	}
	if _, err := tx.ExecContext(ctx, demoUsageEventsTableDDL); err != nil {
		return fmt.Errorf("create new demo_usage_events: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO demo_usage_events
			(request_id, client_ip, demo_token_hash, window_date, total_tokens, created_at)
		SELECT request_id, client_ip, demo_token_hash, window_date, total_tokens, created_at
		FROM demo_usage_events_legacy`); err != nil {
		return fmt.Errorf("copy demo_usage_events rows: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `DROP TABLE demo_usage_events_legacy`); err != nil {
		return fmt.Errorf("drop legacy demo_usage_events table: %w", err)
	}
	if _, err := tx.ExecContext(ctx, demoUsageEventsAuxiliaryDDL); err != nil {
		return fmt.Errorf("recreate demo_usage_events index/trigger: %w", err)
	}
	// Stamp v3 inside the same transaction — atomicity per ISS-196 R4.
	if _, err := tx.ExecContext(ctx,
		`INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(3, ?)`,
		encodeTime(time.Now().UTC())); err != nil {
		return fmt.Errorf("stamp schema_migrations v3 inside rebuild tx: %w", err)
	}
	return tx.Commit()
}

// ensureUsageEventsCoordinatorObservedSource rebuilds v4 usage_events
// tables whose CHECK constraint predates SPEC-022 coordinator finality.
// SQLite cannot ALTER a CHECK constraint in place, so use the same
// canonical-table rebuild pattern as the PK migrations.
func (s *Store) ensureUsageEventsCoordinatorObservedSource(ctx context.Context) error {
	var sqlText string
	err := s.db.QueryRowContext(ctx, `
		SELECT sql FROM sqlite_master
		WHERE type = 'table' AND name = 'usage_events'`).Scan(&sqlText)
	if err != nil {
		return err
	}
	if strings.Contains(sqlText, "coordinator_observed") {
		return nil
	}
	if _, err := s.db.ExecContext(ctx, `PRAGMA foreign_keys = OFF`); err != nil {
		return err
	}
	defer func() {
		_, _ = s.db.ExecContext(ctx, `PRAGMA foreign_keys = ON`)
	}()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `ALTER TABLE usage_events RENAME TO usage_events_legacy`); err != nil {
		return fmt.Errorf("rename usage_events for coordinator_observed migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, usageEventsTableDDL); err != nil {
		return fmt.Errorf("create usage_events with coordinator_observed source: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO usage_events
			(request_id, account_id, demo_identity, window_date,
			 prompt_tokens, completion_tokens, total_tokens,
			 token_source, outcome, created_at)
		SELECT request_id, account_id, demo_identity, window_date,
		       prompt_tokens, completion_tokens, total_tokens,
		       token_source, outcome, created_at
		FROM usage_events_legacy`); err != nil {
		return fmt.Errorf("copy usage_events rows for coordinator_observed migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `DROP TABLE usage_events_legacy`); err != nil {
		return fmt.Errorf("drop legacy usage_events after coordinator_observed migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, usageEventsAuxiliaryDDL); err != nil {
		return fmt.Errorf("recreate usage_events index/trigger after coordinator_observed migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(5, ?)`,
		encodeTime(time.Now().UTC())); err != nil {
		return fmt.Errorf("stamp schema_migrations v5 inside coordinator_observed migration tx: %w", err)
	}
	return tx.Commit()
}

func (s *Store) ensureQuotaSettlementHoldColumn(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(quota_reservations)`)
	if err != nil {
		return err
	}
	defer rows.Close()
	hasSettlementHold := false
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			return err
		}
		if name == "settlement_hold" {
			hasSettlementHold = true
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if hasSettlementHold {
		return nil
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `ALTER TABLE quota_reservations ADD COLUMN settlement_hold INTEGER NOT NULL DEFAULT 0 CHECK (settlement_hold IN (0, 1))`); err != nil {
		return fmt.Errorf("add quota_reservations.settlement_hold: %w", err)
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(6, ?)`,
		encodeTime(time.Now().UTC())); err != nil {
		return fmt.Errorf("stamp schema_migrations v6 with settlement_hold column: %w", err)
	}
	return tx.Commit()
}

func (s *Store) ensureWalletSessionRequestMapModelIDColumn(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(wallet_session_request_map)`)
	if err != nil {
		return err
	}
	defer rows.Close()
	hasModelID := false
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			return err
		}
		if name == "model_id" {
			hasModelID = true
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if hasModelID {
		return nil
	}
	_, err = s.db.ExecContext(ctx, `ALTER TABLE wallet_session_request_map ADD COLUMN model_id TEXT NOT NULL DEFAULT ''`)
	if err != nil {
		return fmt.Errorf("add wallet_session_request_map.model_id: %w", err)
	}
	return nil
}

func (s *Store) ensureWalletSessionReplayDispatchColumns(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(wallet_session_replays)`)
	if err != nil {
		return err
	}
	defer rows.Close()
	existing := map[string]struct{}{}
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			return err
		}
		existing[name] = struct{}{}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for _, column := range []struct {
		name string
		ddl  string
	}{
		{"account_id", `ALTER TABLE wallet_session_replays ADD COLUMN account_id TEXT NOT NULL DEFAULT ''`},
		{"dispatch_armed_at", `ALTER TABLE wallet_session_replays ADD COLUMN dispatch_armed_at TEXT NOT NULL DEFAULT ''`},
		{"dispatched_at", `ALTER TABLE wallet_session_replays ADD COLUMN dispatched_at TEXT NOT NULL DEFAULT ''`},
		{"recovery_policy", `ALTER TABLE wallet_session_replays ADD COLUMN recovery_policy TEXT NOT NULL DEFAULT ''`},
		{"intended_effect", `ALTER TABLE wallet_session_replays ADD COLUMN intended_effect TEXT NOT NULL DEFAULT ''`},
		{"reserved_tokens", `ALTER TABLE wallet_session_replays ADD COLUMN reserved_tokens INTEGER NOT NULL DEFAULT 0 CHECK (reserved_tokens >= 0)`},
	} {
		if _, ok := existing[column.name]; ok {
			continue
		}
		if _, err := s.db.ExecContext(ctx, column.ddl); err != nil {
			return fmt.Errorf("add wallet_session_replays.%s: %w", column.name, err)
		}
	}
	if _, err := s.db.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET account_id = (
			SELECT wallet_sessions.account_id
			FROM wallet_sessions
			WHERE wallet_sessions.session_id = wallet_session_replays.session_id
		)
		WHERE account_id = ''
			AND EXISTS (
				SELECT 1
				FROM wallet_sessions
				WHERE wallet_sessions.session_id = wallet_session_replays.session_id
			)`); err != nil {
		return fmt.Errorf("backfill wallet_session_replays.account_id: %w", err)
	}
	if _, err := s.db.ExecContext(ctx, `CREATE INDEX IF NOT EXISTS idx_wallet_replays_account_created ON wallet_session_replays(account_id, created_at)`); err != nil {
		return fmt.Errorf("create wallet_session_replays.account_id index: %w", err)
	}
	if _, err := s.db.ExecContext(ctx, `CREATE INDEX IF NOT EXISTS idx_wallet_replays_metadata_ip_created ON wallet_session_replays(metadata_client_ip, created_at)`); err != nil {
		return fmt.Errorf("create wallet_session_replays.metadata_client_ip index: %w", err)
	}
	return nil
}

func (s *Store) ensureQuotaReservationStaleHeldStatus(ctx context.Context) error {
	var sqlText string
	err := s.db.QueryRowContext(ctx, `
		SELECT sql FROM sqlite_master
		WHERE type = 'table' AND name = 'quota_reservations'`).Scan(&sqlText)
	if err != nil {
		return err
	}
	if strings.Contains(sqlText, "stale_held") {
		return nil
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `ALTER TABLE quota_reservations RENAME TO quota_reservations_legacy`); err != nil {
		return fmt.Errorf("rename quota_reservations for stale_held migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, quotaReservationsTableDDL); err != nil {
		return fmt.Errorf("create quota_reservations with stale_held status: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO quota_reservations
			(account_id, request_id, window_date, reserved_tokens, settled_tokens,
			 status, settlement_hold, expires_at, created_at, settled_at)
		SELECT account_id, request_id, window_date, reserved_tokens, settled_tokens,
		       status, settlement_hold, expires_at, created_at, settled_at
		FROM quota_reservations_legacy`); err != nil {
		return fmt.Errorf("copy quota_reservations rows for stale_held migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `DROP TABLE quota_reservations_legacy`); err != nil {
		return fmt.Errorf("drop legacy quota_reservations after stale_held migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx, quotaReservationsAuxiliaryDDL); err != nil {
		return fmt.Errorf("recreate quota_reservations indexes after stale_held migration: %w", err)
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(7, ?)`,
		encodeTime(time.Now().UTC())); err != nil {
		return fmt.Errorf("stamp schema_migrations v7 inside stale_held migration tx: %w", err)
	}
	return tx.Commit()
}

func (s *Store) ensureAccountsPrivacyRequiredColumn(ctx context.Context) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(accounts)`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull int
		var defaultValue sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &typ, &notNull, &defaultValue, &pk); err != nil {
			return err
		}
		if name == "privacy_required" {
			return nil
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	_, err = s.db.ExecContext(ctx, `ALTER TABLE accounts ADD COLUMN privacy_required INTEGER NOT NULL DEFAULT 0 CHECK (privacy_required IN (0, 1))`)
	return err
}

func (s *Store) CreateAccount(ctx context.Context, account storage.Account) error {
	if account.CreatedAt.IsZero() {
		account.CreatedAt = time.Now().UTC()
	}
	privacyRequired := 0
	if account.PrivacyRequired {
		privacyRequired = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO accounts(account_id, status, quota_class, concurrency_class, privacy_required, created_at)
		VALUES(?, ?, ?, ?, ?, ?)`,
		account.AccountID, nonEmpty(account.Status, "active"), nonEmpty(account.QuotaClass, "default"),
		nonEmpty(account.ConcurrencyClass, "default"), privacyRequired, encodeTime(account.CreatedAt))
	return err
}

func (s *Store) SetAccountPrivacyRequired(ctx context.Context, accountID string, required bool) error {
	val := 0
	if required {
		val = 1
	}
	res, err := s.db.ExecContext(ctx, `UPDATE accounts SET privacy_required = ? WHERE account_id = ?`, val, accountID)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		return storage.ErrNotFound
	}
	return nil
}

func (s *Store) AddAccountIdentity(ctx context.Context, identity storage.AccountIdentity) error {
	if identity.CreatedAt.IsZero() {
		identity.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO account_identities(account_id, provider, provider_user_id, email, created_at)
		VALUES(?, ?, ?, ?, ?)`,
		identity.AccountID, identity.Provider, identity.ProviderUserID, identity.Email, encodeTime(identity.CreatedAt))
	return err
}

// LookupAccountIdentityByProvider returns the account's linked identity for
// one OAuth provider, or storage.ErrNotFound when none is linked.
func (s *Store) LookupAccountIdentityByProvider(ctx context.Context, accountID, provider string) (storage.AccountIdentity, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT account_id, provider, provider_user_id, email, created_at
		FROM account_identities
		WHERE account_id = ? AND provider = ?
		ORDER BY created_at, provider_user_id
		LIMIT 1`, accountID, provider)
	var identity storage.AccountIdentity
	var created string
	if err := row.Scan(&identity.AccountID, &identity.Provider, &identity.ProviderUserID, &identity.Email, &created); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.AccountIdentity{}, storage.ErrNotFound
		}
		return storage.AccountIdentity{}, err
	}
	identity.CreatedAt = decodeTime(created)
	return identity, nil
}

func (s *Store) LookupAccountByIdentity(ctx context.Context, provider, providerUserID string) (storage.Account, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT a.account_id, a.status, a.quota_class, a.concurrency_class, a.privacy_required, a.created_at
		FROM account_identities i
		JOIN accounts a ON a.account_id = i.account_id
		WHERE i.provider = ? AND i.provider_user_id = ?`, provider, providerUserID)
	var account storage.Account
	var privacyRequired int
	var created string
	if err := row.Scan(&account.AccountID, &account.Status, &account.QuotaClass, &account.ConcurrencyClass, &privacyRequired, &created); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.Account{}, storage.ErrNotFound
		}
		return storage.Account{}, err
	}
	account.PrivacyRequired = privacyRequired != 0
	account.CreatedAt = decodeTime(created)
	return account, nil
}

func (s *Store) LookupAccount(ctx context.Context, accountID string) (storage.Account, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT account_id, status, quota_class, concurrency_class, privacy_required, created_at
		FROM accounts
		WHERE account_id = ?`, accountID)
	var account storage.Account
	var privacyRequired int
	var created string
	if err := row.Scan(&account.AccountID, &account.Status, &account.QuotaClass, &account.ConcurrencyClass, &privacyRequired, &created); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.Account{}, storage.ErrNotFound
		}
		return storage.Account{}, err
	}
	account.PrivacyRequired = privacyRequired != 0
	account.CreatedAt = decodeTime(created)
	return account, nil
}

func (s *Store) CreateAPIKey(ctx context.Context, key storage.APIKey) error {
	if key.CreatedAt.IsZero() {
		key.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO api_keys(key_id, account_id, key_hash, key_hash_prefix, status, created_at)
		VALUES(?, ?, ?, ?, ?, ?)`,
		key.KeyID, key.AccountID, key.KeyHash, key.KeyHashPrefix, nonEmpty(key.Status, "active"), encodeTime(key.CreatedAt))
	return err
}

func (s *Store) ValidateAPIKeyHash(ctx context.Context, keyHash []byte) (storage.KeyValidation, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT k.key_id, k.account_id, k.status, k.key_hash_prefix, k.created_at,
		       a.status, a.quota_class, a.concurrency_class, a.privacy_required
		FROM api_keys k
		JOIN accounts a ON a.account_id = k.account_id
		WHERE k.key_hash = ?
		LIMIT 1`, keyHash)
	var validation storage.KeyValidation
	var privacyRequired int
	var created string
	if err := row.Scan(&validation.KeyID, &validation.AccountID, &validation.KeyStatus, &validation.KeyHashPrefix, &created, &validation.AccountStatus, &validation.QuotaClass, &validation.ConcurrencyClass, &privacyRequired); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.KeyValidation{}, storage.ErrNotFound
		}
		return storage.KeyValidation{}, err
	}
	validation.PrivacyRequired = privacyRequired != 0
	validation.CreatedAt = decodeTime(created)
	validation.Active = validation.KeyStatus == "active" && validation.AccountStatus == "active"
	return validation, nil
}

func (s *Store) ListAPIKeys(ctx context.Context, accountID string) ([]storage.APIKeySummary, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT key_id, key_hash_prefix, status, created_at, revoked_at
		FROM api_keys
		WHERE account_id = ?
		ORDER BY created_at ASC`, accountID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var keys []storage.APIKeySummary
	for rows.Next() {
		var key storage.APIKeySummary
		var created string
		var revoked string
		if err := rows.Scan(&key.KeyID, &key.KeyHashPrefix, &key.Status, &created, &revoked); err != nil {
			return nil, err
		}
		key.CreatedAt = decodeTime(created)
		if revoked != "" {
			key.RevokedAt = decodeTime(revoked)
		}
		keys = append(keys, key)
	}
	return keys, rows.Err()
}

// CreateSignupAccount atomically inserts the account, its OAuth identity, and
// the signup event in a single SQLite transaction so concurrent callbacks
// cannot leave orphaned accounts rows.
func (s *Store) CreateSignupAccount(ctx context.Context, account storage.Account, identity storage.AccountIdentity, event storage.SignupEvent) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer rollback(tx)
	created := encodeTime(account.CreatedAt)
	privacyRequired := 0
	if account.PrivacyRequired {
		privacyRequired = 1
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO accounts(account_id, status, quota_class, concurrency_class, privacy_required, created_at)
		VALUES(?, ?, ?, ?, ?, ?)`,
		account.AccountID, account.Status, account.QuotaClass, account.ConcurrencyClass, privacyRequired, created); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO account_identities(provider, provider_user_id, account_id, email, created_at)
		VALUES(?, ?, ?, ?, ?)`,
		identity.Provider, identity.ProviderUserID, identity.AccountID, identity.Email, encodeTime(identity.CreatedAt)); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO signup_events(event_id, account_id, client_ip, provider, created_at)
		VALUES(?, ?, ?, ?, ?)`,
		event.EventID, event.AccountID, event.ClientIP, event.Provider, encodeTime(event.CreatedAt)); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) RevokeAPIKey(ctx context.Context, keyID, actor, requestID string) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer rollback(tx)
	var accountID, status string
	if err := tx.QueryRowContext(ctx, `SELECT account_id, status FROM api_keys WHERE key_id = ?`, keyID).Scan(&accountID, &status); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrNotFound
		}
		return err
	}
	if status != "active" {
		return nil
	}
	now := encodeTime(time.Now().UTC())
	res, err := tx.ExecContext(ctx, `UPDATE api_keys SET status = 'revoked', revoked_at = ? WHERE key_id = ? AND status = 'active'`, now, keyID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return nil
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO api_key_events(key_id, account_id, request_id, event_type, actor, created_at)
		VALUES(?, ?, ?, 'revoked', ?, ?)`, keyID, accountID, requestID, actor, now); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) RevokeAPIKeyForAccount(ctx context.Context, accountID, keyID, actor, requestID string) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer rollback(tx)
	var status string
	if err := tx.QueryRowContext(ctx, `SELECT status FROM api_keys WHERE key_id = ? AND account_id = ?`, keyID, accountID).Scan(&status); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrNotFound
		}
		return err
	}
	if status != "active" {
		return nil
	}
	now := encodeTime(time.Now().UTC())
	res, err := tx.ExecContext(ctx, `UPDATE api_keys SET status = 'revoked', revoked_at = ? WHERE key_id = ? AND account_id = ? AND status = 'active'`, now, keyID, accountID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return nil
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO api_key_events(key_id, account_id, request_id, event_type, actor, created_at)
		VALUES(?, ?, ?, 'revoked', ?, ?)`, keyID, accountID, requestID, actor, now); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) RotateAPIKey(ctx context.Context, oldKeyID, accountID string, newKey storage.APIKey, actor, requestID string) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer rollback(tx)
	var existingAccountID string
	if err := tx.QueryRowContext(ctx, `SELECT account_id FROM api_keys WHERE key_id = ? AND account_id = ?`, oldKeyID, accountID).Scan(&existingAccountID); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrNotFound
		}
		return err
	}
	if newKey.CreatedAt.IsZero() {
		newKey.CreatedAt = time.Now().UTC()
	}
	newKey.AccountID = accountID
	now := encodeTime(time.Now().UTC())
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO api_keys(key_id, account_id, key_hash, key_hash_prefix, status, created_at)
		VALUES(?, ?, ?, ?, ?, ?)`,
		newKey.KeyID, accountID, newKey.KeyHash, newKey.KeyHashPrefix, nonEmpty(newKey.Status, "active"), encodeTime(newKey.CreatedAt)); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE api_keys SET status = 'revoked', revoked_at = ? WHERE key_id = ? AND account_id = ?`, now, oldKeyID, accountID); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO api_key_events(key_id, account_id, request_id, event_type, actor, created_at)
		VALUES(?, ?, ?, 'rotated_from', ?, ?)`, oldKeyID, accountID, requestID, actor, now); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO api_key_events(key_id, account_id, request_id, event_type, actor, created_at)
		VALUES(?, ?, ?, 'rotated_to', ?, ?)`, newKey.KeyID, accountID, requestID, actor, now); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) StoreOAuthState(ctx context.Context, state storage.OAuthState) error {
	return s.StoreOAuthStateWithCap(ctx, state, 0, time.Now().UTC())
}

func (s *Store) StoreOAuthStateWithCap(ctx context.Context, state storage.OAuthState, maxPerIP int, now time.Time) error {
	if state.CreatedAt.IsZero() {
		if now.IsZero() {
			now = time.Now().UTC()
		}
		state.CreatedAt = now.UTC()
	}
	if state.ExpiresAt.IsZero() {
		state.ExpiresAt = state.CreatedAt.Add(10 * time.Minute)
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if maxPerIP > 0 && state.ClientIP != "" {
		var count int
		if err := tx.QueryRowContext(ctx, `
			SELECT COUNT(*) FROM oauth_states
			WHERE client_ip = ? AND consumed_at = '' AND expires_at > ?`,
			state.ClientIP, encodeTime(now.UTC())).Scan(&count); err != nil {
			return err
		}
		if count >= maxPerIP {
			return storage.ErrOAuthStateCap
		}
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO oauth_states(state_hash, session_id, redirect_uri, return_to, client_ip, created_at, expires_at, action)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?)`,
		state.StateHash, state.SessionID, state.RedirectURI, state.ReturnTo,
		state.ClientIP, encodeTime(state.CreatedAt), encodeTime(state.ExpiresAt), state.Action)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) ConsumeOAuthState(ctx context.Context, stateHash []byte, sessionID string, now time.Time) (string, string, string, error) {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return "", "", "", err
	}
	defer tx.Rollback()
	var redirectURI string
	var returnTo string
	var expiresAt string
	var consumedAt string
	var action string
	if err := tx.QueryRowContext(ctx, `
		SELECT redirect_uri, return_to, expires_at, consumed_at, action
		FROM oauth_states
		WHERE state_hash = ? AND session_id = ?`,
		stateHash, sessionID).Scan(&redirectURI, &returnTo, &expiresAt, &consumedAt, &action); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return "", "", "", storage.ErrNotFound
		}
		return "", "", "", err
	}
	if consumedAt != "" || !now.Before(decodeTime(expiresAt)) {
		return "", "", "", storage.ErrNotFound
	}
	_, err = tx.ExecContext(ctx, `UPDATE oauth_states SET consumed_at = ? WHERE state_hash = ?`, encodeTime(now.UTC()), stateHash)
	if err != nil {
		return "", "", "", err
	}
	return redirectURI, action, returnTo, tx.Commit()
}

func (s *Store) StoreOAuthHandoff(ctx context.Context, handoff storage.OAuthHandoff) error {
	if handoff.CreatedAt.IsZero() {
		handoff.CreatedAt = time.Now().UTC()
	}
	consumedAt := ""
	if !handoff.ConsumedAt.IsZero() {
		consumedAt = encodeTime(handoff.ConsumedAt)
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO oauth_handoffs(token_hash, account_id, action, created_at, expires_at, consumed_at)
		VALUES(?, ?, ?, ?, ?, ?)`,
		handoff.TokenHash, handoff.AccountID, handoff.Action, encodeTime(handoff.CreatedAt), encodeTime(handoff.ExpiresAt), consumedAt)
	return err
}

// ConsumeOAuthHandoff binds a generated key hash to the stored account and
// commits issuance together with consumption. The reusable secret never enters
// storage, and a failed issuance leaves the intent available for a retry.
func (s *Store) ConsumeOAuthHandoff(ctx context.Context, tokenHash []byte, key storage.APIKey, now time.Time) (storage.OAuthHandoff, error) {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return storage.OAuthHandoff{}, err
	}
	defer tx.Rollback()
	var handoff storage.OAuthHandoff
	var expiresAt string
	var consumedAt string
	if err := tx.QueryRowContext(ctx, `
		SELECT h.account_id, h.action, h.expires_at, h.consumed_at
		FROM oauth_handoffs h JOIN accounts a ON a.account_id = h.account_id
		WHERE h.token_hash = ? AND a.status = 'active'`,
		tokenHash).Scan(&handoff.AccountID, &handoff.Action, &expiresAt, &consumedAt); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.OAuthHandoff{}, storage.ErrNotFound
		}
		return storage.OAuthHandoff{}, err
	}
	if consumedAt != "" || !now.Before(decodeTime(expiresAt)) {
		return storage.OAuthHandoff{}, storage.ErrNotFound
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO api_keys(key_id, account_id, key_hash, key_hash_prefix, status, created_at)
		VALUES(?, ?, ?, ?, 'active', ?)`,
		key.KeyID, handoff.AccountID, key.KeyHash, key.KeyHashPrefix, encodeTime(now.UTC())); err != nil {
		return storage.OAuthHandoff{}, err
	}
	_, err = tx.ExecContext(ctx, `UPDATE oauth_handoffs SET consumed_at = ? WHERE token_hash = ?`, encodeTime(now.UTC()), tokenHash)
	if err != nil {
		return storage.OAuthHandoff{}, err
	}
	return handoff, tx.Commit()
}

func (s *Store) PruneExpiredOAuthHandoffs(ctx context.Context, now time.Time) (int64, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	res, err := s.db.ExecContext(ctx, `
		DELETE FROM oauth_handoffs
		WHERE expires_at <= ?`, encodeTime(now.UTC()))
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

func (s *Store) PruneExpiredOAuthState(ctx context.Context, now time.Time) (int64, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	res, err := s.db.ExecContext(ctx, `
		DELETE FROM oauth_states
		WHERE expires_at <= ?`, encodeTime(now.UTC()))
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

func (s *Store) ReservePublicIssuance(ctx context.Context, reservation storage.PublicIssuanceReservation) error {
	if reservation.Limit <= 0 {
		return storage.ErrRateLimit
	}
	if reservation.CreatedAt.IsZero() {
		reservation.CreatedAt = time.Now().UTC()
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()

	windowStart := encodeTime(reservation.WindowStart.UTC())
	createdAt := encodeTime(reservation.CreatedAt.UTC())
	if _, err := tx.ExecContext(ctx, `
		DELETE FROM public_issuance_events
		WHERE surface = ? AND created_at < ?`, reservation.Surface, windowStart); err != nil {
		return err
	}

	var count int
	if err := tx.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM public_issuance_events
		WHERE surface = ? AND client_ip = ? AND created_at >= ?`,
		reservation.Surface, reservation.ClientIP, windowStart).Scan(&count); err != nil {
		return err
	}

	legacyCount, err := s.legacyPublicIssuanceCountTx(ctx, tx, reservation.Surface, reservation.ClientIP, windowStart)
	if err != nil {
		return err
	}
	count += legacyCount
	if count >= reservation.Limit {
		return storage.ErrRateLimit
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO public_issuance_events(surface, client_ip, created_at)
		VALUES(?, ?, ?)`, reservation.Surface, reservation.ClientIP, createdAt)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) legacyPublicIssuanceCountTx(ctx context.Context, tx *immediateTx, surface, clientIP, windowStart string) (int, error) {
	var firstReservation sql.NullString
	if err := tx.QueryRowContext(ctx, `
		SELECT MIN(created_at) FROM public_issuance_events
		WHERE surface = ? AND client_ip = ?`, surface, clientIP).Scan(&firstReservation); err != nil {
		return 0, err
	}
	legacyUpperBound := ""
	if firstReservation.Valid {
		legacyUpperBound = firstReservation.String
	}
	var query string
	switch surface {
	case "signup":
		query = `SELECT COUNT(*) FROM signup_events WHERE client_ip = ? AND created_at >= ?`
	case "demo_session":
		query = `SELECT COUNT(*) FROM demo_session_events WHERE client_ip = ? AND created_at >= ?`
	default:
		return 0, nil
	}
	args := []any{clientIP, windowStart}
	if legacyUpperBound != "" {
		query += ` AND created_at < ?`
		args = append(args, legacyUpperBound)
	}
	var count int
	if err := tx.QueryRowContext(ctx, query, args...).Scan(&count); err != nil {
		return 0, err
	}
	return count, nil
}

func (s *Store) RecordSignupEvent(ctx context.Context, event storage.SignupEvent) error {
	if event.CreatedAt.IsZero() {
		event.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO signup_events(event_id, account_id, client_ip, provider, created_at)
		VALUES(?, ?, ?, ?, ?)`, event.EventID, event.AccountID, event.ClientIP, event.Provider, encodeTime(event.CreatedAt))
	return err
}

func (s *Store) CountSignupEventsSince(ctx context.Context, clientIP string, since time.Time) (int, error) {
	var count int
	err := s.db.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM signup_events
		WHERE client_ip = ? AND created_at >= ?`, clientIP, encodeTime(since)).Scan(&count)
	return count, err
}

func (s *Store) RecordDemoSessionEvent(ctx context.Context, event storage.DemoSessionEvent) error {
	if event.CreatedAt.IsZero() {
		event.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO demo_session_events(event_id, client_ip, created_at)
		VALUES(?, ?, ?)`, event.EventID, event.ClientIP, encodeTime(event.CreatedAt))
	return err
}

func (s *Store) CountDemoSessionEventsSince(ctx context.Context, clientIP string, since time.Time) (int, error) {
	var count int
	err := s.db.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM demo_session_events
		WHERE client_ip = ? AND created_at >= ?`, clientIP, encodeTime(since)).Scan(&count)
	return count, err
}

func (s *Store) ReserveQuota(ctx context.Context, req storage.ReservationRequest) (storage.QuotaDecision, error) {
	if err := validateRelayBlind(req.RelayBlind); err != nil {
		return storage.QuotaDecision{}, err
	}
	fundingSource, err := normalizeFundingSource(req.FundingSource)
	if err != nil {
		return storage.QuotaDecision{}, err
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return storage.QuotaDecision{}, err
	}
	defer tx.Rollback()
	if req.CreatedAt.IsZero() {
		req.CreatedAt = time.Now().UTC()
	}
	if _, err := reapExpiredReservationsTx(ctx, tx, req.CreatedAt); err != nil {
		return storage.QuotaDecision{}, err
	}
	var existingStatus string
	err = tx.QueryRowContext(ctx, `
		SELECT status FROM quota_reservations
		WHERE account_id = ? AND request_id = ?`,
		req.AccountID, req.RequestID).Scan(&existingStatus)
	if err == nil {
		return storage.QuotaDecision{}, storage.ErrReservationExists
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return storage.QuotaDecision{}, err
	}
	used, reserved, err := dailyUsageTx(ctx, tx, req.AccountID, req.WindowDate)
	if err != nil {
		return storage.QuotaDecision{}, err
	}
	remaining := req.DailyQuota - used - reserved
	decision := storage.QuotaDecision{
		Admitted: false, LimitTokens: req.DailyQuota, UsedTokens: used, ReservedTokens: reserved,
		RemainingTokens: max64(0, remaining), ResetUnix: resetUnix(req.WindowDate),
	}
	allowanceFunded := fundingSource == storage.FundingSourceAllowance
	// SPEC-050-R007: an allowance-funded request does not draw on the paid
	// daily quota, so it is admitted whatever the quota's remainder.
	if !allowanceFunded && !req.AllowanceOnly && req.RequestedTokens > remaining {
		tx.Rollback() // read-only path; rollback is equivalent to commit here
		return decision, storage.ErrQuotaExceeded
	}
	if req.ExpiresAt.IsZero() {
		req.ExpiresAt = req.CreatedAt.Add(24 * time.Hour)
	}
	args := []any{req.AccountID, req.RequestID, req.WindowDate, req.RequestedTokens, encodeTime(req.ExpiresAt), encodeTime(req.CreatedAt)}
	args = append(args, relayBlindArgs(req.RelayBlind)...)
	args = append(args, fundingSource)
	_, err = tx.ExecContext(ctx, `
		INSERT INTO quota_reservations(account_id, request_id, window_date, reserved_tokens, status, expires_at, created_at,
			requested_privacy_mode, effective_privacy_outcome, relay_blind_envelope_digest, relay_blind_key_record_digest,
			relay_blind_kid, relay_blind_provider_binding_digest, input_token_upper_bound, max_output_tokens, funding_source)
		VALUES(?, ?, ?, ?, 'active', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, args...)
	if err != nil {
		if isUniqueConstraintError(err) {
			return storage.QuotaDecision{}, storage.ErrReservationExists
		}
		return storage.QuotaDecision{}, err
	}
	decision.Admitted = true
	if !allowanceFunded {
		decision.ReservedTokens += req.RequestedTokens
		decision.RemainingTokens = max64(0, remaining-req.RequestedTokens)
	}
	return decision, tx.Commit()
}

func isUniqueConstraintError(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "constraint failed") &&
		(strings.Contains(msg, "unique") || strings.Contains(msg, "primary key"))
}

func (s *Store) SettleReservation(ctx context.Context, settlement storage.ReservationSettlement) error {
	return s.settleReservation(ctx, settlement, "")
}

func (s *Store) SettleReservationForDrain(ctx context.Context, settlement storage.ReservationSettlement, reconcileResult string) error {
	return s.settleReservation(ctx, settlement, reconcileResult)
}

func (s *Store) settleReservation(ctx context.Context, settlement storage.ReservationSettlement, reconcileResult string) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var windowDate string
	var status string
	var createdAt string
	var requested, effective, envelope, keyRecord, kid, providerBinding string
	var inputCap, outputCap int64
	if err := tx.QueryRowContext(ctx, `
		SELECT window_date, status, created_at, `+relayBlindSelectColumns+` FROM quota_reservations
		WHERE account_id = ? AND request_id = ?`, settlement.AccountID, settlement.RequestID).Scan(
		&windowDate, &status, &createdAt, &requested, &effective, &envelope, &keyRecord, &kid, &providerBinding, &inputCap, &outputCap); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrReservationNotFound
		}
		return err
	}
	if !settlement.ExpectedReservationCreatedAt.IsZero() && createdAt != encodeTime(settlement.ExpectedReservationCreatedAt.UTC()) {
		return storage.ErrReservationNotFound
	}
	if status != "active" {
		return fmt.Errorf("%w: reservation %s is %s", storage.ErrReservationTerminal, settlement.RequestID, status)
	}
	if settlement.SettledAt.IsZero() {
		settlement.SettledAt = time.Now().UTC()
	}
	resolved, err := resolveRelayBlind(relayBlindFromValues(requested, effective, envelope, keyRecord, kid, providerBinding, inputCap, outputCap), settlement.RelayBlind)
	if err != nil {
		return err
	}
	settlement.RelayBlind = resolved
	if err := normalizeSettlementTokens(&settlement); err != nil {
		return err
	}
	metadataArgs := relayBlindArgs(resolved)
	fundingSource := ""
	if settlement.FundingSource != "" {
		if fundingSource, err = normalizeFundingSource(settlement.FundingSource); err != nil {
			return err
		}
	}
	_, err = tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'settled', settled_tokens = ?, settled_at = ?, effective_privacy_outcome = ?, settlement_hold = 0,
		    funding_source = COALESCE(NULLIF(?, ''), funding_source)
		WHERE account_id = ? AND request_id = ?`,
		settlement.TotalTokens, encodeTime(settlement.SettledAt), metadataArgs[1], fundingSource, settlement.AccountID, settlement.RequestID)
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO usage_events(request_id, account_id, window_date, prompt_tokens, completion_tokens, total_tokens, token_source, outcome, created_at,
			requested_privacy_mode, effective_privacy_outcome, relay_blind_envelope_digest, relay_blind_key_record_digest,
			relay_blind_kid, relay_blind_provider_binding_digest, input_token_upper_bound, max_output_tokens)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		settlement.RequestID, settlement.AccountID, windowDate, settlement.PromptTokens, settlement.CompletionTokens,
		settlement.TotalTokens, settlement.TokenSource, settlement.Outcome, encodeTime(settlement.SettledAt),
		metadataArgs[0], metadataArgs[1], metadataArgs[2], metadataArgs[3], metadataArgs[4], metadataArgs[5], metadataArgs[6], metadataArgs[7])
	if err != nil {
		return err
	}
	if err := recordSettlementDrainResultTx(ctx, tx, settlement.AccountID, settlement.RequestID, createdAt, reconcileResult); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) SettleDemoReservation(ctx context.Context, settlement storage.ReservationSettlement, demo storage.DemoUsageEvent) error {
	return s.settleDemoReservation(ctx, settlement, demo, "")
}

func (s *Store) SettleDemoReservationForDrain(ctx context.Context, settlement storage.ReservationSettlement, demo storage.DemoUsageEvent, reconcileResult string) error {
	return s.settleDemoReservation(ctx, settlement, demo, reconcileResult)
}

func (s *Store) settleDemoReservation(ctx context.Context, settlement storage.ReservationSettlement, demo storage.DemoUsageEvent, reconcileResult string) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var windowDate string
	var status string
	var createdAt string
	var requested, effective, envelope, keyRecord, kid, providerBinding string
	var inputCap, outputCap int64
	if err := tx.QueryRowContext(ctx, `
		SELECT window_date, status, created_at, `+relayBlindSelectColumns+` FROM quota_reservations
		WHERE account_id = ? AND request_id = ?`, settlement.AccountID, settlement.RequestID).Scan(
		&windowDate, &status, &createdAt, &requested, &effective, &envelope, &keyRecord, &kid, &providerBinding, &inputCap, &outputCap); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrReservationNotFound
		}
		return err
	}
	if !settlement.ExpectedReservationCreatedAt.IsZero() && createdAt != encodeTime(settlement.ExpectedReservationCreatedAt.UTC()) {
		return storage.ErrReservationNotFound
	}
	if status != "active" {
		// Wraps the sentinel exactly like SettleReservation does. A caller
		// that CLASSIFIES the error (the #763 journal recovery ladder) must
		// see a terminal demo reservation as terminal, or it would retry an
		// already-settled effect forever instead of falling through to the
		// idempotent usage-event rung. The settle path itself is unaffected:
		// settleAfterCommit treats every settle error identically.
		return fmt.Errorf("%w: reservation %s is %s", storage.ErrReservationTerminal, settlement.RequestID, status)
	}
	if settlement.SettledAt.IsZero() {
		settlement.SettledAt = time.Now().UTC()
	}
	resolved, err := resolveRelayBlind(relayBlindFromValues(requested, effective, envelope, keyRecord, kid, providerBinding, inputCap, outputCap), settlement.RelayBlind)
	if err != nil {
		return err
	}
	settlement.RelayBlind = resolved
	if err := normalizeSettlementTokens(&settlement); err != nil {
		return err
	}
	metadataArgs := relayBlindArgs(resolved)
	_, err = tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'settled', settled_tokens = ?, settled_at = ?, effective_privacy_outcome = ?, settlement_hold = 0
		WHERE account_id = ? AND request_id = ?`,
		settlement.TotalTokens, encodeTime(settlement.SettledAt), metadataArgs[1], settlement.AccountID, settlement.RequestID)
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO usage_events(request_id, account_id, demo_identity, window_date, prompt_tokens, completion_tokens, total_tokens, token_source, outcome, created_at,
			requested_privacy_mode, effective_privacy_outcome, relay_blind_envelope_digest, relay_blind_key_record_digest,
			relay_blind_kid, relay_blind_provider_binding_digest, input_token_upper_bound, max_output_tokens)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		settlement.RequestID, settlement.AccountID, demo.ClientIP, windowDate, settlement.PromptTokens, settlement.CompletionTokens,
		settlement.TotalTokens, settlement.TokenSource, settlement.Outcome, encodeTime(settlement.SettledAt),
		metadataArgs[0], metadataArgs[1], metadataArgs[2], metadataArgs[3], metadataArgs[4], metadataArgs[5], metadataArgs[6], metadataArgs[7])
	if err != nil {
		return err
	}
	if demo.CreatedAt.IsZero() {
		demo.CreatedAt = settlement.SettledAt
	}
	if demo.WindowDate == "" {
		demo.WindowDate = windowDate
	}
	if demo.TotalTokens == 0 || settlement.RelayBlind != nil {
		demo.TotalTokens = settlement.TotalTokens
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO demo_usage_events(request_id, client_ip, demo_token_hash, window_date, total_tokens, created_at)
		VALUES(?, ?, ?, ?, ?, ?)`,
		demo.RequestID, demo.ClientIP, demo.DemoTokenHash, demo.WindowDate, demo.TotalTokens, encodeTime(demo.CreatedAt))
	if err != nil {
		return err
	}
	if err := recordSettlementDrainResultTx(ctx, tx, settlement.AccountID, settlement.RequestID, createdAt, reconcileResult); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) RefundReservation(ctx context.Context, accountID, requestID string, refundedAt int64) error {
	return s.refundReservation(ctx, storage.ActiveReservation{AccountID: accountID, RequestID: requestID}, time.Unix(refundedAt, 0).UTC(), "", false)
}

func (s *Store) RefundReservationForDrain(ctx context.Context, reservation storage.ActiveReservation, refundedAt time.Time, reconcileResult string) error {
	return s.refundReservation(ctx, reservation, refundedAt, reconcileResult, false)
}

func (s *Store) refundReservation(ctx context.Context, reservation storage.ActiveReservation, refundedAt time.Time, reconcileResult string, demo bool) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if refundedAt.IsZero() {
		refundedAt = time.Now().UTC()
	}
	var createdAt string
	query := `SELECT created_at FROM quota_reservations WHERE account_id = ? AND request_id = ? AND status = 'active'`
	if demo {
		query += ` AND NOT EXISTS (
			SELECT 1 FROM wallet_session_request_map wrm
			WHERE wrm.account_id = quota_reservations.account_id AND wrm.request_id = quota_reservations.request_id)`
	}
	if err := tx.QueryRowContext(ctx, query, reservation.AccountID, reservation.RequestID).Scan(&createdAt); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrReservationNotFound
		}
		return err
	}
	if !reservation.CreatedAt.IsZero() && createdAt != encodeTime(reservation.CreatedAt.UTC()) {
		return storage.ErrReservationNotFound
	}
	res, err := tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'refunded', settled_tokens = 0, settled_at = ?, settlement_hold = 0
		WHERE account_id = ? AND request_id = ? AND created_at = ? AND status = 'active'`,
		encodeTime(refundedAt.UTC()), reservation.AccountID, reservation.RequestID, createdAt)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return storage.ErrReservationNotFound
	}
	if err := recordSettlementDrainResultTx(ctx, tx, reservation.AccountID, reservation.RequestID, createdAt, reconcileResult); err != nil {
		return err
	}
	return tx.Commit()
}

// DeleteUncommittedSpilloverClaim removes a zero-token active claim inserted
// before routed admission when admission is refused before dispatch, so a
// buyer retry after transient admission rejection is not poisoned with 409.
func (s *Store) DeleteUncommittedSpilloverClaim(ctx context.Context, accountID, requestID string, createdAt time.Time) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `
		DELETE FROM quota_reservations
		WHERE account_id = ? AND request_id = ? AND created_at = ? AND status = 'active' AND reserved_tokens = 0`,
		accountID, requestID, encodeTime(createdAt.UTC())); err != nil {
		return err
	}
	return tx.Commit()
}

// RefundDemoReservation is the demo-specific quota release path. Keeping it
// distinct prevents an operator drain from accidentally treating a wallet or
// ordinary account reservation as a demo reservation based only on caller
// intent.
func (s *Store) RefundDemoReservation(ctx context.Context, accountID, requestID string, refundedAt time.Time) error {
	return s.refundDemoReservation(ctx, storage.ActiveReservation{AccountID: accountID, RequestID: requestID}, refundedAt, "")
}

func (s *Store) RefundDemoReservationForDrain(ctx context.Context, reservation storage.ActiveReservation, refundedAt time.Time, reconcileResult string) error {
	return s.refundDemoReservation(ctx, reservation, refundedAt, reconcileResult)
}

func (s *Store) refundDemoReservation(ctx context.Context, reservation storage.ActiveReservation, refundedAt time.Time, reconcileResult string) error {
	accountID := reservation.AccountID
	if !strings.HasPrefix(accountID, "demo:") {
		return fmt.Errorf("demo reservation account must use demo: prefix")
	}
	return s.refundReservation(ctx, reservation, refundedAt, reconcileResult, true)
}

func (s *Store) ExpireReservation(ctx context.Context, accountID, requestID string, expiredAt time.Time) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if expiredAt.IsZero() {
		expiredAt = time.Now().UTC()
	}
	res, err := tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'expired', settled_tokens = 0, settled_at = ?
		WHERE account_id = ? AND request_id = ? AND status = 'active'`,
		encodeTime(expiredAt.UTC()), accountID, requestID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return storage.ErrReservationNotFound
	}
	return tx.Commit()
}

func (s *Store) MarkReservationStaleHeld(ctx context.Context, accountID, requestID string, staleAt time.Time) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if staleAt.IsZero() {
		staleAt = time.Now().UTC()
	}
	res, err := tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'stale_held', settled_tokens = 0, settled_at = ?, settlement_hold = 1
		WHERE account_id = ? AND request_id = ? AND status = 'active' AND settlement_hold = 1`,
		encodeTime(staleAt.UTC()), accountID, requestID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return storage.ErrReservationNotFound
	}
	return tx.Commit()
}

func (s *Store) MarkReservationSettlementHold(ctx context.Context, accountID, requestID string) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var status string
	if err := tx.QueryRowContext(ctx, `
		SELECT status FROM quota_reservations
		WHERE account_id = ? AND request_id = ?`,
		accountID, requestID).Scan(&status); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrReservationNotFound
		}
		return err
	}
	if status != "active" {
		return fmt.Errorf("%w: reservation %s is %s", storage.ErrReservationTerminal, requestID, status)
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET settlement_hold = 1
		WHERE account_id = ? AND request_id = ? AND status = 'active'`,
		accountID, requestID); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) ClampReservationExpiry(ctx context.Context, accountID, requestID string, expiresAt time.Time) error {
	if expiresAt.IsZero() {
		return fmt.Errorf("reservation expiry cannot be zero")
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	expiresAt = expiresAt.UTC()
	var rawExpiry string
	if err := tx.QueryRowContext(ctx, `
		SELECT expires_at FROM quota_reservations
		WHERE account_id = ? AND request_id = ? AND status = 'active'`,
		accountID, requestID).Scan(&rawExpiry); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrReservationNotFound
		}
		return err
	}
	currentExpiry := decodeTime(rawExpiry)
	if currentExpiry.IsZero() {
		return fmt.Errorf("reservation %s expiry is invalid", requestID)
	}
	newExpiry := currentExpiry
	if expiresAt.Before(currentExpiry) {
		newExpiry = expiresAt
	}
	if _, err := tx.ExecContext(ctx, `
			UPDATE quota_reservations
			SET expires_at = ?, settlement_hold = 1
			WHERE account_id = ? AND request_id = ? AND status = 'active'`,
		encodeTime(newExpiry), accountID, requestID); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) ListSettlementHeldReservations(ctx context.Context, limit int) ([]storage.ActiveReservation, error) {
	if limit <= 0 {
		limit = 100
	}
	if limit > 500 {
		limit = 500
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT qr.account_id, qr.request_id, COALESCE(wrm.session_id, ''), qr.window_date,
			qr.reserved_tokens, qr.expires_at, qr.created_at,
			qr.requested_privacy_mode, qr.effective_privacy_outcome, qr.relay_blind_envelope_digest,
			qr.relay_blind_key_record_digest, qr.relay_blind_kid, qr.relay_blind_provider_binding_digest,
			qr.input_token_upper_bound, qr.max_output_tokens,
			qr.relay_blind_settlement_mode, qr.relay_blind_internal_request_id
		FROM quota_reservations qr
		LEFT JOIN wallet_session_request_map wrm
			ON wrm.account_id = qr.account_id AND wrm.request_id = qr.request_id
		LEFT JOIN settlement_reconcile_attempts sra
			ON sra.account_id = qr.account_id AND sra.request_id = qr.request_id AND sra.reservation_created_at = qr.created_at
		WHERE qr.status = 'active' AND qr.settlement_hold = 1
		ORDER BY COALESCE(sra.attempt_sequence, 0) ASC, qr.expires_at ASC, qr.created_at ASC
		LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]storage.ActiveReservation, 0, limit)
	for rows.Next() {
		reservation, err := scanSettlementHeldReservation(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, reservation)
	}
	return out, rows.Err()
}

// settlementHoldDuePredicate (two "now" arguments) is when an active hold is
// due for reconciliation: its backoff elapsed, or its expiry, the receipt or
// local fallback deadline the gateway clamped it to, passed with no attempt
// since. The backoff doubles on every "held" answer (the request-scoped
// nudges alone reach 40 minutes), so without the deadline term a hold that
// becomes final only at its deadline, or that an older gateway binary held
// for a policy version it did not know, waited up to hours past it and
// blocked the rollback drain (#1816 VM A-1, A-3, A-9). One attempt after the
// deadline re-arms the backoff, so a hold still pending is not re-queried on
// every sweep.
const settlementHoldDuePredicate = `(COALESCE(sra.next_attempt_after, '') = '' OR sra.next_attempt_after <= ?
				OR (julianday(qr.expires_at) <= julianday(?)
					AND (sra.last_attempt_at = '' OR julianday(sra.last_attempt_at) < julianday(qr.expires_at))))`

func (s *Store) ListDueSettlementHeldReservations(ctx context.Context, limit int, now time.Time) ([]storage.ActiveReservation, error) {
	if limit <= 0 {
		limit = 100
	}
	if limit > 500 {
		limit = 500
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT qr.account_id, qr.request_id, COALESCE(wrm.session_id, ''), qr.window_date,
			qr.reserved_tokens, qr.expires_at, qr.created_at,
			qr.requested_privacy_mode, qr.effective_privacy_outcome, qr.relay_blind_envelope_digest,
			qr.relay_blind_key_record_digest, qr.relay_blind_kid, qr.relay_blind_provider_binding_digest,
			qr.input_token_upper_bound, qr.max_output_tokens,
			qr.relay_blind_settlement_mode, qr.relay_blind_internal_request_id
		FROM quota_reservations qr
		LEFT JOIN wallet_session_request_map wrm
			ON wrm.account_id = qr.account_id AND wrm.request_id = qr.request_id
		LEFT JOIN settlement_reconcile_attempts sra
			ON sra.account_id = qr.account_id AND sra.request_id = qr.request_id AND sra.reservation_created_at = qr.created_at
		WHERE qr.status = 'active' AND qr.settlement_hold = 1
			AND COALESCE(sra.operator_review, 0) = 0
			AND `+settlementHoldDuePredicate+`
		ORDER BY COALESCE(sra.attempt_sequence, 0) ASC, qr.expires_at ASC, qr.created_at ASC
		LIMIT ?`, encodeTime(now.UTC()), encodeTime(now.UTC()), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]storage.ActiveReservation, 0, limit)
	for rows.Next() {
		reservation, err := scanSettlementHeldReservation(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, reservation)
	}
	return out, rows.Err()
}

func (s *Store) ListSettlementHeldReservationsForDrain(ctx context.Context, accountID string, createdBefore time.Time, limit int) ([]storage.ActiveReservation, error) {
	if strings.TrimSpace(accountID) == "" || createdBefore.IsZero() {
		return nil, fmt.Errorf("account id and created-before time are required")
	}
	if limit <= 0 {
		limit = 100
	}
	if limit > 1000 {
		limit = 1000
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT qr.account_id, qr.request_id, COALESCE(wrm.session_id, ''), qr.window_date,
			qr.reserved_tokens, qr.expires_at, qr.created_at,
			qr.requested_privacy_mode, qr.effective_privacy_outcome, qr.relay_blind_envelope_digest,
			qr.relay_blind_key_record_digest, qr.relay_blind_kid, qr.relay_blind_provider_binding_digest,
			qr.input_token_upper_bound, qr.max_output_tokens,
			qr.relay_blind_settlement_mode, qr.relay_blind_internal_request_id,
			COALESCE(sra.operator_review, 0),
			CASE WHEN COALESCE(sra.first_not_found_at, '') != '' OR sra.last_result = 'coordinator_404_held' THEN 1 ELSE 0 END
		FROM quota_reservations qr
		LEFT JOIN wallet_session_request_map wrm
			ON wrm.account_id = qr.account_id AND wrm.request_id = qr.request_id
		LEFT JOIN settlement_reconcile_attempts sra
			ON sra.account_id = qr.account_id AND sra.request_id = qr.request_id AND sra.reservation_created_at = qr.created_at
		WHERE qr.status = 'active' AND qr.settlement_hold = 1
			AND qr.account_id = ?
			AND (
				CAST(strftime('%s', qr.created_at) AS INTEGER) < ?
				OR (
					CAST(strftime('%s', qr.created_at) AS INTEGER) = ?
					AND CAST(substr((CASE WHEN instr(qr.created_at, '.') > 0
						THEN substr(qr.created_at, instr(qr.created_at, '.') + 1,
							instr(qr.created_at, 'Z') - instr(qr.created_at, '.') - 1)
						ELSE '0' END) || '000000000', 1, 9) AS INTEGER) < ?
				)
			)
		ORDER BY
			CAST(strftime('%s', qr.created_at) AS INTEGER) ASC,
			CAST(substr((CASE WHEN instr(qr.created_at, '.') > 0
				THEN substr(qr.created_at, instr(qr.created_at, '.') + 1,
					instr(qr.created_at, 'Z') - instr(qr.created_at, '.') - 1)
				ELSE '0' END) || '000000000', 1, 9) AS INTEGER) ASC,
			qr.request_id ASC
		LIMIT ?`, accountID, createdBefore.Unix(), createdBefore.Unix(), createdBefore.Nanosecond(), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]storage.ActiveReservation, 0, limit)
	for rows.Next() {
		var reservation storage.ActiveReservation
		var expiresAt, createdAt string
		var requested, effective, envelope, keyRecord, kid, providerBinding string
		var inputCap, outputCap int64
		var operatorReview, coordinator404 int
		if err := rows.Scan(
			&reservation.AccountID, &reservation.RequestID, &reservation.WalletSessionID,
			&reservation.WindowDate, &reservation.ReservedTokens, &expiresAt, &createdAt,
			&requested, &effective, &envelope, &keyRecord, &kid, &providerBinding, &inputCap, &outputCap,
			&reservation.RelayBlindSettlementMode, &reservation.RelayBlindInternalRequestID,
			&operatorReview, &coordinator404,
		); err != nil {
			return nil, err
		}
		reservation.ExpiresAt = decodeTime(expiresAt)
		reservation.CreatedAt = decodeTime(createdAt)
		reservation.RelayBlind = relayBlindFromValues(requested, effective, envelope, keyRecord, kid, providerBinding, inputCap, outputCap)
		reservation.OperatorReview = operatorReview != 0
		reservation.Coordinator404 = coordinator404 != 0
		out = append(out, reservation)
	}
	return out, rows.Err()
}

func (s *Store) LookupSettlementHeldReservation(ctx context.Context, accountID, requestID string) (storage.ActiveReservation, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT qr.account_id, qr.request_id, COALESCE(wrm.session_id, ''), qr.window_date,
			qr.reserved_tokens, qr.expires_at, qr.created_at,
			qr.requested_privacy_mode, qr.effective_privacy_outcome, qr.relay_blind_envelope_digest,
			qr.relay_blind_key_record_digest, qr.relay_blind_kid, qr.relay_blind_provider_binding_digest,
			qr.input_token_upper_bound, qr.max_output_tokens,
			qr.relay_blind_settlement_mode, qr.relay_blind_internal_request_id
		FROM quota_reservations qr
		LEFT JOIN wallet_session_request_map wrm
			ON wrm.account_id = qr.account_id AND wrm.request_id = qr.request_id
		WHERE qr.account_id = ? AND qr.request_id = ?
			AND qr.status = 'active' AND qr.settlement_hold = 1`, accountID, requestID)
	reservation, err := scanSettlementHeldReservation(row)
	if errors.Is(err, sql.ErrNoRows) {
		return storage.ActiveReservation{}, storage.ErrReservationNotFound
	}
	return reservation, err
}

type settlementHeldReservationScanner interface {
	Scan(dest ...any) error
}

func scanSettlementHeldReservation(row settlementHeldReservationScanner) (storage.ActiveReservation, error) {
	var reservation storage.ActiveReservation
	var expiresAt, createdAt string
	var requested, effective, envelope, keyRecord, kid, providerBinding string
	var inputCap, outputCap int64
	if err := row.Scan(
		&reservation.AccountID, &reservation.RequestID, &reservation.WalletSessionID,
		&reservation.WindowDate, &reservation.ReservedTokens, &expiresAt, &createdAt,
		&requested, &effective, &envelope, &keyRecord, &kid, &providerBinding, &inputCap, &outputCap,
		&reservation.RelayBlindSettlementMode, &reservation.RelayBlindInternalRequestID,
	); err != nil {
		return storage.ActiveReservation{}, err
	}
	reservation.ExpiresAt = decodeTime(expiresAt)
	reservation.CreatedAt = decodeTime(createdAt)
	reservation.RelayBlind = relayBlindFromValues(requested, effective, envelope, keyRecord, kid, providerBinding, inputCap, outputCap)
	return reservation, nil
}

func (s *Store) MarkSettlementHoldOperatorReview(ctx context.Context, reservation storage.ActiveReservation, reason string, reviewedAt time.Time) error {
	if reservation.CreatedAt.IsZero() {
		return storage.ErrReservationNotFound
	}
	if reason == "" || len(reason) > 128 || strings.TrimSpace(reason) != reason {
		return fmt.Errorf("invalid settlement operator-review reason")
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var active int
	if err := tx.QueryRowContext(ctx, `SELECT 1 FROM quota_reservations
		WHERE account_id = ? AND request_id = ? AND created_at = ? AND status = 'active' AND settlement_hold = 1`,
		reservation.AccountID, reservation.RequestID, encodeTime(reservation.CreatedAt.UTC())).Scan(&active); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrReservationNotFound
		}
		return err
	}
	reviewed := encodeTime(reviewedAt.UTC())
	if _, err := tx.ExecContext(ctx, `
		INSERT OR REPLACE INTO settlement_reconcile_attempts
			(account_id, request_id, reservation_created_at, attempt_count, first_attempt_at, last_attempt_at,
				first_not_found_at, last_result, next_attempt_after, operator_review, operator_review_reason)
		VALUES(?, ?, ?,
			COALESCE((SELECT attempt_count FROM settlement_reconcile_attempts
				WHERE account_id = ? AND request_id = ? AND reservation_created_at = ?), 0),
			COALESCE((SELECT first_attempt_at FROM settlement_reconcile_attempts
				WHERE account_id = ? AND request_id = ? AND reservation_created_at = ?), ''),
			COALESCE((SELECT last_attempt_at FROM settlement_reconcile_attempts
				WHERE account_id = ? AND request_id = ? AND reservation_created_at = ?), ''),
			COALESCE((SELECT first_not_found_at FROM settlement_reconcile_attempts
				WHERE account_id = ? AND request_id = ? AND reservation_created_at = ?), ''),
			?,
			'',
			1,
			?)`,
		reservation.AccountID, reservation.RequestID, encodeTime(reservation.CreatedAt.UTC()),
		reservation.AccountID, reservation.RequestID, encodeTime(reservation.CreatedAt.UTC()),
		reservation.AccountID, reservation.RequestID, encodeTime(reservation.CreatedAt.UTC()),
		reservation.AccountID, reservation.RequestID, encodeTime(reservation.CreatedAt.UTC()),
		reservation.AccountID, reservation.RequestID, encodeTime(reservation.CreatedAt.UTC()),
		"operator_review_"+reason+"@"+reviewed,
		reason); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) SettlementHoldBacklogStats(ctx context.Context, now time.Time) (storage.SettlementHoldBacklogStats, error) {
	var stats storage.SettlementHoldBacklogStats
	var oldestActive, oldestDue, oldestReview string
	err := s.db.QueryRowContext(ctx, `
		SELECT
			COUNT(*),
			COALESCE(MIN(qr.created_at), ''),
			COALESCE(SUM(CASE WHEN COALESCE(sra.operator_review, 0) = 0
				AND `+settlementHoldDuePredicate+` THEN 1 ELSE 0 END), 0),
			COALESCE(MIN(CASE WHEN COALESCE(sra.operator_review, 0) = 0
				AND `+settlementHoldDuePredicate+` THEN qr.created_at END), '')
		FROM quota_reservations qr
		LEFT JOIN settlement_reconcile_attempts sra
			ON sra.account_id = qr.account_id AND sra.request_id = qr.request_id AND sra.reservation_created_at = qr.created_at
		WHERE qr.status = 'active' AND qr.settlement_hold = 1`,
		encodeTime(now.UTC()), encodeTime(now.UTC()), encodeTime(now.UTC()), encodeTime(now.UTC())).
		Scan(&stats.TotalActiveHeld, &oldestActive, &stats.DueActiveHeld, &oldestDue)
	if err != nil {
		return storage.SettlementHoldBacklogStats{}, err
	}
	if err := s.db.QueryRowContext(ctx, `
		SELECT COUNT(*), COALESCE(MIN(qr.created_at), '')
		FROM quota_reservations qr
		JOIN settlement_reconcile_attempts sra
			ON sra.account_id = qr.account_id AND sra.request_id = qr.request_id AND sra.reservation_created_at = qr.created_at
		WHERE qr.status = 'active' AND qr.settlement_hold = 1 AND sra.operator_review = 1`).
		Scan(&stats.OperatorReviewHeld, &oldestReview); err != nil {
		return storage.SettlementHoldBacklogStats{}, err
	}
	stats.OldestActiveHeldCreated = decodeTime(oldestActive)
	stats.OldestDueHeldCreated = decodeTime(oldestDue)
	stats.OldestReviewHeldCreated = decodeTime(oldestReview)
	if !stats.OldestActiveHeldCreated.IsZero() {
		stats.OldestActiveHeldAge = now.Sub(stats.OldestActiveHeldCreated)
	}
	if !stats.OldestDueHeldCreated.IsZero() {
		stats.OldestDueActiveHeldAge = now.Sub(stats.OldestDueHeldCreated)
	}
	if !stats.OldestReviewHeldCreated.IsZero() {
		stats.OldestReviewHeldAge = now.Sub(stats.OldestReviewHeldCreated)
	}
	return stats, nil
}

func (s *Store) AcquireConcurrency(ctx context.Context, req storage.ConcurrencyRequest) (storage.ConcurrencyDecision, error) {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return storage.ConcurrencyDecision{}, err
	}
	defer tx.Rollback()
	if req.CreatedAt.IsZero() {
		req.CreatedAt = time.Now().UTC()
	}
	if req.ExpiresAt.IsZero() {
		req.ExpiresAt = req.CreatedAt.Add(10 * time.Minute)
	}
	_, err = tx.ExecContext(ctx, `
		UPDATE concurrency_reservations
		SET status = 'expired', released_at = ?
		WHERE account_id = ? AND status = 'active' AND expires_at <= ?`,
		encodeTime(req.CreatedAt), req.AccountID, encodeTime(req.CreatedAt))
	if err != nil {
		return storage.ConcurrencyDecision{}, err
	}
	var active int
	if err := tx.QueryRowContext(ctx, `
		SELECT COUNT(*) FROM concurrency_reservations
		WHERE account_id = ? AND status = 'active' AND expires_at > ?`,
		req.AccountID, encodeTime(req.CreatedAt)).Scan(&active); err != nil {
		return storage.ConcurrencyDecision{}, err
	}
	decision := storage.ConcurrencyDecision{Admitted: false, Limit: req.Limit, Active: active}
	if active >= req.Limit {
		if err := tx.Commit(); err != nil {
			return storage.ConcurrencyDecision{}, err
		}
		return decision, storage.ErrQuotaExceeded
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO concurrency_reservations(account_id, request_id, status, expires_at, created_at)
		VALUES(?, ?, 'active', ?, ?)`,
		req.AccountID, req.RequestID, encodeTime(req.ExpiresAt), encodeTime(req.CreatedAt))
	if err != nil {
		return storage.ConcurrencyDecision{}, err
	}
	decision.Admitted = true
	decision.Active = active + 1
	return decision, tx.Commit()
}

func (s *Store) ReleaseConcurrency(ctx context.Context, accountID, requestID string, releasedAt time.Time) error {
	if releasedAt.IsZero() {
		releasedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
		UPDATE concurrency_reservations
		SET status = 'released', released_at = ?
		WHERE account_id = ? AND request_id = ? AND status = 'active'`,
		encodeTime(releasedAt), accountID, requestID)
	return err
}

func (s *Store) StoreWalletSessionChallenge(ctx context.Context, challenge storage.WalletSessionChallenge) error {
	if challenge.CreatedAt.IsZero() {
		challenge.CreatedAt = time.Now().UTC()
	}
	if challenge.Purpose == "" {
		challenge.Purpose = "wallet-session-registration-v1"
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO wallet_session_challenges(
			nonce_hash, account_id, wallet_namespace, wallet_fingerprint, purpose, audience,
			requested_expires_at, per_request_token_cap, total_token_cap, model_allowlist_json,
			session_public_key, created_at, expires_at)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		challenge.NonceHash, challenge.AccountID, challenge.WalletNamespace, challenge.WalletFingerprint,
		challenge.Purpose, challenge.Audience, encodeTime(challenge.RequestedExpiresAt),
		challenge.PerRequestTokenCap, challenge.TotalTokenCap, challenge.ModelAllowlistJSON,
		challenge.SessionPublicKey, encodeTime(challenge.CreatedAt), encodeTime(challenge.ExpiresAt))
	return err
}

func (s *Store) RegisterWalletSession(ctx context.Context, req storage.WalletSessionRegistrationRequest) (storage.WalletSession, error) {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return storage.WalletSession{}, err
	}
	defer tx.Rollback()
	if req.CreatedAt.IsZero() {
		req.CreatedAt = time.Now().UTC()
	}
	now := req.CreatedAt.UTC()
	var accountStatus string
	if err := tx.QueryRowContext(ctx, `SELECT status FROM accounts WHERE account_id = ?`, req.AccountID).Scan(&accountStatus); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.WalletSession{}, storage.ErrNotFound
		}
		return storage.WalletSession{}, err
	}
	if accountStatus != "active" {
		return storage.WalletSession{}, storage.ErrWalletSessionInactive
	}
	challenge, err := walletChallengeByNonceTx(ctx, tx, req.ChallengeNonceHash)
	if err != nil {
		return storage.WalletSession{}, err
	}
	if challenge.AccountID != req.AccountID || challenge.WalletNamespace != req.WalletNamespace || challenge.WalletFingerprint != req.WalletFingerprint {
		return storage.WalletSession{}, storage.ErrNotFound
	}
	if challenge.Audience != req.Audience ||
		!challenge.RequestedExpiresAt.Equal(req.RequestedExpiresAt) ||
		challenge.PerRequestTokenCap != req.PerRequestTokenCap ||
		challenge.TotalTokenCap != req.TotalTokenCap ||
		challenge.ModelAllowlistJSON != req.ModelAllowlistJSON ||
		!bytesEqual(challenge.SessionPublicKey, req.SessionPublicKey) {
		return storage.WalletSession{}, storage.ErrWalletChallengeMismatch
	}
	if !challenge.ConsumedAt.IsZero() {
		return storage.WalletSession{}, storage.ErrWalletChallengeConsumed
	}
	if !now.Before(challenge.ExpiresAt) {
		return storage.WalletSession{}, storage.ErrWalletChallengeExpired
	}
	if !now.Before(challenge.RequestedExpiresAt) {
		return storage.WalletSession{}, storage.ErrWalletChallengeExpired
	}
	var identityAccountID, identityStatus string
	err = tx.QueryRowContext(ctx, `
		SELECT account_id, status FROM wallet_identities
		WHERE wallet_namespace = ? AND wallet_fingerprint = ?`,
		req.WalletNamespace, req.WalletFingerprint).Scan(&identityAccountID, &identityStatus)
	if err == nil {
		if identityAccountID != req.AccountID {
			return storage.WalletSession{}, storage.ErrWalletIdentityConflict
		}
		if identityStatus != "active" {
			return storage.WalletSession{}, storage.ErrWalletSessionInactive
		}
	} else if errors.Is(err, sql.ErrNoRows) {
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO wallet_identities(wallet_namespace, wallet_fingerprint, account_id, status, verification_public_key, created_at)
			VALUES(?, ?, ?, 'active', ?, ?)`,
			req.WalletNamespace, req.WalletFingerprint, req.AccountID, req.VerificationPublicKey, encodeTime(now)); err != nil {
			return storage.WalletSession{}, err
		}
	} else {
		return storage.WalletSession{}, err
	}
	if req.MaxActivePerAccount > 0 {
		count, err := activeWalletSessionCountTx(ctx, tx, `account_id = ?`, now, req.AccountID)
		if err != nil {
			return storage.WalletSession{}, err
		}
		if count >= req.MaxActivePerAccount {
			return storage.WalletSession{}, storage.ErrWalletSessionActiveCap
		}
	}
	if req.MaxActivePerWallet > 0 {
		count, err := activeWalletSessionCountTx(ctx, tx, `wallet_namespace = ? AND wallet_fingerprint = ?`, now, req.WalletNamespace, req.WalletFingerprint)
		if err != nil {
			return storage.WalletSession{}, err
		}
		if count >= req.MaxActivePerWallet {
			return storage.WalletSession{}, storage.ErrWalletSessionActiveCap
		}
	}
	session := storage.WalletSession{
		SessionID: req.SessionID, AccountID: req.AccountID, WalletNamespace: req.WalletNamespace,
		WalletFingerprint: req.WalletFingerprint, Status: "active", ExpiresAt: challenge.RequestedExpiresAt,
		TotalTokenCap: challenge.TotalTokenCap, PerRequestTokenCap: challenge.PerRequestTokenCap,
		ModelAllowlistJSON: challenge.ModelAllowlistJSON, BearerHash: req.BearerHash, BearerKeyID: req.BearerKeyID,
		VerificationPublicKey: req.VerificationPublicKey, SessionPublicKey: challenge.SessionPublicKey, CreatedAt: now,
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO wallet_sessions(
			session_id, account_id, wallet_namespace, wallet_fingerprint, status, expires_at,
			total_token_cap, per_request_token_cap, model_allowlist_json, bearer_hash, bearer_key_id,
			verification_public_key, session_public_key, created_at)
		VALUES(?, ?, ?, ?, 'active', ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		session.SessionID, session.AccountID, session.WalletNamespace, session.WalletFingerprint,
		encodeTime(session.ExpiresAt), session.TotalTokenCap, session.PerRequestTokenCap, session.ModelAllowlistJSON,
		session.BearerHash, session.BearerKeyID, session.VerificationPublicKey, session.SessionPublicKey, encodeTime(now)); err != nil {
		return storage.WalletSession{}, err
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE wallet_session_challenges
		SET consumed_at = ?, consumed_session_id = ?
		WHERE nonce_hash = ? AND consumed_at = ''`,
		encodeTime(now), session.SessionID, req.ChallengeNonceHash); err != nil {
		return storage.WalletSession{}, err
	}
	return session, tx.Commit()
}

func (s *Store) LookupWalletSessionByBearerHash(ctx context.Context, bearerHash []byte) (storage.WalletSession, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT session_id, account_id, wallet_namespace, wallet_fingerprint, status, expires_at,
			total_token_cap, per_request_token_cap, model_allowlist_json, bearer_hash, bearer_key_id,
			verification_public_key, session_public_key, created_at, revoked_at, revoked_by, revoked_reason
		FROM wallet_sessions
		WHERE bearer_hash = ?`, bearerHash)
	return scanWalletSession(row)
}

func (s *Store) ListWalletSessions(ctx context.Context, accountID string) ([]storage.WalletSession, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT session_id, account_id, wallet_namespace, wallet_fingerprint, status, expires_at,
			total_token_cap, per_request_token_cap, model_allowlist_json, bearer_hash, bearer_key_id,
			verification_public_key, session_public_key, created_at, revoked_at, revoked_by, revoked_reason
		FROM wallet_sessions
		WHERE account_id = ?
		ORDER BY created_at DESC, session_id DESC`, accountID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var sessions []storage.WalletSession
	for rows.Next() {
		session, err := scanWalletSession(rows)
		if err != nil {
			return nil, err
		}
		sessions = append(sessions, session)
	}
	return sessions, rows.Err()
}

func (s *Store) GetWalletSession(ctx context.Context, accountID, sessionID string) (storage.WalletSession, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT session_id, account_id, wallet_namespace, wallet_fingerprint, status, expires_at,
			total_token_cap, per_request_token_cap, model_allowlist_json, bearer_hash, bearer_key_id,
			verification_public_key, session_public_key, created_at, revoked_at, revoked_by, revoked_reason
		FROM wallet_sessions
		WHERE account_id = ? AND session_id = ?`, accountID, sessionID)
	return scanWalletSession(row)
}

func (s *Store) WalletSessionUsage(ctx context.Context, accountID, sessionID string) (storage.WalletSessionUsage, error) {
	session, err := s.GetWalletSession(ctx, accountID, sessionID)
	if err != nil {
		return storage.WalletSessionUsage{}, err
	}
	var settled, reserved, held int64
	var count int
	if err := s.db.QueryRowContext(ctx, `
		SELECT
			COALESCE(SUM(CASE WHEN status = 'settled' THEN settled_tokens ELSE 0 END), 0),
			COALESCE(SUM(CASE WHEN status = 'active' THEN reserved_tokens ELSE 0 END), 0),
			COALESCE(SUM(CASE WHEN status IN ('held', 'quarantined', 'stale_held') THEN reserved_tokens ELSE 0 END), 0),
			COUNT(*)
		FROM wallet_session_reservations
		WHERE account_id = ? AND session_id = ?`,
		accountID, sessionID).Scan(&settled, &reserved, &held, &count); err != nil {
		return storage.WalletSessionUsage{}, err
	}
	usedExposure := settled + reserved + held
	return storage.WalletSessionUsage{
		SessionID: sessionID, AccountID: accountID, TotalCap: session.TotalTokenCap,
		PerRequestCap: session.PerRequestTokenCap, SettledTokens: settled, ReservedTokens: reserved,
		HeldTokens: held, RemainingTokens: max64(0, session.TotalTokenCap-usedExposure), RequestCount: count,
	}, nil
}

func (s *Store) ListWalletSessionUsageDetails(ctx context.Context, accountID, sessionID string, limit int, cursor string, since, until time.Time) ([]storage.WalletSessionUsageDetail, string, error) {
	if limit <= 0 {
		limit = 50
	}
	if limit > 100 {
		limit = 100
	}
	if since.IsZero() {
		since = time.Unix(0, 0).UTC()
	}
	if until.IsZero() {
		until = time.Now().UTC()
	}
	cursorCreatedAt, cursorRequestID, err := decodeWalletUsageCursor(cursor)
	if err != nil {
		return nil, "", err
	}
	whereCursor := ""
	args := []any{accountID, sessionID, encodeTime(since.UTC()), encodeTime(until.UTC())}
	if cursorCreatedAt != "" {
		whereCursor = ` AND (sr.created_at < ? OR (sr.created_at = ? AND sr.request_id < ?))`
		args = append(args, cursorCreatedAt, cursorCreatedAt, cursorRequestID)
	}
	args = append(args, limit+1)
	rows, err := s.db.QueryContext(ctx, `
		SELECT
			sr.request_id,
			COALESCE(wrm.model_id, ''),
			sr.reserved_tokens,
			sr.settled_tokens,
			sr.status,
			sr.created_at,
			sr.settled_at,
			CASE WHEN ue.request_id IS NULL THEN 0 ELSE 1 END,
			COALESCE(ue.prompt_tokens, 0),
			COALESCE(ue.completion_tokens, 0),
			COALESCE(ue.total_tokens, 0),
			COALESCE(ue.token_source, ''),
			COALESCE(ue.outcome, ''),
			COALESCE(ue.created_at, '')
		FROM wallet_session_reservations sr
		LEFT JOIN wallet_session_request_map wrm
			ON wrm.account_id = sr.account_id AND wrm.request_id = sr.request_id AND wrm.session_id = sr.session_id
		LEFT JOIN usage_events ue
			ON ue.account_id = sr.account_id AND ue.request_id = sr.request_id
		WHERE sr.account_id = ? AND sr.session_id = ?
			AND sr.created_at >= ? AND sr.created_at <= ?`+whereCursor+`
		ORDER BY sr.created_at DESC, sr.request_id DESC
		LIMIT ?`, args...)
	if err != nil {
		return nil, "", err
	}
	defer rows.Close()
	details := make([]storage.WalletSessionUsageDetail, 0, limit)
	var nextCursor string
	for rows.Next() {
		var detail storage.WalletSessionUsageDetail
		var reservationCreatedAt, reservationSettledAt, usageCreatedAt string
		var hasUsage int
		if err := rows.Scan(
			&detail.RequestID, &detail.ModelID, &detail.ReservedTokens, &detail.SettledTokens,
			&detail.TerminalStatus, &reservationCreatedAt, &reservationSettledAt, &hasUsage,
			&detail.PromptTokens, &detail.CompletionTokens, &detail.TotalTokens,
			&detail.TokenSource, &detail.Outcome, &usageCreatedAt,
		); err != nil {
			return nil, "", err
		}
		if len(details) == limit {
			nextCursor = encodeWalletUsageCursor(details[len(details)-1].ReservationCreatedAt, details[len(details)-1].RequestID)
			break
		}
		detail.ReservationCreatedAt = decodeTime(reservationCreatedAt)
		detail.ReservationSettledAt = decodeTime(reservationSettledAt)
		detail.UsageEventCreatedAt = decodeTime(usageCreatedAt)
		detail.QuotaReservationID = "qres_" + detail.RequestID
		detail.SessionReservationID = "wsres_" + detail.RequestID
		if hasUsage == 1 {
			detail.UsageEventID = "uev_" + detail.RequestID
		}
		detail.ReconciliationStatus = walletUsageReconciliationStatus(detail.TerminalStatus, hasUsage == 1)
		details = append(details, detail)
	}
	if err := rows.Err(); err != nil {
		return nil, "", err
	}
	return details, nextCursor, nil
}

func (s *Store) RevokeWalletSession(ctx context.Context, accountID, sessionID, actor, reason string, revokedAt time.Time) error {
	if revokedAt.IsZero() {
		revokedAt = time.Now().UTC()
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	res, err := tx.ExecContext(ctx, `
		UPDATE wallet_sessions
		SET status = 'revoked', revoked_at = ?, revoked_by = ?, revoked_reason = ?
		WHERE account_id = ? AND session_id = ? AND status = 'active'`,
		encodeTime(revokedAt.UTC()), actor, reason, accountID, sessionID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return storage.ErrNotFound
	}
	if err := refundClaimedWalletAdmissionsTx(ctx, tx, accountID, sessionID, revokedAt.UTC()); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) AdmitWalletSessionInference(ctx context.Context, req storage.WalletSessionAdmissionRequest) (storage.WalletSessionAdmissionDecision, error) {
	if err := validateRelayBlind(req.RelayBlind); err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	defer tx.Rollback()
	if req.CreatedAt.IsZero() {
		req.CreatedAt = time.Now().UTC()
	}
	now := req.CreatedAt.UTC()
	if req.ExpiresAt.IsZero() {
		req.ExpiresAt = now.Add(24 * time.Hour)
	}
	if req.Replay.SessionID == "" {
		req.Replay.SessionID = req.SessionID
	}
	if req.Replay.AccountID == "" {
		req.Replay.AccountID = req.AccountID
	}
	if req.Replay.RequestID == "" {
		req.Replay.RequestID = req.RequestID
	}
	if req.Replay.Method == "" {
		req.Replay.Method = req.Method
	}
	if req.Replay.CanonicalRoute == "" {
		req.Replay.CanonicalRoute = req.CanonicalRoute
	}
	if _, err := reapExpiredReservationsTx(ctx, tx, now); err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	session, accountStatus, err := activeWalletSessionTx(ctx, tx, req.AccountID, req.SessionID, now)
	if err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	if accountStatus != "active" {
		return storage.WalletSessionAdmissionDecision{}, storage.ErrWalletSessionInactive
	}
	if req.ModelID != "" && !walletSessionAllowsModel(session.ModelAllowlistJSON, req.ModelID) {
		return storage.WalletSessionAdmissionDecision{}, storage.ErrWalletSessionModelDenied
	}
	if req.RequestedTokens > session.PerRequestTokenCap {
		return storage.WalletSessionAdmissionDecision{}, storage.ErrWalletSessionPerRequestCap
	}
	if existing, matched, err := walletReplayMaterialMatchTx(ctx, tx, req.Replay, now); err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	} else if existing {
		if matched {
			if err := tx.Commit(); err != nil {
				return storage.WalletSessionAdmissionDecision{}, err
			}
			return storage.WalletSessionAdmissionDecision{}, storage.ErrWalletSessionReplayDuplicate
		}
		return storage.WalletSessionAdmissionDecision{}, storage.ErrWalletSessionReplayMismatch
	}
	if req.MaxReplayRows > 0 || req.MaxReplayBytes > 0 {
		rows, bytes, err := walletReplayCapacityTx(ctx, tx, req.SessionID)
		if err != nil {
			return storage.WalletSessionAdmissionDecision{}, err
		}
		if (req.MaxReplayRows > 0 && rows >= req.MaxReplayRows) || (req.MaxReplayBytes > 0 && bytes+req.Replay.BodyBytes > req.MaxReplayBytes) {
			return storage.WalletSessionAdmissionDecision{}, storage.ErrWalletSessionReplayCapacity
		}
	}
	if err := insertWalletReplayTx(ctx, tx, req.Replay, "claimed", now); err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	sessionUsed, sessionReserved, err := walletSessionExposureTx(ctx, tx, req.SessionID)
	if err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	remainingSession := session.TotalTokenCap - sessionUsed - sessionReserved
	decision := storage.WalletSessionAdmissionDecision{
		Admitted: false, AccountID: req.AccountID, SessionID: req.SessionID, RequestID: req.RequestID,
		SessionUsed: sessionUsed, SessionReserved: sessionReserved, SessionRemaining: max64(0, remainingSession),
	}
	if req.RequestedTokens > remainingSession {
		decision.SessionSettledExhausted = req.RequestedTokens > session.TotalTokenCap-sessionUsed
		return decision, storage.ErrWalletSessionCapExceeded
	}
	used, reserved, err := dailyUsageTx(ctx, tx, req.AccountID, req.WindowDate)
	if err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	accountRemaining := req.DailyQuota - used - reserved
	decision.AccountQuota = storage.QuotaDecision{
		Admitted: false, LimitTokens: req.DailyQuota, UsedTokens: used, ReservedTokens: reserved,
		RemainingTokens: max64(0, accountRemaining), ResetUnix: resetUnix(req.WindowDate),
	}
	if req.RequestedTokens > accountRemaining {
		return decision, storage.ErrQuotaExceeded
	}
	args := []any{req.AccountID, req.RequestID, req.WindowDate, req.RequestedTokens, encodeTime(req.ExpiresAt.UTC()), encodeTime(now)}
	args = append(args, relayBlindArgs(req.RelayBlind)...)
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO quota_reservations(account_id, request_id, window_date, reserved_tokens, status, expires_at, created_at,
			requested_privacy_mode, effective_privacy_outcome, relay_blind_envelope_digest, relay_blind_key_record_digest,
			relay_blind_kid, relay_blind_provider_binding_digest, input_token_upper_bound, max_output_tokens)
		VALUES(?, ?, ?, ?, 'active', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, args...); err != nil {
		if isUniqueConstraintError(err) {
			return storage.WalletSessionAdmissionDecision{}, storage.ErrReservationExists
		}
		return storage.WalletSessionAdmissionDecision{}, err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO wallet_session_reservations(session_id, request_id, account_id, reserved_tokens, status, expires_at, created_at)
		VALUES(?, ?, ?, ?, 'active', ?, ?)`,
		req.SessionID, req.RequestID, req.AccountID, req.RequestedTokens, encodeTime(req.ExpiresAt.UTC()), encodeTime(now)); err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO wallet_session_request_map(account_id, request_id, session_id, session_reservation_id, canonical_route, model_id, created_at)
		VALUES(?, ?, ?, ?, ?, ?, ?)`,
		req.AccountID, req.RequestID, req.SessionID, req.RequestID, req.CanonicalRoute, req.ModelID, encodeTime(now)); err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET account_reservation_id = ?, session_reservation_id = ?, updated_at = ?
		WHERE session_id = ? AND request_id = ?`,
		req.RequestID, req.RequestID, encodeTime(now), req.SessionID, req.RequestID); err != nil {
		return storage.WalletSessionAdmissionDecision{}, err
	}
	decision.Admitted = true
	decision.AccountQuota.Admitted = true
	decision.AccountQuota.ReservedTokens += req.RequestedTokens
	decision.AccountQuota.RemainingTokens = max64(0, accountRemaining-req.RequestedTokens)
	decision.SessionReserved += req.RequestedTokens
	decision.SessionRemaining = max64(0, remainingSession-req.RequestedTokens)
	return decision, tx.Commit()
}

func (s *Store) AdmitWalletSessionMetadata(ctx context.Context, req storage.WalletSessionMetadataAdmissionRequest) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if req.CreatedAt.IsZero() {
		req.CreatedAt = time.Now().UTC()
	}
	now := req.CreatedAt.UTC()
	if req.Replay.SessionID == "" {
		req.Replay.SessionID = req.SessionID
	}
	if req.Replay.AccountID == "" {
		req.Replay.AccountID = req.AccountID
	}
	if req.Replay.RequestID == "" {
		return storage.ErrWalletSessionReplayMismatch
	}
	if _, _, err := activeWalletSessionTx(ctx, tx, req.AccountID, req.SessionID, now); err != nil {
		return err
	}
	if existing, matched, err := walletReplayMaterialMatchTx(ctx, tx, req.Replay, now); err != nil {
		return err
	} else if existing {
		if matched {
			if err := tx.Commit(); err != nil {
				return err
			}
			return storage.ErrWalletSessionReplayDuplicate
		}
		return storage.ErrWalletSessionReplayMismatch
	}
	if req.MaxReplayRows > 0 || req.MaxReplayBytes > 0 {
		rows, bytes, err := walletReplayCapacityTx(ctx, tx, req.SessionID)
		if err != nil {
			return err
		}
		if (req.MaxReplayRows > 0 && rows >= req.MaxReplayRows) || (req.MaxReplayBytes > 0 && bytes+req.Replay.BodyBytes > req.MaxReplayBytes) {
			return storage.ErrWalletSessionReplayCapacity
		}
	}
	if req.RateLimit > 0 {
		limited, err := walletMetadataReplayRateLimitedTx(ctx, tx, req.AccountID, req.SessionID, req.Replay.MetadataClientIP, req.WindowStart.UTC(), req.RateLimit)
		if err != nil {
			return err
		}
		if limited {
			if req.RelayBlindReplay != nil {
				replay := *req.RelayBlindReplay
				replay.AccountID, replay.WalletSessionID = req.AccountID, req.SessionID
				seen, err := retainedRelayBlindReplaySeenTx(ctx, tx, replay, now)
				if err != nil {
					return err
				}
				if seen {
					return storage.ErrRelayBlindReplay
				}
			}
			return storage.ErrRateLimit
		}
	}
	if err := insertWalletReplayTx(ctx, tx, req.Replay, "metadata_only", now); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) RecordRelayBlindReplay(ctx context.Context, replay storage.RelayBlindReplayMaterial) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if replay.CreatedAt.IsZero() {
		replay.CreatedAt = time.Now().UTC()
	}
	now := replay.CreatedAt.UTC()
	if replay.RetentionExpiresAt.IsZero() || !replay.RetentionExpiresAt.After(now) {
		return storage.ErrRelayBlindReplay
	}
	if err := deleteExpiredRelayBlindReplaysTx(ctx, tx, now); err != nil {
		return err
	}
	seen, err := relayBlindReplaySeenTx(ctx, tx, replay)
	if err != nil {
		return err
	}
	if seen {
		return storage.ErrRelayBlindReplay
	}
	if replay.MaxReplayRows > 0 || replay.MaxReplayBytes > 0 {
		var rows int
		var bytes int64
		if err := tx.QueryRowContext(ctx, `
			SELECT COUNT(*), COALESCE(SUM(envelope_bytes), 0)
			FROM relay_blind_replays
			WHERE account_id = ? AND wallet_session_id = ?`,
			replay.AccountID, replay.WalletSessionID).Scan(&rows, &bytes); err != nil {
			return err
		}
		if (replay.MaxReplayRows > 0 && rows >= replay.MaxReplayRows) ||
			(replay.MaxReplayBytes > 0 && bytes+replay.EnvelopeBytes > replay.MaxReplayBytes) {
			return storage.ErrRateLimit
		}
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO relay_blind_replays(
			account_id, wallet_session_id, request_id, request_replay_nonce_digest, buyer_ephemeral_public_key_digest,
			provider_binding_digest, kid_digest, envelope_digest, envelope_bytes, retention_expires_at, created_at)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		replay.AccountID, replay.WalletSessionID, replay.RequestID, replay.RequestReplayNonceDigest, replay.BuyerEphemeralPublicKeyDigest,
		replay.ProviderBindingDigest, replay.KIDDigest, replay.EnvelopeDigest, replay.EnvelopeBytes, encodeTime(replay.RetentionExpiresAt.UTC()), encodeTime(now))
	if err != nil {
		if isUniqueConstraintError(err) {
			return storage.ErrRelayBlindReplay
		}
		return err
	}
	return tx.Commit()
}

func (s *Store) RelayBlindReplaySeen(ctx context.Context, replay storage.RelayBlindReplayMaterial) (bool, error) {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	if replay.CreatedAt.IsZero() {
		replay.CreatedAt = time.Now().UTC()
	}
	now := replay.CreatedAt.UTC()
	if err := deleteExpiredRelayBlindReplaysTx(ctx, tx, now); err != nil {
		return false, err
	}
	seen, err := relayBlindReplaySeenTx(ctx, tx, replay)
	if err != nil {
		return false, err
	}
	if err := tx.Commit(); err != nil {
		return false, err
	}
	return seen, nil
}

// The four scoped unique replay identities bound the result set. Parse expiry
// instead of sorting RFC3339Nano text, whose fractional precision can vary.
func retainedRelayBlindReplaySeenTx(ctx context.Context, tx *immediateTx, replay storage.RelayBlindReplayMaterial, now time.Time) (bool, error) {
	rows, err := tx.QueryContext(ctx, `
		SELECT retention_expires_at FROM relay_blind_replays
		WHERE account_id = ? AND wallet_session_id = ?
			AND (request_id = ? OR request_replay_nonce_digest = ?
				OR buyer_ephemeral_public_key_digest = ? OR envelope_digest = ?)`,
		replay.AccountID, replay.WalletSessionID, replay.RequestID, replay.RequestReplayNonceDigest,
		replay.BuyerEphemeralPublicKeyDigest, replay.EnvelopeDigest)
	if err != nil {
		return false, err
	}
	defer rows.Close()
	seen := false
	for rows.Next() {
		var rawExpiry string
		if err := rows.Scan(&rawExpiry); err != nil {
			return false, err
		}
		expiry, err := time.Parse(time.RFC3339Nano, rawExpiry)
		if err != nil {
			return false, errors.New("invalid relay-blind replay retention timestamp")
		}
		seen = seen || expiry.After(now)
	}
	return seen, rows.Err()
}

const deleteExpiredRelayBlindReplaysSQL = `DELETE FROM relay_blind_replays
	WHERE retention_expires_at <= ? AND rtrim(retention_expires_at, 'Z') <= ?`

func deleteExpiredRelayBlindReplaysTx(ctx context.Context, tx *immediateTx, now time.Time) error {
	// Stored expiries are UTC RFC3339Nano ending in Z. The whole-second bound
	// uses the expiry index; stripping Z and using a fixed-nine-digit cutoff
	// orders variable fractional precision correctly, including exact expiry.
	_, err := tx.ExecContext(ctx, deleteExpiredRelayBlindReplaysSQL,
		encodeTime(now.Truncate(time.Second)), now.UTC().Format("2006-01-02T15:04:05.000000000"))
	return err
}

func relayBlindReplaySeenTx(ctx context.Context, tx *immediateTx, replay storage.RelayBlindReplayMaterial) (bool, error) {
	var seen int
	err := tx.QueryRowContext(ctx, `
		SELECT 1
		FROM relay_blind_replays
		WHERE account_id = ?
			AND wallet_session_id = ?
			AND (
				request_id = ?
				OR request_replay_nonce_digest = ?
				OR buyer_ephemeral_public_key_digest = ?
				OR envelope_digest = ?
			)
		LIMIT 1`,
		replay.AccountID, replay.WalletSessionID, replay.RequestID, replay.RequestReplayNonceDigest,
		replay.BuyerEphemeralPublicKeyDigest, replay.EnvelopeDigest).Scan(&seen)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, nil
}

func (s *Store) ArmWalletSessionDispatch(ctx context.Context, arm storage.WalletSessionDispatchArm) error {
	if arm.ArmedAt.IsZero() {
		arm.ArmedAt = time.Now().UTC()
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, _, err := activeWalletSessionTx(ctx, tx, arm.AccountID, arm.SessionID, arm.ArmedAt.UTC()); err != nil {
		return err
	}
	var replayState, replayRoute, reservationStatus, quotaStatus, requestedPrivacyMode string
	var reservedTokens int64
	if err := tx.QueryRowContext(ctx, `
		SELECT r.state, r.canonical_route, sr.status, qr.status, sr.reserved_tokens, qr.requested_privacy_mode
		FROM wallet_session_replays r
		JOIN wallet_session_reservations sr ON sr.session_id = r.session_id AND sr.request_id = r.request_id
		JOIN quota_reservations qr ON qr.account_id = sr.account_id AND qr.request_id = sr.request_id
		WHERE r.session_id = ? AND r.request_id = ? AND sr.account_id = ?`,
		arm.SessionID, arm.RequestID, arm.AccountID).Scan(&replayState, &replayRoute, &reservationStatus, &quotaStatus, &reservedTokens, &requestedPrivacyMode); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrWalletSessionDispatchFence
		}
		return err
	}
	if replayState != "claimed" || reservationStatus != "active" || quotaStatus != "active" ||
		(arm.CanonicalRoute != "" && replayRoute != arm.CanonicalRoute) {
		return storage.ErrWalletSessionDispatchFence
	}
	res, err := tx.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET state = 'dispatch_armed',
			dispatch_armed_at = ?,
			recovery_policy = 'hold_until_settlement_finality',
			intended_effect = 'wallet_session_inference',
			reserved_tokens = ?,
			updated_at = ?
		WHERE session_id = ? AND request_id = ? AND state = 'claimed'`,
		encodeTime(arm.ArmedAt.UTC()), reservedTokens, encodeTime(arm.ArmedAt.UTC()), arm.SessionID, arm.RequestID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return storage.ErrWalletSessionDispatchFence
	}
	if requestedPrivacyMode == "relay_blind_required" {
		res, err := tx.ExecContext(ctx, `
			UPDATE quota_reservations
			SET settlement_hold = 1
			WHERE account_id = ? AND request_id = ? AND status = 'active' AND requested_privacy_mode = ?`,
			arm.AccountID, arm.RequestID, requestedPrivacyMode)
		if err != nil {
			return err
		}
		rows, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if rows == 0 {
			return storage.ErrWalletSessionDispatchFence
		}
	}
	return tx.Commit()
}

func (s *Store) MarkWalletSessionDispatched(ctx context.Context, sessionID, requestID string, dispatchedAt time.Time) error {
	if dispatchedAt.IsZero() {
		dispatchedAt = time.Now().UTC()
	}
	res, err := s.db.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET state = 'dispatched', dispatched_at = ?, updated_at = ?
		WHERE session_id = ? AND request_id = ? AND state = 'dispatch_armed'`,
		encodeTime(dispatchedAt.UTC()), encodeTime(dispatchedAt.UTC()), sessionID, requestID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return storage.ErrWalletSessionDispatchFence
	}
	return nil
}

func (s *Store) HoldStaleWalletSessionDispatchArms(ctx context.Context, before, heldAt time.Time) (int64, error) {
	if heldAt.IsZero() {
		heldAt = time.Now().UTC()
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	rows, err := tx.QueryContext(ctx, `
		SELECT sr.account_id, sr.session_id, sr.request_id
		FROM wallet_session_reservations sr
		JOIN wallet_session_replays r ON r.session_id = sr.session_id AND r.request_id = sr.request_id
		WHERE sr.status = 'active'
			AND r.state IN ('dispatch_armed', 'dispatched')
			AND r.updated_at < ?
		ORDER BY r.updated_at ASC`, encodeTime(before.UTC()))
	if err != nil {
		return 0, err
	}
	defer rows.Close()
	type staleArm struct {
		accountID string
		sessionID string
		requestID string
	}
	var stale []staleArm
	for rows.Next() {
		var row staleArm
		if err := rows.Scan(&row.accountID, &row.sessionID, &row.requestID); err != nil {
			return 0, err
		}
		stale = append(stale, row)
	}
	if err := rows.Err(); err != nil {
		return 0, err
	}
	var held int64
	for _, row := range stale {
		if err := transitionWalletSessionReservationTx(ctx, tx, row.accountID, row.sessionID, row.requestID, "held", "held", heldAt.UTC()); err != nil {
			if errors.Is(err, storage.ErrReservationNotFound) {
				continue
			}
			return 0, err
		}
		held++
	}
	return held, tx.Commit()
}

func (s *Store) RefundStaleWalletSessionClaims(ctx context.Context, before, refundedAt time.Time) (int64, error) {
	if refundedAt.IsZero() {
		refundedAt = time.Now().UTC()
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	refunded, err := refundStaleWalletSessionClaimsTx(ctx, tx, before.UTC(), refundedAt.UTC())
	if err != nil {
		return 0, err
	}
	return refunded, tx.Commit()
}

func (s *Store) FinalizeWalletSessionReservation(ctx context.Context, settlement storage.WalletSessionReservationSettlement) error {
	return s.finalizeWalletSessionReservation(ctx, settlement, "")
}

func (s *Store) FinalizeWalletSessionReservationForDrain(ctx context.Context, settlement storage.WalletSessionReservationSettlement, reconcileResult string) error {
	return s.finalizeWalletSessionReservation(ctx, settlement, reconcileResult)
}

func (s *Store) finalizeWalletSessionReservation(ctx context.Context, settlement storage.WalletSessionReservationSettlement, reconcileResult string) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if settlement.SettledAt.IsZero() {
		settlement.SettledAt = time.Now().UTC()
	}
	accountSettlement := storage.ReservationSettlement{
		AccountID: settlement.AccountID, RequestID: settlement.RequestID, PromptTokens: settlement.PromptTokens,
		CompletionTokens: settlement.CompletionTokens, TotalTokens: settlement.TotalTokens, MaxTotalTokens: settlement.MaxTotalTokens,
		TokenSource: settlement.TokenSource, Outcome: settlement.Outcome, SettledAt: settlement.SettledAt, RelayBlind: settlement.RelayBlind,
	}
	var windowDate, quotaStatus, sessionStatus, reservationCreatedAt string
	var requested, effective, envelope, keyRecord, kid, providerBinding string
	var inputCap, outputCap int64
	if err := tx.QueryRowContext(ctx, `
		SELECT qr.window_date, qr.status, sr.status, qr.created_at,
			qr.requested_privacy_mode, qr.effective_privacy_outcome, qr.relay_blind_envelope_digest,
			qr.relay_blind_key_record_digest, qr.relay_blind_kid, qr.relay_blind_provider_binding_digest,
			qr.input_token_upper_bound, qr.max_output_tokens
		FROM quota_reservations qr
		JOIN wallet_session_reservations sr ON sr.account_id = qr.account_id AND sr.request_id = qr.request_id
		WHERE qr.account_id = ? AND qr.request_id = ? AND sr.session_id = ?`,
		settlement.AccountID, settlement.RequestID, settlement.SessionID).Scan(&windowDate, &quotaStatus, &sessionStatus, &reservationCreatedAt,
		&requested, &effective, &envelope, &keyRecord, &kid, &providerBinding, &inputCap, &outputCap); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrReservationNotFound
		}
		return err
	}
	if !settlement.ExpectedReservationCreatedAt.IsZero() && reservationCreatedAt != encodeTime(settlement.ExpectedReservationCreatedAt.UTC()) {
		return storage.ErrReservationNotFound
	}
	if quotaStatus != "active" || (sessionStatus != "active" && sessionStatus != "held") {
		return fmt.Errorf("%w: wallet reservation %s is %s/%s", storage.ErrReservationTerminal, settlement.RequestID, quotaStatus, sessionStatus)
	}
	resolved, err := resolveRelayBlind(relayBlindFromValues(requested, effective, envelope, keyRecord, kid, providerBinding, inputCap, outputCap), settlement.RelayBlind)
	if err != nil {
		return err
	}
	accountSettlement.RelayBlind = resolved
	if err := normalizeSettlementTokens(&accountSettlement); err != nil {
		return err
	}
	metadataArgs := relayBlindArgs(resolved)
	when := encodeTime(settlement.SettledAt.UTC())
	if _, err := tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'settled', settled_tokens = ?, settled_at = ?, effective_privacy_outcome = ?, settlement_hold = 0
		WHERE account_id = ? AND request_id = ? AND status = 'active'`,
		accountSettlement.TotalTokens, when, metadataArgs[1], settlement.AccountID, settlement.RequestID); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE wallet_session_reservations
		SET status = 'settled', settled_tokens = ?, settled_at = ?
		WHERE session_id = ? AND request_id = ? AND status IN ('active', 'held')`,
		accountSettlement.TotalTokens, when, settlement.SessionID, settlement.RequestID); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO usage_events(request_id, account_id, window_date, prompt_tokens, completion_tokens, total_tokens, token_source, outcome, created_at,
			requested_privacy_mode, effective_privacy_outcome, relay_blind_envelope_digest, relay_blind_key_record_digest,
			relay_blind_kid, relay_blind_provider_binding_digest, input_token_upper_bound, max_output_tokens)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		settlement.RequestID, settlement.AccountID, windowDate, accountSettlement.PromptTokens, accountSettlement.CompletionTokens,
		accountSettlement.TotalTokens, accountSettlement.TokenSource, accountSettlement.Outcome, when,
		metadataArgs[0], metadataArgs[1], metadataArgs[2], metadataArgs[3], metadataArgs[4], metadataArgs[5], metadataArgs[6], metadataArgs[7]); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET state = 'finalized', terminal_state = ?, updated_at = ?
		WHERE session_id = ? AND request_id = ?`,
		settlement.Outcome, when, settlement.SessionID, settlement.RequestID); err != nil {
		return err
	}
	if err := recordSettlementDrainResultTx(ctx, tx, settlement.AccountID, settlement.RequestID, reservationCreatedAt, reconcileResult); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) RefundWalletSessionReservation(ctx context.Context, accountID, sessionID, requestID string, refundedAt time.Time) error {
	if refundedAt.IsZero() {
		refundedAt = time.Now().UTC()
	}
	return s.transitionWalletSessionReservation(ctx, accountID, sessionID, requestID, "refunded", "refunded", refundedAt.UTC())
}

func (s *Store) RefundWalletSessionReservationForDrain(ctx context.Context, reservation storage.ActiveReservation, refundedAt time.Time, reconcileResult string) error {
	if refundedAt.IsZero() {
		refundedAt = time.Now().UTC()
	}
	return s.transitionWalletSessionReservationWithResult(ctx, reservation, "refunded", "refunded", refundedAt.UTC(), reconcileResult)
}

func (s *Store) SealWalletSessionUsageEvent(ctx context.Context, accountID, sessionID, requestID string, settledTokens int64, sealedAt time.Time) error {
	if sealedAt.IsZero() {
		sealedAt = time.Now().UTC()
	}
	if settledTokens < 0 {
		return fmt.Errorf("settled tokens must be non-negative")
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	whenText := encodeTime(sealedAt.UTC())
	res, err := tx.ExecContext(ctx, `
		UPDATE wallet_session_reservations
		SET status = 'settled', settled_tokens = ?, settled_at = ?
		WHERE account_id = ? AND session_id = ? AND request_id = ? AND status IN ('active', 'held')`,
		settledTokens, whenText, accountID, sessionID, requestID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return storage.ErrReservationNotFound
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'settled', settled_tokens = ?, settled_at = ?, settlement_hold = 0
		WHERE account_id = ? AND request_id = ? AND status = 'active'`,
		settledTokens, whenText, accountID, requestID); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET state = 'finalized', terminal_state = 'usage_event', updated_at = ?
		WHERE session_id = ? AND request_id = ?`,
		whenText, sessionID, requestID); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) HoldWalletSessionReservation(ctx context.Context, accountID, sessionID, requestID string, heldAt time.Time) error {
	if heldAt.IsZero() {
		heldAt = time.Now().UTC()
	}
	return s.transitionWalletSessionReservation(ctx, accountID, sessionID, requestID, "held", "held", heldAt.UTC())
}

func (s *Store) QuarantineWalletSessionReservation(ctx context.Context, accountID, sessionID, requestID string, quarantinedAt time.Time) error {
	if quarantinedAt.IsZero() {
		quarantinedAt = time.Now().UTC()
	}
	return s.transitionWalletSessionReservation(ctx, accountID, sessionID, requestID, "quarantined", "quarantined", quarantinedAt.UTC())
}

func (s *Store) MarkWalletSessionReservationStaleHeld(ctx context.Context, accountID, sessionID, requestID string, staleAt time.Time) error {
	if staleAt.IsZero() {
		staleAt = time.Now().UTC()
	}
	return s.transitionWalletSessionReservation(ctx, accountID, sessionID, requestID, "stale_held", "stale_held", staleAt.UTC())
}

func (s *Store) transitionWalletSessionReservation(ctx context.Context, accountID, sessionID, requestID, status, replayState string, when time.Time) error {
	return s.transitionWalletSessionReservationWithResult(ctx, storage.ActiveReservation{
		AccountID: accountID, RequestID: requestID, WalletSessionID: sessionID,
	}, status, replayState, when, "")
}

func (s *Store) transitionWalletSessionReservationWithResult(ctx context.Context, reservation storage.ActiveReservation, status, replayState string, when time.Time, reconcileResult string) error {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := transitionWalletSessionReservationTx(ctx, tx, reservation.AccountID, reservation.WalletSessionID, reservation.RequestID, status, replayState, when); err != nil {
		return err
	}
	if err := recordSettlementDrainResultTx(ctx, tx, reservation.AccountID, reservation.RequestID, encodeTime(reservation.CreatedAt.UTC()), reconcileResult); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) InsertUsageEvent(ctx context.Context, event storage.UsageEvent) error {
	_, err := s.insertUsageEventExec(ctx, event, false)
	return err
}

// EnsureUsageEvent inserts a usage_events row idempotently — duplicate
// request_id PKs are absorbed via INSERT OR IGNORE. Used as the
// SPEC-006 § 17.7 fallback path in chat_proxy.settleAfterCommit when
// the normal SettleReservation path fails: even if the reservation
// is missing or in an unexpected state, the buyer-facing usage record
// MUST exist after bytes have flowed (issue #187).
//
// PK-collision verify (ISS-187 R1 code+security MAJOR): historically
// the gateway `usage_events.request_id` was a GLOBAL primary key,
// allowing cross-account collisions (issue #196). The schema is now
// `(account_id, request_id)`, so the only legitimate INSERT OR IGNORE
// no-op is a same-account retry — typically a SPEC-006 § 17.7 fallback
// firing again after the primary settle path. EnsureUsageEvent still
// checks RowsAffected on 0 and verifies the full billing payload
// (tokens + window + identity) matches; a mismatch returns
// ErrUsageEventConflict so the caller knows the fallback failed and
// must refund. With the composite PK the cross-account branch can no
// longer occur — the verify is retained as defense in depth against
// same-account payload drift (e.g. two settle paths racing with
// different token counts).
func (s *Store) EnsureUsageEvent(ctx context.Context, event storage.UsageEvent) error {
	// Normalize identically to insertUsageEventExec so the post-insert
	// payload comparison below reads the same TotalTokens value that
	// is persisted on disk. Without this, a benign retry that passes
	// TotalTokens=0 (with prompt+completion set) would compare 0
	// against the row's normalized prompt+completion sum and
	// falsely return ErrUsageEventConflict, triggering a wrong
	// refund. Caught by ISS-196 R2 codex CODE MEDIUM.
	if err := normalizeUsageEvent(&event); err != nil {
		return err
	}
	result, err := s.insertUsageEventExec(ctx, event, true)
	if err != nil {
		return err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if affected > 0 {
		return nil
	}
	// PK collision. Read the existing row and verify it matches the
	// incoming event's billing-relevant fields. Mismatch => cross-
	// account collision, a corrupted prior write, OR a payload
	// drift (e.g., same account/request_id retrying with a different
	// token count) — none of which should silently succeed.
	// R2 code MAJOR: verify the FULL billing payload (tokens + window
	// + identity), not just identity. Without this, a buyer who can
	// race two settle paths with different token counts could pin a
	// low-token row first and then have higher-token settles
	// silently no-op.
	var existing struct {
		AccountID        string
		DemoIdentity     string
		WindowDate       string
		PromptTokens     int64
		CompletionTokens int64
		TotalTokens      int64
		TokenSource      string
		Outcome          string
		Requested        string
		Effective        string
		Envelope         string
		KeyRecord        string
		KID              string
		ProviderBinding  string
		InputCap         int64
		OutputCap        int64
	}
	if err := s.db.QueryRowContext(ctx, `
		SELECT account_id, demo_identity, window_date, prompt_tokens, completion_tokens, total_tokens, token_source, outcome, `+relayBlindSelectColumns+`
		FROM usage_events WHERE account_id = ? AND request_id = ?`, event.AccountID, event.RequestID).Scan(
		&existing.AccountID, &existing.DemoIdentity, &existing.WindowDate,
		&existing.PromptTokens, &existing.CompletionTokens, &existing.TotalTokens,
		&existing.TokenSource, &existing.Outcome, &existing.Requested, &existing.Effective,
		&existing.Envelope, &existing.KeyRecord, &existing.KID, &existing.ProviderBinding, &existing.InputCap, &existing.OutputCap,
	); err != nil {
		return err
	}
	if existing.AccountID != event.AccountID ||
		existing.DemoIdentity != event.DemoIdentity ||
		existing.WindowDate != event.WindowDate ||
		existing.PromptTokens != event.PromptTokens ||
		existing.CompletionTokens != event.CompletionTokens ||
		existing.TotalTokens != event.TotalTokens ||
		existing.TokenSource != event.TokenSource ||
		existing.Outcome != event.Outcome ||
		!relayBlindMetadataEqual(relayBlindFromValues(existing.Requested, existing.Effective, existing.Envelope, existing.KeyRecord,
			existing.KID, existing.ProviderBinding, existing.InputCap, existing.OutputCap), event.RelayBlind) {
		return storage.ErrUsageEventConflict
	}
	return nil
}

// EnsureDemoUsageEvent inserts a demo_usage_events row idempotently
// — duplicates on the request_id PK silently no-op. The
// EnsureUsageEvent caller already runs the cross-account payload
// verify on usage_events, so a benign duplicate here on the
// demo-side table is not a security regression: an attacker who
// could pass the usage_events conflict check could already write
// the demo row legitimately.
func (s *Store) EnsureDemoUsageEvent(ctx context.Context, event storage.DemoUsageEvent) error {
	if event.CreatedAt.IsZero() {
		event.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR IGNORE INTO demo_usage_events(request_id, client_ip, demo_token_hash, window_date, total_tokens, created_at)
		VALUES(?, ?, ?, ?, ?, ?)`,
		event.RequestID, event.ClientIP, event.DemoTokenHash, event.WindowDate, event.TotalTokens, encodeTime(event.CreatedAt))
	return err
}

func (s *Store) InsertDemandEvent(ctx context.Context, event storage.DemandEvent) error {
	if event.CreatedAt.IsZero() {
		event.CreatedAt = time.Now().UTC()
	}
	if event.TotalTokens == 0 {
		event.TotalTokens = event.PromptTokens + event.CompletionTokens
	}
	if event.RequestedTotalTokens == 0 {
		event.RequestedTotalTokens = event.RequestedPromptTokens + event.RequestedOutputTokens
	}
	if event.RequestID == "" {
		return fmt.Errorf("demand request_id is required")
	}
	if event.RequestedModel == "" {
		return fmt.Errorf("demand requested_model is required")
	}
	if !validDemandModelID(event.RequestedModel) || (event.RoutedModel != "" && !validDemandModelID(event.RoutedModel)) {
		return fmt.Errorf("demand model id is not recognized")
	}
	if event.ProviderID != "" && !validDemandProviderID(event.ProviderID) {
		return fmt.Errorf("demand provider_id is not recognized")
	}
	if event.RequestedPromptTokens < 0 || event.RequestedOutputTokens < 0 || event.RequestedTotalTokens < 0 ||
		event.PromptTokens < 0 || event.CachedPromptTokens < 0 || event.CompletionTokens < 0 || event.ReasoningTokens < 0 || event.TotalTokens < 0 {
		return fmt.Errorf("demand token counts must be non-negative")
	}
	if event.RequestedPromptTokens > math.MaxInt64-event.RequestedOutputTokens {
		return fmt.Errorf("demand requested token total overflows int64")
	}
	if event.RequestedTotalTokens != event.RequestedPromptTokens+event.RequestedOutputTokens {
		return fmt.Errorf("demand requested_total_tokens does not match requested prompt plus output tokens")
	}
	if event.PromptTokens > math.MaxInt64-event.CompletionTokens {
		return fmt.Errorf("demand token total overflows int64")
	}
	if event.TotalTokens != event.PromptTokens+event.CompletionTokens {
		return fmt.Errorf("demand total_tokens does not match prompt_tokens plus completion_tokens")
	}
	if event.CachedPromptTokens > event.PromptTokens {
		return fmt.Errorf("demand cached_prompt_tokens exceeds prompt_tokens")
	}
	if event.ReasoningTokens > event.CompletionTokens {
		return fmt.Errorf("demand reasoning_tokens exceeds completion_tokens")
	}
	if event.MaxOutputTokens < 0 || event.QueueLatencyMs < 0 || event.TimeToFirstTokenMs < 0 ||
		event.ProviderPrefillMs < 0 || event.ProviderDecodeMs < 0 ||
		event.OutputTPSMilliTokens < 0 || event.TotalLatencyMs < 0 {
		return fmt.Errorf("demand numeric fields must be non-negative")
	}
	if event.TrafficClass == "" {
		event.TrafficClass = "unknown"
	}
	if event.TerminalResult == "" {
		event.TerminalResult = "failure"
	}
	if !validDemandTerminalResult(event.TerminalResult) {
		return fmt.Errorf("demand terminal_result is not recognized")
	}
	if !validDemandFailureReason(event.FailureReason) {
		return fmt.Errorf("demand failure_reason is not recognized")
	}
	servingEngine := "unknown"
	if slices.Contains(storage.DemandServingEngines, event.ServingEngine) {
		servingEngine = event.ServingEngine
	}
	streamingMode := ""
	if slices.Contains(storage.DemandStreamingModes, event.StreamingMode) {
		streamingMode = event.StreamingMode
	}
	// SPEC-006-R028: the gateway, not the column, enforces the served-path
	// vocabulary, so a value outside it stores "unknown" and never fails the
	// INSERT. Rows are stored only for a known path and only within 1..256.
	var servedPath, servedRows any
	if event.ServedPath != "" {
		path := "unknown"
		if slices.Contains(storage.DemandServedPaths, event.ServedPath) {
			path = event.ServedPath
		}
		servedPath = path
		if path != "unknown" && event.ServedRows != nil && *event.ServedRows >= 1 && *event.ServedRows <= storage.DemandServedRowsMax {
			servedRows = *event.ServedRows
		}
	}
	for _, v := range []*int64{event.GatewayFirstReasoningMs, event.GatewayFirstAnswerMs, event.GatewayOutputTPSMilliTokens} {
		if v != nil && *v < 0 {
			return fmt.Errorf("demand serving telemetry must be non-negative")
		}
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO demand_events(
			request_id, buyer_hash, traffic_class, requested_model, routed_model, provider_id,
			pool_id, engine_class, stream, structured_output, tools_requested, max_output_tokens,
			requested_prompt_tokens, requested_output_tokens, requested_total_tokens,
			prompt_tokens, cached_prompt_tokens, completion_tokens, reasoning_tokens, total_tokens,
			terminal_result, failure_reason, eligible_provider_exists, substituted,
			queue_latency_ms, time_to_first_token_ms, provider_prefill_ms, provider_decode_ms,
			output_tps_millitokens, total_latency_ms, created_at,
			gw_first_reasoning_ms, gw_first_answer_ms, gw_output_tps_millitokens, streaming_mode, serving_engine,
			provider_reported_queue_ms, provider_reported_first_token_ms, provider_reported_first_answer_ms, provider_reported_decode_ms,
			served_path, served_rows)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		event.RequestID, event.BuyerHash, event.TrafficClass, event.RequestedModel, event.RoutedModel, event.ProviderID,
		event.PoolID, event.EngineClass, boolInt(event.Stream), boolInt(event.StructuredOutput), boolInt(event.ToolsRequested), event.MaxOutputTokens,
		event.RequestedPromptTokens, event.RequestedOutputTokens, event.RequestedTotalTokens,
		event.PromptTokens, event.CachedPromptTokens, event.CompletionTokens, event.ReasoningTokens, event.TotalTokens,
		event.TerminalResult, event.FailureReason, boolInt(event.EligibleProviderExists), boolInt(event.Substituted),
		event.QueueLatencyMs, event.TimeToFirstTokenMs, event.ProviderPrefillMs, event.ProviderDecodeMs,
		event.OutputTPSMilliTokens, event.TotalLatencyMs, encodeTime(event.CreatedAt),
		nullableInt64(event.GatewayFirstReasoningMs), nullableInt64(event.GatewayFirstAnswerMs), nullableInt64(event.GatewayOutputTPSMilliTokens),
		streamingMode, servingEngine,
		nullableInt64(event.ProviderReportedQueueMs), nullableInt64(event.ProviderReportedFirstTokenMs),
		nullableInt64(event.ProviderReportedFirstAnswerMs), nullableInt64(event.ProviderReportedDecodeMs),
		servedPath, servedRows)
	return err
}

func nullableInt64(v *int64) any {
	if v == nil {
		return nil
	}
	return *v
}

func (s *Store) PruneDemandEvents(ctx context.Context, before time.Time) (int64, error) {
	if before.IsZero() {
		return 0, fmt.Errorf("demand prune cutoff is required")
	}
	s.demandPruneMu.Lock()
	defer s.demandPruneMu.Unlock()
	res, err := s.db.ExecContext(ctx, `
		DELETE FROM demand_events
		WHERE event_id IN (
			SELECT event_id
			FROM demand_events
			WHERE created_at < ?
			ORDER BY event_id
			LIMIT ?
		)`, encodeTime(before.UTC()), demandPruneBatchLimit)
	if err != nil {
		return 0, err
	}
	deleted, err := res.RowsAffected()
	if err != nil {
		return 0, err
	}
	if err := s.checkpointDemandPruneWALPassive(ctx); err != nil {
		return deleted, fmt.Errorf("checkpoint demand_events prune: %w", err)
	}
	return deleted, nil
}

func (s *Store) checkpointDemandPruneWALPassive(ctx context.Context) error {
	var busy, logFrames, checkpointedFrames int64
	if err := s.db.QueryRowContext(ctx, `PRAGMA wal_checkpoint(PASSIVE)`).Scan(&busy, &logFrames, &checkpointedFrames); err != nil {
		return err
	}
	_ = busy
	_ = logFrames
	_ = checkpointedFrames
	return nil
}

func (s *Store) DemandSummary(ctx context.Context, query storage.DemandSummaryQuery) ([]storage.DemandSummaryRow, error) {
	clauses := []string{"1=1"}
	dClauses := []string{"1=1"}
	args := []any{}
	if !query.Since.IsZero() {
		clauses = append(clauses, "created_at >= ?")
		dClauses = append(dClauses, "d.created_at >= ?")
		args = append(args, encodeTime(query.Since.UTC()))
	}
	if !query.Until.IsZero() {
		clauses = append(clauses, "created_at < ?")
		dClauses = append(dClauses, "d.created_at < ?")
		args = append(args, encodeTime(query.Until.UTC()))
	}
	if query.Model != "" {
		clauses = append(clauses, "requested_model = ?")
		dClauses = append(dClauses, "d.requested_model = ?")
		args = append(args, query.Model)
	}
	if query.TrafficClass != "" {
		clauses = append(clauses, "traffic_class = ?")
		dClauses = append(dClauses, "d.traffic_class = ?")
		args = append(args, query.TrafficClass)
	}
	sqlText := `
		WITH buyer_counts AS (
			SELECT requested_model, traffic_class, buyer_hash, COUNT(*) AS n
			FROM demand_events
			WHERE ` + strings.Join(clauses, " AND ") + ` AND buyer_hash <> ''
			GROUP BY requested_model, traffic_class, buyer_hash
		),
		repeat_counts AS (
			SELECT requested_model, traffic_class,
				COUNT(*) AS distinct_buyers,
				SUM(CASE WHEN n > 1 THEN 1 ELSE 0 END) AS repeat_buyers
			FROM buyer_counts
			GROUP BY requested_model, traffic_class
		)
		SELECT d.requested_model, d.traffic_class,
			COUNT(*) AS requested_requests,
			SUM(CASE WHEN d.terminal_result = 'success' THEN 1 ELSE 0 END) AS served_requests,
			SUM(CASE WHEN d.failure_reason = 'no_provider' THEN 1 ELSE 0 END) AS unmet_requests,
			SUM(CASE WHEN d.failure_reason = 'all_providers_busy' THEN 1 ELSE 0 END) AS capacity_constrained_requests,
			SUM(CASE WHEN d.substituted = 1 THEN 1 ELSE 0 END) AS substituted_requests,
			SUM(d.requested_total_tokens) AS requested_tokens,
			SUM(CASE WHEN d.terminal_result = 'success' THEN d.prompt_tokens + d.completion_tokens ELSE 0 END) AS served_tokens,
			SUM(d.reasoning_tokens) AS reasoning_tokens,
			COALESCE(CAST(AVG(NULLIF(d.queue_latency_ms, 0)) AS INTEGER), 0) AS avg_queue_latency_ms,
			COALESCE(CAST(AVG(NULLIF(d.time_to_first_token_ms, 0)) AS INTEGER), 0) AS avg_time_to_first_token_ms,
			COALESCE(CAST(AVG(NULLIF(d.total_latency_ms, 0)) AS INTEGER), 0) AS avg_total_latency_ms,
			COALESCE(CAST(AVG(NULLIF(d.output_tps_millitokens, 0)) AS INTEGER), 0) AS avg_output_tps_millitokens,
			COALESCE(r.distinct_buyers, 0) AS distinct_buyers,
			COALESCE(r.repeat_buyers, 0) AS repeat_buyers
		FROM demand_events d
		LEFT JOIN repeat_counts r
			ON r.requested_model = d.requested_model
			AND r.traffic_class = d.traffic_class
		WHERE ` + strings.Join(dClauses, " AND ") + `
		GROUP BY d.requested_model, d.traffic_class
		ORDER BY requested_requests DESC, d.requested_model, d.traffic_class`
	allArgs := append(append([]any{}, args...), args...)
	rows, err := s.db.QueryContext(ctx, sqlText, allArgs...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []storage.DemandSummaryRow
	for rows.Next() {
		var row storage.DemandSummaryRow
		if err := rows.Scan(&row.RequestedModel, &row.TrafficClass,
			&row.RequestedRequests, &row.ServedRequests, &row.UnmetRequests, &row.CapacityConstrainedRequests,
			&row.SubstitutedRequests, &row.RequestedTokens, &row.ServedTokens, &row.ReasoningTokens,
			&row.AvgQueueLatencyMs, &row.LegacyAvgTimeToFirstTokenMs, &row.AvgTotalLatencyMs, &row.LegacyAvgOutputTPSMilliTokens, &row.DistinctBuyers,
			&row.RepeatBuyers); err != nil {
			return nil, err
		}
		out = append(out, row)
	}
	return out, rows.Err()
}

// buyerModelUsageLimit bounds the per-model rows one /v1/usage read returns.
const buyerModelUsageLimit = 100

// BuyerDemandUsage reads one buyer's own demand rows: per requested model
// since `since`, and the newest `recentLimit` rows since `recentSince`.
// Failed counts failure and timeout rows; a buyer cancellation is not a
// failure. buyerHash is the gateway's keyed account hash; an empty hash
// matches nothing.
func (s *Store) BuyerDemandUsage(ctx context.Context, buyerHash string, since, recentSince time.Time, recentLimit int) ([]storage.BuyerModelUsage, []storage.BuyerRecentRequest, error) {
	if buyerHash == "" {
		return []storage.BuyerModelUsage{}, []storage.BuyerRecentRequest{}, nil
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT requested_model,
			COUNT(*),
			SUM(CASE WHEN terminal_result IN ('failure', 'timeout') THEN 1 ELSE 0 END),
			SUM(prompt_tokens), SUM(cached_prompt_tokens), SUM(completion_tokens)
		FROM demand_events
		WHERE buyer_hash = ? AND created_at >= ?
		GROUP BY requested_model
		ORDER BY SUM(prompt_tokens + completion_tokens) DESC, requested_model
		LIMIT ?`, buyerHash, encodeTime(since.UTC()), buyerModelUsageLimit)
	if err != nil {
		return nil, nil, err
	}
	models := []storage.BuyerModelUsage{}
	for rows.Next() {
		var m storage.BuyerModelUsage
		if err := rows.Scan(&m.Model, &m.Requests, &m.FailedRequests, &m.PromptTokens, &m.CachedPromptTokens, &m.CompletionTokens); err != nil {
			rows.Close()
			return nil, nil, err
		}
		models = append(models, m)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, nil, err
	}
	rows.Close()
	recent := []storage.BuyerRecentRequest{}
	if recentLimit <= 0 {
		return models, recent, nil
	}
	rows, err = s.db.QueryContext(ctx, `
		SELECT created_at, requested_model, stream, prompt_tokens, cached_prompt_tokens,
			completion_tokens, terminal_result, failure_reason, total_latency_ms
		FROM demand_events
		WHERE buyer_hash = ? AND created_at >= ?
		ORDER BY created_at DESC, event_id DESC
		LIMIT ?`, buyerHash, encodeTime(recentSince.UTC()), recentLimit)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var r storage.BuyerRecentRequest
		var createdAt string
		var stream int
		if err := rows.Scan(&createdAt, &r.Model, &stream, &r.PromptTokens, &r.CachedPromptTokens,
			&r.CompletionTokens, &r.TerminalResult, &r.FailureReason, &r.TotalLatencyMs); err != nil {
			return nil, nil, err
		}
		r.CreatedAt = decodeTime(createdAt)
		r.Stream = stream == 1
		recent = append(recent, r)
	}
	if err := rows.Err(); err != nil {
		return nil, nil, err
	}
	return models, recent, nil
}

// demandLatencyQuantityColumns are the SPEC-006-R028 quantities, in the
// order DemandLatencyPercentiles fills a cell. Fixed names, never input.
var demandLatencyQuantityColumns = []string{"gw_first_reasoning_ms", "gw_first_answer_ms", "gw_output_tps_millitokens"}

// DemandLatencyPercentiles returns nearest-rank p50 and p95 per (requested
// model, serving engine) over successful rows in [since, until). The
// unknown_model_id and invalid_model_id buckets are excluded: they pool
// different models. P50 needs 5 samples and P95 needs 20.
func (s *Store) DemandLatencyPercentiles(ctx context.Context, since, until time.Time) ([]storage.DemandLatencyCell, error) {
	groups, err := s.demandLatencyGroups(ctx, since, until, []string{"serving_engine"}, "")
	if err != nil {
		return nil, err
	}
	out := make([]storage.DemandLatencyCell, 0, len(groups))
	for _, g := range groups {
		out = append(out, storage.DemandLatencyCell{RequestedModel: g.model, ServingEngine: g.keys[0], FirstReasoningMs: g.quantities[0], FirstAnswerMs: g.quantities[1], OutputTPSMilliTokens: g.quantities[2]})
	}
	return out, nil
}

// demandServedRowsBand is the SPEC-006-R028 served_rows_band of a row.
const demandServedRowsBand = `CASE WHEN served_rows IS NULL THEN 'unknown' WHEN served_rows = 1 THEN '1' WHEN served_rows <= 4 THEN '2-4' WHEN served_rows <= 8 THEN '5-8' WHEN served_rows <= 16 THEN '9-16' ELSE '17+' END`

// DemandServedPathLatencyPercentiles is DemandLatencyPercentiles per
// (requested model, served path, served rows band) over the rows that carry
// a served path.
func (s *Store) DemandServedPathLatencyPercentiles(ctx context.Context, since, until time.Time) ([]storage.DemandServedPathLatencyCell, error) {
	groups, err := s.demandLatencyGroups(ctx, since, until, []string{"served_path", demandServedRowsBand}, "served_path IS NOT NULL")
	if err != nil {
		return nil, err
	}
	out := make([]storage.DemandServedPathLatencyCell, 0, len(groups))
	for _, g := range groups {
		out = append(out, storage.DemandServedPathLatencyCell{RequestedModel: g.model, ServedPath: g.keys[0], ServedRowsBand: g.keys[1], FirstReasoningMs: g.quantities[0], FirstAnswerMs: g.quantities[1], OutputTPSMilliTokens: g.quantities[2]})
	}
	return out, nil
}

type demandLatencyGroup struct {
	model      string
	keys       []string
	quantities [3]storage.DemandLatencyQuantity
}

// demandLatencyGroups computes the three quantities per requested model and
// the given key expressions. keyExprs and where are fixed SQL, never input.
func (s *Store) demandLatencyGroups(ctx context.Context, since, until time.Time, keyExprs []string, where string) ([]*demandLatencyGroup, error) {
	keyList := strings.Join(keyExprs, ", ")
	keyCols := make([]string, len(keyExprs))
	for i := range keyExprs {
		keyCols[i] = "k" + strconv.Itoa(i)
	}
	selectKeys := make([]string, len(keyExprs))
	for i, expr := range keyExprs {
		selectKeys[i] = expr + " AS " + keyCols[i]
	}
	if where != "" {
		where = " AND " + where
	}
	groups := map[string]*demandLatencyGroup{}
	var order []string
	for i, column := range demandLatencyQuantityColumns {
		rows, err := s.db.QueryContext(ctx, `
			WITH ranked AS (
				SELECT requested_model, `+strings.Join(selectKeys, ", ")+`, `+column+` AS v,
					ROW_NUMBER() OVER (PARTITION BY requested_model, `+keyList+` ORDER BY `+column+`) AS rn,
					COUNT(*) OVER (PARTITION BY requested_model, `+keyList+`) AS n
				FROM demand_events
				WHERE created_at >= ? AND created_at < ?
					AND terminal_result = 'success'
					AND requested_model NOT IN ('unknown_model_id', 'invalid_model_id')
					AND `+column+` IS NOT NULL`+where+`
			)
			SELECT requested_model, `+strings.Join(keyCols, ", ")+`, MAX(n),
				MAX(CASE WHEN rn = (50 * n + 99) / 100 THEN v END),
				MAX(CASE WHEN rn = (95 * n + 99) / 100 THEN v END)
			FROM ranked
			GROUP BY requested_model, `+strings.Join(keyCols, ", "), encodeTime(since.UTC()), encodeTime(until.UTC()))
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var model string
			keys := make([]string, len(keyExprs))
			var n int64
			var p50, p95 sql.NullInt64
			dest := []any{&model}
			for k := range keys {
				dest = append(dest, &keys[k])
			}
			dest = append(dest, &n, &p50, &p95)
			if err := rows.Scan(dest...); err != nil {
				rows.Close()
				return nil, err
			}
			id := model + "\x00" + strings.Join(keys, "\x00")
			group := groups[id]
			if group == nil {
				group = &demandLatencyGroup{model: model, keys: keys}
				groups[id] = group
				order = append(order, id)
			}
			quantity := storage.DemandLatencyQuantity{Samples: n}
			if n >= 5 && p50.Valid {
				v := p50.Int64
				quantity.P50 = &v
			}
			if n >= 20 && p95.Valid {
				v := p95.Int64
				quantity.P95 = &v
			}
			group.quantities[i] = quantity
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return nil, err
		}
		if err := rows.Close(); err != nil {
			return nil, err
		}
	}
	sort.Strings(order)
	out := make([]*demandLatencyGroup, 0, len(order))
	for _, id := range order {
		out = append(out, groups[id])
	}
	return out, nil
}

func (s *Store) DemandRouteSummary(ctx context.Context, query storage.DemandSummaryQuery) ([]storage.DemandRouteSummaryRow, error) {
	clauses := []string{"1=1"}
	args := []any{}
	if !query.Since.IsZero() {
		clauses = append(clauses, "created_at >= ?")
		args = append(args, encodeTime(query.Since.UTC()))
	}
	if !query.Until.IsZero() {
		clauses = append(clauses, "created_at < ?")
		args = append(args, encodeTime(query.Until.UTC()))
	}
	if query.Model != "" {
		clauses = append(clauses, "requested_model = ?")
		args = append(args, query.Model)
	}
	if query.TrafficClass != "" {
		clauses = append(clauses, "traffic_class = ?")
		args = append(args, query.TrafficClass)
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT requested_model, routed_model, traffic_class, terminal_result, failure_reason,
			COUNT(*) AS requests,
			SUM(prompt_tokens) AS prompt_tokens,
			SUM(cached_prompt_tokens) AS cached_prompt_tokens,
			SUM(completion_tokens) AS completion_tokens,
			SUM(reasoning_tokens) AS reasoning_tokens
		FROM demand_events
		WHERE `+strings.Join(clauses, " AND ")+`
		GROUP BY requested_model, routed_model, traffic_class, terminal_result, failure_reason
		ORDER BY requests DESC, requested_model, routed_model, traffic_class, terminal_result, failure_reason`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []storage.DemandRouteSummaryRow
	for rows.Next() {
		var row storage.DemandRouteSummaryRow
		if err := rows.Scan(&row.RequestedModel, &row.RoutedModel, &row.TrafficClass, &row.TerminalResult, &row.FailureReason,
			&row.Requests, &row.PromptTokens, &row.CachedPromptTokens, &row.CompletionTokens, &row.ReasoningTokens); err != nil {
			return nil, err
		}
		out = append(out, row)
	}
	return out, rows.Err()
}

func validDemandTerminalResult(result string) bool {
	switch result {
	case "success", "failure", "cancellation", "timeout":
		return true
	default:
		return false
	}
}

func validDemandModelID(model string) bool {
	model = strings.TrimSpace(model)
	switch model {
	case demandUnknownModelID, demandInvalidModelID:
		return true
	}
	return config.KnownDemandModelID(model)
}

func sanitizeStoredDemandModelID(model string, required bool) string {
	model = strings.TrimSpace(model)
	if model == "" {
		if required {
			return demandInvalidModelID
		}
		return ""
	}
	if !demandModelIDLooksPublic(model) {
		return demandInvalidModelID
	}
	if !validDemandModelID(model) {
		return demandUnknownModelID
	}
	return model
}

func demandModelIDLooksPublic(model string) bool {
	if len(model) > 128 {
		return false
	}
	for _, r := range model {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case r == '.' || r == '-' || r == '_' || r == '/':
		default:
			return false
		}
	}
	return true
}

func validDemandProviderID(providerID string) bool {
	providerID = strings.TrimSpace(providerID)
	if providerID == "" || len(providerID) > 64 {
		return false
	}
	for _, r := range providerID {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case r == '.' || r == '-' || r == '_':
		default:
			return false
		}
	}
	return true
}

func validDemandFailureReason(reason string) bool {
	switch reason {
	case "", "no_provider", "all_providers_busy", "quota_exhausted", "tenant_concurrency_limited",
		"gateway_rejection", "unsupported_context", "unsupported_tools", "trust_routing_rejection",
		"upstream_provider_failure", "buyer_cancelled":
		return true
	default:
		return false
	}
}

func (s *Store) insertUsageEventExec(ctx context.Context, event storage.UsageEvent, idempotent bool) (sql.Result, error) {
	if event.CreatedAt.IsZero() {
		event.CreatedAt = time.Now().UTC()
	}
	if err := normalizeUsageEvent(&event); err != nil {
		return nil, err
	}
	metadataArgs := relayBlindArgs(event.RelayBlind)
	stmt := `
		INSERT INTO usage_events(request_id, account_id, demo_identity, window_date, prompt_tokens, completion_tokens, total_tokens, token_source, outcome, created_at,
			requested_privacy_mode, effective_privacy_outcome, relay_blind_envelope_digest, relay_blind_key_record_digest,
			relay_blind_kid, relay_blind_provider_binding_digest, input_token_upper_bound, max_output_tokens)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
	if idempotent {
		stmt = `
		INSERT OR IGNORE INTO usage_events(request_id, account_id, demo_identity, window_date, prompt_tokens, completion_tokens, total_tokens, token_source, outcome, created_at,
			requested_privacy_mode, effective_privacy_outcome, relay_blind_envelope_digest, relay_blind_key_record_digest,
			relay_blind_kid, relay_blind_provider_binding_digest, input_token_upper_bound, max_output_tokens)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
	}
	return s.db.ExecContext(ctx, stmt,
		event.RequestID, event.AccountID, event.DemoIdentity, event.WindowDate, event.PromptTokens, event.CompletionTokens,
		event.TotalTokens, event.TokenSource, event.Outcome, encodeTime(event.CreatedAt),
		metadataArgs[0], metadataArgs[1], metadataArgs[2], metadataArgs[3], metadataArgs[4], metadataArgs[5], metadataArgs[6], metadataArgs[7])
}

func normalizeUsageEvent(event *storage.UsageEvent) error {
	if event.PromptTokens < 0 || event.CompletionTokens < 0 || event.TotalTokens < 0 {
		return fmt.Errorf("usage tokens must be non-negative")
	}
	if event.PromptTokens > math.MaxInt64-event.CompletionTokens {
		return fmt.Errorf("usage token total overflows int64")
	}
	sum := event.PromptTokens + event.CompletionTokens
	if event.TotalTokens != 0 && event.TotalTokens != sum {
		return fmt.Errorf("usage total_tokens does not match prompt_tokens plus completion_tokens")
	}
	if err := validateRelayBlind(event.RelayBlind); err != nil {
		return err
	}
	event.PromptTokens, event.CompletionTokens = clampRelayBlindTokens(event.PromptTokens, event.CompletionTokens, event.RelayBlind)
	event.TotalTokens = event.PromptTokens + event.CompletionTokens
	return nil
}

func normalizeSettlementTokens(settlement *storage.ReservationSettlement) error {
	if settlement.PromptTokens < 0 || settlement.CompletionTokens < 0 || settlement.TotalTokens < 0 {
		return fmt.Errorf("settlement tokens must be non-negative")
	}
	if settlement.PromptTokens > math.MaxInt64-settlement.CompletionTokens {
		return fmt.Errorf("settlement token total overflows int64")
	}
	sum := settlement.PromptTokens + settlement.CompletionTokens
	if settlement.TotalTokens != 0 && settlement.TotalTokens != sum {
		return fmt.Errorf("settlement total_tokens does not match prompt_tokens plus completion_tokens")
	}
	if err := validateRelayBlind(settlement.RelayBlind); err != nil {
		return err
	}
	settlement.PromptTokens, settlement.CompletionTokens = clampRelayBlindTokens(settlement.PromptTokens, settlement.CompletionTokens, settlement.RelayBlind)
	settlement.TotalTokens = settlement.PromptTokens + settlement.CompletionTokens
	if settlement.MaxTotalTokens > 0 && settlement.TotalTokens > settlement.MaxTotalTokens {
		return fmt.Errorf("settlement total_tokens exceeds request maximum")
	}
	return nil
}

func (s *Store) DailyUsage(ctx context.Context, accountID, windowDate string) (int64, int64, error) {
	return dailyUsageTx(ctx, s.db, accountID, windowDate)
}

func (s *Store) ReapExpiredReservations(ctx context.Context, now time.Time) (int64, error) {
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	n, err := reapExpiredReservationsTx(ctx, tx, now)
	if err != nil {
		return 0, err
	}
	return n, tx.Commit()
}

// ReleaseOrphanedReservations is the gateway's startup sweep (SPEC-006 §7.2,
// v0.9.74). It expires every active quota reservation without a settlement
// hold, and every active concurrency reservation, created in a second before
// bootedAt's second. The gateway is the only writer of both tables (one
// systemd unit per database), so a row from before this process started
// belongs to an exited process whose stream is gone. It must run before the
// listener starts, so this process has admitted nothing yet.
//
// The quota transition is the reaper's ('expired', settled_tokens = 0); only
// the age test differs. Held rows stay with the SPEC-022 reconciler, and rows
// bound to a wallet-session reservation stay with the wallet-session
// recovery, as they do for the reaper. created_at is RFC3339Nano, which only
// sorts lexically to the second, so the comparison is on whole seconds: a
// row from bootedAt's own second is kept for the reaper.
func (s *Store) ReleaseOrphanedReservations(ctx context.Context, bootedAt, now time.Time) (quota, concurrency int64, err error) {
	if bootedAt.IsZero() {
		return 0, 0, fmt.Errorf("bootedAt must be non-zero")
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	cutoff := bootedAt.UTC().Format("2006-01-02T15:04:05")
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return 0, 0, err
	}
	defer tx.Rollback()
	res, err := tx.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'expired', settled_tokens = 0, settled_at = ?
		WHERE status = 'active' AND settlement_hold = 0 AND substr(created_at, 1, 19) < ?
			AND NOT EXISTS (
				SELECT 1
				FROM wallet_session_reservations sr
				WHERE sr.account_id = quota_reservations.account_id
					AND sr.request_id = quota_reservations.request_id
			)`,
		encodeTime(now.UTC()), cutoff)
	if err != nil {
		return 0, 0, err
	}
	if quota, err = res.RowsAffected(); err != nil {
		return 0, 0, err
	}
	res, err = tx.ExecContext(ctx, `
		UPDATE concurrency_reservations
		SET status = 'expired', released_at = ?
		WHERE status = 'active' AND substr(created_at, 1, 19) < ?`,
		encodeTime(now.UTC()), cutoff)
	if err != nil {
		return 0, 0, err
	}
	if concurrency, err = res.RowsAffected(); err != nil {
		return 0, 0, err
	}
	return quota, concurrency, tx.Commit()
}

// DeleteTerminalQuotaReservations removes quota_reservations rows in a
// terminal status (expired / settled / refunded) whose settled_at is
// strictly before `before`. M2-4 / PERF-1 Part B: terminal reservations
// carry no audit value — the usage_events row is the durable record —
// so they're safe to delete past a retention threshold. The caller picks
// `before` (the reaper uses now - 7d).
//
// Only quota_reservations is touched here. concurrency_reservations has
// a `concurrency_reservations_no_delete` BEFORE DELETE trigger that
// forbids deletion; treating that as a Q4-gated decision per the audit's
// PERF-1 / Open Q4 ("append-only-forever: requirement or default?").
func (s *Store) DeleteTerminalQuotaReservations(ctx context.Context, before time.Time) (int64, error) {
	if before.IsZero() {
		return 0, fmt.Errorf("before time must be non-zero")
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	res, err := tx.ExecContext(ctx, `
		DELETE FROM quota_reservations
		WHERE status IN ('expired', 'settled', 'refunded')
		  AND settled_at IS NOT NULL
		  AND settled_at < ?`,
		encodeTime(before))
	if err != nil {
		return 0, err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return 0, err
	}
	return n, tx.Commit()
}

func (s *Store) InsertFeedbackEvent(ctx context.Context, event storage.FeedbackEvent) error {
	if event.CreatedAt.IsZero() {
		event.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO feedback_events(event_id, request_id, account_id, scope, rating, comment, created_at)
		VALUES(?, ?, ?, ?, ?, ?, ?)`,
		event.EventID, event.RequestID, event.AccountID, event.Scope, event.Rating, event.Comment, encodeTime(event.CreatedAt))
	return err
}

func (s *Store) ListFeedbackEventsSince(ctx context.Context, since time.Time) ([]storage.FeedbackSummaryEvent, error) {
	return s.ListFeedbackEventsSinceLimit(ctx, since, 0)
}

func (s *Store) ListFeedbackEventsSinceLimit(ctx context.Context, since time.Time, limit int) ([]storage.FeedbackSummaryEvent, error) {
	limitClause := ""
	args := []any{encodeTime(since)}
	if limit > 0 {
		limitClause = " LIMIT ?"
		args = append(args, limit)
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT event_id, request_id, account_id, scope, rating, comment, created_at
		FROM feedback_events
		WHERE created_at >= ?
		ORDER BY created_at DESC`+limitClause, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var events []storage.FeedbackSummaryEvent
	for rows.Next() {
		var event storage.FeedbackSummaryEvent
		var created string
		if err := rows.Scan(&event.EventID, &event.RequestID, &event.AccountID, &event.Scope, &event.Rating, &event.Comment, &created); err != nil {
			return nil, err
		}
		event.CreatedAt = decodeTime(created)
		events = append(events, event)
	}
	return events, rows.Err()
}

func (s *Store) InsertAuditEvent(ctx context.Context, event storage.AuditEvent) error {
	if event.CreatedAt.IsZero() {
		event.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO audit_events(event_id, request_id, account_id, actor, event_type, payload_json, created_at)
		VALUES(?, ?, ?, ?, ?, ?, ?)`,
		event.EventID, event.RequestID, event.AccountID, event.Actor, event.Type, event.Payload, encodeTime(event.CreatedAt))
	return err
}

func (s *Store) LatestCapacitySignals(ctx context.Context) ([]storage.CapacitySignalEvent, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT c.event_id, c.signal, c.value, c.threshold, c.firing, c.created_at
		FROM capacity_signal_events c
		JOIN (
			SELECT signal, MAX(created_at) AS created_at
			FROM capacity_signal_events
			GROUP BY signal
		) latest ON latest.signal = c.signal AND latest.created_at = c.created_at
		ORDER BY c.signal ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []storage.CapacitySignalEvent
	for rows.Next() {
		var event storage.CapacitySignalEvent
		var firing int
		var created string
		if err := rows.Scan(&event.EventID, &event.Signal, &event.Value, &event.Threshold, &firing, &created); err != nil {
			return nil, err
		}
		event.Firing = firing == 1
		event.CreatedAt = decodeTime(created)
		out = append(out, event)
	}
	return out, rows.Err()
}

// capacityTierDTO is the on-disk JSON shape for capacity_tier runtime_config rows.
// Has the same field names and shape as the old fmt.Sprintf format
// `{"tier":N,"signals":"..."}`, but encoding/json may produce different output
// for characters like <, >, & and correctly handles backslashes, quotes,
// control characters, and Unicode that the old %q verb encoded differently
// (code-review finding CODE-6).
type capacityTierDTO struct {
	Tier    int    `json:"tier"`
	Signals string `json:"signals"`
}

func (s *Store) GetCapacityTier(ctx context.Context) (storage.CapacityTier, error) {
	row := s.db.QueryRowContext(ctx, `SELECT value, updated_at FROM runtime_config WHERE key = 'capacity_tier'`)
	var value string
	var updated string
	if err := row.Scan(&value, &updated); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.CapacityTier{Tier: 0}, nil
		}
		return storage.CapacityTier{}, err
	}
	var dto capacityTierDTO
	if err := json.Unmarshal([]byte(value), &dto); err != nil {
		// Legacy compat: old rows were written by fmt.Sprintf with %q, which
		// produces Go-quoted strings (e.g., \xNN escapes) that json.Unmarshal
		// rejects. Try the old format as a fallback so we can read existing rows.
		var legacyTier int
		var legacySignals string
		if _, scanErr := fmt.Sscanf(value, `{"tier":%d,"signals":%q}`, &legacyTier, &legacySignals); scanErr == nil {
			return storage.CapacityTier{Tier: legacyTier, Signals: legacySignals, UpdatedAt: decodeTime(updated)}, nil
		}
		return storage.CapacityTier{}, fmt.Errorf("decode capacity_tier: %w", err)
	}
	return storage.CapacityTier{Tier: dto.Tier, Signals: dto.Signals, UpdatedAt: decodeTime(updated)}, nil
}

func (s *Store) SetCapacityTier(ctx context.Context, tier storage.CapacityTier) error {
	if tier.UpdatedAt.IsZero() {
		tier.UpdatedAt = time.Now().UTC()
	}
	value, err := json.Marshal(capacityTierDTO{Tier: tier.Tier, Signals: tier.Signals})
	if err != nil {
		return err
	}
	_, err = s.db.ExecContext(ctx, `
		INSERT INTO runtime_config(key, value, updated_at)
		VALUES('capacity_tier', ?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at`,
		string(value), encodeTime(tier.UpdatedAt))
	return err
}

func (s *Store) GetKillSwitch(ctx context.Context) (storage.KillSwitchState, error) {
	row := s.db.QueryRowContext(ctx, `SELECT value, updated_at FROM runtime_config WHERE key = 'kill_switch'`)
	var value string
	var updated string
	if err := row.Scan(&value, &updated); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.KillSwitchState{}, nil
		}
		return storage.KillSwitchState{}, err
	}
	var state storage.KillSwitchState
	if err := json.Unmarshal([]byte(value), &state); err != nil {
		return storage.KillSwitchState{}, err
	}
	state.UpdatedAt = decodeTime(updated)
	return state, nil
}

func (s *Store) SetKillSwitch(ctx context.Context, state storage.KillSwitchState) error {
	if state.UpdatedAt.IsZero() {
		state.UpdatedAt = time.Now().UTC()
	}
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := func() error {
		current, err := getKillSwitchTx(ctx, tx)
		if err != nil {
			return err
		}
		state.Version = current.Version + 1
		return setKillSwitchTx(ctx, tx, state)
	}(); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) CompareAndSwapKillSwitch(ctx context.Context, expectedVersion int64, state storage.KillSwitchState) (bool, error) {
	if state.UpdatedAt.IsZero() {
		state.UpdatedAt = time.Now().UTC()
	}
	applied := false
	tx, err := s.beginImmediate(ctx)
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	if err := func() error {
		current, err := getKillSwitchTx(ctx, tx)
		if err != nil {
			return err
		}
		if current.Version != expectedVersion {
			return nil
		}
		state.Version = current.Version + 1
		if err := setKillSwitchTx(ctx, tx, state); err != nil {
			return err
		}
		applied = true
		return nil
	}(); err != nil {
		return false, err
	}
	if err := tx.Commit(); err != nil {
		return false, err
	}
	return applied, err
}

func getKillSwitchTx(ctx context.Context, tx queryer) (storage.KillSwitchState, error) {
	row := tx.QueryRowContext(ctx, `SELECT value, updated_at FROM runtime_config WHERE key = 'kill_switch'`)
	var value string
	var updated string
	if err := row.Scan(&value, &updated); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.KillSwitchState{}, nil
		}
		return storage.KillSwitchState{}, err
	}
	var state storage.KillSwitchState
	if err := json.Unmarshal([]byte(value), &state); err != nil {
		return storage.KillSwitchState{}, err
	}
	state.UpdatedAt = decodeTime(updated)
	return state, nil
}

func setKillSwitchTx(ctx context.Context, tx execer, state storage.KillSwitchState) error {
	value, err := json.Marshal(struct {
		DemoOnly     bool  `json:"demo_only"`
		AllPublicAPI bool  `json:"all_public_api"`
		Version      int64 `json:"version"`
	}{DemoOnly: state.DemoOnly, AllPublicAPI: state.AllPublicAPI, Version: state.Version})
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO runtime_config(key, value, updated_at)
		VALUES('kill_switch', ?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at`,
		string(value), encodeTime(state.UpdatedAt))
	return err
}

func (s *Store) InsertCapacitySignalEvent(ctx context.Context, event storage.CapacitySignalEvent) error {
	if event.CreatedAt.IsZero() {
		event.CreatedAt = time.Now().UTC()
	}
	firing := 0
	if event.Firing {
		firing = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO capacity_signal_events(event_id, signal, value, threshold, firing, created_at)
		VALUES(?, ?, ?, ?, ?, ?)`,
		event.EventID, event.Signal, event.Value, event.Threshold, firing, encodeTime(event.CreatedAt))
	return err
}

type queryer interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

type execer interface {
	ExecContext(context.Context, string, ...any) (sql.Result, error)
}

func reapExpiredReservationsTx(ctx context.Context, q execer, now time.Time) (int64, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if _, err := refundExpiredWalletSessionClaimsTx(ctx, q, now.UTC()); err != nil {
		return 0, err
	}
	res, err := q.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'expired', settled_tokens = 0, settled_at = ?
		WHERE status = 'active' AND settlement_hold = 0 AND expires_at <= ?
			AND NOT EXISTS (
				SELECT 1
				FROM wallet_session_reservations sr
				JOIN wallet_session_replays r ON r.session_id = sr.session_id AND r.request_id = sr.request_id
				WHERE sr.account_id = quota_reservations.account_id
					AND sr.request_id = quota_reservations.request_id
					AND sr.status = 'active'
					AND r.state IN ('dispatch_armed', 'dispatched')
			)`,
		encodeTime(now), encodeTime(now))
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// dailyUsageTx is the paid daily quota's use and holds. Usage and holds of
// SPEC-050 allowance-funded requests are excluded (SPEC-050-R007).
func dailyUsageTx(ctx context.Context, q queryer, accountID, windowDate string) (int64, int64, error) {
	var used sql.NullInt64
	if err := q.QueryRowContext(ctx, `
		SELECT COALESCE(SUM(total_tokens), 0)
		FROM usage_events
		WHERE account_id = ? AND window_date = ?
		  AND NOT EXISTS (
		      SELECT 1 FROM quota_reservations qr
		       WHERE qr.account_id = usage_events.account_id
		         AND qr.request_id = usage_events.request_id
		         AND qr.funding_source = 'allowance')`, accountID, windowDate).Scan(&used); err != nil {
		return 0, 0, err
	}
	var reserved sql.NullInt64
	if err := q.QueryRowContext(ctx, `
		SELECT COALESCE(SUM(reserved_tokens), 0)
		FROM quota_reservations
		WHERE account_id = ? AND window_date = ? AND status = 'active' AND funding_source = 'quota'`, accountID, windowDate).Scan(&reserved); err != nil {
		return 0, 0, err
	}
	return used.Int64, reserved.Int64, nil
}

type rowScanner interface {
	Scan(dest ...any) error
}

func scanWalletSession(row rowScanner) (storage.WalletSession, error) {
	var session storage.WalletSession
	var expiresAt, createdAt, revokedAt string
	if err := row.Scan(
		&session.SessionID, &session.AccountID, &session.WalletNamespace, &session.WalletFingerprint,
		&session.Status, &expiresAt, &session.TotalTokenCap, &session.PerRequestTokenCap,
		&session.ModelAllowlistJSON, &session.BearerHash, &session.BearerKeyID,
		&session.VerificationPublicKey, &session.SessionPublicKey, &createdAt, &revokedAt,
		&session.RevokedBy, &session.RevokedReason,
	); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.WalletSession{}, storage.ErrNotFound
		}
		return storage.WalletSession{}, err
	}
	session.ExpiresAt = decodeTime(expiresAt)
	session.CreatedAt = decodeTime(createdAt)
	session.RevokedAt = decodeTime(revokedAt)
	return session, nil
}

func walletChallengeByNonceTx(ctx context.Context, tx *immediateTx, nonceHash []byte) (storage.WalletSessionChallenge, error) {
	var challenge storage.WalletSessionChallenge
	var requestedExpiresAt, createdAt, expiresAt, consumedAt string
	if err := tx.QueryRowContext(ctx, `
		SELECT nonce_hash, account_id, wallet_namespace, wallet_fingerprint, purpose, audience,
			requested_expires_at, per_request_token_cap, total_token_cap, model_allowlist_json,
			session_public_key, created_at, expires_at, consumed_at, consumed_session_id
		FROM wallet_session_challenges
		WHERE nonce_hash = ?`, nonceHash).Scan(
		&challenge.NonceHash, &challenge.AccountID, &challenge.WalletNamespace, &challenge.WalletFingerprint,
		&challenge.Purpose, &challenge.Audience, &requestedExpiresAt, &challenge.PerRequestTokenCap,
		&challenge.TotalTokenCap, &challenge.ModelAllowlistJSON, &challenge.SessionPublicKey,
		&createdAt, &expiresAt, &consumedAt, &challenge.ConsumedSessionID,
	); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.WalletSessionChallenge{}, storage.ErrNotFound
		}
		return storage.WalletSessionChallenge{}, err
	}
	challenge.RequestedExpiresAt = decodeTime(requestedExpiresAt)
	challenge.CreatedAt = decodeTime(createdAt)
	challenge.ExpiresAt = decodeTime(expiresAt)
	challenge.ConsumedAt = decodeTime(consumedAt)
	return challenge, nil
}

func activeWalletSessionCountTx(ctx context.Context, tx *immediateTx, predicate string, now time.Time, args ...any) (int, error) {
	query := `SELECT COUNT(*) FROM wallet_sessions WHERE status = 'active' AND expires_at > ? AND ` + predicate
	allArgs := append([]any{encodeTime(now.UTC())}, args...)
	var count int
	if err := tx.QueryRowContext(ctx, query, allArgs...).Scan(&count); err != nil {
		return 0, err
	}
	return count, nil
}

func activeWalletSessionTx(ctx context.Context, tx *immediateTx, accountID, sessionID string, now time.Time) (storage.WalletSession, string, error) {
	var accountStatus string
	row := tx.QueryRowContext(ctx, `
		SELECT ws.session_id, ws.account_id, ws.wallet_namespace, ws.wallet_fingerprint, ws.status, ws.expires_at,
			ws.total_token_cap, ws.per_request_token_cap, ws.model_allowlist_json, ws.bearer_hash, ws.bearer_key_id,
			ws.verification_public_key, ws.session_public_key, ws.created_at, ws.revoked_at, ws.revoked_by, ws.revoked_reason,
			a.status
		FROM wallet_sessions ws
		JOIN accounts a ON a.account_id = ws.account_id
		WHERE ws.account_id = ? AND ws.session_id = ?`,
		accountID, sessionID)
	var session storage.WalletSession
	var expiresAt, createdAt, revokedAt string
	if err := row.Scan(
		&session.SessionID, &session.AccountID, &session.WalletNamespace, &session.WalletFingerprint,
		&session.Status, &expiresAt, &session.TotalTokenCap, &session.PerRequestTokenCap,
		&session.ModelAllowlistJSON, &session.BearerHash, &session.BearerKeyID,
		&session.VerificationPublicKey, &session.SessionPublicKey, &createdAt, &revokedAt,
		&session.RevokedBy, &session.RevokedReason, &accountStatus,
	); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.WalletSession{}, "", storage.ErrNotFound
		}
		return storage.WalletSession{}, "", err
	}
	session.ExpiresAt = decodeTime(expiresAt)
	session.CreatedAt = decodeTime(createdAt)
	session.RevokedAt = decodeTime(revokedAt)
	if session.Status != "active" || accountStatus != "active" || !now.Before(session.ExpiresAt) {
		return storage.WalletSession{}, accountStatus, storage.ErrWalletSessionInactive
	}
	return session, accountStatus, nil
}

func walletSessionAllowsModel(allowlistJSON, modelID string) bool {
	var models []string
	if err := json.Unmarshal([]byte(allowlistJSON), &models); err != nil {
		return false
	}
	for _, model := range models {
		if model == modelID {
			return true
		}
	}
	return false
}

const (
	walletReplayBodyHashDomain = "macprovider/content-hash/wallet-replay-body/v1"
	accountContentHashKeyLen   = 32
	contentHashMasterKeyEnv    = "MACPROVIDER_CONTENT_HASH_MASTER_KEY"
	minContentHashMasterKeyLen = 16
)

var walletReplayBodyHashPrefix = []byte("hmacv1:")

func parseContentHashMasterKey(raw string) ([]byte, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, nil
	}
	if len(raw)%2 == 0 {
		if decoded, err := hex.DecodeString(raw); err == nil && len(decoded) >= minContentHashMasterKeyLen {
			return decoded, nil
		}
	}
	if len(raw) < minContentHashMasterKeyLen {
		return nil, fmt.Errorf("%s must be at least %d bytes", contentHashMasterKeyEnv, minContentHashMasterKeyLen)
	}
	return []byte(raw), nil
}

func deriveEffectiveContentHashKey(dbKeyBytes []byte) ([]byte, error) {
	masterKey, err := parseContentHashMasterKey(os.Getenv(contentHashMasterKeyEnv))
	if err != nil {
		return nil, err
	}
	if len(masterKey) == 0 {
		out := make([]byte, len(dbKeyBytes))
		copy(out, dbKeyBytes)
		return out, nil
	}
	mac := hmac.New(sha256.New, masterKey)
	mac.Write(dbKeyBytes)
	return mac.Sum(nil), nil
}

func getOrCreateAccountContentHashKeyTx(ctx context.Context, tx *immediateTx, accountID string, now time.Time) ([]byte, error) {
	if strings.TrimSpace(accountID) == "" {
		return nil, fmt.Errorf("account_id is required for account content hash key")
	}
	var key []byte
	err := tx.QueryRowContext(ctx, `SELECT key_bytes FROM account_content_hash_keys WHERE account_id = ?`, accountID).Scan(&key)
	if err == nil && len(key) == accountContentHashKeyLen {
		return deriveEffectiveContentHashKey(key)
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}
	newKey := make([]byte, accountContentHashKeyLen)
	if _, err := rand.Read(newKey); err != nil {
		return nil, fmt.Errorf("generate account content hash key: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT OR IGNORE INTO account_content_hash_keys(account_id, key_bytes, created_at)
		VALUES(?, ?, ?)`, accountID, newKey, encodeTime(now.UTC())); err != nil {
		return nil, err
	}
	if err := tx.QueryRowContext(ctx, `SELECT key_bytes FROM account_content_hash_keys WHERE account_id = ?`, accountID).Scan(&key); err != nil {
		return nil, err
	}
	if len(key) != accountContentHashKeyLen {
		return nil, fmt.Errorf("invalid account content hash key length %d", len(key))
	}
	return deriveEffectiveContentHashKey(key)
}

func keyWalletReplayBodyHashTx(ctx context.Context, tx *immediateTx, accountID string, rawBodyHash []byte, now time.Time) ([]byte, error) {
	if len(rawBodyHash) == 0 {
		return []byte{}, nil
	}
	key, err := getOrCreateAccountContentHashKeyTx(ctx, tx, accountID, now)
	if err != nil {
		return nil, err
	}
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(walletReplayBodyHashDomain))
	mac.Write([]byte{0})
	mac.Write(rawBodyHash)
	out := make([]byte, 0, len(walletReplayBodyHashPrefix)+sha256.Size)
	out = append(out, walletReplayBodyHashPrefix...)
	out = mac.Sum(out)
	return out, nil
}

func insertWalletReplayTx(ctx context.Context, tx *immediateTx, replay storage.WalletSessionReplayMaterial, state string, now time.Time) error {
	if existing, matched, err := walletReplayMaterialMatchTx(ctx, tx, replay, now); err != nil {
		return err
	} else if existing {
		if matched {
			return storage.ErrWalletSessionReplayDuplicate
		}
		return storage.ErrWalletSessionReplayMismatch
	}
	// SPEC-040 v0.1.11 / SPEC-049-R011: never persist unsalted SHA-256 of
	// request bodies in durable replay rows; store per-account keyed HMAC.
	storedBodyHash, err := keyWalletReplayBodyHashTx(ctx, tx, replay.AccountID, replay.RawBodyHash, now)
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO wallet_session_replays(
			session_id, account_id, request_id, method, canonical_route, semantic_headers_hash, raw_body_hash,
			body_bytes, metadata_client_ip, state, created_at, updated_at)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		replay.SessionID, replay.AccountID, replay.RequestID, replay.Method, replay.CanonicalRoute, replay.SemanticHeadersHash,
		storedBodyHash, replay.BodyBytes, replay.MetadataClientIP, state, encodeTime(now.UTC()), encodeTime(now.UTC()))
	if isUniqueConstraintError(err) {
		return storage.ErrWalletSessionReplayDuplicate
	}
	return err
}

func walletMetadataReplayRateLimitedTx(ctx context.Context, tx *immediateTx, accountID, sessionID, metadataClientIP string, windowStart time.Time, limit int) (bool, error) {
	if limit <= 0 {
		return false, nil
	}
	cutoff := encodeTime(windowStart.UTC())
	checks := []struct {
		column string
		value  string
	}{
		{column: "session_id", value: sessionID},
		{column: "account_id", value: accountID},
		{column: "metadata_client_ip", value: metadataClientIP},
	}
	for _, check := range checks {
		var count int
		if err := tx.QueryRowContext(ctx, `
			SELECT COUNT(*) FROM wallet_session_replays
			WHERE state = 'metadata_only' AND `+check.column+` = ? AND created_at >= ?`,
			check.value, cutoff).Scan(&count); err != nil {
			return false, err
		}
		if count >= limit {
			return true, nil
		}
	}
	return false, nil
}

func walletReplayMaterialMatchTx(ctx context.Context, tx *immediateTx, replay storage.WalletSessionReplayMaterial, now time.Time) (bool, bool, error) {
	var method, route, metadataClientIP string
	var semanticHash, rawBodyHash []byte
	var bodyBytes int64
	err := tx.QueryRowContext(ctx, `
		SELECT method, canonical_route, semantic_headers_hash, raw_body_hash, body_bytes, metadata_client_ip
		FROM wallet_session_replays
		WHERE session_id = ? AND request_id = ?`,
		replay.SessionID, replay.RequestID).Scan(&method, &route, &semanticHash, &rawBodyHash, &bodyBytes, &metadataClientIP)
	if errors.Is(err, sql.ErrNoRows) {
		return false, false, nil
	}
	if err != nil {
		return false, false, err
	}
	expectedBodyHash, err := keyWalletReplayBodyHashTx(ctx, tx, replay.AccountID, replay.RawBodyHash, now)
	if err != nil {
		return false, false, err
	}
	baseMatched := method == replay.Method && route == replay.CanonicalRoute &&
		hmac.Equal(semanticHash, replay.SemanticHeadersHash) &&
		bodyBytes == replay.BodyBytes && metadataClientIP == replay.MetadataClientIP
	var bodyMatched bool
	upgradeLegacy := false
	switch {
	case len(rawBodyHash) == 0 && len(expectedBodyHash) == 0:
		bodyMatched = true
	case bytes.HasPrefix(rawBodyHash, walletReplayBodyHashPrefix):
		bodyMatched = hmac.Equal(rawBodyHash, expectedBodyHash)
	default:
		// Legacy pre-migration row with unsalted 32-byte SHA-256: verify
		// constant-time against raw digest and upgrade in place on full match.
		bodyMatched = len(replay.RawBodyHash) > 0 && hmac.Equal(rawBodyHash, replay.RawBodyHash)
		upgradeLegacy = true
	}
	matched := baseMatched && bodyMatched
	if matched && upgradeLegacy {
		if _, err := tx.ExecContext(ctx, `
			UPDATE wallet_session_replays
			   SET raw_body_hash = ?, updated_at = ?
			 WHERE session_id = ? AND request_id = ?`,
			expectedBodyHash, encodeTime(now.UTC()), replay.SessionID, replay.RequestID); err != nil {
			return false, false, err
		}
	}
	return true, matched, nil
}

func walletSessionExposureTx(ctx context.Context, tx *immediateTx, sessionID string) (used int64, reserved int64, err error) {
	var usedNull, reservedNull sql.NullInt64
	if err := tx.QueryRowContext(ctx, `
		SELECT COALESCE(SUM(settled_tokens), 0)
		FROM wallet_session_reservations
		WHERE session_id = ? AND status = 'settled'`, sessionID).Scan(&usedNull); err != nil {
		return 0, 0, err
	}
	if err := tx.QueryRowContext(ctx, `
		SELECT COALESCE(SUM(reserved_tokens), 0)
		FROM wallet_session_reservations
		WHERE session_id = ? AND status IN ('active', 'held', 'quarantined', 'stale_held')`, sessionID).Scan(&reservedNull); err != nil {
		return 0, 0, err
	}
	return usedNull.Int64, reservedNull.Int64, nil
}

func walletReplayCapacityTx(ctx context.Context, tx *immediateTx, sessionID string) (rows int, bytes int64, err error) {
	var bytesNull sql.NullInt64
	if err := tx.QueryRowContext(ctx, `
		SELECT COUNT(*), COALESCE(SUM(body_bytes), 0)
		FROM wallet_session_replays
		WHERE session_id = ?`, sessionID).Scan(&rows, &bytesNull); err != nil {
		return 0, 0, err
	}
	return rows, bytesNull.Int64, nil
}

func refundClaimedWalletAdmissionsTx(ctx context.Context, tx *immediateTx, accountID, sessionID string, when time.Time) error {
	rows, err := tx.QueryContext(ctx, `
		SELECT request_id FROM wallet_session_replays
		WHERE session_id = ? AND state = 'claimed'`, sessionID)
	if err != nil {
		return err
	}
	defer rows.Close()
	var requestIDs []string
	for rows.Next() {
		var requestID string
		if err := rows.Scan(&requestID); err != nil {
			return err
		}
		requestIDs = append(requestIDs, requestID)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for _, requestID := range requestIDs {
		if err := transitionWalletSessionReservationTx(ctx, tx, accountID, sessionID, requestID, "refunded", "refunded", when); err != nil && !errors.Is(err, storage.ErrReservationNotFound) {
			return err
		}
	}
	return nil
}

func refundStaleWalletSessionClaimsTx(ctx context.Context, q execer, before, refundedAt time.Time) (int64, error) {
	whenText := encodeTime(refundedAt.UTC())
	res, err := q.ExecContext(ctx, `
		UPDATE wallet_session_reservations
		SET status = 'refunded', settled_tokens = 0, settled_at = ?
		WHERE status = 'active'
			AND EXISTS (
				SELECT 1
				FROM wallet_session_replays r
				WHERE r.session_id = wallet_session_reservations.session_id
					AND r.request_id = wallet_session_reservations.request_id
					AND r.state = 'claimed'
					AND r.updated_at < ?
			)`,
		whenText, encodeTime(before.UTC()))
	if err != nil {
		return 0, err
	}
	refunded, err := res.RowsAffected()
	if err != nil {
		return 0, err
	}
	if refunded == 0 {
		return 0, nil
	}
	if _, err := q.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'refunded', settled_tokens = 0, settled_at = ?, settlement_hold = 0
		WHERE status = 'active'
			AND EXISTS (
				SELECT 1
				FROM wallet_session_reservations sr
				JOIN wallet_session_replays r ON r.session_id = sr.session_id AND r.request_id = sr.request_id
				WHERE sr.account_id = quota_reservations.account_id
					AND sr.request_id = quota_reservations.request_id
					AND sr.status = 'refunded'
					AND sr.settled_at = ?
					AND r.state = 'claimed'
					AND r.updated_at < ?
			)`,
		whenText, whenText, encodeTime(before.UTC())); err != nil {
		return 0, err
	}
	if _, err := q.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET state = 'refunded', terminal_state = 'refunded', updated_at = ?
		WHERE state = 'claimed'
			AND updated_at < ?
			AND EXISTS (
				SELECT 1
				FROM wallet_session_reservations sr
				WHERE sr.session_id = wallet_session_replays.session_id
					AND sr.request_id = wallet_session_replays.request_id
					AND sr.status = 'refunded'
					AND sr.settled_at = ?
			)`,
		whenText, encodeTime(before.UTC()), whenText); err != nil {
		return 0, err
	}
	return refunded, nil
}

func refundExpiredWalletSessionClaimsTx(ctx context.Context, q execer, now time.Time) (int64, error) {
	whenText := encodeTime(now.UTC())
	res, err := q.ExecContext(ctx, `
		UPDATE wallet_session_reservations
		SET status = 'refunded', settled_tokens = 0, settled_at = ?
		WHERE status = 'active'
			AND EXISTS (
				SELECT 1
				FROM wallet_session_replays r
				JOIN quota_reservations qr ON qr.account_id = wallet_session_reservations.account_id
					AND qr.request_id = wallet_session_reservations.request_id
				WHERE r.session_id = wallet_session_reservations.session_id
					AND r.request_id = wallet_session_reservations.request_id
					AND r.state = 'claimed'
					AND qr.status = 'active'
					AND qr.expires_at <= ?
			)`,
		whenText, whenText)
	if err != nil {
		return 0, err
	}
	refunded, err := res.RowsAffected()
	if err != nil {
		return 0, err
	}
	if refunded == 0 {
		return 0, nil
	}
	if _, err := q.ExecContext(ctx, `
		UPDATE quota_reservations
		SET status = 'refunded', settled_tokens = 0, settled_at = ?, settlement_hold = 0
		WHERE status = 'active'
			AND expires_at <= ?
			AND EXISTS (
				SELECT 1
				FROM wallet_session_reservations sr
				JOIN wallet_session_replays r ON r.session_id = sr.session_id AND r.request_id = sr.request_id
				WHERE sr.account_id = quota_reservations.account_id
					AND sr.request_id = quota_reservations.request_id
					AND sr.status = 'refunded'
					AND sr.settled_at = ?
					AND r.state = 'claimed'
			)`,
		whenText, whenText, whenText); err != nil {
		return 0, err
	}
	if _, err := q.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET state = 'refunded', terminal_state = 'refunded', updated_at = ?
		WHERE state = 'claimed'
			AND EXISTS (
				SELECT 1
				FROM wallet_session_reservations sr
				WHERE sr.session_id = wallet_session_replays.session_id
					AND sr.request_id = wallet_session_replays.request_id
					AND sr.status = 'refunded'
					AND sr.settled_at = ?
			)`,
		whenText, whenText); err != nil {
		return 0, err
	}
	return refunded, nil
}

func transitionWalletSessionReservationTx(ctx context.Context, tx *immediateTx, accountID, sessionID, requestID, status, replayState string, when time.Time) error {
	whenText := encodeTime(when.UTC())
	quotaStatus := "refunded"
	settlementHold := 0
	if status == "held" || status == "quarantined" {
		quotaStatus = "active"
		settlementHold = 1
	} else if status == "stale_held" {
		quotaStatus = "stale_held"
		settlementHold = 1
	}
	var exists int
	if err := tx.QueryRowContext(ctx, `
		SELECT 1
		FROM wallet_session_reservations sr
		JOIN quota_reservations qr ON qr.account_id = sr.account_id AND qr.request_id = sr.request_id
		WHERE sr.account_id = ?
			AND sr.session_id = ?
			AND sr.request_id = ?
			AND sr.status IN ('active', 'held', 'quarantined')
			AND qr.status = 'active'`,
		accountID, sessionID, requestID).Scan(&exists); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return storage.ErrReservationNotFound
		}
		return err
	}
	res, err := tx.ExecContext(ctx, `
		UPDATE wallet_session_reservations
		SET status = ?, settled_tokens = 0, settled_at = ?
		WHERE account_id = ? AND session_id = ? AND request_id = ? AND status IN ('active', 'held', 'quarantined')`,
		status, whenText, accountID, sessionID, requestID)
	if err != nil {
		return err
	}
	rows, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return fmt.Errorf("wallet session reservation transition affected %d wallet rows", rows)
	}
	var resQuota sql.Result
	if quotaStatus == "active" {
		resQuota, err = tx.ExecContext(ctx, `
			UPDATE quota_reservations
			SET settlement_hold = ?
			WHERE account_id = ? AND request_id = ? AND status = 'active'`,
			settlementHold, accountID, requestID)
	} else {
		resQuota, err = tx.ExecContext(ctx, `
			UPDATE quota_reservations
			SET status = ?, settled_tokens = 0, settled_at = ?, settlement_hold = ?
			WHERE account_id = ? AND request_id = ? AND status = 'active'`,
			quotaStatus, whenText, settlementHold, accountID, requestID)
	}
	if err != nil {
		return err
	}
	quotaRows, err := resQuota.RowsAffected()
	if err != nil {
		return err
	}
	if quotaRows != 1 {
		return fmt.Errorf("wallet session reservation transition affected %d quota rows", quotaRows)
	}
	_, err = tx.ExecContext(ctx, `
		UPDATE wallet_session_replays
		SET state = ?, terminal_state = ?, updated_at = ?
		WHERE session_id = ? AND request_id = ?`,
		replayState, replayState, whenText, sessionID, requestID)
	return err
}

type walletUsageCursor struct {
	CreatedAt string `json:"created_at"`
	RequestID string `json:"request_id"`
}

func encodeWalletUsageCursor(createdAt time.Time, requestID string) string {
	raw, _ := json.Marshal(walletUsageCursor{CreatedAt: encodeTime(createdAt.UTC()), RequestID: requestID})
	return base64.RawURLEncoding.EncodeToString(raw)
}

func decodeWalletUsageCursor(cursor string) (string, string, error) {
	if strings.TrimSpace(cursor) == "" {
		return "", "", nil
	}
	raw, err := base64.RawURLEncoding.DecodeString(cursor)
	if err != nil {
		return "", "", storage.ErrBadCursor
	}
	var decoded walletUsageCursor
	if err := json.Unmarshal(raw, &decoded); err != nil || decoded.CreatedAt == "" || decoded.RequestID == "" {
		return "", "", storage.ErrBadCursor
	}
	return decoded.CreatedAt, decoded.RequestID, nil
}

func walletUsageReconciliationStatus(status string, hasUsage bool) string {
	switch {
	case status == "settled" && hasUsage:
		return "matched"
	case status == "settled":
		return "settled_missing_usage_event"
	case hasUsage:
		return "usage_event_present"
	case status == "active":
		return "pending"
	case status == "held" || status == "quarantined" || status == "stale_held":
		return status
	default:
		return "reservation_" + status
	}
}

func bytesEqual(a, b []byte) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

type immediateTx struct {
	ctx  context.Context
	conn *sql.Conn
	done bool
}

func (tx *immediateTx) ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error) {
	return tx.conn.ExecContext(ctx, query, args...)
}

func (tx *immediateTx) QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row {
	return tx.conn.QueryRowContext(ctx, query, args...)
}

func (tx *immediateTx) QueryContext(ctx context.Context, query string, args ...any) (*sql.Rows, error) {
	return tx.conn.QueryContext(ctx, query, args...)
}

// immediateTxTerminalTimeout bounds each terminal COMMIT/ROLLBACK statement.
const immediateTxTerminalTimeout = 5 * time.Second

// execTerminal runs a single terminal statement (COMMIT or ROLLBACK) on its own
// fresh, uncancellable context. It is deliberately NOT derived from tx.ctx (the
// request/reconcile context): under an already-cancelled tx.ctx the statement
// would fail without ending the SQLite transaction, and conn.Close() would then
// return a connection with an OPEN transaction to the MaxOpenConns=1 pool —
// poisoning every later writer with "cannot start a transaction within a
// transaction" until restart (the 2026-08-07 gateway quota-reservation outage).
// Each call gets its OWN context so a COMMIT that consumed its whole deadline on
// a lock cannot hand an already-expired context to the compensating ROLLBACK.
func execTerminal(conn *sql.Conn, stmt string) error {
	ctx, cancel := context.WithTimeout(context.Background(), immediateTxTerminalTimeout)
	defer cancel()
	_, err := conn.ExecContext(ctx, stmt)
	return err
}

// discardConn destroys the underlying driver connection so the pool opens a
// fresh one next time instead of reusing this one. Returning driver.ErrBadConn
// from Raw marks the driver connection bad; database/sql then drops it rather
// than returning it to the MaxOpenConns=1 pool. Used only when a transaction
// could not be cleanly terminated, so a connection that may still hold an open
// transaction is never handed to the next borrower.
func discardConn(conn *sql.Conn) {
	_ = conn.Raw(func(any) error { return driver.ErrBadConn })
	_ = conn.Close()
}

func (tx *immediateTx) Commit() error {
	if tx.done {
		return nil
	}
	tx.done = true
	err := execTerminal(tx.conn, "COMMIT")
	if err != nil {
		// COMMIT failed, so the transaction may still be open. Roll it back on
		// a FRESH context (execTerminal), so a COMMIT that exhausted its own
		// deadline cannot leave ROLLBACK unable to run.
		if rbErr := execTerminal(tx.conn, "ROLLBACK"); rbErr != nil {
			// Neither COMMIT nor ROLLBACK could end the transaction; the
			// connection may still be mid-transaction. Discard it rather than
			// return a poisoned connection to the pool.
			discardConn(tx.conn)
			return err
		}
	}
	closeErr := tx.conn.Close()
	if err != nil {
		return err
	}
	return closeErr
}

func (tx *immediateTx) Rollback() {
	if tx.done {
		return
	}
	tx.done = true
	if err := execTerminal(tx.conn, "ROLLBACK"); err != nil {
		// ROLLBACK could not end the transaction; do not return a possibly
		// mid-transaction connection to the pool.
		discardConn(tx.conn)
		return
	}
	_ = tx.conn.Close()
}

func (s *Store) beginImmediate(ctx context.Context) (*immediateTx, error) {
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return nil, err
	}
	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		// Discard rather than return the connection to the pool: defends
		// against a driver/runtime race where BEGIN IMMEDIATE started the
		// transaction before reporting a cancellation, which a plain Close
		// would hand back to the next borrower mid-transaction.
		discardConn(conn)
		return nil, err
	}
	return &immediateTx{ctx: ctx, conn: conn}, nil
}

func rollback(tx *sql.Tx) {
	_ = tx.Rollback()
}

func encodeTime(t time.Time) string {
	return t.UTC().Format(time.RFC3339Nano)
}

func decodeTime(s string) time.Time {
	t, _ := time.Parse(time.RFC3339Nano, s)
	return t
}

func nonEmpty(v, fallback string) string {
	if v == "" {
		return fallback
	}
	return v
}

func max64(a, b int64) int64 {
	if a > b {
		return a
	}
	return b
}

func resetUnix(windowDate string) int64 {
	t, err := time.Parse("2006-01-02", windowDate)
	if err != nil {
		return 0
	}
	return t.Add(24 * time.Hour).Unix()
}
