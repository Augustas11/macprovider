package billing

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"strings"
	"testing"
)

func signTestV04ReceiptHeader(t *testing.T, priv ed25519.PrivateKey, tuple map[string]any) string {
	t.Helper()
	_, canonical, err := CanonicalSHA256Hex(tuple)
	if err != nil {
		t.Fatalf("CanonicalSHA256Hex: %v", err)
	}
	sig := ed25519.Sign(priv, canonical)
	return base64.StdEncoding.EncodeToString(canonical) + "." + base64.StdEncoding.EncodeToString(sig)
}

func TestKeyedPromptAndOutputHashesDifferAcrossAccounts(t *testing.T) {
	ctx := context.Background()
	_, store := newRequestAndBillingStores(t)

	rawPromptDigestBytes := sha256.Sum256([]byte(`{"messages":[{"content":"secret prompt","role":"user"}],"model":"llama"}`))
	rawPromptHash := hex.EncodeToString(rawPromptDigestBytes[:])

	scopeA := AccountScopeForSettlement("acct_alpha")
	scopeB := AccountScopeForSettlement("acct_beta")

	promptHashA1, err := store.KeyPromptHash(ctx, scopeA, rawPromptHash)
	if err != nil {
		t.Fatalf("KeyPromptHash(A1): %v", err)
	}
	promptHashA2, err := store.KeyPromptHash(ctx, scopeA, rawPromptHash)
	if err != nil {
		t.Fatalf("KeyPromptHash(A2): %v", err)
	}
	promptHashB, err := store.KeyPromptHash(ctx, scopeB, rawPromptHash)
	if err != nil {
		t.Fatalf("KeyPromptHash(B): %v", err)
	}

	if len(promptHashA1) != 64 || len(promptHashB) != 64 {
		t.Fatalf("expected 64-hex keyed prompt hashes, got len=%d and len=%d", len(promptHashA1), len(promptHashB))
	}
	if promptHashA1 != promptHashA2 {
		t.Fatalf("same account produced non-deterministic prompt hash: %s != %s", promptHashA1, promptHashA2)
	}
	if promptHashA1 == rawPromptHash || promptHashB == rawPromptHash {
		t.Fatalf("keyed prompt hash must not equal unsalted SHA-256 %s", rawPromptHash)
	}
	if promptHashA1 == promptHashB {
		t.Fatalf("identical prompt across different accounts produced identical hash %s", promptHashA1)
	}

	// Verify identical settlement outputs from two different accounts store
	// different per-account keyed HMAC digests and never the unsalted SHA-256.
	output := testSettlementOutput()
	rawOutputHash, _, err := output.Digest()
	if err != nil {
		t.Fatalf("output.Digest: %v", err)
	}
	attemptA := SettlementAttemptOutput{
		AccountScope:          scopeA,
		RequestID:             "req-hmac-1",
		AttemptN:              0,
		ProviderID:            "prov-1",
		Output:                output,
		OutputAvailable:       true,
		Usage:                 testSettlementUsage(),
		UsageSource:           UsageSourceCoordinatorObserved,
		TerminalStateTSUnixMS: 1716768001000,
	}
	attemptB := attemptA
	attemptB.AccountScope = scopeB

	storedOutA, err := store.InsertSettlementAttemptOutput(ctx, attemptA)
	if err != nil {
		t.Fatalf("InsertSettlementAttemptOutput(A): %v", err)
	}
	storedOutB, err := store.InsertSettlementAttemptOutput(ctx, attemptB)
	if err != nil {
		t.Fatalf("InsertSettlementAttemptOutput(B): %v", err)
	}
	if storedOutA == rawOutputHash || storedOutB == rawOutputHash {
		t.Fatalf("stored output_hash must not equal unsalted SHA-256 %s", rawOutputHash)
	}
	if storedOutA == storedOutB {
		t.Fatalf("identical output across different accounts produced identical output_hash %s", storedOutA)
	}

	// Verify SQLite rows directly hold the keyed values and never the raw hash.
	var dbOutA, dbOutB string
	if err := store.db.QueryRowContext(ctx, `SELECT output_hash FROM settlement_attempt_outputs WHERE account_scope = ? AND request_id = ?`, scopeA, "req-hmac-1").Scan(&dbOutA); err != nil {
		t.Fatalf("query dbOutA: %v", err)
	}
	if err := store.db.QueryRowContext(ctx, `SELECT output_hash FROM settlement_attempt_outputs WHERE account_scope = ? AND request_id = ?`, scopeB, "req-hmac-1").Scan(&dbOutB); err != nil {
		t.Fatalf("query dbOutB: %v", err)
	}
	if dbOutA != storedOutA || dbOutB != storedOutB || dbOutA == rawOutputHash || dbOutB == rawOutputHash {
		t.Fatalf("SQLite output_hash mismatch or unsalted: A=%s B=%s raw=%s", dbOutA, dbOutB, rawOutputHash)
	}
}

func TestPrivacyClassRelayBlindStoresNoPlaintextContentHash(t *testing.T) {
	ctx := context.Background()
	_, store := newRequestAndBillingStores(t)

	scope := AccountScopeForSettlement("acct_privacy")
	ciphertextDigest := strings.Repeat("c", 64)
	attempt := SettlementAttemptOutput{
		AccountScope:          scope,
		RequestID:             "req-priv-1",
		AttemptN:              0,
		ProviderID:            "prov-priv",
		OutputAvailable:       true,
		UsageSource:           UsageSourceCoordinatorObserved,
		TerminalStateTSUnixMS: 1716768001000,
		Output: SettlementOutput{
			Available:                true,
			OutputPrefixStartByte:    0,
			OutputPrefixEndByte:      256,
			TerminalState:            TerminalStateNormalDone,
			RelayBlindResponseSHA256: ciphertextDigest,
		},
		Usage: SettlementUsage{
			BillableInputTokens:  10,
			BillableOutputTokens: 20,
			DeliveredOutputBytes: 256,
			ObservedInputTokens:  10,
			ObservedOutputTokens: 20,
		},
	}

	gotHash, err := store.InsertSettlementAttemptOutput(ctx, attempt)
	if err != nil {
		t.Fatalf("InsertSettlementAttemptOutput(privacy): %v", err)
	}
	if gotHash != ciphertextDigest {
		t.Fatalf("relay-blind ciphertext digest changed: got %s want %s", gotHash, ciphertextDigest)
	}
	var canonicalJSON sql.NullString
	if err := store.db.QueryRowContext(ctx, `SELECT settlement_output_canonical_json FROM settlement_attempt_outputs WHERE account_scope = ? AND request_id = ?`, scope, "req-priv-1").Scan(&canonicalJSON); err != nil {
		t.Fatalf("query canonical json: %v", err)
	}
	if canonicalJSON.Valid && canonicalJSON.String != "" {
		t.Fatalf("privacy-class attempt must not store plaintext canonical output JSON, got %q", canonicalJSON.String)
	}
	var keyCount int
	if err := store.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM account_content_hash_keys WHERE account_scope = ?`, scope).Scan(&keyCount); err != nil {
		t.Fatalf("query account_content_hash_keys: %v", err)
	}
	if keyCount != 0 {
		t.Fatalf("privacy-class relay-blind attempt should not create plaintext content hash key, count=%d", keyCount)
	}
}

func TestKeyedOutputHashSettlementReceiptVerification(t *testing.T) {
	ctx := context.Background()
	_, store := newRequestAndBillingStores(t)

	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	keyID, err := ReceiptKeyID(pub)
	if err != nil {
		t.Fatalf("ReceiptKeyID: %v", err)
	}

	scope := AccountScopeForSettlement("acct_settlement_hmac")
	rawPromptHash := strings.Repeat("a", 64)
	keyedPromptHash, err := store.KeyPromptHash(ctx, scope, rawPromptHash)
	if err != nil {
		t.Fatalf("KeyPromptHash: %v", err)
	}

	snapshot := testRouteSnapshot()
	snapshot.AccountScope = scope
	snapshot.RequestID = "req-settle-hmac-1"
	snapshot.AttemptN = 0
	snapshot.ProviderID = "prov-hmac-1"
	snapshot.ProviderReceiptKeyID = keyID
	snapshot.PromptHash = keyedPromptHash
	routeDigest, err := store.InsertRouteSnapshot(ctx, snapshot)
	if err != nil {
		t.Fatalf("InsertRouteSnapshot: %v", err)
	}

	attempt := SettlementAttemptOutput{
		AccountScope:          scope,
		RequestID:             snapshot.RequestID,
		AttemptN:              snapshot.AttemptN,
		ProviderID:            snapshot.ProviderID,
		Output:                testSettlementOutput(),
		OutputAvailable:       true,
		Usage:                 testSettlementUsage(),
		UsageSource:           UsageSourceCoordinatorObserved,
		TerminalStateTSUnixMS: snapshot.RequestStartTSUnixMS + 100,
	}
	rawOutputHash, _, err := attempt.Output.Digest()
	if err != nil {
		t.Fatalf("attempt.Output.Digest: %v", err)
	}
	keyedOutputHash, err := store.InsertSettlementAttemptOutput(ctx, attempt)
	if err != nil {
		t.Fatalf("InsertSettlementAttemptOutput: %v", err)
	}
	if keyedOutputHash == rawOutputHash {
		t.Fatalf("expected keyed output hash != raw output hash")
	}

	// Provider signs ephemeral raw output_hash and coordinator-supplied keyed prompt_hash.
	header := signTestV04ReceiptHeader(t, priv, map[string]any{
		"account_scope":                 scope,
		"attempt_n":                     snapshot.AttemptN,
		"catalog_body_digest":           snapshot.CatalogBodyDigest,
		"catalog_id":                    snapshot.CatalogID,
		"expected_catalog_model_hash":   snapshot.ExpectedCatalogModelHash,
		"issued_at_unix_ms":             snapshot.RequestStartTSUnixMS + 50,
		"model_hash":                    snapshot.ProviderReportedModelHash,
		"model_id":                      snapshot.ModelID,
		"output_hash":                   rawOutputHash,
		"output_prefix_end_byte":        attempt.Output.OutputPrefixEndByte,
		"output_prefix_start_byte":      attempt.Output.OutputPrefixStartByte,
		"prompt_hash":                   keyedPromptHash,
		"provider_id":                   snapshot.ProviderID,
		"provider_receipt_key_id":       keyID,
		"receipt_version":               "4",
		"request_id":                    snapshot.RequestID,
		"route_snapshot_digest":         routeDigest,
		"route_snapshot_mode":           snapshot.RouteSnapshotMode,
		"route_snapshot_policy_version": snapshot.RouteSnapshotPolicyVersion,
		"signature_key_alg":             "Ed25519",
		"terminal_state":                attempt.Output.TerminalState,
		"terminal_state_ts_unix_ms":     attempt.TerminalStateTSUnixMS,
		"usage": map[string]any{
			"billable_input_tokens":  attempt.Usage.BillableInputTokens,
			"billable_output_tokens": attempt.Usage.BillableOutputTokens,
			"delivered_output_bytes": attempt.Usage.DeliveredOutputBytes,
			"observed_input_tokens":  attempt.Usage.ObservedInputTokens,
			"observed_output_tokens": attempt.Usage.ObservedOutputTokens,
		},
	})

	state, err := store.IngestSettlementReceipt(ctx, SettlementReceiptIngestionInput{
		SettlementReceiptIdentity: SettlementReceiptIdentity{
			AccountScope: scope,
			RequestID:    snapshot.RequestID,
			AttemptN:     snapshot.AttemptN,
			ProviderID:   snapshot.ProviderID,
		},
		Header:                header,
		ProviderReceiptPubkey: pub,
		receiptReceivedUnixMS: attempt.TerminalStateTSUnixMS + 100,
	})
	if err != nil {
		t.Fatalf("IngestSettlementReceipt: %v", err)
	}
	if state.SettlementOutcome != SettlementOutcomeVerified || state.ReceiptResult != SettlementReceiptResultValid {
		t.Fatalf("outcome=%s/%s reason=%s, want verified/valid", state.SettlementOutcome, state.ReceiptResult, state.Reason)
	}
	if !state.Checks.PromptHashMatched || !state.Checks.OutputHashMatched {
		t.Fatalf("expected prompt and output hashes matched: %#v", state.Checks)
	}
	if state.OutputHash != keyedOutputHash || state.OutputHash == rawOutputHash {
		t.Fatalf("verdict output_hash=%s, want keyed %s (not raw %s)", state.OutputHash, keyedOutputHash, rawOutputHash)
	}
	if state.PromptHash != keyedPromptHash || state.PromptHash == rawPromptHash {
		t.Fatalf("verdict prompt_hash=%s, want keyed %s (not raw %s)", state.PromptHash, keyedPromptHash, rawPromptHash)
	}

	// Confirm persisted SQLite verdict holds only the keyed hashes.
	var verdictPrompt, verdictOutput string
	if err := store.db.QueryRowContext(ctx, `
SELECT prompt_hash, output_hash
  FROM settlement_receipt_verdicts
 WHERE account_scope_hash = ? AND request_id = ?`,
		SettlementAccountScopeHash(scope), snapshot.RequestID,
	).Scan(&verdictPrompt, &verdictOutput); err != nil {
		t.Fatalf("query settlement_receipt_verdicts: %v", err)
	}
	if verdictPrompt != keyedPromptHash || verdictOutput != keyedOutputHash {
		t.Fatalf("persisted verdict hashes=(%s,%s), want keyed (%s,%s)", verdictPrompt, verdictOutput, keyedPromptHash, keyedOutputHash)
	}
}
