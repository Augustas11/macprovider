package router

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/augstar/macprovider-gateway/internal/config"
)

// SPEC-052: a key issued without a sign-in has no free quota, reaches the
// coordinator once it paid in, and is refused locally before that.
func TestPrepaidAccountPaysFromItsBalance(t *testing.T) {
	var paths []string
	chatStatus, funding := http.StatusOK, "allowance"
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		paths = append(paths, r.URL.Path)
		if r.Body != nil {
			_, _ = io.Copy(io.Discard, r.Body)
		}
		jsonHeader := http.Header{"Content-Type": []string{"application/json"}}
		switch r.URL.Path {
		case "/internal/prepaid/topup":
			if !isPrepaidAccount(r.Header.Get(prepaidAccountHeader)) || r.URL.Query().Get("amount") != "5" ||
				!strings.HasSuffix(r.Header.Get(prepaidResourceHeader), "/v1/balance/topup?amount=5") {
				t.Errorf("topup url %s headers %v", r.URL, r.Header)
			}
			if r.Header.Get("PAYMENT-SIGNATURE") == "" {
				jsonHeader.Set("PAYMENT-REQUIRED", "terms")
				return responseWithBody(http.StatusPaymentRequired, jsonHeader, `{"x402Version":2}`), nil
			}
			return responseWithBody(http.StatusOK, jsonHeader, `{"paid":"5.000000","payment":"credited"}`), nil
		case "/internal/prepaid/balance":
			return responseWithBody(http.StatusOK, jsonHeader, `{"paid":"0.000000"}`), nil
		}
		if r.Header.Get(allowanceRequiredHeader) != "1" {
			t.Error("a prepaid account was sent on free quota")
		}
		if chatStatus != http.StatusOK {
			h := markedNoProviderHeaders()
			return responseWithBody(chatStatus, h, `{"error":{"code":"insufficient_balance","message":"low","type":"insufficient_quota"}}`), nil
		}
		return responseWithBody(http.StatusOK, allowanceOKHeaders(funding, "0"), retryChatSuccessBody), nil
	})}
	h, _, _, _ := newRetryHarness(t, client, func(cfg *config.Config) { cfg.Retry503.Enabled = false })

	do := func(method, path, key, payment string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, path, nil)
		if key != "" {
			req.Header.Set("Authorization", "Bearer "+key)
		}
		if payment != "" {
			req.Header.Set("PAYMENT-SIGNATURE", payment)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}
	rec := do(http.MethodPost, "/v1/balance/account", "", "")
	var created struct {
		Key string `json:"api_key"`
	}
	if rec.Code != http.StatusCreated || json.Unmarshal(rec.Body.Bytes(), &created) != nil || created.Key == "" {
		t.Fatalf("create status %d body %s", rec.Code, rec.Body)
	}
	if rec := do(http.MethodGet, "/v1/balance", created.Key, ""); rec.Code != http.StatusOK {
		t.Fatalf("balance status %d body %s", rec.Code, rec.Body)
	}
	if rec := do(http.MethodGet, "/v1/balance", "", ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("balance without a key: %d", rec.Code)
	}
	if rec := do(http.MethodPost, "/v1/balance/topup?amount=5", created.Key, ""); rec.Code != http.StatusPaymentRequired || rec.Header().Get("PAYMENT-REQUIRED") != "terms" {
		t.Fatalf("terms status %d headers %v", rec.Code, rec.Header())
	}
	before := len(paths)
	if rec := postChat(t, h, created.Key, chatBody(false), map[string]string{"X-Request-ID": "00000000-0000-4000-8000-000000000300"}); rec.Code != http.StatusTooManyRequests || len(paths) != before {
		t.Fatalf("unpaid chat status %d, hops %v", rec.Code, paths[before:])
	}
	if rec := do(http.MethodPost, "/v1/balance/topup?amount=5", created.Key, "signed"); rec.Code != http.StatusOK {
		t.Fatalf("topup status %d body %s", rec.Code, rec.Body)
	}
	if rec := postChat(t, h, created.Key, chatBody(false), map[string]string{"X-Request-ID": "00000000-0000-4000-8000-000000000301"}); rec.Code != http.StatusOK {
		t.Fatalf("paid chat status %d body %s", rec.Code, rec.Body)
	}
	chatStatus = http.StatusPaymentRequired
	if rec := postChat(t, h, created.Key, chatBody(false), map[string]string{"X-Request-ID": "00000000-0000-4000-8000-000000000302"}); rec.Code != http.StatusPaymentRequired || !strings.Contains(rec.Body.String(), "insufficient_balance") {
		t.Fatalf("refused chat status %d body %s", rec.Code, rec.Body)
	}
	if used := dailyTokensUsed(t, h, created.Key); used != 0 {
		t.Fatalf("daily_tokens_used %v", used)
	}
	// A coordinator that serves without funding knows no balance: the refusal
	// above kept the account going, this answer stops it.
	chatStatus, funding = http.StatusOK, "quota"
	if rec := postChat(t, h, created.Key, chatBody(false), map[string]string{"X-Request-ID": "00000000-0000-4000-8000-000000000303"}); rec.Code != http.StatusOK {
		t.Fatalf("unfunded chat status %d", rec.Code)
	}
	if rec := postChat(t, h, created.Key, chatBody(false), map[string]string{"X-Request-ID": "00000000-0000-4000-8000-000000000304"}); rec.Code != http.StatusTooManyRequests {
		t.Fatalf("chat after an unfunded answer: %d", rec.Code)
	}
}
