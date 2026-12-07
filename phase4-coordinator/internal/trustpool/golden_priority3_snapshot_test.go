package trustpool_test

import (
	"context"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/trustpool"
)

// TestGoldenPriority3_PrePopulatedMultiPoolSnapshotReconstruct populates a
// SQLite DB with multiple pools in distinct states (created, frozen, retired),
// reopens a fresh trustpool.Store on the same DB, and verifies Reconstruct +
// RouteableSnapshots preserve every pool's exact state across restarts.
func TestGoldenPriority3_PrePopulatedMultiPoolSnapshotReconstruct(t *testing.T) {
	ctx := context.Background()
	db := openTrustPoolDB(t)
	store1, err := trustpool.NewStore(db)
	if err != nil {
		t.Fatalf("NewStore(1): %v", err)
	}

	ts := time.Unix(1800002000, 0).UTC()
	pCreated := newRootFixture(t)
	pFrozen := newRootFixture(t)
	pRetired := newRootFixture(t)

	nonceFrozen := issueRootNonce(t, store1, "creator-a", "approval-v1", ts.Add(time.Hour))

	events := []trustpool.DurableEvent{
		ev("p3-create-1", ts, trustpool.EventPoolCreated, pCreated.poolID, func(e *trustpool.DurableEvent) {
			e.CreatorAccountID = "creator-a"
			e.ApprovalRecordID = "approval-v1"
		}),
		ev("p3-create-2", ts.Add(time.Second), trustpool.EventPoolCreated, pFrozen.poolID, func(e *trustpool.DurableEvent) {
			e.CreatorAccountID = "creator-a"
			e.ApprovalRecordID = "approval-v1"
		}),
		signedRootRegistrationForIssue(t, "p3-root-2", ts.Add(2*time.Second), pFrozen.poolID, "creator-a", "approval-v1", nonceFrozen, pFrozen),
		ev("p3-create-3", ts.Add(3*time.Second), trustpool.EventPoolCreated, pRetired.poolID, func(e *trustpool.DurableEvent) {
			e.CreatorAccountID = "creator-a"
			e.ApprovalRecordID = "approval-v1"
		}),
		ev("p3-retire-3", ts.Add(4*time.Second), trustpool.EventLifecycleChanged, pRetired.poolID, func(e *trustpool.DurableEvent) {
			e.Lifecycle = trustpool.LifecycleRetired
		}),
		ev("p3-freeze-2", ts.Add(5*time.Second), trustpool.EventRootCompromiseFrozen, pFrozen.poolID, func(e *trustpool.DurableEvent) {
			e.CreatorAccountID = "creator-a"
			e.RootIssuerPublicKeyFingerprint = pFrozen.fingerprint
			e.Reason = trustpool.RootCompromiseFreezeReason
		}),
	}
	for _, e := range events {
		if _, _, _, err := store1.AppendValidatedEvent(ctx, e); err != nil {
			t.Fatalf("AppendValidatedEvent(%s): %v", e.OperationID, err)
		}
	}

	// Simulate coordinator restart on the pre-populated SQLite DB
	store2, err := trustpool.NewStore(db)
	if err != nil {
		t.Fatalf("NewStore(2): %v", err)
	}
	reconstructed, err := store2.Reconstruct(ctx)
	if err != nil {
		t.Fatalf("Reconstruct after restart: %v", err)
	}

	if got := reconstructed.Pools[pCreated.poolID].Lifecycle; got != trustpool.LifecycleCreated {
		t.Fatalf("pCreated lifecycle=%q, want created", got)
	}
	if got := reconstructed.Pools[pFrozen.poolID].CreatorGateReason; got != trustpool.RootCompromiseFreezeReason {
		t.Fatalf("pFrozen CreatorGateReason=%q, want %q", got, trustpool.RootCompromiseFreezeReason)
	}
	if got := reconstructed.Pools[pRetired.poolID].Lifecycle; got != trustpool.LifecycleRetired {
		t.Fatalf("pRetired lifecycle=%q, want retired", got)
	}
	for _, snap := range reconstructed.RouteableSnapshots() {
		if snap.Routeable {
			t.Fatalf("non-active pool %q unexpectedly marked Routeable=true", snap.PoolID)
		}
	}
}
