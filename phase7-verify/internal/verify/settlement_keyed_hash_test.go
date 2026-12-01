package verify

import (
	"bytes"
	"testing"
)

func TestVerifySettlementReceiptWithKeyedOutputHash(t *testing.T) {
	fixtures := loadSettlementFixtures(t)
	if len(fixtures.ReceiptTuples) == 0 {
		t.Fatal("missing v0.4 settlement receipt fixtures")
	}
	pubkey := decodeSettlementPubkey(t, fixtures.ProviderReceiptPubkeyB64)
	tuple := fixtures.ReceiptTuples[0]
	input := settlementInputFromFixture(t, fixtures, tuple, pubkey)

	rawOutputHash := input.OutputHash
	keyA := bytes.Repeat([]byte{0x41}, 32)
	keyB := bytes.Repeat([]byte{0x42}, 32)
	keyedOutputA := KeyedContentHashHex(keyA, ContentHashDomainOutput, rawOutputHash)
	keyedOutputB := KeyedContentHashHex(keyB, ContentHashDomainOutput, rawOutputHash)

	if keyedOutputA == rawOutputHash || keyedOutputA == keyedOutputB {
		t.Fatalf("expected distinct keyed output hashes: raw=%s A=%s B=%s", rawOutputHash, keyedOutputA, keyedOutputB)
	}

	input.OutputHash = keyedOutputA
	input.OutputHashKey = keyA
	got := VerifySettlementReceipt(input)
	if got.Outcome != SettlementOutcomeVerified || got.ReceiptResult != SettlementReceiptResultValid {
		t.Fatalf("keyed output verification failed: outcome=%s/%s reason=%s", got.Outcome, got.ReceiptResult, got.Reason)
	}
	if got.Facts == nil || got.Facts.OutputHash != keyedOutputA || got.Facts.OutputHash == rawOutputHash {
		t.Fatalf("Facts.OutputHash=%v, want keyed %s (not raw %s)", got.Facts, keyedOutputA, rawOutputHash)
	}

	// Wrong account key must fail with output_hash_mismatch.
	input.OutputHashKey = keyB
	mismatch := VerifySettlementReceipt(input)
	if mismatch.Outcome != SettlementOutcomeQuarantined || mismatch.Reason != "output_hash_mismatch" {
		t.Fatalf("expected output_hash_mismatch for wrong key, got outcome=%s reason=%s", mismatch.Outcome, mismatch.Reason)
	}
}
