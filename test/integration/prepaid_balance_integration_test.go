package integration

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// SPEC-052 across the real coordinator and gateway with settlement enforced: a
// key issued without a sign-in pays from its balance, exactly what the provider
// is paid for, and nothing for work without a valid receipt.
func TestPrepaidBalancePaysOnlyForVerifiedWork(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true, settlementReceiptProvider: true, settlementEnforceMode: true, settlementReconcileIntervalSeconds: 1, pendingDeadlineSeconds: 1})
	defer s.shutdown()
	status, _, body := s.jsonRequest(http.MethodPost, "/v1/balance/account", nil, "")
	var created struct {
		APIKey    string `json:"api_key"`
		AccountID string `json:"account_id"`
	}
	if status != http.StatusCreated || json.Unmarshal(body, &created) != nil {
		t.Fatalf("create account status %d body %s", status, body)
	}
	auth := func(requestID string) map[string]string {
		return map[string]string{"Authorization": "Bearer " + created.APIKey, "X-Request-ID": requestID}
	}
	chat := func(requestID string) (int, []byte) {
		status, _, body := s.chatRequest(auth(requestID), fmt.Sprintf(`{"model":%q,"max_tokens":32,"stream":true,"messages":[{"role":"user","content":%q}]}`, settlementFixtureModelID, requestID))
		return status, body
	}
	const refused, verified, unverified = "00000000-0000-4000-8000-000000000521", "00000000-0000-4000-8000-000000000522", "00000000-0000-4000-8000-000000000523"
	if status, body := chat(refused); status != http.StatusTooManyRequests {
		t.Fatalf("unpaid request status %d body %s", status, body)
	}

	coord := s.openCoordDB()
	defer coord.Close()
	execCoord := func(query string, args ...any) {
		t.Helper()
		for attempt := 0; ; attempt++ {
			_, err := coord.Exec(query, args...)
			if err == nil {
				return
			}
			if attempt == 50 || !strings.Contains(err.Error(), "locked") {
				t.Fatal(err)
			}
			time.Sleep(50 * time.Millisecond)
		}
	}
	execCoord(`INSERT INTO prepaid_balances (account_id, paid_credits) VALUES (?, 5000000)`, created.AccountID)
	balance := func() map[string]any {
		t.Helper()
		status, _, body := s.jsonRequest(http.MethodGet, "/v1/balance", auth(""), "")
		var b map[string]any
		if status != http.StatusOK || json.Unmarshal(body, &b) != nil {
			t.Fatalf("balance status %d body %s", status, body)
		}
		return b
	}
	if b := balance(); b["available"] != "5.000000" {
		t.Fatalf("balance %v", b)
	}

	if status, body := chat(verified); status != http.StatusOK {
		t.Fatalf("paid request status %d body %s", status, body)
	}
	waitForSettlementVerdicts(t, s, 1)
	s.fakeProv.setOmitSettlementReceipts(true)
	if status, body := chat(unverified); status != http.StatusOK {
		t.Fatalf("request without a receipt: status %d body %s", status, body)
	}
	waitForMissingReceiptDeadlineQuarantine(t, s, 2)
	if b := balance(); b["held"] == "0.000000" {
		t.Fatalf("nothing held before the charge: %v", b)
	}

	// The fixture model is priced so low that 20 tokens round to 0 credits.
	const gross = 700
	execCoord(`UPDATE ledger_request_credits SET gross_credits = ?`, gross)
	// Skip the one-minute charge delay.
	past := time.Now().Add(-2 * time.Minute).UTC().Format(time.RFC3339Nano)
	execCoord(`UPDATE prepaid_holds SET closed_at_utc = ? WHERE status = 'closed'`, past)
	charged := func(requestID string) (credits int64) {
		t.Helper()
		deadline := time.Now().Add(45 * time.Second)
		for {
			err := coord.QueryRow(`SELECT charged_credits FROM prepaid_holds WHERE request_id = ? AND status = 'charged'`, requestID).Scan(&credits)
			if err == nil {
				return credits
			}
			if err != sql.ErrNoRows || time.Now().After(deadline) {
				t.Fatalf("request %s was not charged: %v", requestID, err)
			}
			time.Sleep(250 * time.Millisecond)
		}
	}
	if got := charged(verified); got != gross {
		t.Fatalf("verified request charged %d, want the payable %d", got, gross)
	}
	if got := charged(unverified); got != 0 {
		t.Fatalf("request without a valid receipt charged %d", got)
	}
	if b := balance(); b["held"] != "0.000000" || b["spent"] != fmt.Sprintf("0.%06d", gross) {
		t.Fatalf("balance after the charge %v, want %d spent", b, gross)
	}
}
