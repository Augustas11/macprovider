package payout

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/go-chi/chi/v5"
)

type scopedFakeTokens struct {
	tokens    map[string]string
	scopes    map[string]string
	providers map[string]bool
}

func (f *scopedFakeTokens) ValidateToken(_ context.Context, raw string) (string, bool, error) {
	pid, ok := f.tokens[raw]
	return pid, ok, nil
}

func (f *scopedFakeTokens) ValidateTokenWithScope(_ context.Context, raw string) (string, string, bool, error) {
	pid, ok := f.tokens[raw]
	if !ok {
		return "", "", false, nil
	}
	return pid, f.scopes[raw], true, nil
}

func (f *scopedFakeTokens) HasActiveTokenForProvider(_ context.Context, providerID string) (bool, error) {
	return f.providers[providerID], nil
}

func TestServePayoutEndpoints_RejectsProviderHostScopeWith403(t *testing.T) {
	db := openTestDB(t)
	hotWallet := "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359"
	svc := newServiceForTest(t, db, hotWallet, "test-pid", "full-scoped-bearer", &fakePause{})
	toks := &scopedFakeTokens{
		tokens: map[string]string{
			"host-scoped-bearer": "test-pid",
			"full-scoped-bearer": "test-pid",
		},
		scopes: map[string]string{
			"host-scoped-bearer": "provider_host",
			"full-scoped-bearer": "provider_full",
		},
		providers: map[string]bool{"test-pid": true},
	}
	svc.Tokens = toks
	svc.Identity = toks

	r := chi.NewRouter()
	r.Post("/providers/{provider_id}/payout-address", svc.ServePayoutAddress)
	r.Get("/providers/{provider_id}/payout-address/challenge", svc.ServePayoutChallenge)

	// 1. POST /payout-address with provider_host token -> 403 token_scope_insufficient.
	req := httptest.NewRequest(http.MethodPost, "/providers/test-pid/payout-address", strings.NewReader("{}"))
	req.Header.Set("Authorization", "Bearer host-scoped-bearer")
	rec := httptest.NewRecorder()
	r.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("POST payout-address with provider_host: status=%d want=403 body=%s", rec.Code, rec.Body.String())
	}
	var errResp map[string]string
	if err := json.Unmarshal(rec.Body.Bytes(), &errResp); err != nil || errResp["error"] != "token_scope_insufficient" {
		t.Fatalf("POST payout-address error=%v want token_scope_insufficient", errResp)
	}

	// 2. GET /payout-address/challenge with provider_host token -> 403 token_scope_insufficient.
	req2 := httptest.NewRequest(http.MethodGet, "/providers/test-pid/payout-address/challenge", nil)
	req2.Header.Set("Authorization", "Bearer host-scoped-bearer")
	rec2 := httptest.NewRecorder()
	r.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusForbidden {
		t.Fatalf("GET challenge with provider_host: status=%d want=403 body=%s", rec2.Code, rec2.Body.String())
	}

	// 3. GET /payout-address/challenge with provider_full token -> 200 OK.
	req3 := httptest.NewRequest(http.MethodGet, "/providers/test-pid/payout-address/challenge", nil)
	req3.Header.Set("Authorization", "Bearer full-scoped-bearer")
	rec3 := httptest.NewRecorder()
	r.ServeHTTP(rec3, req3)
	if rec3.Code != http.StatusOK {
		t.Fatalf("GET challenge with provider_full: status=%d want=200 body=%s", rec3.Code, rec3.Body.String())
	}
}
