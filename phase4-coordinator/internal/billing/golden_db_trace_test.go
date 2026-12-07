package billing

import (
	"context"
	"database/sql"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

type goldenBillingTraceStep struct {
	Action string         `json:"action"`
	Before map[string]any `json:"before"`
	After  map[string]any `json:"after"`
}

func verifyBillingGoldenTrace(t *testing.T, specName string, trace []goldenBillingTraceStep) {
	t.Helper()
	repoRoot, err := filepath.Abs(filepath.Join("..", "..", ".."))
	if err != nil {
		t.Fatalf("resolve repo root: %v", err)
	}
	traceFile := filepath.Join(t.TempDir(), "trace.jsonl")
	f, err := os.Create(traceFile)
	if err != nil {
		t.Fatalf("create trace file: %v", err)
	}
	enc := json.NewEncoder(f)
	for _, step := range trace {
		if err := enc.Encode(step); err != nil {
			_ = f.Close()
			t.Fatalf("encode trace step: %v", err)
		}
	}
	_ = f.Close()

	cmd := exec.Command("python3", filepath.Join(repoRoot, "scripts", "golden", "verify_specs.py"), "--verify-trace", filepath.Join(repoRoot, "golden", "specs", specName), traceFile)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("DB trace failed formal spec verification (%s): %v\n%s", specName, err, string(out))
	}
}

func snapshotPrepaidBillingDB(t *testing.T, store *Store, payer, nonce, account, reqID string, unitCredits int64) map[string]any {
	t.Helper()
	ctx := context.Background()
	payStatus := "none"
	_ = store.db.QueryRowContext(ctx, `SELECT status FROM prepaid_payments WHERE payer = ? AND nonce = ?`, payer, nonce).Scan(&payStatus)

	holdStatus := "none"
	_ = store.db.QueryRowContext(ctx, `SELECT status FROM prepaid_holds WHERE account_id = ? AND request_id = ?`, account, reqID).Scan(&holdStatus)
	if holdStatus == "none" {
		_ = store.db.QueryRowContext(ctx, `SELECT status FROM promo_credit_holds WHERE account_id = ? AND request_id = ?`, account, reqID).Scan(&holdStatus)
	}

	bal, err := store.PrepaidBalanceFor(ctx, account)
	if err != nil {
		t.Fatalf("PrepaidBalanceFor: %v", err)
	}
	return map[string]any{
		"payment_status": payStatus,
		"hold_status":    holdStatus,
		"paid_units":     int(bal.PaidCredits / unitCredits),
		"held_units":     int(bal.HeldCredits / unitCredits),
		"spent_units":    int(bal.SpentCredits / unitCredits),
		"promo_granted":  int(bal.PromoGranted / unitCredits),
		"promo_held":     int(bal.PromoHeld / unitCredits),
		"promo_spent":    int(bal.PromoSpent / unitCredits),
	}
}

// TestGoldenDBTrace_BillingSettlement records real SQLite prepaid payment,
// promo grant, split promo+USDC hold, close, and production ChargePrepaidHolds
// settlement transitions against golden/specs/billing-settlement.spec.json.
func TestGoldenDBTrace_BillingSettlement(t *testing.T) {
	_, store := newRequestAndBillingStores(t)
	ctx := context.Background()
	const unit int64 = 1_000_000
	payer := "0xgoldenpayer"
	nonce := "golden-nonce-1"
	account := "acct_golden_billing"
	reqID := "req_golden_billing_1"

	var trace []goldenBillingTraceStep

	// 1. GrantPromoCredit (isolated promo balance)
	before := snapshotPrepaidBillingDB(t, store, payer, nonce, account, reqID, unit)
	if err := store.withImmediateTx(ctx, func(conn *sql.Conn) error {
		_, err := grantPromoCreditsTx(ctx, conn, account, "admin_grant", unit, "golden-promo-1", "{}", allowanceTestNow)
		return err
	}); err != nil {
		t.Fatalf("grantPromoCreditsTx: %v", err)
	}
	after := snapshotPrepaidBillingDB(t, store, payer, nonce, account, reqID, unit)
	trace = append(trace, goldenBillingTraceStep{Action: "GrantPromoCredit", Before: before, After: after})

	// 2. BeginPrepaidPayment
	before = after
	p := PrepaidPayment{Payer: payer, Nonce: nonce, AccountID: account, PayTo: "0xpayto", AmountCredits: 2 * unit, FromBlock: 10, ValidBefore: 20}
	if _, err := store.BeginPrepaidPayment(ctx, p, allowanceTestNow); err != nil {
		t.Fatalf("BeginPrepaidPayment: %v", err)
	}
	after = snapshotPrepaidBillingDB(t, store, payer, nonce, account, reqID, unit)
	trace = append(trace, goldenBillingTraceStep{Action: "BeginPrepaidPayment", Before: before, After: after})

	// 3. CreditPrepaidPayment
	before = after
	if err := store.CreditPrepaidPayment(ctx, payer, nonce, "0xgoldentx", allowanceTestNow); err != nil {
		t.Fatalf("CreditPrepaidPayment: %v", err)
	}
	after = snapshotPrepaidBillingDB(t, store, payer, nonce, account, reqID, unit)
	trace = append(trace, goldenBillingTraceStep{Action: "CreditPrepaidPayment", Before: before, After: after})

	// 4. AdmitSplitHold (2-unit request spans 1 promo unit + 1 paid USDC unit via production AdmitPrepaid)
	before = after
	dec, err := store.AdmitPrepaid(ctx, account, reqID, "model-a", 2*unit, true, allowanceTestNow)
	if err != nil || !dec.Held {
		t.Fatalf("AdmitPrepaid(split): dec=%+v err=%v", dec, err)
	}
	after = snapshotPrepaidBillingDB(t, store, payer, nonce, account, reqID, unit)
	trace = append(trace, goldenBillingTraceStep{Action: "AdmitSplitHold", Before: before, After: after})

	// 5. ClosePrepaidHold (production ClosePrepaidHold closes both promo_credit_holds and prepaid_holds)
	before = after
	if err := store.ClosePrepaidHold(ctx, account, reqID, allowanceTestNow.Add(time.Second)); err != nil {
		t.Fatalf("ClosePrepaidHold: %v", err)
	}
	after = snapshotPrepaidBillingDB(t, store, payer, nonce, account, reqID, unit)
	trace = append(trace, goldenBillingTraceStep{Action: "ClosePrepaidHold", Before: before, After: after})

	// 6. ZeroChargeSplitHold (production ChargePrepaidHolds releases both promo and USDC holds atomically)
	before = after
	if _, err := store.ChargePrepaidHolds(ctx, allowanceTestNow.Add(2*time.Minute), time.Hour); err != nil {
		t.Fatalf("ChargePrepaidHolds: %v", err)
	}
	after = snapshotPrepaidBillingDB(t, store, payer, nonce, account, reqID, unit)
	trace = append(trace, goldenBillingTraceStep{Action: "ZeroChargeSplitHold", Before: before, After: after})

	verifyBillingGoldenTrace(t, "billing-settlement.spec.json", trace)
}

// TestGoldenDBTrace_ReceiptVerification records real SQLite settlement verdict
// transitions (pending -> verified via real Ed25519 signature) reading all state
// fields directly from SQLite and checking against golden/specs/receipt-verification.spec.json.
func TestGoldenDBTrace_ReceiptVerification(t *testing.T) {
	fixtures := loadSettlementVerifierFixtures(t)
	pubkey := decodeSettlementVerifierPubkey(t, fixtures.ProviderReceiptPubkeyB64)
	tuple := firstSettlementTupleWithNegativeVariant(t, fixtures, "normal_done")
	input := settlementVerifierInputFromFixture(t, fixtures, tuple, pubkey)
	_, store := newRequestAndBillingStores(t)
	createSettlementReceiptAuditLog(t, store.db)
	seedSettlementReceiptEvidence(t, store, input)

	ctx := context.Background()
	id := SettlementReceiptIdentity{
		AccountScope: input.AccountScope,
		RequestID:    input.RequestID,
		AttemptN:     input.AttemptN,
		ProviderID:   input.ProviderID,
	}
	deadline := input.TerminalStateTSUnixMS + input.RouteSnapshot.PendingDeadlineSeconds*1000

	snapshotVerdict := func() map[string]any {
		verdict := "none"
		sigValid := "unknown"
		var receiptResult string
		if err := store.db.QueryRowContext(ctx,
			`SELECT settlement_outcome, receipt_result FROM settlement_receipt_verdicts WHERE request_id = ? AND attempt_n = ?`,
			id.RequestID, id.AttemptN,
		).Scan(&verdict, &receiptResult); err == nil {
			if verdict == SettlementOutcomeVerified && receiptResult == "valid" {
				sigValid = "valid"
			} else if receiptResult == "invalid" {
				sigValid = "invalid"
			}
		}
		var creditedRows int
		_ = store.db.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM ledger_request_credits WHERE request_id = ? AND attempt_n = ? AND provider_credits > 0`,
			id.RequestID, id.AttemptN,
		).Scan(&creditedRows)
		return map[string]any{
			"sig_valid":         sigValid,
			"verdict":           verdict,
			"provider_credited": creditedRows > 0,
		}
	}

	var trace []goldenBillingTraceStep

	// 1. RecordPendingReceipt
	before := snapshotVerdict()
	if _, err := store.RecordMissingSettlementReceipt(ctx, SettlementReceiptMissingInput{
		SettlementReceiptIdentity: id,
		NowUnixMS:                 deadline - 1,
	}); err != nil {
		t.Fatalf("RecordMissingSettlementReceipt: %v", err)
	}
	after := snapshotVerdict()
	trace = append(trace, goldenBillingTraceStep{Action: "RecordPendingReceipt", Before: before, After: after})

	// 2. VerifyValidSignature (ingests real Ed25519 receipt and credits ledger row)
	before = after
	got, err := store.IngestSettlementReceipt(ctx, SettlementReceiptIngestionInput{
		SettlementReceiptIdentity: id,
		Header:                    input.Header,
		ProviderReceiptPubkey:     pubkey,
		receiptReceivedUnixMS:     deadline - 1,
	})
	if err != nil {
		t.Fatalf("IngestSettlementReceipt: %v", err)
	}
	if got.SettlementOutcome != SettlementOutcomeVerified {
		t.Fatalf("IngestSettlementReceipt outcome=%q, want verified", got.SettlementOutcome)
	}
	insertSPEC022LedgerCredit(t, store.db, input, 700)
	after = snapshotVerdict()
	trace = append(trace, goldenBillingTraceStep{Action: "VerifyValidSignature", Before: before, After: after})

	verifyBillingGoldenTrace(t, "receipt-verification.spec.json", trace)
}
