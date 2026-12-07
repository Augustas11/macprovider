package billing

import (
	"context"
	"testing"
	"time"
)

// TestGoldenPriority3_RealClaimPayoutReadyEndToEnd exercises the full
// real settlement -> ledger_payout_ready -> ClaimPayoutReady pipeline and
// proves double-claim protection (second claim returns claimed=false).
func TestGoldenPriority3_RealClaimPayoutReadyEndToEnd(t *testing.T) {
	_, store := newRequestAndBillingStores(t)
	ctx := context.Background()
	start := time.Date(2026, 6, 1, 0, 0, 0, 0, time.UTC)

	insertCreditWithOperator(t, store.db, "p3-claim-req-1", "prov-p3-claim", start.Add(time.Hour), 1_000_000)
	if err := store.RunSettlement(ctx, SettlementConfig{CadenceDays: 7, MinPayoutCredits: 500_000}, start, start.AddDate(0, 0, 7)); err != nil {
		t.Fatalf("RunSettlement: %v", err)
	}
	payoutID := scalar(t, store.db, `SELECT id FROM ledger_payout_ready WHERE provider_id = 'prov-p3-claim'`)
	expectedGross := scalar(t, store.db, `SELECT gross_credits FROM ledger_payout_ready WHERE id = ?`, payoutID)

	claimed, err := store.ClaimPayoutReady(ctx, payoutID, expectedGross, "0xtxhash_p3_1", "USDC-BASE")
	if err != nil || !claimed {
		t.Fatalf("first ClaimPayoutReady: claimed=%v err=%v", claimed, err)
	}

	var status, extID string
	if err := store.db.QueryRowContext(ctx, `SELECT status, payout_external_id FROM ledger_payout_ready WHERE id = ?`, payoutID).Scan(&status, &extID); err != nil {
		t.Fatalf("read claimed row: %v", err)
	}
	if status != "consumed" || extID != "0xtxhash_p3_1" {
		t.Fatalf("claimed row status=%q extID=%q, want consumed/0xtxhash_p3_1", status, extID)
	}

	// Second claim on already-consumed row must return claimed=false
	claimedAgain, err := store.ClaimPayoutReady(ctx, payoutID, expectedGross, "0xtxhash_p3_2", "USDC-BASE")
	if err != nil {
		t.Fatalf("second ClaimPayoutReady err=%v", err)
	}
	if claimedAgain {
		t.Fatalf("expected second ClaimPayoutReady on consumed row to return claimed=false")
	}
}
