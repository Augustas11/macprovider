package sqlite

import (
	"context"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

func TestCreateSignupAccountAtomicRollbackOnDuplicateIdentity(t *testing.T) {
	store := newTestStore(t)
	ctx := context.Background()
	now := fixedTime()

	acct1 := storage.Account{AccountID: "acct_p1_first", Status: "active", QuotaClass: "default", ConcurrencyClass: "default", CreatedAt: now}
	ident1 := storage.AccountIdentity{AccountID: acct1.AccountID, Provider: "github", ProviderUserID: "gh_dup_1", Email: "a@example.com", CreatedAt: now}
	ev1 := storage.SignupEvent{EventID: "signup_p1_1", AccountID: acct1.AccountID, ClientIP: "192.0.2.1", Provider: "github", CreatedAt: now}
	if err := store.CreateSignupAccount(ctx, acct1, ident1, ev1); err != nil {
		t.Fatalf("first CreateSignupAccount: %v", err)
	}

	// Second signup with same (provider, provider_user_id) must fail AND roll back accounts row
	acct2 := storage.Account{AccountID: "acct_p1_orphan", Status: "active", QuotaClass: "default", ConcurrencyClass: "default", CreatedAt: now.Add(time.Second)}
	ident2 := storage.AccountIdentity{AccountID: acct2.AccountID, Provider: "github", ProviderUserID: "gh_dup_1", Email: "b@example.com", CreatedAt: now.Add(time.Second)}
	ev2 := storage.SignupEvent{EventID: "signup_p1_2", AccountID: acct2.AccountID, ClientIP: "192.0.2.2", Provider: "github", CreatedAt: now.Add(time.Second)}
	if err := store.CreateSignupAccount(ctx, acct2, ident2, ev2); err == nil {
		t.Fatalf("expected duplicate identity CreateSignupAccount to fail")
	}

	var orphanCount int
	if err := store.db.QueryRow(`SELECT COUNT(*) FROM accounts WHERE account_id = ?`, acct2.AccountID).Scan(&orphanCount); err != nil {
		t.Fatalf("query accounts: %v", err)
	}
	if orphanCount != 0 {
		t.Fatalf("orphan account rows=%d, want 0", orphanCount)
	}
}

func TestRevokeAPIKeyIdempotentPreservesTimestampAndSingleEvent(t *testing.T) {
	store := newTestStore(t)
	ctx := context.Background()
	createAccount(t, store, "acct_p1_revoke")
	k := oauthHandoffTestKey("p1_rev")
	k.AccountID = "acct_p1_revoke"
	if err := store.CreateAPIKey(ctx, k); err != nil {
		t.Fatalf("CreateAPIKey: %v", err)
	}

	if err := store.RevokeAPIKeyForAccount(ctx, k.AccountID, k.KeyID, "actor1", "req1"); err != nil {
		t.Fatalf("first RevokeAPIKeyForAccount: %v", err)
	}
	var firstRevokedAt string
	if err := store.db.QueryRow(`SELECT revoked_at FROM api_keys WHERE key_id = ?`, k.KeyID).Scan(&firstRevokedAt); err != nil {
		t.Fatalf("read first revoked_at: %v", err)
	}

	time.Sleep(5 * time.Millisecond)
	if err := store.RevokeAPIKeyForAccount(ctx, k.AccountID, k.KeyID, "actor2", "req2"); err != nil {
		t.Fatalf("second RevokeAPIKeyForAccount: %v", err)
	}
	var secondRevokedAt string
	if err := store.db.QueryRow(`SELECT revoked_at FROM api_keys WHERE key_id = ?`, k.KeyID).Scan(&secondRevokedAt); err != nil {
		t.Fatalf("read second revoked_at: %v", err)
	}
	if secondRevokedAt != firstRevokedAt {
		t.Fatalf("revoked_at overwritten: first=%q second=%q", firstRevokedAt, secondRevokedAt)
	}

	var evCount int
	if err := store.db.QueryRow(`SELECT COUNT(*) FROM api_key_events WHERE key_id = ? AND event_type = 'revoked'`, k.KeyID).Scan(&evCount); err != nil {
		t.Fatalf("count api_key_events: %v", err)
	}
	if evCount != 1 {
		t.Fatalf("revoked api_key_events count=%d, want 1", evCount)
	}
}
