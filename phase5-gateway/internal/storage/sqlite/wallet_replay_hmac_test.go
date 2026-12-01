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
