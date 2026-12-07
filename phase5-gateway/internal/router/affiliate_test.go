package router

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/augstar/macprovider-gateway/internal/auth"
	"github.com/augstar/macprovider-gateway/internal/storage"
)

func TestGatewayAffiliateAndPayoutProxy(t *testing.T) {
	var mu sync.Mutex
	var recorded []struct {
		method string
		path   string
		acct   string
		gh     string
		body   string
	}
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		var raw []byte
		if r.Body != nil {
			raw, _ = io.ReadAll(r.Body)
		}
		mu.Lock()
		recorded = append(recorded, struct {
			method string
			path   string
			acct   string
			gh     string
			body   string
		}{
			method: r.Method,
			path:   r.URL.Path,
			acct:   r.Header.Get(affiliateAccountHeader),
			gh:     r.Header.Get(affiliateGitHubHeader),
			body:   string(raw),
		})
		mu.Unlock()
		switch r.URL.Path {
		case "/internal/affiliate/click":
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, `{"recorded":true}`), nil
		case "/internal/affiliate/me":
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, `{"code":"drj","tier":"partner"}`), nil
		case "/internal/affiliate/convert-to-credit":
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, `{"credit_balance":"11.000000"}`), nil
		case "/internal/payout-account/summary":
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, `{"eligible":true,"total_withdrawable_usdc":"25.000000"}`), nil
		case "/internal/prepaid/deposit-tx":
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, `{"status":"credited","credited_usdc":"10.000000"}`), nil
		default:
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, `{"ok":true}`), nil
		}
	})}

	h, store, _, cfg := newRetryHarness(t, client, nil)
	key := createAccountAndKey(t, store, cfg, "acct_gw_aff")
	if err := store.AddAccountIdentity(context.Background(), storage.AccountIdentity{
		AccountID:      "acct_gw_aff",
		Provider:       "github",
		ProviderUserID: "424242",
		CreatedAt:      fixedNow(),
	}); err != nil {
		t.Fatalf("AddAccountIdentity: %v", err)
	}

	// 1. Public unauthenticated click endpoint works without API key.
	clickReq := httptest.NewRequest(http.MethodPost, "/v1/affiliate/click", strings.NewReader(`{"code":"drj"}`))
	clickRec := httptest.NewRecorder()
	h.ServeHTTP(clickRec, clickReq)
	if clickRec.Code != http.StatusOK {
		t.Fatalf("public click status=%d body=%s", clickRec.Code, clickRec.Body.String())
	}

	// 2. Demo & wallet session tokens are rejected on affiliate/payout/deposit endpoints.
	for _, tc := range []struct {
		name string
		hdrs map[string]string
	}{
		{"demo", map[string]string{"X-Demo-Token": "demo-tok"}},
		{"wallet_session", map[string]string{"Authorization": "Bearer " + walletSessionBearerPrefix + "abc"}},
	} {
		req := httptest.NewRequest(http.MethodPost, "/v1/affiliate/convert-to-credit", strings.NewReader(`{}`))
		for k, v := range tc.hdrs {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("%s token should be rejected with 403, got %d", tc.name, rec.Code)
		}
	}

	// 3. Authenticated affiliate dashboard, convert-to-credit (marks prepaid routing), payout summary, and direct deposit-tx proxy cleanly.
	for _, tc := range []struct {
		method string
		path   string
		body   string
	}{
		{http.MethodGet, "/v1/affiliate/me", ""},
		{http.MethodPost, "/v1/affiliate/convert-to-credit", `{}`},
		{http.MethodGet, "/v1/payout/summary", ""},
		{http.MethodPost, "/v1/balance/deposit-tx", `{"tx_hash":"0x` + strings.Repeat("aa", 32) + `"}`},
	} {
		req := httptest.NewRequest(tc.method, tc.path, strings.NewReader(tc.body))
		req.Header.Set("Authorization", "Bearer "+key)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s %s status=%d body=%s", tc.method, tc.path, rec.Code, rec.Body.String())
		}
	}

	// Convert-to-credit & credited deposit-tx mark prepaid routing active in gateway allowance store.
	if active, err := store.AllowanceDayActive(context.Background(), "acct_gw_aff", prepaidMarker); err != nil || !active {
		t.Fatalf("expected prepaid marker active after convert-to-credit / deposit-tx: active=%v err=%v", active, err)
	}

	// 4. OAuth handoff exchange accepts optional ?ref and forwards best-effort attribution.
	handoffRaw := "handoff-ref-token"
	if err := store.StoreOAuthHandoff(context.Background(), storage.OAuthHandoff{
		TokenHash: auth.StateHash(handoffRaw),
		AccountID: "acct_gw_aff",
		Action:    "mint",
		ExpiresAt: fixedNow().Add(300),
		CreatedAt: fixedNow(),
	}); err != nil {
		t.Fatal(err)
	}
	exReq := httptest.NewRequest(http.MethodPost, "/auth/handoff/exchange", strings.NewReader(`{"handoff":"`+handoffRaw+`","ref":"drj"}`))
	exRec := httptest.NewRecorder()
	h.ServeHTTP(exRec, exReq)
	if exRec.Code != http.StatusOK {
		t.Fatalf("handoff exchange status=%d body=%s", exRec.Code, exRec.Body.String())
	}
	var exResp map[string]any
	if err := json.Unmarshal(exRec.Body.Bytes(), &exResp); err != nil || exResp["api_key"] == "" {
		t.Fatalf("unexpected handoff exchange response: %s", exRec.Body.String())
	}

	mu.Lock()
	sawHandoffAttr := false
	for _, r := range recorded {
		if r.path == "/internal/affiliate/attribute" && r.acct == "acct_gw_aff" && strings.Contains(r.body, `"code":"drj"`) {
			sawHandoffAttr = true
		}
	}
	mu.Unlock()
	if !sawHandoffAttr {
		t.Fatalf("expected handoff exchange to forward attribution to coordinator, recorded=%+v", recorded)
	}

	// 5. Public click endpoint enforces per-IP rate limiting (M5).
	hit429 := false
	for i := 0; i < publicStatsRPM+5; i++ {
		r := httptest.NewRequest(http.MethodPost, "/v1/affiliate/click", strings.NewReader(`{"code":"drj"}`))
		r.RemoteAddr = "198.51.100.42:12345"
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, r)
		if rec.Code == http.StatusTooManyRequests {
			hit429 = true
			break
		}
	}
	if !hit429 {
		t.Fatalf("expected /v1/affiliate/click to enforce per-IP rate limit with 429")
	}
}
