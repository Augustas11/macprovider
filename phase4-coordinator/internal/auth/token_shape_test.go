package auth_test

import (
	"bytes"
	"context"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
)

// Every provider token issuer must produce a bearer that IsProviderTokenShape
// accepts; the WS credential overflow pool drops anything else without I/O.
func TestEveryProviderTokenIssuerMatchesTokenShape(t *testing.T) {
	store, err := auth.OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	ctx := context.Background()
	now := time.Now().UTC()

	tokens := map[string]string{}
	if _, tok, err := store.IssueToken(ctx, "shape-issue", "issue"); err != nil {
		t.Fatalf("IssueToken: %v", err)
	} else {
		tokens["IssueToken"] = tok
	}
	if _, tok, err := store.IssueSelfServeToken(ctx, "shape-self", "self", "", auth.ReferralPolicy{}); err != nil {
		t.Fatalf("IssueSelfServeToken: %v", err)
	} else {
		tokens["IssueSelfServeToken"] = tok
	}
	if _, tok, err := store.MintScopedProviderToken(ctx, "shape-scoped", "scoped", auth.TokenScopeProviderHost); err != nil {
		t.Fatalf("MintScopedProviderToken: %v", err)
	} else {
		tokens["MintScopedProviderToken"] = tok
	}
	if tok, err := store.MintProviderTokenAppTrack(ctx, "shape-apptrack", nil, nil); err != nil {
		t.Fatalf("MintProviderTokenAppTrack: %v", err)
	} else {
		tokens["MintProviderTokenAppTrack"] = tok
	}
	if mint, err := store.MintAdmissionTokenAndPairOT(ctx, "shape-admission", "admission", now); err != nil {
		t.Fatalf("MintAdmissionTokenAndPairOT: %v", err)
	} else {
		tokens["MintAdmissionTokenAndPairOT"] = mint.ProviderToken
	}
	if mint, err := store.MintBootstrapToken(ctx, bootstrapRequest("shape-bootstrap", "192.0.2.90", bytes.Repeat([]byte{0x90}, 32), now)); err != nil {
		t.Fatalf("MintBootstrapToken: %v", err)
	} else {
		tokens["MintBootstrapToken"] = mint.ProviderToken
	}

	for issuer, tok := range tokens {
		if !auth.IsProviderTokenShape(tok) {
			t.Errorf("%s issued %d-char token outside IsProviderTokenShape", issuer, len(tok))
		}
	}
}

func TestIsProviderTokenShapeRejectsJunk(t *testing.T) {
	for _, tok := range []string{
		"",
		strings.Repeat("a", 63),
		strings.Repeat("a", 65),
		strings.Repeat("A", 64),
		strings.Repeat("g", 64),
		" " + strings.Repeat("a", 63),
		"Bearer " + strings.Repeat("a", 64),
	} {
		if auth.IsProviderTokenShape(tok) {
			t.Errorf("IsProviderTokenShape(%q) = true", tok)
		}
	}
	if !auth.IsProviderTokenShape(strings.Repeat("0123456789abcdef", 4)) {
		t.Fatal("64 lowercase hex rejected")
	}
}

// EstablishedProviderToken accepts only a used token older than the cutoff.
func TestEstablishedProviderToken(t *testing.T) {
	store, err := auth.OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	ctx := context.Background()
	_, tok, err := store.IssueSelfServeToken(ctx, "established-1", "e", "", auth.ReferralPolicy{})
	if err != nil {
		t.Fatal(err)
	}
	cutoff := time.Now().UTC().Add(-24 * time.Hour)
	check := func(name string, want bool) {
		t.Helper()
		id, ok, err := store.EstablishedProviderToken(ctx, tok, cutoff)
		if err != nil || ok != want {
			t.Fatalf("%s: got (%q, %v, %v), want established=%v", name, id, ok, err, want)
		}
	}
	check("fresh unused", false)
	if err := store.MarkTokenUsed(ctx, tok); err != nil {
		t.Fatal(err)
	}
	check("fresh used", false)
	if _, err := store.DB().ExecContext(ctx, `UPDATE provider_tokens SET created_at = ? WHERE provider_id = ?`,
		time.Now().UTC().Add(-48*time.Hour).Format(time.RFC3339), "established-1"); err != nil {
		t.Fatal(err)
	}
	check("aged used", true)
	if _, ok, err := store.EstablishedProviderToken(ctx, strings.Repeat("ab", 32), cutoff); ok || err != nil {
		t.Fatalf("unknown token: ok=%v err=%v", ok, err)
	}
	if _, err := store.DB().ExecContext(ctx, `UPDATE provider_tokens SET revoked_at = created_at WHERE provider_id = ?`, "established-1"); err != nil {
		t.Fatal(err)
	}
	check("revoked", false)
}
