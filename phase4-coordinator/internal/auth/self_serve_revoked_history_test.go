package auth

import (
	"context"
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

func openRevokedHistoryStore(t *testing.T) *Store {
	t.Helper()
	store, err := OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return store
}

func revokeOnlyToken(t *testing.T, store *Store, providerID string) {
	t.Helper()
	ctx := context.Background()
	rec, token, err := store.IssueToken(ctx, providerID, "owner-host")
	if err != nil {
		t.Fatal(err)
	}
	if err := store.MarkTokenUsed(ctx, token); err != nil {
		t.Fatal(err)
	}
	if _, err := store.RevokeToken(ctx, rec.TokenPrefix); err != nil {
		t.Fatal(err)
	}
}

func countRevokedHistoryRows(t *testing.T, store *Store, providerID string) (active, total int) {
	t.Helper()
	if err := store.db.QueryRow(`SELECT COUNT(1) FROM provider_tokens WHERE provider_id = ? AND revoked_at IS NULL`, providerID).Scan(&active); err != nil {
		t.Fatal(err)
	}
	if err := store.db.QueryRow(`SELECT COUNT(1) FROM provider_tokens WHERE provider_id = ?`, providerID).Scan(&total); err != nil {
		t.Fatal(err)
	}
	return active, total
}

func TestSelfServeMintRefusesRevokedProviderID(t *testing.T) {
	store := openRevokedHistoryStore(t)
	ctx := context.Background()
	revokeOnlyToken(t, store, "revoked-provider")

	if _, _, err := store.IssueSelfServeToken(ctx, "revoked-provider", "other-host", "", ReferralPolicy{}); !errors.Is(err, ErrProviderTokenRevokedHistory) {
		t.Fatalf("IssueSelfServeToken err = %v, want ErrProviderTokenRevokedHistory", err)
	}
	if _, err := store.MintSelfServeAdmissionTokenAndPairOT(ctx, "revoked-provider", "other-host", time.Now(), "", ReferralPolicy{}); !errors.Is(err, ErrProviderTokenRevokedHistory) {
		t.Fatalf("MintSelfServeAdmissionTokenAndPairOT err = %v, want ErrProviderTokenRevokedHistory", err)
	}
	if active, total := countRevokedHistoryRows(t, store, "revoked-provider"); active != 0 || total != 1 {
		t.Fatalf("rows active=%d total=%d, want 0/1", active, total)
	}
	var pairs int
	if err := store.db.QueryRow(`SELECT COUNT(1) FROM pair_ots WHERE provider_id = ?`, "revoked-provider").Scan(&pairs); err != nil {
		t.Fatal(err)
	}
	if pairs != 0 {
		t.Fatalf("pair_ots rows = %d, want 0", pairs)
	}

	// A fresh provider_id is unaffected.
	if _, _, err := store.IssueSelfServeToken(ctx, "fresh-provider", "fresh-host", "", ReferralPolicy{}); err != nil {
		t.Fatalf("fresh self-serve mint: %v", err)
	}
}

func TestSelfServeMintRevokedProviderIDDoesNotConsumeReferral(t *testing.T) {
	store := openRevokedHistoryStore(t)
	ctx := context.Background()
	policy := coreReferralPolicy()
	revokeOnlyToken(t, store, "revoked-provider")
	code := seedCoreReferral(t, store, policy, "seedrevoked")

	if _, _, err := store.IssueSelfServeToken(ctx, "revoked-provider", "other-host", code, policy); !errors.Is(err, ErrProviderTokenRevokedHistory) {
		t.Fatalf("IssueSelfServeToken err = %v, want ErrProviderTokenRevokedHistory", err)
	}
	// The unused invite still works for a new provider_id.
	if _, _, err := store.IssueSelfServeToken(ctx, "new-provider", "new-host", code, policy); err != nil {
		t.Fatalf("invite after refused mint: %v", err)
	}
}

func TestOperatorIssueRecoversRevokedProviderID(t *testing.T) {
	store := openRevokedHistoryStore(t)
	ctx := context.Background()
	revokeOnlyToken(t, store, "revoked-provider")

	// coordinator-cli issue-token goes through MintScopedProviderToken.
	_, token, err := store.MintScopedProviderToken(ctx, "revoked-provider", "owner-host", TokenScopeProviderFull)
	if err != nil {
		t.Fatalf("operator issue-token after revoke: %v", err)
	}
	providerID, ok, err := store.ValidateToken(ctx, token)
	if err != nil || !ok || providerID != "revoked-provider" {
		t.Fatalf("recovered token validate: id=%q ok=%v err=%v", providerID, ok, err)
	}
	// Recovery does not reopen the tokenless path.
	if _, _, err := store.IssueSelfServeToken(ctx, "revoked-provider", "other-host", "", ReferralPolicy{}); !errors.Is(err, ErrProviderTokenRevokedHistory) {
		t.Fatalf("self-serve after recovery err = %v, want ErrProviderTokenRevokedHistory", err)
	}
}

// A self-serve mint racing an operator revoke must never succeed: it either
// sees the active row (ErrActiveTokenAlreadyExists) or the revoked row
// (ErrProviderTokenRevokedHistory). Both run in BEGIN IMMEDIATE transactions.
func TestSelfServeMintRacingRevokeNeverMints(t *testing.T) {
	store := openRevokedHistoryStore(t)
	ctx := context.Background()
	for i := 0; i < 40; i++ {
		providerID := "race-provider-" + string(rune('a'+i%26)) + string(rune('a'+i/26))
		rec, token, err := store.IssueToken(ctx, providerID, "owner-host")
		if err != nil {
			t.Fatal(err)
		}
		if err := store.MarkTokenUsed(ctx, token); err != nil {
			t.Fatal(err)
		}
		var wg sync.WaitGroup
		mintErrs := make([]error, 4)
		start := make(chan struct{})
		wg.Add(len(mintErrs) + 1)
		go func() {
			defer wg.Done()
			<-start
			if _, err := store.RevokeToken(ctx, rec.TokenPrefix); err != nil {
				t.Errorf("revoke: %v", err)
			}
		}()
		for j := range mintErrs {
			go func(j int) {
				defer wg.Done()
				<-start
				_, _, mintErrs[j] = store.IssueSelfServeToken(ctx, providerID, "intruder-host", "", ReferralPolicy{})
			}(j)
		}
		close(start)
		wg.Wait()
		for j, err := range mintErrs {
			if !errors.Is(err, ErrActiveTokenAlreadyExists) && !errors.Is(err, ErrProviderTokenRevokedHistory) {
				t.Fatalf("round %d mint %d err = %v, want active-exists or revoked-history", i, j, err)
			}
		}
		if active, total := countRevokedHistoryRows(t, store, providerID); active != 0 || total != 1 {
			t.Fatalf("round %d rows active=%d total=%d, want 0/1", i, active, total)
		}
	}
}
