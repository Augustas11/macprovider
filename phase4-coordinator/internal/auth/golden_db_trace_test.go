package auth_test

import (
	"context"
	"database/sql"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	_ "modernc.org/sqlite"
)

type goldenOnboardingTraceStep struct {
	Action string         `json:"action"`
	Before map[string]any `json:"before"`
	After  map[string]any `json:"after"`
}

func snapshotProviderOnboardingDB(t *testing.T, db *sql.DB, reg *pool.Registry, providerID, lastKnownTier string) (map[string]any, string) {
	t.Helper()
	tokenState := "none"
	var activeCount, revokedCount int
	_ = db.QueryRow(`SELECT COUNT(*) FROM provider_tokens WHERE provider_id = ? AND revoked_at IS NULL`, providerID).Scan(&activeCount)
	_ = db.QueryRow(`SELECT COUNT(*) FROM provider_tokens WHERE provider_id = ? AND revoked_at IS NOT NULL`, providerID).Scan(&revokedCount)
	switch {
	case activeCount > 0:
		tokenState = "active"
	case revokedCount > 0:
		tokenState = "revoked"
	}

	poolState := "offline"
	trustTier := lastKnownTier
	for _, snap := range reg.EntrySnapshot() {
		if snap.ProviderID == providerID {
			switch snap.State {
			case pool.StateReady:
				poolState = "ready"
			case pool.StateDraining:
				poolState = "draining"
			default:
				poolState = "offline"
			}
			switch snap.Tier {
			case pool.TierProvisional:
				trustTier = "provisional"
			case pool.TierTrusted:
				trustTier = "trusted"
			case pool.TierRejected:
				trustTier = "rejected"
			}
			break
		}
	}
	return map[string]any{
		"token_state": tokenState,
		"pool_state":  poolState,
		"trust_tier":  trustTier,
	}, trustTier
}

// TestGoldenDBTrace_ProviderOnboarding records real SQLite provider_tokens +
// real pool.Registry state transitions and verifies them against
// golden/specs/provider-onboarding.spec.json.
func TestGoldenDBTrace_ProviderOnboarding(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "auth.sqlite")
	store, err := auth.OpenStore(dbPath)
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	readDB, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("sql.Open: %v", err)
	}
	defer readDB.Close()

	reg := pool.NewRegistry(nil)
	ctx := context.Background()
	providerID := "prov-golden-trace-1"
	assignedID := "sess-golden-1"
	lastTier := "none"

	var trace []goldenOnboardingTraceStep

	// 1. MintProviderToken
	before, lastTier := snapshotProviderOnboardingDB(t, readDB, reg, providerID, lastTier)
	rec, rawToken, err := store.IssueToken(ctx, providerID, "golden-mac")
	if err != nil {
		t.Fatalf("IssueToken: %v", err)
	}
	if _, ok, err := store.ValidateToken(ctx, rawToken); err != nil || !ok {
		t.Fatalf("ValidateToken after issue: ok=%v err=%v", ok, err)
	}
	after, lastTier := snapshotProviderOnboardingDB(t, readDB, reg, providerID, lastTier)
	trace = append(trace, goldenOnboardingTraceStep{Action: "MintProviderToken", Before: before, After: after})

	// 2. AdmitProviderWS via real pool.Registry.Register
	before = after
	if _, ok := reg.Register(&pool.Provider{
		ProviderID: providerID,
		AssignedID: assignedID,
		State:      pool.StateReady,
		Tier:       pool.TierProvisional,
	}, nil); !ok {
		t.Fatalf("pool.Registry.Register returned false")
	}
	after, lastTier = snapshotProviderOnboardingDB(t, readDB, reg, providerID, lastTier)
	trace = append(trace, goldenOnboardingTraceStep{Action: "AdmitProviderWS", Before: before, After: after})

	// 3. PromoteProvider via real pool.Registry.SetTier
	before = after
	if _, ok := reg.SetTier(providerID, pool.TierTrusted); !ok {
		t.Fatalf("pool.Registry.SetTier returned false")
	}
	after, lastTier = snapshotProviderOnboardingDB(t, readDB, reg, providerID, lastTier)
	trace = append(trace, goldenOnboardingTraceStep{Action: "PromoteProvider", Before: before, After: after})

	// 4. RevokeAndKickProvider via real SQLite RevokeToken + pool.Registry.RemoveIfSession
	before = after
	if _, err := store.RevokeToken(ctx, rec.TokenPrefix); err != nil {
		t.Fatalf("RevokeToken: %v", err)
	}
	if _, ok, err := store.ValidateToken(ctx, rawToken); err != nil || ok {
		t.Fatalf("ValidateToken after revoke: ok=%v err=%v, want false", ok, err)
	}
	if !reg.RemoveIfSession(providerID, assignedID) {
		t.Fatalf("pool.Registry.RemoveIfSession returned false")
	}
	after, _ = snapshotProviderOnboardingDB(t, readDB, reg, providerID, lastTier)
	trace = append(trace, goldenOnboardingTraceStep{Action: "RevokeAndKickProvider", Before: before, After: after})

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

	cmd := exec.Command("python3", filepath.Join(repoRoot, "scripts", "golden", "verify_specs.py"), "--verify-trace", filepath.Join(repoRoot, "golden", "specs", "provider-onboarding.spec.json"), traceFile)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("DB trace failed formal spec verification: %v\n%s", err, string(out))
	}
}
