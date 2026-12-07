package verify

import (
	"crypto/ed25519"
	"encoding/base64"
	"testing"
)

func TestSplitSettlementHeaderRejectsWhitespace(t *testing.T) {
	sig := make([]byte, ed25519.SignatureSize)
	tupleB64 := base64.StdEncoding.EncodeToString([]byte(`{"ok":true}`))
	sigB64 := base64.StdEncoding.EncodeToString(sig)

	if _, _, err := splitSettlementHeader(tupleB64 + "." + sigB64); err != nil {
		t.Fatalf("valid settlement header rejected: %v", err)
	}
	for _, bad := range []string{
		tupleB64 + "\r\n." + sigB64,
		tupleB64 + "." + sigB64 + "\n",
		tupleB64 + " ." + sigB64,
	} {
		if _, _, err := splitSettlementHeader(bad); err == nil {
			t.Fatalf("expected whitespace-smuggled header %q to be rejected", bad)
		}
	}
}
