package sqlite

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"testing"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

func TestWalletReplayRawBodyHashKeyedPerAccount(t *testing.T) {
	ctx := context.Background()
	store := newTestStore(t)
	now := fixedTime()

	createWalletSession(t, store, "acct_hmac_a", "ws_hmac_a", 1000, 100)
	createWalletSession(t, store, "acct_hmac_b", "ws_hmac_b", 1000, 100)

	rawBodyHash := sha256.Sum256([]byte(`{"model":"llama","messages":[{"role":"user","content":"identical prompt"}]}`))
	reqA := storage.WalletSessionMetadataAdmissionRequest{
		SessionID: "ws_hmac_a",
		AccountID: "acct_hmac_a",
		Replay: storage.WalletSessionReplayMaterial{
			SessionID:           "ws_hmac_a",
			AccountID:           "acct_hmac_a",
			RequestID:           "11111111-1111-4111-8111-111111111111",
			Method:              "POST",
			CanonicalRoute:      "/v1/chat/completions",
			SemanticHeadersHash: []byte("headers-a"),
			RawBodyHash:         rawBodyHash[:],
			BodyBytes:           64,
		},
		CreatedAt: now,
	}
	reqB := storage.WalletSessionMetadataAdmissionRequest{
		SessionID: "ws_hmac_b",
		AccountID: "acct_hmac_b",
		Replay: storage.WalletSessionReplayMaterial{
			SessionID:           "ws_hmac_b",
			AccountID:           "acct_hmac_b",
			RequestID:           "22222222-2222-4222-8222-222222222222",
			Method:              "POST",
			CanonicalRoute:      "/v1/chat/completions",
			SemanticHeadersHash: []byte("headers-b"),
			RawBodyHash:         rawBodyHash[:],
			BodyBytes:           64,
		},
		CreatedAt: now,
	}

	if err := store.AdmitWalletSessionMetadata(ctx, reqA); err != nil {
		t.Fatalf("AdmitWalletSessionMetadata(A): %v", err)
	}
	if err := store.AdmitWalletSessionMetadata(ctx, reqB); err != nil {
		t.Fatalf("AdmitWalletSessionMetadata(B): %v", err)
	}

	var storedA, storedB []byte
	if err := store.db.QueryRowContext(ctx, `SELECT raw_body_hash FROM wallet_session_replays WHERE session_id = ? AND request_id = ?`, reqA.SessionID, reqA.Replay.RequestID).Scan(&storedA); err != nil {
		t.Fatalf("query storedA: %v", err)
	}
	if err := store.db.QueryRowContext(ctx, `SELECT raw_body_hash FROM wallet_session_replays WHERE session_id = ? AND request_id = ?`, reqB.SessionID, reqB.Replay.RequestID).Scan(&storedB); err != nil {
		t.Fatalf("query storedB: %v", err)
	}

	if bytes.Equal(storedA, rawBodyHash[:]) || bytes.Equal(storedB, rawBodyHash[:]) {
		t.Fatalf("unsalted raw_body_hash persisted in wallet_session_replays")
	}
	if !bytes.HasPrefix(storedA, walletReplayBodyHashPrefix) || len(storedA) != len(walletReplayBodyHashPrefix)+sha256.Size {
		t.Fatalf("expected hmacv1:-prefixed 39-byte raw_body_hash, got len=%d prefix=%q", len(storedA), string(storedA[:min(len(storedA), 7)]))
	}
	if bytes.Equal(storedA, storedB) {
		t.Fatalf("identical bodies from two different accounts produced identical stored raw_body_hash")
	}

	// Duplicate with same raw body hash returns duplicate; different body returns mismatch.
	if err := store.AdmitWalletSessionMetadata(ctx, reqA); !errors.Is(err, storage.ErrWalletSessionReplayDuplicate) {
		t.Fatalf("expected ErrWalletSessionReplayDuplicate, got %v", err)
	}
	otherBodyHash := sha256.Sum256([]byte(`{"model":"llama","messages":[{"role":"user","content":"different prompt"}]}`))
	reqAMismatch := reqA
	reqAMismatch.Replay.RawBodyHash = otherBodyHash[:]
	if err := store.AdmitWalletSessionMetadata(ctx, reqAMismatch); !errors.Is(err, storage.ErrWalletSessionReplayMismatch) {
		t.Fatalf("expected ErrWalletSessionReplayMismatch, got %v", err)
	}

	// Omitted RawBodyHash (privacy-class) stores empty bytes and no content hash.
	reqPriv := reqA
	reqPriv.Replay.RequestID = "33333333-3333-4333-8333-333333333333"
	reqPriv.Replay.RawBodyHash = nil
	if err := store.AdmitWalletSessionMetadata(ctx, reqPriv); err != nil {
		t.Fatalf("AdmitWalletSessionMetadata(privacy): %v", err)
	}
	var storedPriv []byte
	if err := store.db.QueryRowContext(ctx, `SELECT raw_body_hash FROM wallet_session_replays WHERE session_id = ? AND request_id = ?`, reqPriv.SessionID, reqPriv.Replay.RequestID).Scan(&storedPriv); err != nil {
		t.Fatalf("query storedPriv: %v", err)
	}
	if len(storedPriv) != 0 {
		t.Fatalf("expected empty raw_body_hash when omitted for privacy-class, got %d bytes", len(storedPriv))
	}
}

func TestWalletReplayLegacyUnprefixedRowRollingUpgrade(t *testing.T) {
	ctx := context.Background()
	store := newTestStore(t)
	now := fixedTime()

	createWalletSession(t, store, "acct_legacy_ws", "ws_legacy_1", 1000, 100)

	rawBodyHash := sha256.Sum256([]byte(`{"model":"llama","messages":[{"role":"user","content":"legacy body"}]}`))
	otherBodyHash := sha256.Sum256([]byte(`{"model":"llama","messages":[{"role":"user","content":"tampered body"}]}`))
	reqID := "44444444-4444-4444-8444-444444444444"

	// Seed a legacy pre-migration row with an unprefixed 32-byte SHA-256 raw_body_hash.
	if _, err := store.db.ExecContext(ctx, `
		INSERT INTO wallet_session_replays(
			session_id, account_id, request_id, method, canonical_route, semantic_headers_hash, raw_body_hash,
			body_bytes, metadata_client_ip, state, created_at, updated_at)
		VALUES(?, ?, ?, 'POST', '/v1/chat/completions', ?, ?, 64, '', 'metadata_only', ?, ?)`,
		"ws_legacy_1", "acct_legacy_ws", reqID, []byte("headers-legacy"), rawBodyHash[:],
		encodeTime(now), encodeTime(now),
	); err != nil {
		t.Fatalf("seed legacy replay row: %v", err)
	}

	baseReq := storage.WalletSessionMetadataAdmissionRequest{
		SessionID: "ws_legacy_1",
		AccountID: "acct_legacy_ws",
		Replay: storage.WalletSessionReplayMaterial{
			SessionID:           "ws_legacy_1",
			AccountID:           "acct_legacy_ws",
			RequestID:           reqID,
			Method:              "POST",
			CanonicalRoute:      "/v1/chat/completions",
			SemanticHeadersHash: []byte("headers-legacy"),
			RawBodyHash:         otherBodyHash[:],
			BodyBytes:           64,
		},
		CreatedAt: now,
	}

	// Mismatched retry must fail and leave the legacy row un-upgraded.
	if err := store.AdmitWalletSessionMetadata(ctx, baseReq); !errors.Is(err, storage.ErrWalletSessionReplayMismatch) {
		t.Fatalf("mismatched legacy retry: got %v, want ErrWalletSessionReplayMismatch", err)
	}
	var afterMismatch []byte
	if err := store.db.QueryRowContext(ctx, `SELECT raw_body_hash FROM wallet_session_replays WHERE session_id = ? AND request_id = ?`, "ws_legacy_1", reqID).Scan(&afterMismatch); err != nil {
		t.Fatalf("query after mismatch: %v", err)
	}
	if !bytes.Equal(afterMismatch, rawBodyHash[:]) {
		t.Fatalf("mismatched retry should not upgrade legacy row")
	}

	// Matching retry must return ErrWalletSessionReplayDuplicate and upgrade in place to hmacv1: || HMAC.
	matchReq := baseReq
	matchReq.Replay.RawBodyHash = rawBodyHash[:]
	if err := store.AdmitWalletSessionMetadata(ctx, matchReq); !errors.Is(err, storage.ErrWalletSessionReplayDuplicate) {
		t.Fatalf("matching legacy retry: got %v, want ErrWalletSessionReplayDuplicate", err)
	}
	var upgraded []byte
	if err := store.db.QueryRowContext(ctx, `SELECT raw_body_hash FROM wallet_session_replays WHERE session_id = ? AND request_id = ?`, "ws_legacy_1", reqID).Scan(&upgraded); err != nil {
		t.Fatalf("query upgraded: %v", err)
	}
	if !bytes.HasPrefix(upgraded, walletReplayBodyHashPrefix) || len(upgraded) != len(walletReplayBodyHashPrefix)+sha256.Size {
		t.Fatalf("expected upgraded 39-byte hmacv1: hash, got len=%d", len(upgraded))
	}

	// Subsequent identical retry matches upgraded row; mismatched retry still fails.
	if err := store.AdmitWalletSessionMetadata(ctx, matchReq); !errors.Is(err, storage.ErrWalletSessionReplayDuplicate) {
		t.Fatalf("second matching retry after upgrade: got %v, want ErrWalletSessionReplayDuplicate", err)
	}
	if err := store.AdmitWalletSessionMetadata(ctx, baseReq); !errors.Is(err, storage.ErrWalletSessionReplayMismatch) {
		t.Fatalf("mismatched retry after upgrade: got %v, want ErrWalletSessionReplayMismatch", err)
	}
}

func TestWalletReplayMasterKeyAndEmptyAccountRejected(t *testing.T) {
	ctx := context.Background()
	store := newTestStore(t)
	now := fixedTime()

	tx, err := store.beginImmediate(ctx)
	if err != nil {
		t.Fatalf("beginImmediate: %v", err)
	}
	defer tx.Rollback()

	if _, err := getOrCreateAccountContentHashKeyTx(ctx, tx, "", now); err == nil {
		t.Fatalf("expected error for empty accountID in getOrCreateAccountContentHashKeyTx")
	}

	rawHash := sha256.Sum256([]byte("body"))
	t.Setenv(contentHashMasterKeyEnv, "")
	noMaster, err := keyWalletReplayBodyHashTx(ctx, tx, "acct_master_gw", rawHash[:], now)
	if err != nil {
		t.Fatalf("keyWalletReplayBodyHashTx(no master): %v", err)
	}

	t.Setenv(contentHashMasterKeyEnv, "gateway-master-key-at-least-16-bytes")
	withMaster, err := keyWalletReplayBodyHashTx(ctx, tx, "acct_master_gw", rawHash[:], now)
	if err != nil {
		t.Fatalf("keyWalletReplayBodyHashTx(with master): %v", err)
	}
	if bytes.Equal(noMaster, withMaster) {
		t.Fatalf("expected master key to change derived wallet replay HMAC")
	}

	t.Setenv(contentHashMasterKeyEnv, "short")
	if _, err := keyWalletReplayBodyHashTx(ctx, tx, "acct_master_gw", rawHash[:], now); err == nil {
		t.Fatalf("expected error for master key shorter than 16 bytes")
	}
}
