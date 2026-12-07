package billing

import (
	"context"
	"database/sql"
	"testing"
	"time"
)

func TestAffiliate_PromoSpendOrderMarginCapAndMaturation(t *testing.T) {
	ctx := context.Background()
	store := openTestBillingStore(t)
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	// 1. Referrer generates default code and attracts a buyer via ?ref=.
	dash0, err := store.GetAffiliateDashboard(ctx, "acct_ref", 101, 20, now)
	if err != nil {
		t.Fatalf("referrer dashboard: %v", err)
	}
	if dash0.Code == "" || dash0.Tier != "starter" {
		t.Fatalf("unexpected initial affiliate profile: %+v", dash0)
	}
	if ok, err := store.RecordAffiliateClick(ctx, dash0.Code, now); err != nil || !ok {
		t.Fatalf("record click: ok=%v err=%v", ok, err)
	}

	// Expired (>90d) first-touch click does not attribute.
	if _, created, err := store.AttributeReferral(ctx, "acct_old_click", 202, dash0.Code, now.Add(-91*24*time.Hour), "link", now); err != nil || created {
		t.Fatalf("expired click should not attribute: created=%v err=%v", created, err)
	}

	// Valid first-touch attribution binds to acct_buyer.
	if _, created, err := store.AttributeReferral(ctx, "acct_buyer", 203, dash0.Code, now.Add(-time.Hour), "link", now); err != nil || !created {
		t.Fatalf("attribute referral: created=%v err=%v", created, err)
	}

	// Second referrer cannot overwrite first-touch attribution.
	dashOther, err := store.GetAffiliateDashboard(ctx, "acct_other_ref", 109, 20, now)
	if err != nil {
		t.Fatalf("other dashboard: %v", err)
	}
	attr, created, err := store.AttributeReferral(ctx, "acct_buyer", 203, dashOther.Code, now, "link", now.Add(time.Minute))
	if err != nil || created || attr.ReferrerAccountID != "acct_ref" {
		t.Fatalf("first-touch must stick: attr=%+v created=%v err=%v", attr, created, err)
	}

	// 2. Buyer deposits $100.00 USDC -> +10% first-deposit bonus = $10.00 promo credit!
	if _, err := store.BeginPrepaidPayment(ctx, PrepaidPayment{
		Payer: "0x1111111111111111111111111111111111111111", Nonce: "n1",
		AccountID: "acct_buyer", PayTo: "0x9999999999999999999999999999999999999999",
		AmountCredits: 100_000_000, FromBlock: 10, ValidBefore: now.Add(time.Hour).Unix(),
	}, now); err != nil {
		t.Fatalf("begin payment: %v", err)
	}
	if err := store.CreditPrepaidPayment(ctx, "0x1111111111111111111111111111111111111111", "n1", "0xaaa1", now); err != nil {
		t.Fatalf("credit payment: %v", err)
	}
	bal, err := store.PrepaidBalanceFor(ctx, "acct_buyer")
	if err != nil {
		t.Fatalf("balance: %v", err)
	}
	if bal.USDCAvailable() != 100_000_000 || bal.PromoAvailable() != 10_000_000 || bal.Available() != 110_000_000 {
		t.Fatalf("unexpected balances after deposit+bonus: %+v", bal)
	}

	// 3. First routed request ($6.00) consumes ONLY promo credit -> USDC untouched, $0 affiliate commission.
	hold1, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct_buyer",
		RequestID:           "req_promo_only",
		Model:               "deepseek-r1",
		NormalizedModel:     "deepseek-r1",
		Funding:             RoutedFundingAuto,
		MaxPromptTokens:     1_000_000,
		MaxOutputTokens:     1_000_000,
		PromptRatePerMtok:   3_000_000,
		CompletionRateMtok:  3_000_000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if err != nil || hold1.Funding != RoutedFundingPrepaid || hold1.BoundCredits != 6_000_000 {
		t.Fatalf("admit promo hold: hold=%+v err=%v", hold1, err)
	}
	if _, err := store.CloseRoutedHold(ctx, RoutedCloseInput{
		HoldID: hold1.HoldID, PromptTokens: 1_000_000, CompletionTokens: 1_000_000, SettleReason: "ok", Now: now,
	}); err != nil {
		t.Fatalf("close promo hold: %v", err)
	}
	bal, _ = store.PrepaidBalanceFor(ctx, "acct_buyer")
	if bal.PromoAvailable() != 4_000_000 || bal.USDCAvailable() != 100_000_000 {
		t.Fatalf("expected promo spent first ($4 promo, $100 USDC left), got %+v", bal)
	}
	dash1, _ := store.GetAffiliateDashboard(ctx, "acct_ref", 101, 20, now)
	if dash1.LifetimeEarnedCredits != 0 {
		t.Fatalf("expected $0 commission on promo spend, got %d", dash1.LifetimeEarnedCredits)
	}

	// 4. Second routed request ($24.00) spends remaining $4 promo + $20 USDC.
	// Starter routed rate = 5% of $20 USDC spend = $1.00 pending commission!
	hold2, err := store.AdmitRoutedHold(ctx, RoutedHoldAdmission{
		AccountID:           "acct_buyer",
		RequestID:           "req_mixed",
		Model:               "qwen-235b",
		NormalizedModel:     "qwen-235b",
		Funding:             RoutedFundingPrepaid,
		MaxPromptTokens:     4_000_000,
		MaxOutputTokens:     4_000_000,
		PromptRatePerMtok:   3_000_000,
		CompletionRateMtok:  3_000_000,
		GlobalMultiplierPPM: 1_000_000,
		Now:                 now,
	})
	if err != nil {
		t.Fatalf("admit mixed hold: %v", err)
	}
	if _, err := store.CloseRoutedHold(ctx, RoutedCloseInput{
		HoldID: hold2.HoldID, PromptTokens: 4_000_000, CompletionTokens: 4_000_000, SettleReason: "ok", Now: now,
	}); err != nil {
		t.Fatalf("close mixed hold: %v", err)
	}
	bal, _ = store.PrepaidBalanceFor(ctx, "acct_buyer")
	if bal.PromoAvailable() != 0 || bal.USDCAvailable() != 80_000_000 {
		t.Fatalf("expected $0 promo and $80 USDC left, got %+v", bal)
	}
	dash2, _ := store.GetAffiliateDashboard(ctx, "acct_ref", 101, 20, now)
	if dash2.PendingCredits != 1_000_000 || dash2.AvailableCredits != 0 {
		t.Fatalf("expected $1.00 pending commission (5%% of $20 USDC), got pending=%d avail=%d", dash2.PendingCredits, dash2.AvailableCredits)
	}

	// 5. Before 7 days, MatureAffiliateCommissions leaves it pending; after 7 days, it matures.
	if matured, err := store.MatureAffiliateCommissions(ctx, now.Add(6*24*time.Hour)); err != nil || matured != 0 {
		t.Fatalf("early maturation should be 0: matured=%d err=%v", matured, err)
	}
	if matured, err := store.MatureAffiliateCommissions(ctx, now.Add(8*24*time.Hour)); err != nil || matured != 1 {
		t.Fatalf("maturation at day 8: matured=%d err=%v", matured, err)
	}

	// 6. Convert $0.50 with +10% bonus -> grants $0.55 non-withdrawable credit to acct_ref, leaving $0.50 available!
	conv, err := store.ConvertAffiliateToCredit(ctx, "acct_ref", 500_000, now.Add(8*24*time.Hour))
	if err != nil {
		t.Fatalf("convert to credit: %v", err)
	}
	if conv.CommissionCredits != 500_000 || conv.PromoCreditsGranted != 550_000 {
		t.Fatalf("unexpected conversion: %+v", conv)
	}
	refBal, _ := store.PrepaidBalanceFor(ctx, "acct_ref")
	if refBal.PromoAvailable() != 550_000 || refBal.Available() != 550_000 {
		t.Fatalf("referrer should hold $0.55 spendable promo credit without ever depositing: %+v", refBal)
	}
	// Referrer with $0 paid USDC and $0.55 converted credit can immediately pass AdmitPrepaid!
	dec, err := store.AdmitPrepaid(ctx, "acct_ref", "req_ref_promo", "llama-8b", 300_000, true, now.Add(8*24*time.Hour))
	if err != nil || !dec.Held || dec.Short {
		t.Fatalf("referrer promo balance should admit fleet request: dec=%+v err=%v", dec, err)
	}

	// 7. Partner vanity claim blocked until 5 active paying referrals.
	if _, err := store.ClaimVanityCode(ctx, "acct_ref", 101, "drj", now); err != ErrAffiliatePartnerRequired {
		t.Fatalf("expected partner required error, got %v", err)
	}
}

func TestAffiliate_FleetMarginCapPartnerAndWithdrawals(t *testing.T) {
	ctx := context.Background()
	store := openTestBillingStore(t)
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	dash, err := store.GetAffiliateDashboard(ctx, "acct_partner", 500, 20, now)
	if err != nil {
		t.Fatalf("partner dashboard: %v", err)
	}

	// Refer 5 active paying buyers to unlock Partner tier (20% fleet / 10% routed + vanity slug).
	for i := 1; i <= 5; i++ {
		buyer := "acct_pay_" + string(rune('0'+i))
		payer := "0x000000000000000000000000000000000000100" + string(rune('0'+i))
		if _, _, err := store.AttributeReferral(ctx, buyer, int64(600+i), dash.Code, now, "link", now); err != nil {
			t.Fatalf("attribute %s: %v", buyer, err)
		}
		if _, err := store.BeginPrepaidPayment(ctx, PrepaidPayment{
			Payer: payer, Nonce: "pn", AccountID: buyer,
			PayTo: "0x9999999999999999999999999999999999999999", AmountCredits: 200_000_000,
			FromBlock: 1, ValidBefore: now.Add(time.Hour).Unix(),
		}, now); err != nil {
			t.Fatalf("begin %s: %v", buyer, err)
		}
		if err := store.CreditPrepaidPayment(ctx, payer, "pn", "0xhash"+string(rune('a'+i)), now); err != nil {
			t.Fatalf("credit %s: %v", buyer, err)
		}
		if _, err := store.db.ExecContext(ctx, `UPDATE prepaid_balances SET spent_credits = 10000000 WHERE account_id = ?`, buyer); err != nil {
			t.Fatalf("record spend %s: %v", buyer, err)
		}
	}

	// Reserved slug must fail; custom vanity slug "drj" must succeed!
	if _, err := store.ClaimVanityCode(ctx, "acct_partner", 500, "console", now); err != ErrAffiliateInvalidCode {
		t.Fatalf("expected invalid code for reserved slug, got %v", err)
	}
	prof, err := store.ClaimVanityCode(ctx, "acct_partner", 500, "DRJ", now)
	if err != nil || prof.Code != "drj" || !prof.IsVanity {
		t.Fatalf("claim vanity slug: prof=%+v err=%v", prof, err)
	}

	// Fleet request on acct_pay_1 ($100 gross, $70 provider / $30 operator margin):
	// First spend $20 first-deposit bonus credit on acct_pay_1, leaving $80 paid USDC spend?
	// Make it simple: simulate fleet transaction directly via accrueAffiliateCommissionTx:
	// On $100 USDC fleet spend with $70 provider ($30 net operator margin):
	// Partner raw 20% = $20, capped <= 50% of $30 net margin = $15!
	if err := store.withImmediateTx(ctx, func(conn *sql.Conn) error {
		return store.accrueAffiliateCommissionTx(ctx, conn, "acct_pay_1", "fleet", "fleet:acct_pay_1:req_cap", "llama-70b", "llama-70b", 100_000_000, 100_000_000, 70_000_000, now)
	}); err != nil {
		t.Fatalf("accrue capped fleet: %v", err)
	}

	if _, err := store.MatureAffiliateCommissions(ctx, now.Add(8*24*time.Hour)); err != nil {
		t.Fatalf("mature: %v", err)
	}
	dashAfter, _ := store.GetAffiliateDashboard(ctx, "acct_partner", 500, 20, now.Add(8*24*time.Hour))
	if dashAfter.Tier != "partner" || dashAfter.AvailableCredits != 15_000_000 {
		t.Fatalf("expected partner tier & margin-capped $15.00 available, got tier=%s avail=%d", dashAfter.Tier, dashAfter.AvailableCredits)
	}

	// Seed node ownership + ledger_payout_ready for Apple/NVIDIA node withdrawal (#2709).
	if _, err := store.db.Exec(`INSERT INTO ledger_payout_ready (provider_id, window_start_utc, window_end_utc, cadence_days, source_credit_count, gross_credits, provider_credits, operator_credits, min_payout_credits, status, idempotency_key, created_at_utc) VALUES ('node-m4-1', '2026-12-01T00:00:00Z', '2026-12-01T12:00:00Z', 7, 1, 10000000, 7000000, 3000000, 1000000, 'ready', 'lpr-test-1', '2026-12-01T12:00:00Z')`); err != nil {
		t.Fatalf("seed ledger_payout_ready: %v", err)
	}

	// Withdrawal requires bound EIP-712 wallet first.
	if _, err := store.RequestUSDCWithdrawal(ctx, "acct_partner", 500, []string{"node-m4-1"}, 12_000_000, now.Add(8*24*time.Hour)); err != ErrPayoutWalletNotBound {
		t.Fatalf("expected ErrPayoutWalletNotBound, got %v", err)
	}
	if _, err := store.BindAccountPayoutWallet(ctx, "acct_partner", 500, "0x742d35Cc6634C0532925a3b844Bc9e7595f2bD6e", "0x01", "0xsig", "0xdig", now.Add(8*24*time.Hour)); err != nil {
		t.Fatalf("bind wallet: %v", err)
	}

	// Withdraw $12.00 ($7.00 from Apple/NVIDIA node + $5.00 from Affiliate USDC).
	wd, err := store.RequestUSDCWithdrawal(ctx, "acct_partner", 500, []string{"node-m4-1"}, 12_000_000, now.Add(8*24*time.Hour))
	if err != nil {
		t.Fatalf("withdraw: %v", err)
	}
	if wd.NodeCredits != 7_000_000 || wd.AffiliateCredits != 5_000_000 || wd.TotalCredits != 12_000_000 {
		t.Fatalf("unexpected withdrawal split: %+v", wd)
	}
	sum, err := store.GetAccountPayoutSummary(ctx, "acct_partner", 500, []string{"node-m4-1"}, []string{"apple_silicon"}, now.Add(8*24*time.Hour))
	if err != nil {
		t.Fatalf("summary: %v", err)
	}
	if sum.NodeWithdrawableCredits != 0 || sum.AffiliateAvailableCredits != 10_000_000 || sum.TotalWithdrawableCredits != 10_000_000 {
		t.Fatalf("unexpected remaining balances after withdraw: %+v", sum)
	}
}

func TestAffiliate_SelfReferralBlockedAndVoided(t *testing.T) {
	ctx := context.Background()
	store := openTestBillingStore(t)
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	dash, _ := store.GetAffiliateDashboard(ctx, "acct_r1", 888, 20, now)
	// Same account -> blocked.
	if _, _, err := store.AttributeReferral(ctx, "acct_r1", 888, dash.Code, now, "link", now); err != ErrAffiliateSelfReferral {
		t.Fatalf("same account should fail: %v", err)
	}
	// Shared GitHub user -> blocked.
	if _, _, err := store.AttributeReferral(ctx, "acct_r2", 888, dash.Code, now, "link", now); err != ErrAffiliateSelfReferral {
		t.Fatalf("shared GitHub user should fail: %v", err)
	}
	// Clean signup with distinct GitHub user attributes initially, accrues pending commission,
	// and then binds the SAME payout wallet -> attribution blocked & pending commission voided!
	if _, _, err := store.AttributeReferral(ctx, "acct_b1", 999, dash.Code, now, "link", now); err != nil {
		t.Fatalf("clean attribute: %v", err)
	}
	if err := store.withImmediateTx(ctx, func(conn *sql.Conn) error {
		return store.accrueAffiliateCommissionTx(ctx, conn, "acct_b1", "routed", "routed:1:req1", "m", "m", 10_000_000, 10_000_000, 0, now)
	}); err != nil {
		t.Fatalf("accrue: %v", err)
	}

	// Test direct Base USDC deposit intent + tx_hash replay protection (#2709).
	intent, err := store.CreateDepositIntent(ctx, "acct_direct", "0x9999999999999999999999999999999999999999", "wallet", "0x2222222222222222222222222222222222222222", 15_000_000, 100, now)
	if err != nil {
		t.Fatalf("create deposit intent: %v", err)
	}
	if _, err := store.CreditDirectDeposit(ctx, "acct_direct", intent.ID, "0x3333333333333333333333333333333333333333", "0x9999999999999999999999999999999999999999", "0xdddd", 15_000_000, 101, now); err != ErrDepositSenderMismatch {
		t.Fatalf("expected sender mismatch error, got %v", err)
	}
	if _, err := store.CreditDirectDeposit(ctx, "acct_direct", intent.ID, "0x2222222222222222222222222222222222222222", "0x9999999999999999999999999999999999999999", "0xdddd", 15_000_000, 101, now); err != nil {
		t.Fatalf("credit direct deposit: %v", err)
	}
	if _, err := store.CreditDirectDeposit(ctx, "acct_direct", "", "0x2222222222222222222222222222222222222222", "0x9999999999999999999999999999999999999999", "0xdddd", 15_000_000, 101, now); err != ErrDepositTxAlreadyUsed {
		t.Fatalf("replay tx_hash must fail with ErrDepositTxAlreadyUsed, got %v", err)
	}
	sharedWallet := "0x742d35Cc6634C0532925a3b844Bc9e7595f2bD6e"
	_, _ = store.BindAccountPayoutWallet(ctx, "acct_r1", 888, sharedWallet, "0x01", "0xsig", "0xdig", now)
	_, err = store.BindAccountPayoutWallet(ctx, "acct_b1", 999, sharedWallet, "0x02", "0xsig", "0xdig", now)
	if err != nil {
		t.Fatalf("bind buyer wallet: %v", err)
	}
	matured, err := store.MatureAffiliateCommissions(ctx, now.Add(8*24*time.Hour))
	if err != nil || matured != 0 {
		t.Fatalf("shared payout wallet should void pending row instead of maturing: matured=%d err=%v", matured, err)
	}
	dashAfter, _ := store.GetAffiliateDashboard(ctx, "acct_r1", 888, 20, now.Add(8*24*time.Hour))
	if dashAfter.AvailableCredits != 0 || dashAfter.PendingCredits != 0 {
		t.Fatalf("expected zero commissions after self-referral voiding, got %+v", dashAfter)
	}
}

func TestAffiliate_WithdrawalCompleteAndCancelRollback(t *testing.T) {
	ctx := context.Background()
	store := openTestBillingStore(t)
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	dash, _ := store.GetAffiliateDashboard(ctx, "acct_wd", 701, 20, now)
	if _, _, err := store.AttributeReferral(ctx, "acct_buyer_wd", 702, dash.Code, now, "link", now); err != nil {
		t.Fatalf("attribute: %v", err)
	}
	if err := store.withImmediateTx(ctx, func(conn *sql.Conn) error {
		return store.accrueAffiliateCommissionTx(ctx, conn, "acct_buyer_wd", "fleet", "fleet:wd:1", "m", "m", 200_000_000, 200_000_000, 100_000_000, now)
	}); err != nil {
		t.Fatalf("accrue: %v", err)
	}
	if _, err := store.MatureAffiliateCommissions(ctx, now.Add(8*24*time.Hour)); err != nil {
		t.Fatalf("mature: %v", err)
	}
	if _, err := store.db.Exec(`INSERT INTO ledger_payout_ready (provider_id, window_start_utc, window_end_utc, cadence_days, source_credit_count, gross_credits, provider_credits, operator_credits, min_payout_credits, status, idempotency_key, created_at_utc) VALUES ('node-wd-1', '2026-12-01T00:00:00Z', '2026-12-01T12:00:00Z', 7, 1, 10000000, 5000000, 5000000, 1000000, 'ready', 'lpr-wd-1', '2026-12-01T12:00:00Z')`); err != nil {
		t.Fatalf("seed ledger_payout_ready: %v", err)
	}
	if _, err := store.BindAccountPayoutWallet(ctx, "acct_wd", 701, "0x742d35Cc6634C0532925a3b844Bc9e7595f2bD6e", "0x01", "0xsig", "0xdig", now.Add(8*24*time.Hour)); err != nil {
		t.Fatalf("bind: %v", err)
	}

	// Queue withdrawal of $15.00 ($5 node + $10 affiliate), then fail/cancel -> full balance restored (M7).
	wd1, err := store.RequestUSDCWithdrawal(ctx, "acct_wd", 701, []string{"node-wd-1"}, 15_000_000, now.Add(8*24*time.Hour))
	if err != nil {
		t.Fatalf("request wd1: %v", err)
	}
	if err := store.FailOrCancelUSDCWithdrawal(ctx, wd1.ID, "failed", "rpc_timeout", now.Add(8*24*time.Hour)); err != nil {
		t.Fatalf("fail wd1: %v", err)
	}
	sumAfterFail, err := store.GetAccountPayoutSummary(ctx, "acct_wd", 701, []string{"node-wd-1"}, []string{"apple_silicon"}, now.Add(8*24*time.Hour))
	if err != nil {
		t.Fatalf("summary after fail: %v", err)
	}
	if sumAfterFail.NodeWithdrawableCredits != 5_000_000 || sumAfterFail.AffiliateAvailableCredits != 20_000_000 {
		t.Fatalf("expected full restore after failed withdrawal, got node=%d aff=%d", sumAfterFail.NodeWithdrawableCredits, sumAfterFail.AffiliateAvailableCredits)
	}

	// Re-request $5 node-only withdrawal and complete it -> node balance must NOT reinflate (H3).
	wd2, err := store.RequestUSDCWithdrawal(ctx, "acct_wd", 701, []string{"node-wd-1"}, 5_000_000, now.Add(8*24*time.Hour))
	if err != nil {
		t.Fatalf("request wd2: %v", err)
	}
	if err := store.CompleteUSDCWithdrawal(ctx, wd2.ID, "0xtxhash", now.Add(8*24*time.Hour)); err != nil {
		t.Fatalf("complete wd2: %v", err)
	}
	sumAfterComplete, err := store.GetAccountPayoutSummary(ctx, "acct_wd", 701, []string{"node-wd-1"}, []string{"apple_silicon"}, now.Add(8*24*time.Hour))
	if err != nil {
		t.Fatalf("summary after complete: %v", err)
	}
	if sumAfterComplete.NodeWithdrawableCredits != 0 {
		t.Fatalf("completed node withdrawal must stay 0, got %d", sumAfterComplete.NodeWithdrawableCredits)
	}
}
