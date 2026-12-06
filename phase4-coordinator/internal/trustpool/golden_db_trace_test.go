package trustpool_test

import (
	"context"
	"database/sql"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/trustpool"
)

type goldenTrustPoolTraceStep struct {
	Action string         `json:"action"`
	Before map[string]any `json:"before"`
	After  map[string]any `json:"after"`
}

func snapshotTrustPoolDB(t *testing.T, db *sql.DB, store *trustpool.Store, poolID string) map[string]any {
	t.Helper()
	reconstructed, err := store.Reconstruct(context.Background())
	if err != nil {
		t.Fatalf("Reconstruct: %v", err)
	}
	pool, ok := reconstructed.Pools[poolID]
	if !ok {
		return map[string]any{
			"lifecycle": "none",
			"frozen":    false,
			"routable":  false,
		}
	}
	var freezeCount int
	_ = db.QueryRow(`SELECT COUNT(*) FROM trustpool_events WHERE pool_id = ? AND event_type = ?`, poolID, trustpool.EventRootCompromiseFrozen).Scan(&freezeCount)
	lc := string(pool.Lifecycle)
	frozen := freezeCount > 0 || pool.CreatorGateReason == trustpool.RootCompromiseFreezeReason
	routable := false
	for _, snap := range reconstructed.RouteableSnapshots() {
		if snap.PoolID == poolID {
			routable = snap.Routeable
			break
		}
	}
	return map[string]any{
		"lifecycle": lc,
		"frozen":    frozen,
		"routable":  routable,
	}
}

// TestGoldenDBTrace_TrustPools records real SQLite trustpool_events writes and
// verifies every transition against golden/specs/trust-pools.spec.json.
func TestGoldenDBTrace_TrustPools(t *testing.T) {
	ctx := context.Background()
	db := openTrustPoolDB(t)
	store, err := trustpool.NewStore(db)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	ts := time.Unix(1800001000, 0).UTC()
	root := newRootFixture(t)
	nonce := issueRootNonce(t, store, "creator-a", "approval-v1", ts.Add(time.Hour))

	var trace []goldenTrustPoolTraceStep

	// 1. CreatePool
	before := snapshotTrustPoolDB(t, db, store, root.poolID)
	createEv := ev("op-golden-create", ts, trustpool.EventPoolCreated, root.poolID, func(e *trustpool.DurableEvent) {
		e.CreatorAccountID = "creator-a"
		e.ApprovalRecordID = "approval-v1"
	})
	if _, _, _, err := store.AppendValidatedEvent(ctx, createEv); err != nil {
		t.Fatalf("CreatePool: %v", err)
	}
	if _, _, _, err := store.AppendValidatedEvent(ctx, signedRootRegistrationForIssue(t, "op-golden-root", ts.Add(500*time.Millisecond), root.poolID, "creator-a", "approval-v1", nonce, root)); err != nil {
		t.Fatalf("RootIssuerRegistered: %v", err)
	}
	after := snapshotTrustPoolDB(t, db, store, root.poolID)
	trace = append(trace, goldenTrustPoolTraceStep{Action: "CreatePool", Before: before, After: after})

	// 2. EmergencyFreezeRootCompromise
	before = after
	freezeEv := ev("op-golden-freeze", ts.Add(time.Second), trustpool.EventRootCompromiseFrozen, root.poolID, func(e *trustpool.DurableEvent) {
		e.CreatorAccountID = "creator-a"
		e.RootIssuerPublicKeyFingerprint = root.fingerprint
		e.Reason = trustpool.RootCompromiseFreezeReason
	})
	if _, _, _, err := store.AppendValidatedEvent(ctx, freezeEv); err != nil {
		t.Fatalf("EmergencyFreezeRootCompromise: %v", err)
	}
	after = snapshotTrustPoolDB(t, db, store, root.poolID)
	trace = append(trace, goldenTrustPoolTraceStep{Action: "EmergencyFreezeRootCompromise", Before: before, After: after})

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

	cmd := exec.Command("python3", filepath.Join(repoRoot, "scripts", "golden", "verify_specs.py"), "--verify-trace", filepath.Join(repoRoot, "golden", "specs", "trust-pools.spec.json"), traceFile)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("DB trace failed formal spec verification: %v\n%s", err, string(out))
	}
}
