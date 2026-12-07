package integration

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

// TestGoldenPriority3_RoutedBillingAdmitCloseAndBalanceDeduction exercises the
// cross-service routed-billing lifecycle against real coordinator + gateway
// binaries and seeded SQLite databases:
//  1. Seed prepaid_balances for an account.
//  2. POST /internal/routed-billing/admit -> active routed_holds row.
//  3. POST /internal/routed-billing/close -> closed routed_holds + append-only
//     routed_billing_charges row (provider_credits = 0).
//  4. GET /v1/balance through gateway reflects exact post-charge available balance.
func TestGoldenPriority3_RoutedBillingAdmitCloseAndBalanceDeduction(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true, settlementReceiptProvider: true, settlementEnforceMode: true})
	defer s.shutdown()

	// Create a prepaid account via gateway
	status, _, body := s.jsonRequest(http.MethodPost, "/v1/balance/account", nil, "")
	var created struct {
		APIKey    string `json:"api_key"`
		AccountID string `json:"account_id"`
	}
	if status != http.StatusCreated || json.Unmarshal(body, &created) != nil {
		t.Fatalf("create prepaid account status=%d body=%s", status, string(body))
	}

	// Seed 5.000000 credits in coordinator SQLite
	coord := s.openCoordDB()
	defer coord.Close()
	for attempt := 0; ; attempt++ {
		_, err := coord.Exec(`INSERT INTO prepaid_balances (account_id, paid_credits) VALUES (?, 5000000)`, created.AccountID)
		if err == nil {
			break
		}
		if attempt == 40 || !strings.Contains(err.Error(), "locked") {
			t.Fatalf("seed prepaid_balances: %v", err)
		}
		time.Sleep(50 * time.Millisecond)
	}

	// 1. Admit routed hold directly against coordinator internal routed-billing surface
	admitBody := fmt.Sprintf(`{
		"account_id": %q,
		"request_id": "00000000-0000-4000-8000-000000009301",
		"model": %q,
		"funding": "prepaid",
		"max_prompt_tokens_bound": 500000,
		"max_output_tokens_bound": 500000
	}`, created.AccountID, settlementFixtureModelID)
	admitReq, err := http.NewRequest(http.MethodPost, s.coordProvURL+"/internal/routed-billing/admit", bytes.NewBufferString(admitBody))
	if err != nil {
		t.Fatalf("new admit request: %v", err)
	}
	admitReq.Header.Set("Authorization", "Bearer "+s.serviceToken)
	admitReq.Header.Set("Content-Type", "application/json")
	admitResp, err := http.DefaultClient.Do(admitReq)
	if err != nil {
		t.Fatalf("POST /internal/routed-billing/admit: %v", err)
	}
	defer admitResp.Body.Close()
	admitRaw, _ := io.ReadAll(admitResp.Body)
	if admitResp.StatusCode != http.StatusOK {
		t.Fatalf("admit status=%d body=%s", admitResp.StatusCode, string(admitRaw))
	}
	var admitted struct {
		HoldID       string `json:"hold_id"`
		BoundCredits int64  `json:"bound_credits"`
	}
	if err := json.Unmarshal(admitRaw, &admitted); err != nil || admitted.HoldID == "" || admitted.BoundCredits <= 0 {
		t.Fatalf("unexpected admit payload: err=%v body=%s", err, string(admitRaw))
	}

	// Verify gateway GET /v1/balance shows active hold before close
	status, _, body = s.jsonRequest(http.MethodGet, "/v1/balance", map[string]string{
		"Authorization": "Bearer " + created.APIKey,
	}, "")
	var balBefore map[string]any
	if status != http.StatusOK || json.Unmarshal(body, &balBefore) != nil || balBefore["held"] == "0.000000" {
		t.Fatalf("pre-close balance should show active hold: status=%d body=%s", status, string(body))
	}

	// 2. Close routed hold with actual usage
	closeBody := fmt.Sprintf(`{
		"hold_id": %q,
		"prompt_tokens": 250000,
		"completion_tokens": 250000,
		"use_bound": false,
		"settle_reason": "completed"
	}`, admitted.HoldID)
	closeReq, err := http.NewRequest(http.MethodPost, s.coordProvURL+"/internal/routed-billing/close", bytes.NewBufferString(closeBody))
	if err != nil {
		t.Fatalf("new close request: %v", err)
	}
	closeReq.Header.Set("Authorization", "Bearer "+s.serviceToken)
	closeReq.Header.Set("Content-Type", "application/json")
	closeResp, err := http.DefaultClient.Do(closeReq)
	if err != nil {
		t.Fatalf("POST /internal/routed-billing/close: %v", err)
	}
	defer closeResp.Body.Close()
	closeRaw, _ := io.ReadAll(closeResp.Body)
	if closeResp.StatusCode != http.StatusOK {
		t.Fatalf("close status=%d body=%s", closeResp.StatusCode, string(closeRaw))
	}
	var closed struct {
		GrossCredits    int64 `json:"gross_credits"`
		ProviderCredits int64 `json:"provider_credits"`
	}
	if err := json.Unmarshal(closeRaw, &closed); err != nil || closed.ProviderCredits != 0 || closed.GrossCredits <= 0 {
		t.Fatalf("unexpected close payload (want gross>0, provider=0): err=%v body=%s", err, string(closeRaw))
	}

	// 3. Verify coordinator SQLite state (routed_holds=closed, routed_billing_charges exists)
	var holdStatus string
	if err := coord.QueryRow(`SELECT status FROM routed_holds WHERE hold_id = ?`, admitted.HoldID).Scan(&holdStatus); err != nil || holdStatus != "closed" {
		t.Fatalf("routed_holds status=%q err=%v, want closed", holdStatus, err)
	}
	var chargeCount int
	if err := coord.QueryRow(`SELECT COUNT(*) FROM routed_billing_charges WHERE hold_id = ?`, admitted.HoldID).Scan(&chargeCount); err != nil || chargeCount != 1 {
		t.Fatalf("routed_billing_charges count=%d err=%v, want 1", chargeCount, err)
	}

	// 4. Verify gateway GET /v1/balance reflects exact post-charge deduction
	status, _, body = s.jsonRequest(http.MethodGet, "/v1/balance", map[string]string{
		"Authorization": "Bearer " + created.APIKey,
	}, "")
	var bal map[string]any
	wantAvail := fmt.Sprintf("%.6f", float64(5_000_000-closed.GrossCredits)/1_000_000)
	if status != http.StatusOK || json.Unmarshal(body, &bal) != nil || bal["held"] != "0.000000" || bal["available"] != wantAvail {
		t.Fatalf("post-close balance status=%d body=%s, want held=0.000000 available=%s", status, string(body), wantAvail)
	}
}
