package auth_test

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
)

func TestOwnerSelfProbeGate_OwnershipAndRateLimit(t *testing.T) {
	store, err := auth.OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	ctx := context.Background()
	base := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	if err := store.UpsertGitHubIdentity(ctx, 42, "owner", base); err != nil {
		t.Fatal(err)
	}
	if err := store.UpsertGitHubIdentity(ctx, 99, "stranger", base); err != nil {
		t.Fatal(err)
	}
	if _, err := store.DB().ExecContext(ctx, `INSERT INTO provider_ownership (provider_id, github_user_id) VALUES ('studio-1', 42)`); err != nil {
		t.Fatal(err)
	}

	gate := auth.NewOwnerSelfProbeGate(2, time.Hour)

	// 1. Non-owner is denied and must NOT consume owner's rate-limit budget.
	for i := 0; i < 5; i++ {
		dec, err := gate.Authorize(ctx, store, "studio-1", 99, base.Add(time.Duration(i)*time.Second))
		if err != nil || dec.Allowed || dec.Reason != "not_provider_owner" {
			t.Fatalf("stranger attempt %d = (%+v, %v), want not_provider_owner", i, dec, err)
		}
	}

	// 2. Owner succeeds up to window limit (2), with zero-charge/credit/emission invariants.
	for i := 0; i < 2; i++ {
		dec, err := gate.Authorize(ctx, store, "studio-1", 42, base.Add(time.Duration(i)*time.Minute))
		if err != nil || !dec.Allowed || !dec.ZeroCharge || !dec.ZeroCredit || !dec.ZeroEmission {
			t.Fatalf("owner attempt %d = (%+v, %v), want allowed zero-charge/credit/emission", i, dec, err)
		}
	}

	// 3. Third probe within window is rate-limited.
	dec, err := gate.Authorize(ctx, store, "studio-1", 42, base.Add(5*time.Minute))
	if err != nil || dec.Allowed || dec.Reason != "rate_limited" || dec.RetryAfter <= 0 {
		t.Fatalf("third probe = (%+v, %v), want rate_limited with positive RetryAfter", dec, err)
	}

	// 4. After window expires, owner can probe again.
	dec, err = gate.Authorize(ctx, store, "studio-1", 42, base.Add(61*time.Minute))
	if err != nil || !dec.Allowed {
		t.Fatalf("post-window probe = (%+v, %v), want allowed", dec, err)
	}

	// 5. Zero-value gate fails closed without panicking.
	var zeroGate auth.OwnerSelfProbeGate
	if ok, _ := zeroGate.Allow("studio-1", base); ok {
		t.Fatal("zero-value OwnerSelfProbeGate must fail closed")
	}

	// 6. Non-monotonic timestamps (NTP backward jump) still evict expired slots.
	ntpGate := auth.NewOwnerSelfProbeGate(2, time.Hour)
	if ok, _ := ntpGate.Allow("studio-1", base.Add(10*time.Minute)); !ok {
		t.Fatal("expected first NTP probe allowed")
	}
	if ok, _ := ntpGate.Allow("studio-1", base); !ok {
		t.Fatal("expected second (earlier) NTP probe allowed")
	}
	if ok, _ := ntpGate.Allow("studio-1", base.Add(65*time.Minute)); !ok {
		t.Fatal("expected expired earlier timestamp to be pruned despite non-monotonic order")
	}
}
