package auth_test

import (
	"context"
	"errors"
	"path/filepath"
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/auth"
)

func TestProviderTokenScope_MintValidateAndDowngrade(t *testing.T) {
	store, err := auth.OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	ctx := context.Background()

	// 1. Mint a least-privilege host-only token.
	_, hostToken, err := store.MintScopedProviderToken(ctx, "headless-mini-1", "Headless Mini 1", auth.TokenScopeProviderHost)
	if err != nil {
		t.Fatalf("MintScopedProviderToken(host): %v", err)
	}
	// Host token still passes WS / standard ValidateToken.
	pid, valid, err := store.ValidateToken(ctx, hostToken)
	if err != nil || !valid || pid != "headless-mini-1" {
		t.Fatalf("ValidateToken(host) = (%q, %v, %v), want (headless-mini-1, true, nil)", pid, valid, err)
	}
	// ValidateTokenWithScope reports provider_host.
	pid, scope, valid, err := store.ValidateTokenWithScope(ctx, hostToken)
	if err != nil || !valid || pid != "headless-mini-1" || scope != auth.TokenScopeProviderHost {
		t.Fatalf("ValidateTokenWithScope(host) = (%q, %q, %v, %v)", pid, scope, valid, err)
	}

	// 2. Mint a default/full token (empty scope normalizes to provider_full).
	_, fullToken, err := store.MintScopedProviderToken(ctx, "studio-main-1", "Studio Main 1", "")
	if err != nil {
		t.Fatalf("MintScopedProviderToken(full): %v", err)
	}
	pid, scope, valid, err = store.ValidateTokenWithScope(ctx, fullToken)
	if err != nil || !valid || pid != "studio-main-1" || scope != auth.TokenScopeProviderFull {
		t.Fatalf("ValidateTokenWithScope(full) = (%q, %q, %v, %v)", pid, scope, valid, err)
	}

	// 3. Downgrade full token to provider_host in-place without rotation.
	if err := store.SetActiveTokenScope(ctx, "studio-main-1", auth.TokenScopeProviderHost); err != nil {
		t.Fatalf("SetActiveTokenScope: %v", err)
	}
	_, scope, valid, err = store.ValidateTokenWithScope(ctx, fullToken)
	if err != nil || !valid || scope != auth.TokenScopeProviderHost {
		t.Fatalf("after downgrade: scope=%q valid=%v err=%v", scope, valid, err)
	}

	// 4. Reject invalid scope on mint and update.
	if _, _, err := store.MintScopedProviderToken(ctx, "bad-scope-1", "Bad", "admin_all"); !errors.Is(err, auth.ErrInvalidTokenScope) {
		t.Fatalf("expected ErrInvalidTokenScope, got %v", err)
	}
	if err := store.SetActiveTokenScope(ctx, "studio-main-1", "bogus"); !errors.Is(err, auth.ErrInvalidTokenScope) {
		t.Fatalf("expected ErrInvalidTokenScope on update, got %v", err)
	}

	// 5. Reject empty scope on SetActiveTokenScope (must not silently upgrade).
	if err := store.SetActiveTokenScope(ctx, "studio-main-1", ""); !errors.Is(err, auth.ErrInvalidTokenScope) {
		t.Fatalf("expected ErrInvalidTokenScope on empty SetActiveTokenScope, got %v", err)
	}
	if _, scope, valid, err := store.ValidateTokenWithScope(ctx, fullToken); err != nil || !valid || scope != auth.TokenScopeProviderHost {
		t.Fatalf("empty SetActiveTokenScope mutated scope: scope=%q valid=%v err=%v", scope, valid, err)
	}

	// 6. App-track reissue of a provider_host token MUST preserve provider_host
	// (no privilege escalation to provider_full).
	reissued, err := store.MintProviderTokenAppTrack(ctx, "headless-mini-1", &hostToken, nil)
	if err != nil {
		t.Fatalf("MintProviderTokenAppTrack(host): %v", err)
	}
	pid, scope, valid, err = store.ValidateTokenWithScope(ctx, reissued)
	if err != nil || !valid || pid != "headless-mini-1" || scope != auth.TokenScopeProviderHost {
		t.Fatalf("reissued host token escalated or invalid: pid=%q scope=%q valid=%v err=%v", pid, scope, valid, err)
	}

	// 7. Updating scope for unknown provider fails closed with ErrNoActiveToken.
	if err := store.SetActiveTokenScope(ctx, "nonexistent-provider", auth.TokenScopeProviderHost); !errors.Is(err, auth.ErrNoActiveToken) {
		t.Fatalf("expected ErrNoActiveToken, got %v", err)
	}
}
