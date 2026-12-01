package router

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/augstar/macprovider-gateway/internal/config"
)

// privacyModeHarness is the engine harness with the coordinator response
// carrying routeTrace and the coordinator capturing the internal mode.
func privacyModeHarness(t *testing.T) (http.Handler, *engineCoordCapture, string) {
	t.Helper()
	return newEngineHarness(t, "")
}

func TestPrivacyMode_DefaultAndPoolServeAsToday(t *testing.T) {
	for _, mode := range []string{"", "pool", " pool "} {
		h, cap, key := privacyModeHarness(t)
		headers := map[string]string{}
		if mode != "" {
			headers[privacyModeHeader] = mode
		}
		resp := postChat(t, h, key, poolChatBody, headers)
		if resp.Code != http.StatusOK || cap.chatHits != 1 {
			t.Fatalf("mode %q: status=%d hits=%d body=%s", mode, resp.Code, cap.chatHits, resp.Body.String())
		}
		if resp.Header().Get(privacyModeHeader) != "pool" || resp.Header().Get(privacyModeDisclosureHeader) != privacyModeDisclosures["pool"] {
			t.Fatalf("mode %q: disclosure %q / %q", mode, resp.Header().Get(privacyModeHeader), resp.Header().Get(privacyModeDisclosureHeader))
		}
	}
}

func TestPrivacyMode_InvalidValuesRejectedBeforeDispatch(t *testing.T) {
	for _, mode := range []string{"Pool", "relay_blind", "local_only", "pool,owned_provider", "\t"} {
		h, cap, key := privacyModeHarness(t)
		resp := postChat(t, h, key, poolChatBody, map[string]string{privacyModeHeader: mode})
		if resp.Code != http.StatusBadRequest || cap.chatHits != 0 {
			t.Fatalf("mode %q: status=%d hits=%d", mode, resp.Code, cap.chatHits)
		}
		assertErrorCode(t, resp.Body.String(), privacyModeInvalid)
	}
	// Two header lines are invalid even when both name a valid mode.
	h, cap, key := privacyModeHarness(t)
	req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(poolChatBody))
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Add(privacyModeHeader, "pool")
	req.Header.Add(privacyModeHeader, "pool")
	resp := httptest.NewRecorder()
	h.ServeHTTP(resp, req)
	if resp.Code != http.StatusBadRequest || cap.chatHits != 0 {
		t.Fatalf("repeated header: status=%d hits=%d", resp.Code, cap.chatHits)
	}
}

// relay_blind_required never serves plaintext and refuses pool scope (#1985).
func TestPrivacyMode_RelayBlindRequiredFailsClosed(t *testing.T) {
	h, cap, key := privacyModeHarness(t)
	resp := postChat(t, h, key, poolChatBody, map[string]string{privacyModeHeader: "relay_blind_required"})
	if resp.Code != http.StatusBadRequest || cap.chatHits != 0 {
		t.Fatalf("plaintext: status=%d hits=%d", resp.Code, cap.chatHits)
	}
	assertErrorCode(t, resp.Body.String(), privacyModeUnsatisfied)
	if !strings.Contains(resp.Body.String(), `"retryable":false`) {
		t.Fatalf("must be non-retryable: %s", resp.Body.String())
	}

	h, cap, key = privacyModeHarness(t)
	resp = postChat(t, h, key, poolChatBody, map[string]string{privacyModeHeader: "relay_blind_required", poolSelectHeader: testPoolID})
	if resp.Code != http.StatusBadRequest || cap.chatHits != 0 {
		t.Fatalf("pool scope: status=%d hits=%d", resp.Code, cap.chatHits)
	}
	assertErrorCode(t, resp.Body.String(), privacyModeUnsatisfied)

	// An envelope is handed to the existing relay-blind path, which owns
	// every outcome; it is never dispatched as plaintext chat.
	h, cap, key = privacyModeHarness(t)
	resp = postChat(t, h, key, `{"version":"relay-blind-request-v1","mode":"required"}`, map[string]string{privacyModeHeader: "relay_blind_required"})
	if cap.chatHits != 0 || strings.Contains(resp.Body.String(), privacyModeUnsatisfied) {
		t.Fatalf("envelope: status=%d hits=%d body=%s", resp.Code, cap.chatHits, resp.Body.String())
	}
	if resp.Header().Get(privacyModeHeader) != "relay_blind_required" {
		t.Fatalf("envelope disclosure %q", resp.Header().Get(privacyModeHeader))
	}
}

// owned_provider maps onto the Trusted Pool selection and never spills.
func TestPrivacyMode_OwnedProviderNeedsPoolSelection(t *testing.T) {
	h, cap, key := privacyModeHarness(t)
	resp := postChat(t, h, key, poolChatBody, map[string]string{privacyModeHeader: "owned_provider"})
	if resp.Code != http.StatusBadRequest || cap.chatHits != 0 {
		t.Fatalf("no pool: status=%d hits=%d", resp.Code, cap.chatHits)
	}
	assertErrorCode(t, resp.Body.String(), privacyModeUnsatisfied)

	h, cap, key = privacyModeHarness(t)
	resp = postChat(t, h, key, poolChatBody, map[string]string{privacyModeHeader: "owned_provider", poolSelectHeader: testPoolID})
	if resp.Code != http.StatusOK || cap.poolHeader != testPoolID {
		t.Fatalf("pool: status=%d pool=%q body=%s", resp.Code, cap.poolHeader, resp.Body.String())
	}
	if resp.Header().Get(privacyModeHeader) != "owned_provider" || resp.Header().Get(privacyModeDisclosureHeader) != privacyModeDisclosures["owned_provider"] {
		t.Fatalf("disclosure %q", resp.Header().Get(privacyModeHeader))
	}

	// An unauthorized pool keeps the generic pool_unavailable.
	h, cap, key = privacyModeHarness(t)
	resp = postChat(t, h, key, poolChatBody, map[string]string{privacyModeHeader: "owned_provider", poolSelectHeader: "zzzzzzzzzzzzzzzzzzzzzz"})
	if cap.chatHits != 0 || !strings.Contains(resp.Body.String(), "pool_unavailable") {
		t.Fatalf("unauthorized pool: status=%d body=%s", resp.Code, resp.Body.String())
	}
}

// The effective mode is what the request got, even when the buyer asked for
// the default: a resolved pool is disclosed as owned_provider.
func TestPrivacyMode_EffectiveModeAndInternalLabel(t *testing.T) {
	h, cap, key := privacyModeHarness(t)
	resp := postChat(t, h, key, poolChatBody, map[string]string{poolSelectHeader: testPoolID})
	if resp.Code != http.StatusOK || resp.Header().Get(privacyModeHeader) != "owned_provider" {
		t.Fatalf("status=%d mode=%q", resp.Code, resp.Header().Get(privacyModeHeader))
	}
	if cap.privacyMode != "owned_provider" || cap.sawBuyerPrivacyMode {
		t.Fatalf("upstream internal mode %q, buyer header forwarded=%v", cap.privacyMode, cap.sawBuyerPrivacyMode)
	}
	h, cap, key = privacyModeHarness(t)
	if resp := postChat(t, h, key, poolChatBody, map[string]string{privacyModeHeader: "pool"}); resp.Code != http.StatusOK || cap.privacyMode != "pool" || cap.sawBuyerPrivacyMode {
		t.Fatalf("pool: status=%d internal=%q forwarded=%v", resp.Code, cap.privacyMode, cap.sawBuyerPrivacyMode)
	}
	for mode, disclosure := range privacyModeDisclosures {
		for _, overclaim := range []string{"encrypted_end_to_end", "attested", "enclave", "owned_by_buyer", "private"} {
			if strings.Contains(disclosure, overclaim) {
				t.Fatalf("%s disclosure overclaims %q: %s", mode, overclaim, disclosure)
			}
		}
	}
	for _, code := range []string{privacyModeInvalid, privacyModeUnsatisfied} {
		if !gatewayPermanentCodes[code] || gatewayRetryable(code) {
			t.Fatalf("%s must be permanent and non-retryable", code)
		}
	}
}

// SPEC-006-R020: only an exact SPEC-002-R007 value reaches the buyer.
func TestRouteTraceForwardingIsClosed(t *testing.T) {
	valid := "v=1; phase=interactive; basis=measured; evidence=fresh; engine=native_mtp; latency=low"
	for upstream, want := range map[string]string{
		valid: valid,
		"v=1; phase=long_input; basis=fallback; evidence=none; engine=unknown; latency=unknown":  "v=1; phase=long_input; basis=fallback; evidence=none; engine=unknown; latency=unknown",
		"v=2; phase=interactive; basis=measured; evidence=fresh; engine=native_mtp; latency=low": "",
		valid + "; provider=p1": "",
		" " + valid:             "",
		strings.Replace(valid, "basis=measured", "basis=provider-1", 1):                          "",
		strings.Replace(valid, "; ", ";", 1):                                                     "",
		"v=1; basis=measured; phase=interactive; evidence=fresh; engine=native_mtp; latency=low": "",
		valid + "\r\nX-Evil: 1": "",
	} {
		dst := http.Header{}
		copyCleanHeaders(dst, http.Header{routeTraceResponseHeader: []string{upstream}})
		if got := dst.Get(routeTraceResponseHeader); got != want {
			t.Fatalf("upstream %q: buyer saw %q want %q", upstream, got, want)
		}
	}
	// The gateway never forwards the buyer privacy header or the upstream
	// privacy-mode headers verbatim.
	dst := http.Header{}
	copyCleanHeaders(dst, http.Header{privacyModeHeader: []string{"relay_blind_required"}, privacyModeDisclosureHeader: []string{"fully_private"}})
	if dst.Get(privacyModeHeader) != "" || dst.Get(privacyModeDisclosureHeader) != "" {
		t.Fatalf("upstream privacy headers leaked: %v", dst)
	}
}

// Browsers can send the privacy header and read the disclosure and trace.
func TestPrivacyModeCORSHeaders(t *testing.T) {
	if !strings.Contains(corsAllowedHeaders, privacyModeHeader) {
		t.Fatalf("CORS preflight does not allow %s", privacyModeHeader)
	}
	h := http.Header{}
	setCORSHeaders(h, "https://example.test")
	for _, name := range []string{privacyModeHeader, privacyModeDisclosureHeader, routeTraceResponseHeader} {
		if !strings.Contains(h.Get("Access-Control-Expose-Headers"), name) {
			t.Fatalf("CORS does not expose %s", name)
		}
	}
}

func TestAccountPrivacyRequiredEnforcesPrivacyClass(t *testing.T) {
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(c *config.Config) {
		c.Features.RelayBlindRequests.Enabled = true
		c.Features.PrivacyClass.Enabled = true
	})
	accountID := "acct-privacy-required"
	key := createAccountAndKey(t, store, cfg, accountID)
	if err := store.SetAccountPrivacyRequired(context.Background(), accountID, true); err != nil {
		t.Fatalf("SetAccountPrivacyRequired: %v", err)
	}

	// Missing privacy header + plaintext body -> 400 privacy_mode_unsatisfied.
	resp := postChat(t, h, key, poolChatBody, nil)
	if resp.Code != http.StatusBadRequest {
		t.Fatalf("absent header plaintext: status=%d body=%s", resp.Code, resp.Body.String())
	}
	assertErrorCode(t, resp.Body.String(), privacyModeUnsatisfied)

	// Explicit pool header + plaintext -> 400 privacy_mode_unsatisfied.
	resp = postChat(t, h, key, poolChatBody, map[string]string{privacyModeHeader: "pool"})
	if resp.Code != http.StatusBadRequest {
		t.Fatalf("explicit pool plaintext: status=%d body=%s", resp.Code, resp.Body.String())
	}
	assertErrorCode(t, resp.Body.String(), privacyModeUnsatisfied)

	// Plain SPEC-041 envelope without SPEC-049 privacy-class marker -> 400 privacy_mode_unsatisfied.
	resp = postChat(t, h, key, `{"version":"relay-blind-request-v1","mode":"required"}`, nil)
	if resp.Code != http.StatusBadRequest {
		t.Fatalf("plain SPEC-041 envelope: status=%d body=%s", resp.Code, resp.Body.String())
	}
	assertErrorCode(t, resp.Body.String(), privacyModeUnsatisfied)

	// Privacy-class envelope with marker passes privacy_mode gate into relay-blind validation.
	resp = postChat(t, h, key, `{"version":"relay-blind-request-v1","mode":"required"}`, map[string]string{privacyClassHeader: privacyClassV1})
	if strings.Contains(resp.Body.String(), privacyModeUnsatisfied) {
		t.Fatalf("privacy-class envelope should pass privacy_mode gate: status=%d body=%s", resp.Code, resp.Body.String())
	}
}

func TestPlainSpec041RetiredWhenPrivacyClassEnabled(t *testing.T) {
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(c *config.Config) {
		c.Features.RelayBlindRequests.Enabled = true
		c.Features.PrivacyClass.Enabled = true
	})
	key := createAccountAndKey(t, store, cfg, "acct-retire-plain-41")

	// Plain SPEC-041 reservation without X-MacProvider-Privacy-Class is refused.
	req := httptest.NewRequest(http.MethodPost, "/v1/relay-blind/route-reservations", strings.NewReader(`{
		"endpoint_family":"chat_completions",
		"model":"model-a",
		"stream":false,
		"max_output_tokens":16,
		"input_token_upper_bound":8,
		"encrypted_request_bytes":256
	}`))
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), privacyClassDowngrade) {
		t.Fatalf("plain SPEC-041 reservation should be retired: status=%d body=%s", rec.Code, rec.Body.String())
	}

	// Plain SPEC-041 chat envelope without X-MacProvider-Privacy-Class is refused.
	resp := postChat(t, h, key, `{"version":"relay-blind-request-v1","mode":"required"}`, nil)
	if resp.Code != http.StatusBadRequest {
		t.Fatalf("plain SPEC-041 chat envelope should be retired: status=%d body=%s", resp.Code, resp.Body.String())
	}
	assertErrorCode(t, resp.Body.String(), privacyModeUnsatisfied)
}
