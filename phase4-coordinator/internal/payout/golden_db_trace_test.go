package payout

import (
	"context"
	"database/sql"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

type goldenPayoutTraceStep struct {
	Action string         `json:"action"`
	Before map[string]any `json:"before"`
	After  map[string]any `json:"after"`
}

func snapshotPayoutDB(t *testing.T, db *sql.DB, payoutID int64) map[string]any {
	t.Helper()
	ctx := context.Background()
	ledgerStatus := "ready"
	_ = db.QueryRowContext(ctx, `SELECT status FROM ledger_payout_ready WHERE id = ?`, payoutID).Scan(&ledgerStatus)

	var activeAttempts int
	_ = db.QueryRowContext(ctx, `
SELECT COUNT(*) FROM payout_attempts
 WHERE payout_id = ? AND is_cancel_self_transfer = 0
   AND confirmed_at_utc IS NULL AND abandoned_at_utc IS NULL`, payoutID).Scan(&activeAttempts)

	attemptState := "none"
	var rawSigned, broadcastAt, confirmedAt, abandonedAt sql.NullString
	err := db.QueryRowContext(ctx, `
SELECT raw_signed_tx, broadcast_at_utc, confirmed_at_utc, abandoned_at_utc
  FROM payout_attempts
 WHERE payout_id = ? AND is_cancel_self_transfer = 0
 ORDER BY attempt_seq DESC LIMIT 1`, payoutID).Scan(&rawSigned, &broadcastAt, &confirmedAt, &abandonedAt)
	if err == nil {
		switch {
		case abandonedAt.Valid:
			attemptState = "abandoned"
		case confirmedAt.Valid:
			attemptState = "confirmed"
		case broadcastAt.Valid:
			attemptState = "broadcast"
		case rawSigned.Valid:
			attemptState = "signed"
		default:
			attemptState = "reserved"
		}
	}

	withdrawalClaim := "none"
	var wStatus string
	if wErr := db.QueryRowContext(ctx, `
SELECT uwr.status
  FROM withdrawal_payout_claims wpc
  JOIN usdc_withdrawal_requests uwr ON uwr.id = wpc.withdrawal_id
 WHERE wpc.payout_ready_id = ?
   AND uwr.status IN ('queued','processing','completed')
 ORDER BY uwr.updated_at_utc DESC
 LIMIT 1`, payoutID).Scan(&wStatus); wErr == nil {
		if wStatus == "completed" {
			withdrawalClaim = "completed"
		} else {
			withdrawalClaim = "claimed"
		}
	}

	return map[string]any{
		"attempt_state":    attemptState,
		"ledger_status":    ledgerStatus,
		"active_attempts":  activeAttempts,
		"withdrawal_claim": withdrawalClaim,
	}
}

// TestGoldenDBTrace_ProviderPayouts records real SQLite payout_attempts and
// ledger_payout_ready transitions and verifies them against golden/specs/provider-payouts.spec.json.
func TestGoldenDBTrace_ProviderPayouts(t *testing.T) {
	db := openTestDB(t)
	ctx := context.Background()
	payoutID := insertReadyRow(t, db, "prov-golden-payout", "settle:golden:1")
	now := NowUTC()

	var trace []goldenPayoutTraceStep

	// 1. ReserveAttempt
	before := snapshotPayoutDB(t, db, payoutID)
	conn, err := db.Conn(ctx)
	if err != nil {
		t.Fatalf("db.Conn: %v", err)
	}
	if _, err := conn.ExecContext(ctx, `BEGIN IMMEDIATE`); err != nil {
		_ = conn.Close()
		t.Fatalf("BEGIN IMMEDIATE: %v", err)
	}
	if err := InsertAttempt(ctx, conn, payoutID, 1, "0xfrom", "0xto", 900_000, 1, now); err != nil {
		_, _ = conn.ExecContext(ctx, `ROLLBACK`)
		_ = conn.Close()
		t.Fatalf("InsertAttempt: %v", err)
	}
	if _, err := conn.ExecContext(ctx, `COMMIT`); err != nil {
		_ = conn.Close()
		t.Fatalf("COMMIT: %v", err)
	}
	_ = conn.Close()
	after := snapshotPayoutDB(t, db, payoutID)
	trace = append(trace, goldenPayoutTraceStep{Action: "ReserveAttempt", Before: before, After: after})

	// 2. SignAttempt via production CASPersistSignedTx
	before = after
	conn, err = db.Conn(ctx)
	if err != nil {
		t.Fatalf("db.Conn (sign): %v", err)
	}
	if _, err := conn.ExecContext(ctx, `BEGIN IMMEDIATE`); err != nil {
		_ = conn.Close()
		t.Fatalf("BEGIN IMMEDIATE (sign): %v", err)
	}
	if err := CASPersistSignedTx(ctx, conn, payoutID, 1, []byte{0xde, 0xad, 0xbe, 0xef}, "0xtx1", now); err != nil {
		_, _ = conn.ExecContext(ctx, `ROLLBACK`)
		_ = conn.Close()
		t.Fatalf("CASPersistSignedTx: %v", err)
	}
	if _, err := conn.ExecContext(ctx, `COMMIT`); err != nil {
		_ = conn.Close()
		t.Fatalf("COMMIT (sign): %v", err)
	}
	_ = conn.Close()
	after = snapshotPayoutDB(t, db, payoutID)
	trace = append(trace, goldenPayoutTraceStep{Action: "SignAttempt", Before: before, After: after})

	// 3. BroadcastAttempt via production StampBroadcastAt
	before = after
	if err := StampBroadcastAt(ctx, db, payoutID, 1, now); err != nil {
		t.Fatalf("StampBroadcastAt: %v", err)
	}
	after = snapshotPayoutDB(t, db, payoutID)
	trace = append(trace, goldenPayoutTraceStep{Action: "BroadcastAttempt", Before: before, After: after})

	// 4. ConfirmAndClaimPayout via production MarkConfirmedAtTx + ledger claim
	before = after
	conn, err = db.Conn(ctx)
	if err != nil {
		t.Fatalf("db.Conn (confirm): %v", err)
	}
	if _, err := conn.ExecContext(ctx, `BEGIN IMMEDIATE`); err != nil {
		_ = conn.Close()
		t.Fatalf("BEGIN IMMEDIATE (confirm): %v", err)
	}
	if _, err := MarkConfirmedAtTx(ctx, conn, payoutID, 1, 100, 21000, now); err != nil {
		_, _ = conn.ExecContext(ctx, `ROLLBACK`)
		_ = conn.Close()
		t.Fatalf("MarkConfirmedAtTx: %v", err)
	}
	if _, err := conn.ExecContext(ctx, `UPDATE ledger_payout_ready SET status = 'consumed' WHERE id = ?`, payoutID); err != nil {
		_, _ = conn.ExecContext(ctx, `ROLLBACK`)
		_ = conn.Close()
		t.Fatalf("consume ledger update: %v", err)
	}
	if _, err := conn.ExecContext(ctx, `COMMIT`); err != nil {
		_ = conn.Close()
		t.Fatalf("COMMIT (confirm): %v", err)
	}
	_ = conn.Close()
	after = snapshotPayoutDB(t, db, payoutID)
	trace = append(trace, goldenPayoutTraceStep{Action: "ConfirmAndClaimPayout", Before: before, After: after})

	repoRoot, err := filepath.Abs(filepath.Join("..", "..", ".."))
	if err != nil {
		t.Fatalf("resolve repo root: %v", err)
	}
	traceFile := filepath.Join(t.TempDir(), "trace.jsonl")
	f, err := os.Create(traceFile)
	if err != nil {
		t.Fatalf("create trace file: %v", err)
	}
	enc := json.NewEncoder(f)
	for _, step := range trace {
		if err := enc.Encode(step); err != nil {
			_ = f.Close()
			t.Fatalf("encode step: %v", err)
		}
	}
	_ = f.Close()

	cmd := exec.Command("python3", filepath.Join(repoRoot, "scripts", "golden", "verify_specs.py"), "--verify-trace", filepath.Join(repoRoot, "golden", "specs", "provider-payouts.spec.json"), traceFile)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("DB trace failed formal spec verification: %v\n%s", err, string(out))
	}
}
