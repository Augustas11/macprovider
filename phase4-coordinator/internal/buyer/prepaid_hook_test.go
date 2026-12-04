package buyer

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
)

// SPEC-052-R003: the balance pays only once the free quota is spent, and only
// for a request it covers.
func TestPrepaidBalanceFundsRequestsPastTheFreeQuota(t *testing.T) {
	h := newAllowanceHarness(t)
	ctx := context.Background()
	p := billing.PrepaidPayment{Payer: "0xpayer", Nonce: "n", AccountID: "acct_pay", PayTo: "0xpayto", AmountCredits: 1_000_000}
	if _, err := h.store.BeginPrepaidPayment(ctx, p, time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := h.store.CreditPrepaidPayment(ctx, p.Payer, p.Nonce, "0xtx", time.Now()); err != nil {
		t.Fatal(err)
	}

	rec := allowanceChat(h, "acct_pay", "free", allowanceHeaders("50", false))
	if rec.Code != http.StatusOK || rec.Header().Get(allowanceFundingHeader) == billing.AllowanceFundingAllowance {
		t.Fatalf("free request status %d headers %v", rec.Code, rec.Header())
	}
	rec = allowanceChat(h, "acct_pay", "paid", allowanceHeaders("50", true))
	if rec.Code != http.StatusOK || rec.Header().Get(allowanceFundingHeader) != billing.AllowanceFundingAllowance {
		t.Fatalf("paid request status %d headers %v body %s", rec.Code, rec.Header(), rec.Body)
	}
	rec = allowanceChat(h, "acct_pay", "big", allowanceHeaders("900000000", true))
	if rec.Code != http.StatusPaymentRequired || !strings.Contains(rec.Body.String(), "insufficient_balance") ||
		rec.Header().Get(settlementNoPriorDispatchHeader) != "1" || ledgerRowsFor(t, h, "acct_pay", "big") != 0 {
		t.Fatalf("oversized request status %d headers %v body %s", rec.Code, rec.Header(), rec.Body)
	}
	// The same Idempotency-Key again is refused under its own id, so it cannot
	// void the first request's credit and make its answer free.
	keyed := allowanceHeaders("50", true)
	keyed["Idempotency-Key"] = "k"
	if rec = allowanceChat(h, "acct_pay", "key-1", keyed); rec.Code != http.StatusOK {
		t.Fatalf("keyed request status %d body %s", rec.Code, rec.Body)
	}
	if rec = allowanceChat(h, "acct_pay", "key-2", keyed); rec.Code != http.StatusConflict {
		t.Fatalf("replayed request status %d body %s", rec.Code, rec.Body)
	}
	var first, second string
	if err := h.db.QueryRow(`SELECT (SELECT request_id FROM request_log WHERE external_request_id = 'key-1'), (SELECT request_id FROM request_log WHERE external_request_id = 'key-2')`).Scan(&first, &second); err != nil || first == second {
		t.Fatalf("request ids %q %q err %v", first, second, err)
	}
	if rec = allowanceChat(h, "acct_none", "none", allowanceHeaders("50", true)); rec.Code != http.StatusTooManyRequests {
		t.Fatalf("account without a balance: status %d", rec.Code)
	}

	if _, err := h.store.ChargePrepaidHolds(ctx, time.Now().Add(2*time.Minute), time.Hour); err != nil {
		t.Fatal(err)
	}
	var gross int64
	if err := h.db.QueryRow(`SELECT SUM(gross_credits) FROM ledger_request_credits WHERE quarantined = 0 AND request_id IN (SELECT request_id FROM request_log WHERE external_request_id IN ('paid', 'key-1'))`).Scan(&gross); err != nil {
		t.Fatal(err)
	}
	b, err := h.store.PrepaidBalanceFor(ctx, "acct_pay")
	if err != nil || gross <= 0 || b.SpentCredits != gross || b.HeldCredits != 0 {
		t.Fatalf("balance %+v err %v, want only the two paid requests' %d spent", b, err, gross)
	}
}
