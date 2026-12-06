package sqlite

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/auth"
	"github.com/augstar/macprovider-gateway/internal/storage"
)

type goldenTraceStep struct {
	Action string         `json:"action"`
	Before map[string]any `json:"before"`
	After  map[string]any `json:"after"`
}

func snapshotBuyerAuthDB(t *testing.T, store *Store, accountID string, handoffHash []byte) map[string]any {
	t.Helper()
	acctStatus := "none"
	_ = store.db.QueryRow(`SELECT status FROM accounts WHERE account_id = ?`, accountID).Scan(&acctStatus)

	handoffStatus := "none"
	consumptions := 0
	var consumedAt, expiresAt string
	if err := store.db.QueryRow(`SELECT consumed_at, expires_at FROM oauth_handoffs WHERE token_hash = ?`, handoffHash).Scan(&consumedAt, &expiresAt); err == nil {
		if consumedAt != "" {
			handoffStatus = "consumed"
			consumptions = 1
		} else {
			handoffStatus = "pending"
		}
	}

	var activeKeys, revokedKeys int
	_ = store.db.QueryRow(`SELECT COUNT(*) FROM api_keys WHERE account_id = ? AND status = 'active'`, accountID).Scan(&activeKeys)
	_ = store.db.QueryRow(`SELECT COUNT(*) FROM api_keys WHERE account_id = ? AND status = 'revoked'`, accountID).Scan(&revokedKeys)

	return map[string]any{
		"account_status":       acctStatus,
		"handoff_status":       handoffStatus,
		"active_keys":          activeKeys,
		"revoked_keys":         revokedKeys,
		"handoff_consumptions": consumptions,
	}
}

// TestGoldenDBTrace_BuyerAuth records real SQLite writes for the buyer-auth
// golden path and checks every transition against golden/specs/buyer-auth.spec.json.
func TestGoldenDBTrace_BuyerAuth(t *testing.T) {
	store := newTestStore(t)
	ctx := context.Background()
	now := fixedTime()
	accountID := "acct_golden_trace"
	handoffHash := auth.StateHash("golden-handoff-token")

	var trace []goldenTraceStep

	// 1. CreateAccountAndHandoff
	before := snapshotBuyerAuthDB(t, store, accountID, handoffHash)
	createAccount(t, store, accountID)
	if err := store.StoreOAuthHandoff(ctx, storage.OAuthHandoff{
		TokenHash: handoffHash,
		AccountID: accountID,
		Action:    "mint",
		CreatedAt: now,
		ExpiresAt: now.Add(5 * time.Minute),
	}); err != nil {
		t.Fatalf("StoreOAuthHandoff: %v", err)
	}
	after := snapshotBuyerAuthDB(t, store, accountID, handoffHash)
	trace = append(trace, goldenTraceStep{Action: "CreateAccountAndHandoff", Before: before, After: after})

	// 2. ConsumeOAuthHandoff (and prove replay consumption is rejected by SQLite)
	before = after
	k1 := oauthHandoffTestKey("golden1")
	if _, err := store.ConsumeOAuthHandoff(ctx, handoffHash, k1, now.Add(time.Second)); err != nil {
		t.Fatalf("ConsumeOAuthHandoff: %v", err)
	}
	if _, err := store.ConsumeOAuthHandoff(ctx, handoffHash, oauthHandoffTestKey("golden1_replay"), now.Add(2*time.Second)); err == nil {
		t.Fatalf("expected replay ConsumeOAuthHandoff to fail, got nil")
	}
	after = snapshotBuyerAuthDB(t, store, accountID, handoffHash)
	trace = append(trace, goldenTraceStep{Action: "ConsumeOAuthHandoff", Before: before, After: after})

	// 3. RotateAPIKey
	before = after
	k2 := oauthHandoffTestKey("golden2")
	k2.AccountID = accountID
	if err := store.RotateAPIKey(ctx, k1.KeyID, accountID, k2, "golden-test", "req-rotate-1"); err != nil {
		t.Fatalf("RotateAPIKey: %v", err)
	}
	after = snapshotBuyerAuthDB(t, store, accountID, handoffHash)
	trace = append(trace, goldenTraceStep{Action: "RotateAPIKey", Before: before, After: after})

	// 4. RevokeAPIKey
	before = after
	if err := store.RevokeAPIKeyForAccount(ctx, accountID, k2.KeyID, "golden-test", "req-revoke-1"); err != nil {
		t.Fatalf("RevokeAPIKeyForAccount: %v", err)
	}
	after = snapshotBuyerAuthDB(t, store, accountID, handoffHash)
	trace = append(trace, goldenTraceStep{Action: "RevokeAPIKey", Before: before, After: after})

	verifyGoldenTrace(t, "buyer-auth.spec.json", trace)
}

func verifyGoldenTrace(t *testing.T, specName string, trace []goldenTraceStep) {
	t.Helper()
	repoRoot, err := filepath.Abs(filepath.Join("..", "..", "..", ".."))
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
			t.Fatalf("encode trace step: %v", err)
		}
	}
	if err := f.Close(); err != nil {
		t.Fatalf("close trace file: %v", err)
	}

	script := filepath.Join(repoRoot, "scripts", "golden", "verify_specs.py")
	spec := filepath.Join(repoRoot, "golden", "specs", specName)
	cmd := exec.Command("python3", script, "--verify-trace", spec, traceFile)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("DB trace failed formal spec verification (%s): %v\n%s", specName, err, string(out))
	}
}
