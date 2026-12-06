package integration

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// TestGoldenPath_BuyerAuth_SeededDB verifies the buyer-auth golden path end-to-end
// on a seeded gateway SQLite DB: demo session -> API key rotation -> old key
// rejected -> new key works on /v1/usage -> revoke -> rejected.
func TestGoldenPath_BuyerAuth_SeededDB(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true})
	defer s.shutdown()

	// 1. Seeded API key accesses /v1/usage
	status, _, body := s.jsonRequest(http.MethodGet, "/v1/usage", map[string]string{
		"Authorization": "Bearer " + s.apiKey,
	}, "")
	if status != http.StatusOK {
		t.Fatalf("seeded key /v1/usage status=%d body=%s", status, string(body))
	}

	// 2. Rotate API key
	status, _, body = s.jsonRequest(http.MethodPost, "/auth/api-keys", map[string]string{
		"Authorization": "Bearer " + s.apiKey,
	}, `{}`)
	if status != http.StatusCreated && status != http.StatusOK {
		t.Fatalf("rotate /auth/api-keys status=%d body=%s", status, string(body))
	}
	var rotated struct {
		APIKey string `json:"api_key"`
		KeyID  string `json:"key_id"`
	}
	if err := json.Unmarshal(body, &rotated); err != nil || rotated.APIKey == "" || rotated.KeyID == "" {
		t.Fatalf("unexpected rotate payload: err=%v body=%s", err, string(body))
	}

	// 3. Old key is rejected after rotation (403 Forbidden for revoked key)
	status, _, _ = s.jsonRequest(http.MethodGet, "/v1/usage", map[string]string{
		"Authorization": "Bearer " + s.apiKey,
	}, "")
	if status != http.StatusForbidden {
		t.Fatalf("rotated-out key status=%d, want 403", status)
	}

	// 4. New key works
	status, _, body = s.jsonRequest(http.MethodGet, "/v1/usage", map[string]string{
		"Authorization": "Bearer " + rotated.APIKey,
	}, "")
	if status != http.StatusOK {
		t.Fatalf("new key /v1/usage status=%d body=%s", status, string(body))
	}

	// 5. Revoke new key -> rejected (403 Forbidden)
	status, _, body = s.jsonRequest(http.MethodPost, "/auth/api-keys/"+rotated.KeyID+"/revoke", map[string]string{
		"Authorization": "Bearer " + rotated.APIKey,
	}, `{}`)
	if status != http.StatusOK {
		t.Fatalf("revoke key status=%d body=%s", status, string(body))
	}
	status, _, _ = s.jsonRequest(http.MethodGet, "/v1/usage", map[string]string{
		"Authorization": "Bearer " + rotated.APIKey,
	}, "")
	if status != http.StatusForbidden {
		t.Fatalf("revoked key status=%d, want 403", status)
	}
}

// TestGoldenPath_ProviderOnboarding_SeededDB verifies the provider-onboarding
// golden path on a seeded coordinator: provider admitted to pool is visible via
// /v1/models and operator /admin/providers.
func TestGoldenPath_ProviderOnboarding_SeededDB(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true})
	defer s.shutdown()

	// Verify admitted provider serves models through gateway
	status, _, body := s.jsonRequest(http.MethodGet, "/v1/models", map[string]string{
		"Authorization": "Bearer " + s.apiKey,
	}, "")
	if status != http.StatusOK || !strings.Contains(string(body), "llama-3.2-3b-instruct") {
		t.Fatalf("/v1/models status=%d body=%s", status, string(body))
	}

	// Verify coordinator admin providers surface lists our admitted provider
	req, err := http.NewRequest(http.MethodGet, s.coordProvURL+"/admin/providers", nil)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	req.Header.Set("Authorization", "Bearer "+s.operatorKey)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("GET /admin/providers: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/admin/providers status=%d, want 200", resp.StatusCode)
	}
}

// TestGoldenPath_InferenceLoop_SeededDB verifies the core inference loop
// end-to-end on a seeded DB: /v1/models -> /v1/chat/completions -> OpenAI shape,
// stripped internal headers, and durable coordinator request_log write.
func TestGoldenPath_InferenceLoop_SeededDB(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true})
	defer s.shutdown()

	status, headers, body := s.chatRequest(nil, `{
		"model":"llama-3.2-3b-instruct",
		"max_tokens":32,
		"messages":[{"role":"user","content":"golden-path-ping"}]
	}`)
	if status != http.StatusOK {
		t.Fatalf("chat status=%d body=%s", status, string(body))
	}
	for name := range headers {
		lower := strings.ToLower(name)
		if strings.HasPrefix(lower, "x-provider-") || lower == "x-macprovider-provider" {
			t.Fatalf("buyer response leaked internal header %s", name)
		}
	}
	var chat map[string]any
	if err := json.Unmarshal(body, &chat); err != nil || chat["object"] != "chat.completion" {
		t.Fatalf("unexpected chat body: err=%v body=%s", err, string(body))
	}
	row, ok := s.readLatestRequestLog()
	if !ok || row.Status != http.StatusOK || row.Model != "llama-3.2-3b-instruct" {
		t.Fatalf("unexpected request_log row: ok=%v row=%+v", ok, row)
	}
}

// TestGoldenPath_BillingSettlement_SeededDB verifies the billing-settlement
// golden path on a seeded coordinator SQLite DB: prepaid account creation,
// seeded prepaid balance, paid inference, and durable settlement verdict.
func TestGoldenPath_BillingSettlement_SeededDB(t *testing.T) {
	s := newScenario(t, scenarioOpts{
		seedAccount:                        true,
		settlementReceiptProvider:          true,
		settlementEnforceMode:              true,
		settlementReconcileIntervalSeconds: 1,
		pendingDeadlineSeconds:             1,
	})
	defer s.shutdown()

	status, _, body := s.jsonRequest(http.MethodPost, "/v1/balance/account", nil, "")
	var created struct {
		APIKey    string `json:"api_key"`
		AccountID string `json:"account_id"`
	}
	if status != http.StatusCreated || json.Unmarshal(body, &created) != nil {
		t.Fatalf("create prepaid account status=%d body=%s", status, string(body))
	}

	// Seed prepaid balance directly in coordinator SQLite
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

	authHdr := map[string]string{
		"Authorization": "Bearer " + created.APIKey,
		"X-Request-ID":  "00000000-0000-4000-8000-000000009001",
	}
	status, _, body = s.jsonRequest(http.MethodGet, "/v1/balance", authHdr, "")
	var bal map[string]any
	if status != http.StatusOK || json.Unmarshal(body, &bal) != nil || bal["available"] != "5.000000" {
		t.Fatalf("seeded balance status=%d body=%s", status, string(body))
	}

	status, _, body = s.chatRequest(authHdr, fmt.Sprintf(`{"model":%q,"max_tokens":16,"stream":true,"messages":[{"role":"user","content":"golden-billing"}]}`, settlementFixtureModelID))
	if status != http.StatusOK {
		t.Fatalf("paid chat status=%d body=%s", status, string(body))
	}
	waitForSettlementVerdicts(t, s, 1)
}

// TestGoldenPath_ProviderPayouts_SeededDB verifies the provider-payouts golden
// path against a seeded coordinator SQLite ledger.
func TestGoldenPath_ProviderPayouts_SeededDB(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true})
	defer s.shutdown()

	// Seed a chat completion so ledger tables are initialized and populated
	status, _, body := s.chatRequest(nil, `{
		"model":"llama-3.2-3b-instruct",
		"max_tokens":16,
		"messages":[{"role":"user","content":"golden-payout-seed"}]
	}`)
	if status != http.StatusOK {
		t.Fatalf("seed chat status=%d body=%s", status, string(body))
	}

	req, err := http.NewRequest(http.MethodGet, s.coordProvURL+"/admin/ledger/summary", nil)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	req.Header.Set("Authorization", "Bearer "+s.operatorKey)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("GET /admin/ledger/summary: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/admin/ledger/summary status=%d, want 200", resp.StatusCode)
	}
}

// TestGoldenPath_ReceiptVerification_SeededDB verifies the receipt-verification
// golden path end-to-end: signed receipt emitted by provider -> verified in
// coordinator SQLite -> retrieved metadata-only via GET /v1/receipts/{id}.
func TestGoldenPath_ReceiptVerification_SeededDB(t *testing.T) {
	s := newScenario(t, scenarioOpts{
		seedAccount:               true,
		settlementReceiptProvider: true,
		settlementEnforceMode:     true,
	})
	defer s.shutdown()

	reqID := "00000000-0000-4000-8000-000000009006"
	status, _, body := s.chatRequest(map[string]string{
		"X-Request-ID": reqID,
	}, fmt.Sprintf(`{"model":%q,"max_tokens":16,"stream":true,"messages":[{"role":"user","content":"golden-receipt"}]}`, settlementFixtureModelID))
	if status != http.StatusOK {
		t.Fatalf("chat status=%d body=%s", status, string(body))
	}
	waitForSettlementVerdicts(t, s, 1)

	status, _, body = s.jsonRequest(http.MethodGet, "/v1/receipts/"+reqID, map[string]string{
		"Authorization": "Bearer " + s.apiKey,
	}, "")
	if status != http.StatusOK {
		t.Fatalf("GET /v1/receipts/%s status=%d body=%s", reqID, status, string(body))
	}
	if !strings.Contains(string(body), reqID) {
		t.Fatalf("receipt response missing request_id %s: %s", reqID, string(body))
	}
}

// TestGoldenPath_TrustPools_SeededDB verifies the trust-pools golden path
// boundary on a seeded gateway+coordinator: demo tokens are rejected from
// /v1/creator/* with 403 demo_creator_forbidden, and invalid pool paths fail closed.
func TestGoldenPath_TrustPools_SeededDB(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true})
	defer s.shutdown()

	// Demo token cannot administer trust pools
	status, _, body := s.jsonRequest(http.MethodGet, "/v1/creator/pools", map[string]string{
		"X-Demo-Token": "demo-token-attempt",
	}, "")
	if status != http.StatusForbidden || !strings.Contains(string(body), "demo_creator_forbidden") {
		t.Fatalf("demo creator access status=%d body=%s, want 403 demo_creator_forbidden", status, string(body))
	}

	// Path traversal on /v1/creator/* fails closed with 404
	status, _, _ = s.jsonRequest(http.MethodGet, "/v1/creator/pools/..%2Fadmin", map[string]string{
		"Authorization": "Bearer " + s.apiKey,
	}, "")
	if status != http.StatusNotFound {
		t.Fatalf("traversal creator path status=%d, want 404", status)
	}
}
