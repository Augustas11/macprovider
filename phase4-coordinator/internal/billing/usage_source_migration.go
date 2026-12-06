package billing

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
)

// SPEC-022-R012.6a migration: widen the settlement_attempt_outputs.usage_source
// CHECK to the R-12.2 vocabulary without rewriting any existing row.
const (
	usageSourceCheckV01 = "CHECK(usage_source IN ('coordinator_observed','byte_estimated'))"
	usageSourceCheckV02 = "CHECK(usage_source IN ('coordinator_observed','byte_estimated','pool_operator_attested'))"
)

// ensureSettlementAttemptOutputUsageSourceVocabulary edits only the stored
// table definition (the SQLite writable_schema procedure for a constraint
// change that does not alter the on-disk row format). Every existing value
// already satisfies the wider CHECK, no row is read or written, and the
// schema cookie is bumped so every open connection reloads the definition.
// A database created at this version already carries the wide CHECK.
func (s *Store) ensureSettlementAttemptOutputUsageSourceVocabulary(ctx context.Context) error {
	if err := s.requireBillingCompatFloor(ctx); err != nil {
		return err
	}
	if err := s.widenSettlementAttemptOutputUsageSourceCheck(ctx); err != nil {
		return err
	}
	// Contract 2 only: contract 3 is recorded with the relay-blind outcome
	// widening it describes (ensureRelayBlindSettlementOutcomeVocabulary), so
	// a failed relay-blind migration leaves a contract-2 rollback target.
	return s.recordBillingCompatFloorAt(ctx, billingCompatContractPoolOperatorAttested)
}

// billingCompatContract is the billing read contract this binary implements.
// 2 = SPEC-022 v0.2.0: settlement_attempt_outputs may hold
// pool_operator_attested rows that only a v0.2.0-aware verifier, finality,
// and report path may read. A coordinator refuses to open a database whose
// recorded floor is above its own contract, so a later rollback onto a binary
// that cannot read the newer rows fails closed at startup. Binaries that
// predate this floor cannot read it; SPEC-022-R012 (R-12.8) gates a
// downgrade to them with `coordinator pool-rollback-preflight`.
// 3 = SPEC-022 v0.3.0 (R-14.8): settlement_receipt_verdicts may hold
// relay_blind_settled rows with the relay-blind-settlement-v1 profile. A
// binary that cannot read them is not a rollback target; roll forward.
// 4 = SPEC-022 v0.4.0 (R-15.9): settled-evidence retention may delete
// evidence; archived credits are payable only through the archived-credit
// tombstones, which a contract-3 binary does not read. Recorded at open,
// before any retention run, and again in every deletion transaction.
// 5 = SPEC-022 v0.4.5 (R-15.9): retention may tombstone a credit before it
// settles; weekly settlement and nightly reconcile then read the tombstone
// instead of the evidence, which a contract-4 binary does not. Recorded in
// the deletion transaction that first tombstones an unsettled credit.
// 6 = SPEC-022 v0.4.6 (R-15.9, R-15.11): settled ledger detail rows may be
// replaced by ledger_settled_rollups aggregates, which a contract-5 binary
// does not add to payable totals or payout revalidation. Recorded in the
// first rollup transaction.
// 7 = SPEC-022 v0.4.9 (R-16): compute-integrity earnings holds withhold
// credits from the payable view and settlement, which a contract-6 binary
// would pay. Recorded in the transaction that writes the first hold, so a
// rollback stays possible until a hold exists and fails closed after.
// 8 = SPEC-005 v0.6.33 (D1c): isolated routed billing holds and charges share
// prepaid and stake-allowance availability checks. Recorded in the transaction
// that inserts the first routed hold, so rollback stays possible until one exists.
const billingCompatContract = billingCompatContractRoutedBilling

// billingCompatContractRoutedBilling is contract 8 (SPEC-005 §2.1d, v0.6.33).
const billingCompatContractRoutedBilling = 8

// billingCompatContractEarlyArchive is contract 5 (SPEC-022 R-15.9, v0.4.5).
const billingCompatContractEarlyArchive = 5

// billingCompatContractLedgerRollup is contract 6 (SPEC-022 R-15.11, v0.4.6).
const billingCompatContractLedgerRollup = 6

// billingCompatContractComputeIntegrityHold is contract 7, the floor the
// first SPEC-022 R-16 hold records (v0.4.9).
const billingCompatContractComputeIntegrityHold = 7

// billingCompatContractRelayBlind is contract 3, the floor the relay-blind
// outcome widening records.
const billingCompatContractRelayBlind = 3

// billingCompatContractEvidenceRetention is contract 4, the evidence
// retention floor (SPEC-022 R-15.9).
const billingCompatContractEvidenceRetention = 4

// billingCompatContractPoolOperatorAttested is contract 2, the floor the
// R-12.6a usage-source widening records.
const billingCompatContractPoolOperatorAttested = 2

// ErrBillingCompatFloor means the database was written under a newer billing
// contract than this binary implements.
var ErrBillingCompatFloor = errors.New("billing: database requires a newer coordinator billing contract")

func (s *Store) requireBillingCompatFloor(ctx context.Context) error {
	if _, err := s.db.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS billing_compat_floor (
    id INTEGER PRIMARY KEY CHECK(id = 1),
    contract INTEGER NOT NULL CHECK(contract > 0),
    recorded_at_utc TEXT NOT NULL
)`); err != nil {
		return err
	}
	var floor int64
	err := s.db.QueryRowContext(ctx, `SELECT contract FROM billing_compat_floor WHERE id = 1`).Scan(&floor)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if floor > billingCompatContract {
		return fmt.Errorf("%w: floor %d > contract %d; roll forward instead", ErrBillingCompatFloor, floor, billingCompatContract)
	}
	return nil
}

// recordBillingCompatFloorAt raises the recorded floor to contract; it never
// lowers it.
func (s *Store) recordBillingCompatFloorAt(ctx context.Context, contract int64) error {
	return recordBillingCompatFloorExec(ctx, s.db, contract)
}

func recordBillingCompatFloorExec(ctx context.Context, db interface {
	ExecContext(context.Context, string, ...any) (sql.Result, error)
}, contract int64) error {
	_, err := db.ExecContext(ctx, `
INSERT INTO billing_compat_floor (id, contract, recorded_at_utc) VALUES (1, ?, ?)
ON CONFLICT(id) DO UPDATE SET contract = excluded.contract, recorded_at_utc = excluded.recorded_at_utc
 WHERE excluded.contract > billing_compat_floor.contract`,
		contract, time.Now().UTC().Format(time.RFC3339Nano))
	return err
}

func (s *Store) widenSettlementAttemptOutputUsageSourceCheck(ctx context.Context) error {
	var definition string
	if err := s.db.QueryRowContext(ctx, `SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'settlement_attempt_outputs'`).Scan(&definition); err != nil {
		return err
	}
	if strings.Contains(definition, usageSourceCheckV02) {
		return nil
	}
	if strings.Count(definition, usageSourceCheckV01) != 1 {
		return fmt.Errorf("settlement_attempt_outputs usage_source CHECK has an unexpected definition")
	}
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := sqliteutil.BeginImmediate(ctx, conn); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), `PRAGMA writable_schema = OFF`)
			sqliteutil.Rollback(conn)
		}
	}()
	var schemaVersion int64
	if err := conn.QueryRowContext(ctx, `PRAGMA schema_version`).Scan(&schemaVersion); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, `PRAGMA writable_schema = ON`); err != nil {
		return err
	}
	res, err := conn.ExecContext(ctx, `UPDATE sqlite_master SET sql = replace(sql, ?, ?) WHERE type = 'table' AND name = 'settlement_attempt_outputs'`, usageSourceCheckV01, usageSourceCheckV02)
	if err != nil {
		return err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return fmt.Errorf("settlement_attempt_outputs usage_source CHECK migration updated %d definitions: %v", n, err)
	}
	if _, err := conn.ExecContext(ctx, fmt.Sprintf(`PRAGMA schema_version = %d`, schemaVersion+1)); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, `PRAGMA writable_schema = OFF`); err != nil {
		return err
	}
	if err := sqliteutil.Commit(ctx, conn); err != nil {
		return err
	}
	committed = true
	// Verify the edited definition only. A whole-database PRAGMA quick_check
	// reads every page (4.8 GB on Pearl) before the coordinator listens and
	// blew the updater's 60 s health window; the edit touches no row, so a
	// schema re-read plus a forced re-parse of the table is the right proof.
	var edited string
	if err := conn.QueryRowContext(ctx, `SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'settlement_attempt_outputs'`).Scan(&edited); err != nil {
		return err
	}
	if strings.Count(edited, usageSourceCheckV02) != 1 || strings.Contains(edited, usageSourceCheckV01) {
		return fmt.Errorf("settlement_attempt_outputs usage_source CHECK migration left an unexpected definition")
	}
	rows, err := conn.QueryContext(ctx, `SELECT usage_source FROM settlement_attempt_outputs LIMIT 0`)
	if err != nil {
		return fmt.Errorf("settlement_attempt_outputs usage_source CHECK migration: edited schema does not parse: %w", err)
	}
	if err := rows.Close(); err != nil {
		return err
	}
	return nil
}
