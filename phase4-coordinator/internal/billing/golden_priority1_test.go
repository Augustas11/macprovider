package billing

import (
	"crypto/ed25519"
	"encoding/base64"
	"testing"
)

func TestSplitSettlementReceiptEnvelopeRejectsWhitespace(t *testing.T) {
	sig := make([]byte, ed25519.SignatureSize)
	tupleB64 := base64.StdEncoding.EncodeToString([]byte(`{"ok":true}`))
	sigB64 := base64.StdEncoding.EncodeToString(sig)

	// Valid envelope succeeds
	if _, _, err := splitSettlementReceiptEnvelope(tupleB64 + "." + sigB64); err != nil {
		t.Fatalf("valid envelope rejected: %v", err)
	}

	// Embedded CR/LF/space/tab must fail closed
	for _, bad := range []string{
		tupleB64 + "\r\n." + sigB64,
		tupleB64 + "." + sigB64 + "\n",
		" " + tupleB64 + "." + sigB64,
		tupleB64 + ".\t" + sigB64,
	} {
		if _, _, err := splitSettlementReceiptEnvelope(bad); err == nil {
			t.Fatalf("expected whitespace-smuggled envelope %q to be rejected", bad)
		}
	}
}

func TestComputeRoutedBoundCreditsRoundsUpSmallPositiveTokens(t *testing.T) {
	rate := RateCardEntry{
		PromptCreditsPerMtok:     100,
		CompletionCreditsPerMtok: 200,
	}
	bound, err := ComputeRoutedBoundCredits(1, 1, rate, 1_000_000)
	if err != nil {
		t.Fatalf("ComputeRoutedBoundCredits: %v", err)
	}
	if bound != 1 {
		t.Fatalf("bound=%d, want 1 (ceiling division for small positive token budget)", bound)
	}
}
