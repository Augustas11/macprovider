package billing

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/requestlog"
)

func prepaidAccount(t *testing.T, store *Store, account string, credits int64) {
	t.Helper()
	ctx := context.Background()
	p := PrepaidPayment{Payer: "0xpayer", Nonce: "nonce-" + account, AccountID: account, PayTo: "0xpayto", AmountCredits: credits, FromBlock: 10, ValidBefore: 20}
	if _, err := store.BeginPrepaidPayment(ctx, p, allowanceTestNow); err != nil {
		t.Fatal(err)
	}
	if err := store.CreditPrepaidPayment(ctx, p.Payer, p.Nonce, "0xtx", allowanceTestNow); err != nil {
		t.Fatal(err)
	}
}

func admitPrepaid(t *testing.T, store *Store, account, request string, bound int64, canStart bool) PrepaidDecision {
	t.Helper()
	d, err := store.AdmitPrepaid(context.Background(), account, request, "model-a", bound, canStart, allowanceTestNow)
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func checkPrepaid(t *testing.T, store *Store, account string, want PrepaidBalance) {
	t.Helper()
	got, err := store.PrepaidBalanceFor(context.Background(), account)
	if err != nil || got != want {
		t.Fatalf("balance %+v err %v, want %+v", got, err, want)
	}
}

// SPEC-052-R002: one payment credits one account once.
func TestPrepaidPaymentCreditsOnce(t *testing.T) {
	_, store := newRequestAndBillingStores(t)
	ctx := context.Background()
	prepaidAccount(t, store, "acct", 5_000_000)
	again := PrepaidPayment{Payer: "0xpayer", Nonce: "nonce-acct", AccountID: "acct", PayTo: "0xpayto", AmountCredits: 5_000_000}
	stored, err := store.BeginPrepaidPayment(ctx, again, allowanceTestNow)
	if err != nil || stored.Status != "credited" || stored.TxHash != "0xtx" || stored.FromBlock != 10 {
		t.Fatalf("resent payment %+v err %v", stored, err)
	}
	if err := store.CreditPrepaidPayment(ctx, again.Payer, again.Nonce, "0xtx2", allowanceTestNow); err != nil {
		t.Fatal(err)
	}
	if err := store.ExpirePrepaidPayment(ctx, again.Payer, again.Nonce, allowanceTestNow); err != nil {
		t.Fatal(err)
	}
	again.AccountID = "thief"
	if _, err := store.BeginPrepaidPayment(ctx, again, allowanceTestNow); !errors.Is(err, ErrPrepaidPaymentConflict) {
		t.Fatalf("another account claimed the payment: %v", err)
	}
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 5_000_000})
	checkPrepaid(t, store, "thief", PrepaidBalance{})
	if pending, err := store.PendingPrepaidPayments(ctx, 10, allowanceTestNow); err != nil || len(pending) != 0 {
		t.Fatalf("pending %v err %v", pending, err)
	}
}

// SPEC-052-R003/R004: a request holds its maximum cost and is charged its
// ledger credits, every attempt together.
func TestPrepaidHoldIsChargedFromTheLedger(t *testing.T) {
	reqStore, store := newRequestAndBillingStores(t)
	ctx := context.Background()
	prepaidAccount(t, store, "acct", 1_000_000)

	if d := admitPrepaid(t, store, "nobody", "r", 1, true); d != (PrepaidDecision{}) {
		t.Fatalf("an account that never paid in got %+v", d)
	}
	if d := admitPrepaid(t, store, "acct", "r1", 600_000, false); d.Held || d.Short {
		t.Fatalf("a new request started without canStart: %+v", d)
	}
	if d := admitPrepaid(t, store, "acct", "r1", 600_000, true); !d.Held {
		t.Fatalf("admission %+v", d)
	}
	if d := admitPrepaid(t, store, "acct", "r2", 600_000, true); d.Held || !d.Short {
		t.Fatalf("held credits were promised twice: %+v", d)
	}
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, HeldCredits: 600_000})

	gross := writeAllowanceAttempt(t, reqStore, store, "acct", "r1", "coord-1", 0, "provider-a")
	if gross <= 0 {
		t.Fatalf("fixture gross %d", gross)
	}
	if err := store.ClosePrepaidHold(ctx, "acct", "r1", allowanceTestNow); err != nil {
		t.Fatal(err)
	}
	charge := func(at time.Time, want int) {
		t.Helper()
		if n, err := store.ChargePrepaidHolds(ctx, at, time.Hour); err != nil || n != want {
			t.Fatalf("charged %d holds err %v, want %d", n, err, want)
		}
	}
	charge(allowanceTestNow.Add(prepaidChargeDelay/2), 0)
	charge(allowanceTestNow.Add(prepaidChargeDelay), 1)
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, SpentCredits: gross})

	// A late retry must fit the balance, then is charged with the first one.
	if d := admitPrepaid(t, store, "acct", "r1", 1_000_000, false); d.Held || !d.Short {
		t.Fatalf("a retry went past the balance: %+v", d)
	}
	if d := admitPrepaid(t, store, "acct", "r1", 10_000, false); !d.Held {
		t.Fatalf("retry %+v", d)
	}
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, SpentCredits: gross, HeldCredits: 10_000})
	gross += writeAllowanceAttempt(t, reqStore, store, "acct", "r1", "coord-2", 0, "provider-b")
	if err := store.ClosePrepaidHold(ctx, "acct", "r1", allowanceTestNow); err != nil {
		t.Fatal(err)
	}
	charge(allowanceTestNow.Add(prepaidChargeDelay), 1)
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, SpentCredits: gross})

	// A request with no payable work costs nothing.
	admitPrepaid(t, store, "acct", "r3", 10_000, true)
	if err := store.ClosePrepaidHold(ctx, "acct", "r3", allowanceTestNow); err != nil {
		t.Fatal(err)
	}
	charge(allowanceTestNow.Add(prepaidChargeDelay), 1)
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, SpentCredits: gross})
}

// A hold whose process died is released and charged like any other.
func TestPrepaidOrphanedHoldIsClosed(t *testing.T) {
	_, store := newRequestAndBillingStores(t)
	ctx := context.Background()
	prepaidAccount(t, store, "acct", 1_000_000)
	admitPrepaid(t, store, "acct", "live", 100, true)
	admitPrepaid(t, store, "acct", "dead", 200, true)
	if _, err := store.db.ExecContext(ctx, `UPDATE prepaid_holds SET process_epoch = 'gone' WHERE request_id = 'dead'`); err != nil {
		t.Fatal(err)
	}
	for _, at := range []time.Duration{0, prepaidChargeDelay} {
		if _, err := store.ChargePrepaidHolds(ctx, allowanceTestNow.Add(at), time.Minute); err != nil {
			t.Fatal(err)
		}
	}
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, HeldCredits: 100})
}

// SPEC-052-R004: an id used again never undoes its earlier charge, even when the
// rows behind it are gone, and the new request is charged on its own.
func TestPrepaidReusedRequestIDKeepsItsCharge(t *testing.T) {
	reqStore, store := newRequestAndBillingStores(t)
	ctx := context.Background()
	prepaidAccount(t, store, "acct", 1_000_000)
	admit := func(at time.Time) {
		t.Helper()
		if d, err := store.AdmitPrepaid(ctx, "acct", "r", "model-a", 10_000, true, at); err != nil || !d.Held {
			t.Fatalf("admission %+v err %v", d, err)
		}
	}
	closeHold := func(at time.Time) {
		t.Helper()
		if err := store.ClosePrepaidHold(ctx, "acct", "r", at); err != nil {
			t.Fatal(err)
		}
	}
	charge := func(at time.Time, want int) {
		t.Helper()
		if n, err := store.ChargePrepaidHolds(ctx, at, 30*24*time.Hour); err != nil || n != want {
			t.Fatalf("charged %d err %v, want %d", n, err, want)
		}
	}
	admit(allowanceTestNow)
	first := writeAllowanceAttempt(t, reqStore, store, "acct", "r", "coord-1", 0, "provider-a")
	closeHold(allowanceTestNow)
	charge(allowanceTestNow.Add(time.Hour), 1)

	later := allowanceTestNow.Add(8 * 24 * time.Hour)
	if _, err := store.db.ExecContext(ctx, `DELETE FROM request_log`); err != nil {
		t.Fatal(err)
	}
	admit(later)
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, SpentCredits: first, HeldCredits: 10_000})
	// A long generation is still running: the old id must not close its hold.
	charge(later.Add(time.Hour), 0)
	charge(later.Add(2*time.Hour), 0)
	second := writeAllowanceAttempt(t, reqStore, store, "acct", "r", "coord-2", 0, "provider-a")
	closeHold(later.Add(2 * time.Hour))
	charge(later.Add(3*time.Hour), 1)
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, SpentCredits: first + second})
}

// A gateway retry holds the cost once when nothing ran, and an attempt that ends
// late does not close the hold of the one still running.
func TestPrepaidRetryHoldsOnce(t *testing.T) {
	_, store := newRequestAndBillingStores(t)
	ctx := context.Background()
	prepaidAccount(t, store, "acct", 1_000_000)
	admitPrepaid(t, store, "acct", "r", 600_000, true)
	if err := store.ClosePrepaidHold(ctx, "acct", "r", allowanceTestNow); err != nil {
		t.Fatal(err)
	}
	if d := admitPrepaid(t, store, "acct", "r", 600_000, false); !d.Held {
		t.Fatalf("retry %+v", d)
	}
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000, HeldCredits: 600_000})
	if d := admitPrepaid(t, store, "acct", "r", 100_000, false); !d.Held {
		t.Fatalf("overlapping retry %+v", d)
	}
	for _, want := range []string{"active", "closed"} {
		if err := store.ClosePrepaidHold(ctx, "acct", "r", allowanceTestNow); err != nil {
			t.Fatal(err)
		}
		var status string
		if err := store.db.QueryRowContext(ctx, `SELECT status FROM prepaid_holds`).Scan(&status); err != nil || status != want {
			t.Fatalf("status %q err %v, want %q", status, err, want)
		}
	}
}

// SPEC-052-R004: the charge waits for the receipt of the request's own work, and
// for a compute-integrity hold, but not past 24 hours.
func TestPrepaidChargeWaitsForFinality(t *testing.T) {
	fixtures := loadSettlementVerifierFixtures(t)
	tuple := firstSettlementTupleWithTerminal(t, fixtures, "normal_done")
	input := settlementVerifierInputFromFixture(t, fixtures, tuple, decodeSettlementVerifierPubkey(t, fixtures.ProviderReceiptPubkeyB64))
	input.AccountScope = AccountScopeForSettlement("acct")
	input.RouteSnapshot.AccountScope = input.AccountScope
	reqStore, store := newRequestAndBillingStores(t)
	createSettlementReceiptAuditLog(t, store.db)
	ctx := context.Background()
	prepaidAccount(t, store, "acct", 1_000_000)
	ended := time.UnixMilli(input.TerminalStateTSUnixMS).UTC()
	if d, err := store.AdmitPrepaid(ctx, "acct", "r", "m", 10_000, true, ended); err != nil || !d.Held {
		t.Fatalf("admission %+v err %v", d, err)
	}
	insertSPEC022LedgerCredit(t, store.db, input, 700)
	if err := reqStore.Insert(ctx, requestlog.Row{TSUtc: ended, RequestID: input.RequestID, ExternalRequestID: "r", AccountID: "acct", Model: "m", ProviderAssignedID: "a", Status: 200, BuyerIP: "127.0.0.1"}); err != nil {
		t.Fatal(err)
	}
	if err := store.ClosePrepaidHold(ctx, "acct", "r", ended); err != nil {
		t.Fatal(err)
	}
	final := func(at time.Time, want bool) {
		t.Helper()
		if got, err := store.prepaidRequestFinal(ctx, "acct", "r", at); err != nil || got != want {
			t.Fatalf("final %v err %v, want %v", got, err, want)
		}
	}
	final(ended, false) // The route snapshot is still missing.
	final(ended.Add(enforceEvidenceMissingGrace+time.Second), true)
	seedSettlementReceiptEvidence(t, store, input)
	deadline := ended.Add(time.Duration(input.RouteSnapshot.PendingDeadlineSeconds) * time.Second)
	final(deadline, false)
	final(deadline.Add(time.Millisecond), true)
	markSPEC022ReceiptVerified(t, store.db, input)
	final(ended, true)
	if _, err := store.db.ExecContext(ctx, `
INSERT INTO compute_integrity_earnings_holds (provider_id, model_id, kind, window_start_utc, reason, status, created_at_utc)
VALUES (?, ?, 'failure', '2000-01-01T00:00:00Z', 'x', 'held', '2000-01-01T00:00:00Z')`, input.ProviderID, input.RouteSnapshot.ModelID); err != nil {
		t.Fatal(err)
	}
	final(ended, false)
	if n, err := store.ChargePrepaidHolds(ctx, ended.Add(prepaidChargeMaxWait), time.Hour); err != nil || n != 1 {
		t.Fatalf("charged %d err %v", n, err)
	}
	checkPrepaid(t, store, "acct", PrepaidBalance{PaidCredits: 1_000_000})
}

// One account cannot fill the list of payments the chain is searched for.
func TestPrepaidPendingPaymentsAreBounded(t *testing.T) {
	_, store := newRequestAndBillingStores(t)
	ctx := context.Background()
	begin := func(account string, i int) error {
		_, err := store.BeginPrepaidPayment(ctx, PrepaidPayment{Payer: "0xpayer", Nonce: fmt.Sprint(account, i), AccountID: account, PayTo: "0xpayto", AmountCredits: 1}, allowanceTestNow)
		return err
	}
	for i := 0; i < prepaidPendingPerAccount; i++ {
		if err := begin("spam", i); err != nil {
			t.Fatal(err)
		}
	}
	if err := begin("spam", 99); !errors.Is(err, ErrPrepaidTooManyPending) {
		t.Fatalf("err %v", err)
	}
	if err := begin("spam", 0); err != nil {
		t.Fatalf("a resent payment was refused: %v", err)
	}
	if err := begin("acct", 0); err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for i := 1; i <= 3; i++ {
		pending, err := store.PendingPrepaidPayments(ctx, 4, allowanceTestNow.Add(time.Duration(i)*time.Second))
		if err != nil || len(pending) != 4 {
			t.Fatalf("pending %v err %v", pending, err)
		}
		for _, p := range pending {
			seen[p.Nonce] = true
		}
	}
	if len(seen) != prepaidPendingPerAccount+1 {
		t.Fatalf("%d payments got a turn", len(seen))
	}
}
