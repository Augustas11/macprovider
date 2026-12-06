package billing

import (
	"context"
	"errors"
	"net/http"
	"testing"
	"time"
)

func openTestBillingStore(t *testing.T) *Store {
	t.Helper()
	_, store := newRequestAndBillingStores(t)
	return store
}

func seedPrepaidAccount(t *testing.T, store *Store, accountID string, paidCredits int64) {
	t.Helper()
	ctx := context.Background()
	now := time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)
	_, err := store.BeginPrepaidPayment(ctx, PrepaidPayment{
		Payer:         "0xpayer-" + accountID,
		Nonce:         "0xnonce-" + accountID,
		AccountID:     accountID,
		PayTo:         "0xrecipient",
		AmountCredits: paidCredits,
		FromBlock:     1,
		ValidBefore:   now.Add(time.Hour).Unix(),
	}, now)
	if err != nil {
		t.Fatalf("BeginPrepaidPayment: %v", err)
	}
	if err := store.CreditPrepaidPayment(ctx, "0xpayer-"+accountID, "0xnonce-"+accountID, "0xtx", now); err != nil {
		t.Fatalf("CreditPrepaidPayment: %v", err)
	}
}

func seedAllowanceGrant(t *testing.T, store *Store, accountID, day string, granted int64) {
	t.Helper()
	ctx := context.Background()
	if _, err := store.db.ExecContext(ctx, `
INSERT INTO allowance_refresh_runs (
    day, budget_credits, credits_per_malibu, per_account_cap_credits, stake_source,
    total_stake_units, total_raw_credits, total_granted_credits, scale_ppm, account_count, created_at_utc
) VALUES (?, ?, 1, ?, 'test', 1, ?, ?, 1000000, 1, ?)
ON CONFLICT(day) DO NOTHING`,
		day, granted*10, granted*2, granted, granted, "2026-12-06T00:00:00Z"); err != nil {
		t.Fatalf("insert allowance_refresh_runs: %v", err)
	}
	if _, err := store.db.ExecContext(ctx, `
INSERT INTO allowance_grants (account_id, day, github_user_id, stake_units, raw_credits, granted_credits, created_at_utc)
VALUES (?, ?, 123, 1, ?, ?, ?)`,
		accountID, day, granted, granted, "2026-12-06T00:00:00Z"); err != nil {
		t.Fatalf("insert allowance_grants: %v", err)
	}
}

func TestRoutedBillingJointPrepaidBalanceAndCompatFloor(t *testing.T) {
	store := openTestBillingStore(t)
	ctx := context.Background()
	now := time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)

	seedPrepaidAccount(t, store, "acct-prepaid", 500)

	// Hold 300 locally via AdmitPrepaid so 200 remains available.
	d, err := store.AdmitPrepaid(ctx, "acct-prepaid", "local-req-1", "test-model", 300, true, now)
	if err != nil || !d.Held {
		t.Fatalf("AdmitPrepaid local failed: held=%v err=%v", d.Held, err)
	}

	// Attempt routed hold requiring 250 credits (250k prompt * 1000 per mtok = 250).
	_, err = store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-prepaid",
		RequestID:           "routed-req-over",
		Model:               "deepseek/deepseek-v4.1-flash-uncensored",
		NormalizedModel:     "deepseek/deepseek-v4.1-flash-uncensored",
		Funding:             RoutedFundingPrepaid,
		MaxPromptTokens:     250_000,
		MaxOutputTokens:     0,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if !errors.Is(err, ErrRoutedInsufficientPrepaid) {
		t.Fatalf("expected ErrRoutedInsufficientPrepaid when local+routed exceeds balance, got %v", err)
	}

	// Compat floor remains 7 until a routed hold actually inserts.
	var compatBefore int64
	if err := store.db.QueryRowContext(ctx, `SELECT COALESCE(MAX(contract), 0) FROM billing_compat_floor WHERE id = 1`).Scan(&compatBefore); err != nil {
		t.Fatalf("query compat before: %v", err)
	}
	if compatBefore >= billingCompatContractRoutedBilling {
		t.Fatalf("compatBefore=%d, expected < %d before any routed hold", compatBefore, billingCompatContractRoutedBilling)
	}

	// Routed hold of 200 credits fits.
	hold, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-prepaid",
		RequestID:           "routed-req-ok",
		Model:               "deepseek/deepseek-v4.1-flash-uncensored",
		NormalizedModel:     "deepseek/deepseek-v4.1-flash-uncensored",
		Funding:             RoutedFundingPrepaid,
		MaxPromptTokens:     100_000,
		MaxOutputTokens:     50_000,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if err != nil {
		t.Fatalf("AdmitRoutedHold: %v", err)
	}
	if hold.BoundCredits != 200 {
		t.Fatalf("BoundCredits=%d, want 200", hold.BoundCredits)
	}

	// C1: Duplicate request_id fails closed with ErrRoutedHoldConflict even while active.
	if _, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-prepaid",
		RequestID:           "routed-req-ok",
		Model:               "deepseek/deepseek-v4.1-flash-uncensored",
		NormalizedModel:     "deepseek/deepseek-v4.1-flash-uncensored",
		Funding:             RoutedFundingPrepaid,
		MaxPromptTokens:     100_000,
		MaxOutputTokens:     50_000,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	}); !errors.Is(err, ErrRoutedHoldConflict) {
		t.Fatalf("expected ErrRoutedHoldConflict on active duplicate request_id, got %v", err)
	}

	// Compat floor is now 8.
	var compatAfter int64
	if err := store.db.QueryRowContext(ctx, `SELECT contract FROM billing_compat_floor WHERE id = 1`).Scan(&compatAfter); err != nil {
		t.Fatalf("query compat after: %v", err)
	}
	if compatAfter != billingCompatContractRoutedBilling {
		t.Fatalf("compatAfter=%d, want %d", compatAfter, billingCompatContractRoutedBilling)
	}

	// Local AdmitPrepaid sees the active routed hold (300 + 200 = 500 held, 0 available).
	dOver, err := store.AdmitPrepaid(ctx, "acct-prepaid", "local-req-2", "test-model", 10, true, now)
	if err != nil || dOver.Held || !dOver.Short {
		t.Fatalf("expected local AdmitPrepaid Short=true with routed hold active, got %+v err=%v", dOver, err)
	}

	// Close routed hold with actual 50k prompt + 25k completion = 100 credits.
	charge, err := store.CloseRoutedHold(ctx, RoutedCloseInput{
		HoldID:           hold.HoldID,
		PromptTokens:     50_000,
		CompletionTokens: 25_000,
		SettleReason:     "completed",
		Now:              now.Add(time.Second),
	})
	if err != nil {
		t.Fatalf("CloseRoutedHold: %v", err)
	}
	if charge.GrossCredits != 100 || charge.ProviderCredits != 0 || charge.ProviderShareBps != 0 || charge.OperatorCredits != 100 || charge.CachedPromptTokens != 0 {
		t.Fatalf("unexpected charge: %+v", charge)
	}

	// Idempotent close returns same charge.
	chargeAgain, err := store.CloseRoutedHold(ctx, RoutedCloseInput{
		HoldID:           hold.HoldID,
		PromptTokens:     1_000,
		CompletionTokens: 1_000,
		SettleReason:     "retry",
		Now:              now.Add(2 * time.Second),
	})
	if err != nil || chargeAgain.ChargeID != charge.ChargeID || chargeAgain.GrossCredits != 100 {
		t.Fatalf("idempotent CloseRoutedHold failed: %+v err=%v", chargeAgain, err)
	}

	// PrepaidBalanceFor reflects 500 paid, 100 spent, 300 local held -> 100 available.
	bal, err := store.PrepaidBalanceFor(ctx, "acct-prepaid")
	if err != nil {
		t.Fatalf("PrepaidBalanceFor: %v", err)
	}
	if bal.SpentCredits != 100 || bal.HeldCredits != 300 || bal.Available() != 100 {
		t.Fatalf("unexpected balance after routed close: %+v", bal)
	}

	// Append-only triggers block UPDATE and DELETE on routed_billing_charges.
	if _, err := store.db.ExecContext(ctx, `UPDATE routed_billing_charges SET gross_credits = 0 WHERE hold_id = ?`, hold.HoldID); err == nil {
		t.Fatal("expected UPDATE trigger to abort")
	}
	if _, err := store.db.ExecContext(ctx, `DELETE FROM routed_billing_charges WHERE hold_id = ?`, hold.HoldID); err == nil {
		t.Fatal("expected DELETE trigger to abort")
	}

	// LookupBuyerReceipt serves gateway_metered metadata view for owning account only.
	view, status, err := store.LookupBuyerReceipt(ctx, "acct-prepaid", "routed-req-ok", false)
	if err != nil || status != http.StatusOK || view.Receipt != "none" || len(view.Attempts) != 1 || view.Attempts[0].SettlementOutcome != "gateway_metered" {
		t.Fatalf("LookupBuyerReceipt unexpected: status=%d err=%v view=%+v", status, err, view)
	}
	if _, statusOther, err := store.LookupBuyerReceipt(ctx, "other-acct", "routed-req-ok", false); err != nil || statusOther != http.StatusForbidden {
		t.Fatalf("expected 403 for non-owner receipt lookup, got status=%d err=%v", statusOther, err)
	}

	// C1: Post-close replay of the same request_id also fails closed with ErrRoutedHoldConflict.
	if _, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-prepaid",
		RequestID:           "routed-req-ok",
		Model:               "deepseek/deepseek-v4.1-flash-uncensored",
		NormalizedModel:     "deepseek/deepseek-v4.1-flash-uncensored",
		Funding:             RoutedFundingPrepaid,
		MaxPromptTokens:     100_000,
		MaxOutputTokens:     50_000,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now.Add(3 * time.Second),
	}); !errors.Is(err, ErrRoutedHoldConflict) {
		t.Fatalf("expected ErrRoutedHoldConflict on closed request_id replay, got %v", err)
	}
}

func TestRoutedBillingJointAllowanceBalance(t *testing.T) {
	store := openTestBillingStore(t)
	ctx := context.Background()
	now := time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)
	day := "2026-12-06"
	seedAllowanceGrant(t, store, "acct-allow", day, 400)

	// Admit a routed hold consuming 250 allowance credits (auto picks allowance).
	hold, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-allow",
		RequestID:           "routed-allow-1",
		Model:               "qwen-4-35b-a3b-uncensored",
		NormalizedModel:     "qwen-4-35b-a3b-uncensored",
		Funding:             RoutedFundingAuto,
		Day:                 day,
		MaxPromptTokens:     250_000,
		MaxOutputTokens:     0,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if err != nil {
		t.Fatalf("AdmitRoutedHold auto: %v", err)
	}
	if hold.Funding != RoutedFundingAllowance || hold.BoundCredits != 250 {
		t.Fatalf("unexpected hold: %+v", hold)
	}

	// Local AdmitAllowance for 200 credits must be refused because 250 of 400 is held.
	d, err := store.AdmitAllowance(ctx, AllowanceAdmission{
		AccountID:    "acct-allow",
		RequestID:    "local-allow-1",
		Day:          day,
		Model:        "test-model",
		BoundCredits: 200,
		Required:     true,
		Now:          now,
	})
	if err != nil {
		t.Fatalf("AdmitAllowance: %v", err)
	}
	if d.Funding != AllowanceFundingRefused {
		t.Fatalf("expected AllowanceFundingRefused, got %q", d.Funding)
	}

	// Close routed hold with UseBound:true charges 250 and leaves 150 available.
	charge, err := store.CloseRoutedHold(ctx, RoutedCloseInput{
		HoldID:       hold.HoldID,
		UseBound:     true,
		SettleReason: "crash_recovery",
		Now:          now.Add(time.Minute),
	})
	if err != nil || charge.GrossCredits != 250 {
		t.Fatalf("CloseRoutedHold UseBound: charge=%+v err=%v", charge, err)
	}

	// CountStaleRoutedHolds is 0 now.
	stale, err := store.CountStaleRoutedHolds(ctx, time.Millisecond, now.Add(2*time.Minute))
	if err != nil || stale != 0 {
		t.Fatalf("CountStaleRoutedHolds=%d err=%v", stale, err)
	}
}

func TestRoutedBillingOverageOptOutDonationZeroBalanceAndReaper(t *testing.T) {
	store := openTestBillingStore(t)
	ctx := context.Background()
	now := time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)
	day := "2026-12-06"

	// M5: Account with neither prepaid balance nor allowance grant is refused as unsupported.
	_, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-donation",
		RequestID:           "routed-donation-1",
		Model:               "qwen-4-35b-a3b-uncensored",
		NormalizedModel:     "qwen-4-35b-a3b-uncensored",
		Funding:             RoutedFundingAuto,
		Day:                 day,
		MaxPromptTokens:     100_000,
		MaxOutputTokens:     50_000,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if !errors.Is(err, ErrRoutedBillingUnsupported) {
		t.Fatalf("expected ErrRoutedBillingUnsupported for donation account, got %v", err)
	}

	// H4: Auto funding respects allowanceOverage=false even when prepaid balance exists.
	seedAllowanceGrant(t, store, "acct-optout", day, 100)
	seedPrepaidAccount(t, store, "acct-optout", 5000)
	if err := store.SetAllowanceOverage(ctx, "acct-optout", false, now); err != nil {
		t.Fatalf("SetAllowanceOverage: %v", err)
	}
	_, err = store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-optout",
		RequestID:           "routed-optout-1",
		Model:               "qwen-4-35b-a3b-uncensored",
		NormalizedModel:     "qwen-4-35b-a3b-uncensored",
		Funding:             RoutedFundingAuto,
		Day:                 day,
		MaxPromptTokens:     200_000,
		MaxOutputTokens:     0,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if !errors.Is(err, ErrRoutedAllowanceExhausted) {
		t.Fatalf("expected ErrRoutedAllowanceExhausted when overage=false, got %v", err)
	}

	// H4: Zero available prepaid balance cannot admit even tiny/0-credit requests.
	seedPrepaidAccount(t, store, "acct-zero", 10)
	if _, err := store.AdmitPrepaid(ctx, "acct-zero", "local-drain", "m", 10, true, now); err != nil {
		t.Fatalf("AdmitPrepaid drain: %v", err)
	}
	_, err = store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-zero",
		RequestID:           "routed-zero-1",
		Model:               "qwen-4-35b-a3b-uncensored",
		NormalizedModel:     "qwen-4-35b-a3b-uncensored",
		Funding:             RoutedFundingPrepaid,
		Day:                 day,
		MaxPromptTokens:     10,
		MaxOutputTokens:     10,
		PromptRatePerMtok:   1,
		CompletionRateMtok:  1,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if !errors.Is(err, ErrRoutedInsufficientPrepaid) {
		t.Fatalf("expected ErrRoutedInsufficientPrepaid when available <= 0, got %v", err)
	}

	// H4: ReapStaleRoutedHolds closes abandoned holds at BoundCredits.
	seedPrepaidAccount(t, store, "acct-reap", 1000)
	staleHold, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-reap",
		RequestID:           "routed-stale-1",
		Model:               "qwen-4-35b-a3b-uncensored",
		NormalizedModel:     "qwen-4-35b-a3b-uncensored",
		Funding:             RoutedFundingPrepaid,
		Day:                 day,
		MaxPromptTokens:     100_000,
		MaxOutputTokens:     50_000,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if err != nil {
		t.Fatalf("AdmitRoutedHold stale: %v", err)
	}
	reaped, err := store.ReapStaleRoutedHolds(ctx, 10*time.Minute, 10, now.Add(20*time.Minute))
	if err != nil || reaped != 1 {
		t.Fatalf("ReapStaleRoutedHolds got reaped=%d err=%v, want 1", reaped, err)
	}
	charge, ok, err := store.LookupRoutedBillingCharge(ctx, staleHold.RequestID)
	if err != nil || !ok || charge.GrossCredits != 200 || charge.SettleReason != "stale_hold_reaped" {
		t.Fatalf("reaped charge mismatch: ok=%v err=%v charge=%+v", ok, err, charge)
	}

	// R2-L4: Zero remaining allowance skips allowance tier in RoutedFundingAuto (falls back to prepaid if overage=true, else ErrRoutedAllowanceExhausted).
	seedAllowanceGrant(t, store, "acct-zero-allow", day, 100)
	if err := store.SetAllowanceOverage(ctx, "acct-zero-allow", false, now); err != nil {
		t.Fatalf("SetAllowanceOverage: %v", err)
	}
	if _, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-zero-allow",
		RequestID:           "routed-drain-allow",
		Model:               "qwen-4-35b-a3b-uncensored",
		NormalizedModel:     "qwen-4-35b-a3b-uncensored",
		Funding:             RoutedFundingAuto,
		Day:                 day,
		MaxPromptTokens:     100_000,
		MaxOutputTokens:     0,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	}); err != nil {
		t.Fatalf("AdmitRoutedHold drain allowance: %v", err)
	}
	if _, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-zero-allow",
		RequestID:           "routed-zero-allow-exhausted",
		Model:               "qwen-4-35b-a3b-uncensored",
		NormalizedModel:     "qwen-4-35b-a3b-uncensored",
		Funding:             RoutedFundingAuto,
		Day:                 day,
		MaxPromptTokens:     10_000,
		MaxOutputTokens:     0,
		PromptRatePerMtok:   1,
		CompletionRateMtok:  1,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	}); !errors.Is(err, ErrRoutedAllowanceExhausted) {
		t.Fatalf("expected ErrRoutedAllowanceExhausted when remaining allowance is 0, got %v", err)
	}
	seedPrepaidAccount(t, store, "acct-zero-allow", 50)
	if err := store.SetAllowanceOverage(ctx, "acct-zero-allow", true, now); err != nil {
		t.Fatalf("SetAllowanceOverage true: %v", err)
	}
	fallbackHold, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct-zero-allow",
		RequestID:           "routed-zero-allow-fallback",
		Model:               "qwen-4-35b-a3b-uncensored",
		NormalizedModel:     "qwen-4-35b-a3b-uncensored",
		Funding:             RoutedFundingAuto,
		Day:                 day,
		MaxPromptTokens:     10_000,
		MaxOutputTokens:     0,
		PromptRatePerMtok:   1000,
		CompletionRateMtok:  2000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if err != nil || fallbackHold.Funding != RoutedFundingPrepaid {
		t.Fatalf("expected fallback to prepaid when remaining allowance is 0 and overage=true, got hold=%+v err=%v", fallbackHold, err)
	}
}
