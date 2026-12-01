package requestlog

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"path/filepath"
	"testing"
	"time"
)

func TestIdempotencyBodyHashKeyedPerAccount(t *testing.T) {
	ctx := context.Background()
	store, err := OpenStore(filepath.Join(t.TempDir(), "requestlog.db"))
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	rawSum := sha256.Sum256([]byte(`{"model":"llama","messages":[{"role":"user","content":"identical prompt"}]}`))
	rawHex := hex.EncodeToString(rawSum[:])

	// Two distinct accounts send identical bodies with the same idempotency key.
	if _, replay, err := store.ReserveIdempotencyKey(ctx, "acct_alpha", "idem-1", rawHex, "req-alpha-1", now); err != nil || replay {
		t.Fatalf("ReserveIdempotencyKey(alpha): replay=%v err=%v", replay, err)
	}
	if _, replay, err := store.ReserveIdempotencyKey(ctx, "acct_beta", "idem-1", rawHex, "req-beta-1", now); err != nil || replay {
		t.Fatalf("ReserveIdempotencyKey(beta): replay=%v err=%v", replay, err)
	}

	var storedAlpha, storedBeta string
	if err := store.db.QueryRowContext(ctx, `SELECT body_sha256 FROM request_idempotency_keys WHERE account_id = ? AND idempotency_key = ?`, "acct_alpha", "idem-1").Scan(&storedAlpha); err != nil {
		t.Fatalf("query alpha body_sha256: %v", err)
	}
	if err := store.db.QueryRowContext(ctx, `SELECT body_sha256 FROM request_idempotency_keys WHERE account_id = ? AND idempotency_key = ?`, "acct_beta", "idem-1").Scan(&storedBeta); err != nil {
		t.Fatalf("query beta body_sha256: %v", err)
	}
	if storedAlpha == rawHex || storedBeta == rawHex {
		t.Fatalf("unsalted body_sha256 persisted in request_idempotency_keys: alpha=%s beta=%s raw=%s", storedAlpha, storedBeta, rawHex)
	}
	if storedAlpha == storedBeta {
		t.Fatalf("identical body across two accounts produced identical stored hash %s", storedAlpha)
	}

	// Same account + same body replays cleanly; different body conflicts.
	gotReqID, replay, err := store.ReserveIdempotencyKey(ctx, "acct_alpha", "idem-1", rawHex, "req-alpha-dup", now)
	if err != nil || !replay || gotReqID != "req-alpha-1" {
		t.Fatalf("expected replay req-alpha-1, got id=%q replay=%v err=%v", gotReqID, replay, err)
	}
	otherSum := sha256.Sum256([]byte(`{"model":"llama","messages":[{"role":"user","content":"different prompt"}]}`))
	if _, _, err := store.ReserveIdempotencyKey(ctx, "acct_alpha", "idem-1", hex.EncodeToString(otherSum[:]), "req-alpha-conflict", now); !errors.Is(err, ErrIdempotencyConflict) {
		t.Fatalf("expected ErrIdempotencyConflict, got %v", err)
	}

	// Privacy-class requests that omit body_sha256 store empty string (no content hash).
	if _, replay, err := store.ReserveIdempotencyKey(ctx, "acct_privacy", "idem-priv", "", "req-priv-1", now); err != nil || replay {
		t.Fatalf("ReserveIdempotencyKey(privacy): replay=%v err=%v", replay, err)
	}
	var storedPriv string
	if err := store.db.QueryRowContext(ctx, `SELECT body_sha256 FROM request_idempotency_keys WHERE account_id = ? AND idempotency_key = ?`, "acct_privacy", "idem-priv").Scan(&storedPriv); err != nil {
		t.Fatalf("query privacy body_sha256: %v", err)
	}
	if storedPriv != "" {
		t.Fatalf("privacy-class omitted body hash should store empty string, got %q", storedPriv)
	}
}

func TestIdempotencyMasterKeyAndEmptyAccountRejected(t *testing.T) {
	ctx := context.Background()
	store, err := OpenStore(filepath.Join(t.TempDir(), "requestlog.db"))
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	// Empty accountID must be rejected by getOrCreateIdempotencyHashKeyTx.
	if _, err := getOrCreateIdempotencyHashKeyTx(ctx, store.db, "", now); err == nil {
		t.Fatalf("expected error for empty accountID in getOrCreateIdempotencyHashKeyTx")
	}

	t.Setenv(idempotencyMasterKeyEnv, "")
	keyNoMaster, err := getOrCreateIdempotencyHashKeyTx(ctx, store.db, "acct_master", now)
	if err != nil {
		t.Fatalf("getOrCreateIdempotencyHashKeyTx(no master): %v", err)
	}
	digestNoMaster := keyedIdempotencyBodyHashHex(keyNoMaster, "raw-body-digest")

	t.Setenv(idempotencyMasterKeyEnv, "master-secret-at-least-16-bytes")
	keyWithMaster, err := getOrCreateIdempotencyHashKeyTx(ctx, store.db, "acct_master", now)
	if err != nil {
		t.Fatalf("getOrCreateIdempotencyHashKeyTx(with master): %v", err)
	}
	digestWithMaster := keyedIdempotencyBodyHashHex(keyWithMaster, "raw-body-digest")
	if digestWithMaster == digestNoMaster {
		t.Fatalf("expected master key to change derived idempotency digest")
	}

	t.Setenv(idempotencyMasterKeyEnv, "short")
	if _, err := getOrCreateIdempotencyHashKeyTx(ctx, store.db, "acct_master", now); err == nil {
		t.Fatalf("expected error for master key shorter than 16 bytes")
	}
}
