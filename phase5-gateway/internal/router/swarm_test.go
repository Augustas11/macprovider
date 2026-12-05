package router

import (
	"encoding/json"
	"net/http"
	"strings"
	"sync"
	"testing"

	"github.com/augstar/macprovider-gateway/internal/config"
)

func TestSwarmHeaderValidationAndIdlessDedupeSeparation(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		return responseWithBody(http.StatusOK, http.Header{
			"Content-Type":           {"application/json"},
			"X-MacProvider-Provider": {"prov-1"},
		}, `{"id":"chatcmpl_1","usage":{"prompt_tokens":10,"cached_prompt_tokens":0,"completion_tokens":5,"total_tokens":15},"choices":[{"message":{"content":"ok"}}]}`), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_validation")

	body := `{"model":"llama","max_tokens":20,"messages":[{"role":"user","content":"hi"}]}`

	// Invalid swarm ID rejected with 400.
	resp := postChat(t, h, key, body, map[string]string{
		swarmIDHeader: "bad swarm/id!",
	})
	if resp.Code != http.StatusBadRequest {
		t.Fatalf("invalid swarm id: status=%d want 400 body=%s", resp.Code, resp.Body.String())
	}

	// Overlong swarm ID rejected with 400.
	resp = postChat(t, h, key, body, map[string]string{
		swarmIDHeader: strings.Repeat("a", maxSwarmTagLen+1),
	})
	if resp.Code != http.StatusBadRequest {
		t.Fatalf("overlong swarm id: status=%d want 400 body=%s", resp.Code, resp.Body.String())
	}

	// Seat ID without Swarm ID rejected with 400.
	resp = postChat(t, h, key, body, map[string]string{
		seatIDHeader: "worker-1",
	})
	if resp.Code != http.StatusBadRequest {
		t.Fatalf("seat without swarm: status=%d want 400 body=%s", resp.Code, resp.Body.String())
	}

	// Two seats sending the exact same prompt body must produce distinct
	// idless-dedupe fingerprints so concurrent Legion/Panel seats never collide.
	raw := []byte(body)
	fp1 := swarmIdlessRequestFingerprint(idlessDedupeEntrypointChat, "acct", "", "", "", "", "", "", "swarm-1", "seat-1", raw)
	fp2 := swarmIdlessRequestFingerprint(idlessDedupeEntrypointChat, "acct", "", "", "", "", "", "", "swarm-1", "seat-2", raw)
	fpNone := idlessRequestFingerprint(idlessDedupeEntrypointChat, "acct", "", "", "", "", "", raw)
	if fp1 == fp2 {
		t.Fatalf("different seats in same swarm collided on idless fingerprint: %s", fp1)
	}
	if fp1 == fpNone {
		t.Fatalf("swarm request collided with non-swarm fingerprint: %s", fp1)
	}
}

func TestSwarmAffinityHeaderForwardingAndUsageRollup(t *testing.T) {
	var (
		mu             sync.Mutex
		seenSwarmKeys  []string
		failNext       bool
		requestCounter int
	)
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Path != "/v1/chat/completions" {
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
		mu.Lock()
		seenSwarmKeys = append(seenSwarmKeys, r.Header.Get(internalSwarmHeader))
		shouldFail := failNext
		requestCounter++
		idx := requestCounter
		mu.Unlock()
		if shouldFail {
			return responseWithBody(http.StatusServiceUnavailable, markedNoProviderHeaders(), noProviderBody()), nil
		}
		cached := 0
		if idx == 2 {
			cached = 80
		}
		hdr := http.Header{
			"Content-Type":           {"application/json"},
			"X-MacProvider-Provider": {"prov-studio-1"},
			"X-MacProvider-Receipt":  {"rcpt_" + string(rune('0'+idx))},
		}
		body := `{"id":"chatcmpl_swarm","usage":{"prompt_tokens":100,"cached_prompt_tokens":` + itoa(cached) + `,"completion_tokens":25,"total_tokens":125},"choices":[{"message":{"content":"ok"}}]}`
		return responseWithBody(http.StatusOK, hdr, body), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	keyA := createAccountAndKey(t, store, cfg, "acct_swarm_a")
	keyB := createAccountAndKey(t, store, cfg, "acct_swarm_b")

	chatBody := `{"model":"llama","max_tokens":50,"messages":[{"role":"user","content":"analyze repo"}]}`

	// Seat 1 (lead) and Seat 2 (worker-1) on acct A share the same swarm ID.
	resp1 := postChat(t, h, keyA, chatBody, map[string]string{
		swarmIDHeader: "swarm-alpha",
		seatIDHeader:  "lead",
	})
	if resp1.Code != http.StatusOK {
		t.Fatalf("seat 1 status=%d body=%s", resp1.Code, resp1.Body.String())
	}
	resp2 := postChat(t, h, keyA, chatBody, map[string]string{
		swarmIDHeader: "swarm-alpha",
		seatIDHeader:  "worker-1",
	})
	if resp2.Code != http.StatusOK {
		t.Fatalf("seat 2 status=%d body=%s", resp2.Code, resp2.Body.String())
	}

	// Account B using the same swarm ID must get a distinct HMAC affinity key.
	respB := postChat(t, h, keyB, chatBody, map[string]string{
		swarmIDHeader: "swarm-alpha",
		seatIDHeader:  "lead",
	})
	if respB.Code != http.StatusOK {
		t.Fatalf("acct B status=%d body=%s", respB.Code, respB.Body.String())
	}

	mu.Lock()
	keys := append([]string(nil), seenSwarmKeys...)
	mu.Unlock()
	if len(keys) != 3 {
		t.Fatalf("expected 3 coordinator calls, got %d", len(keys))
	}
	if !strings.HasPrefix(keys[0], "swarm:") || keys[0] != keys[1] {
		t.Fatalf("expected seats 1 and 2 of same account+swarm to share swarm:* affinity key, got %q vs %q", keys[0], keys[1])
	}
	if keys[2] == keys[0] || !strings.HasPrefix(keys[2], "swarm:") {
		t.Fatalf("expected account B to receive a distinct swarm:* affinity key, got %q vs %q", keys[2], keys[0])
	}

	// GET /v1/swarms/swarm-alpha/usage for account A returns complete rollup.
	usageResp := assertStatus(t, h, http.MethodGet, "/v1/swarms/swarm-alpha/usage", keyA, "", "1.2.3.4", http.StatusOK)
	var rollup struct {
		SwarmID              string  `json:"swarm_id"`
		AccountID            string  `json:"account_id"`
		Requests             int64   `json:"requests"`
		SeatCount            int     `json:"seat_count"`
		PromptTokens         int64   `json:"prompt_tokens"`
		UncachedPromptTokens int64   `json:"uncached_prompt_tokens"`
		CachedPromptTokens   int64   `json:"cached_prompt_tokens"`
		CompletionTokens     int64   `json:"completion_tokens"`
		TotalTokens          int64   `json:"total_tokens"`
		CompleteTotalTokens  *int64  `json:"complete_total_tokens"`
		CacheHitRatio        float64 `json:"cache_hit_ratio"`
		UsageComplete        bool    `json:"usage_complete"`
		Seats                []struct {
			SeatID              string `json:"seat_id"`
			CachedPromptTokens  int64  `json:"cached_prompt_tokens"`
			UsageComplete       bool   `json:"usage_complete"`
			CompleteTotalTokens *int64 `json:"complete_total_tokens"`
		} `json:"seats"`
	}
	if err := json.Unmarshal(usageResp.Body.Bytes(), &rollup); err != nil {
		t.Fatalf("decode swarm usage: %v body=%s", err, usageResp.Body.String())
	}
	if !rollup.UsageComplete || rollup.CompleteTotalTokens == nil || *rollup.CompleteTotalTokens != 250 {
		t.Fatalf("expected complete rollup with total 250, got %+v", rollup)
	}
	if rollup.SeatCount != 2 || rollup.CachedPromptTokens != 80 || rollup.UncachedPromptTokens != 120 {
		t.Fatalf("unexpected token breakdown: %+v", rollup)
	}

	// Now simulate a failed turn on seat worker-2: rollup must fail closed.
	mu.Lock()
	failNext = true
	mu.Unlock()
	respFail := postChat(t, h, keyA, chatBody, map[string]string{
		swarmIDHeader: "swarm-alpha",
		seatIDHeader:  "worker-2",
	})
	if respFail.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 for failed seat, got %d", respFail.Code)
	}

	partialResp := assertStatus(t, h, http.MethodGet, "/v1/swarms/swarm-alpha/usage", keyA, "", "1.2.3.4", http.StatusOK)
	var partial struct {
		Requests            int64  `json:"requests"`
		CompletedRequests   int64  `json:"completed_requests"`
		FailedRequests      int64  `json:"failed_requests"`
		CompleteTotalTokens *int64 `json:"complete_total_tokens"`
		UsageComplete       bool   `json:"usage_complete"`
	}
	if err := json.Unmarshal(partialResp.Body.Bytes(), &partial); err != nil {
		t.Fatalf("decode partial rollup: %v", err)
	}
	if partial.UsageComplete || partial.CompleteTotalTokens != nil {
		t.Fatalf("expected fail-closed rollup (usage_complete=false, complete_total_tokens=null), got %+v", partial)
	}
	if partial.Requests != 3 || partial.CompletedRequests != 2 || partial.FailedRequests != 1 {
		t.Fatalf("unexpected partial counts: %+v", partial)
	}

	// Account B sees only its own 1 complete request, never Account A's failures.
	respBUsage := assertStatus(t, h, http.MethodGet, "/v1/swarms/swarm-alpha/usage", keyB, "", "1.2.3.4", http.StatusOK)
	var rollupB struct {
		Requests      int64 `json:"requests"`
		UsageComplete bool  `json:"usage_complete"`
	}
	if err := json.Unmarshal(respBUsage.Body.Bytes(), &rollupB); err != nil {
		t.Fatalf("decode acct B rollup: %v", err)
	}
	if rollupB.Requests != 1 || !rollupB.UsageComplete {
		t.Fatalf("expected acct B isolated to 1 complete request, got %+v", rollupB)
	}

	// Unknown swarm returns 404; bad swarm path returns 400; POST returns 405; unauthenticated returns 401.
	assertStatus(t, h, http.MethodGet, "/v1/swarms/does-not-exist/usage", keyA, "", "1.2.3.4", http.StatusNotFound)
	assertStatus(t, h, http.MethodGet, "/v1/swarms/bad!swarm/usage", keyA, "", "1.2.3.4", http.StatusBadRequest)
	assertStatus(t, h, http.MethodPost, "/v1/swarms/swarm-alpha/usage", keyA, "", "1.2.3.4", http.StatusMethodNotAllowed)
	assertStatus(t, h, http.MethodGet, "/v1/swarms/swarm-alpha/usage", "", "", "1.2.3.4", http.StatusUnauthorized)
}

func TestSwarmUsageFailsClosedWhenProviderOmitsUsage(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Path != "/v1/chat/completions" {
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
		// 200 OK with omitted usage object -> gateway_estimated settlement -> must NOT mark usage_complete=true.
		return responseWithBody(http.StatusOK, http.Header{
			"Content-Type":           {"application/json"},
			"X-MacProvider-Provider": {"prov-studio-1"},
		}, `{"id":"chatcmpl_nousage","choices":[{"message":{"content":"ok"}}]}`), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_omitted_usage")

	resp := postChat(t, h, key, `{"model":"llama","max_tokens":50,"messages":[{"role":"user","content":"hi"}]}`, map[string]string{
		swarmIDHeader: "swarm-omitted",
		seatIDHeader:  "seat-1",
	})
	if resp.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
	}

	usageResp := assertStatus(t, h, http.MethodGet, "/v1/swarms/swarm-omitted/usage", key, "", "1.2.3.4", http.StatusOK)
	var rollup struct {
		UsageComplete       bool   `json:"usage_complete"`
		CompleteTotalTokens *int64 `json:"complete_total_tokens"`
	}
	if err := json.Unmarshal(usageResp.Body.Bytes(), &rollup); err != nil {
		t.Fatalf("decode rollup: %v", err)
	}
	if rollup.UsageComplete || rollup.CompleteTotalTokens != nil {
		t.Fatalf("omitted provider usage must fail closed, got %+v", rollup)
	}
}

func itoa(n int) string {
	b, _ := json.Marshal(n)
	return string(b)
}
