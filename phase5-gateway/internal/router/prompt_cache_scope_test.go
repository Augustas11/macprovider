package router

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/augstar/macprovider-gateway/internal/config"
)

// TestAutoPrefixCacheKeyIsolatedPerCredentialAndEndUser pins that provider
// prompt-cache keys never cross API keys of one account, nor end users an
// app names in the OpenAI "user" field. A shared key would let one caller
// read cached-token counts or timing to test guesses about another caller's
// prompt that starts with the same system prompt.
func TestAutoPrefixCacheKeyIsolatedPerCredentialAndEndUser(t *testing.T) {
	var captured []string
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		captured = append(captured, r.Header.Get("X-MacProvider-Internal-Conv-Cache"))
		return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, `{"id":"chatcmpl_1","object":"chat.completion","usage":{"prompt_tokens":3,"completion_tokens":4,"total_tokens":7},"choices":[{"index":0,"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]}`), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Coordinator.OperatorURL = "http://operator.test"
		cfg.Features.ResponsesAPIEnabled = true
	}, WithHTTPClient(client))
	const account = "acct_prompt_cache_scope"
	keyA := createAccountAndKey(t, store, cfg, account)
	keyB, _ := issueKey(t, store, cfg, account)

	send := func(key, path, body string) string {
		t.Helper()
		before := len(captured)
		req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+key)
		req.Header.Set("Content-Type", "application/json")
		resp := httptest.NewRecorder()
		h.ServeHTTP(resp, req)
		if resp.Code != http.StatusOK {
			t.Fatalf("%s status=%d body=%s", path, resp.Code, resp.Body.String())
		}
		if len(captured) != before+1 || captured[before] == "" {
			t.Fatalf("%s: want one upstream request carrying a cache key, got %q", path, captured[before:])
		}
		return captured[before]
	}
	chat := func(extra, question string) string {
		return `{"model":"llama","max_tokens":20` + extra + `,"messages":[{"role":"system","content":"shared app prompt"},{"role":"user","content":"` + question + `"}]}`
	}
	responses := func(extra string) string {
		return `{"model":"llama","max_output_tokens":20,"store":false` + extra + `,"instructions":"shared app prompt","input":"q"}`
	}

	a1 := send(keyA, "/v1/chat/completions", chat("", "victim question"))
	a2 := send(keyA, "/v1/chat/completions", chat("", "another question"))
	b1 := send(keyB, "/v1/chat/completions", chat("", "victim question"))
	if a1 != a2 {
		t.Fatalf("same key and scaffold must keep one cache key: %q vs %q", a1, a2)
	}
	if a1 == b1 {
		t.Fatalf("two API keys of one account must not share a cache key: %q", a1)
	}
	// The same partition value on two keys still stays apart.
	if send(keyA, "/v1/chat/completions", chat(`,"prompt_cache_key":"p"`, "q")) ==
		send(keyB, "/v1/chat/completions", chat(`,"prompt_cache_key":"p"`, "q")) {
		t.Fatal("prompt_cache_key must not join two API keys into one cache key")
	}

	// End users named in "user" on one key stay apart; a named user
	// repeats its own key; an unnamed request keeps the shared key.
	u1 := send(keyA, "/v1/chat/completions", chat(`,"user":"end-user-1"`, "q"))
	u1again := send(keyA, "/v1/chat/completions", chat(`,"user":"end-user-1"`, "other"))
	u2 := send(keyA, "/v1/chat/completions", chat(`,"user":"end-user-2"`, "q"))
	if u1 != u1again {
		t.Fatalf("same end user must keep one cache key: %q vs %q", u1, u1again)
	}
	if u1 == u2 || u1 == a1 || u2 == a1 {
		t.Fatalf("end users must not share cache keys: user1=%q user2=%q none=%q", u1, u2, a1)
	}
	// "user" and prompt_cache_key with the same value are different partitions.
	if send(keyA, "/v1/chat/completions", chat(`,"prompt_cache_key":"end-user-1"`, "q")) == u1 {
		t.Fatal("user and prompt_cache_key with equal values must not collide")
	}
	// Non-string and oversized values are ignored, not rejected.
	if send(keyA, "/v1/chat/completions", chat(`,"user":42`, "q")) != a1 {
		t.Fatal("non-string user must keep the unpartitioned key")
	}
	if send(keyA, "/v1/chat/completions", chat(`,"user":"`+strings.Repeat("u", maxPromptCacheKeyBytes+1)+`"`, "q")) != a1 {
		t.Fatal("oversized user must keep the unpartitioned key")
	}

	// The Responses API carries "user" through the translated chat body.
	r1 := send(keyA, "/v1/responses", responses(`,"user":"end-user-1"`))
	r2 := send(keyA, "/v1/responses", responses(`,"user":"end-user-2"`))
	rb := send(keyB, "/v1/responses", responses(`,"user":"end-user-1"`))
	if r1 == r2 || r1 == rb {
		t.Fatalf("Responses cache keys must split by end user and key: %q %q %q", r1, r2, rb)
	}
}

// TestIdlessReplayIsolatedPerAPIKey pins that the id-less duplicate replay
// never hands one API key the stored answer of another key of the same
// account, while a retry from the same key still replays.
func TestIdlessReplayIsolatedPerAPIKey(t *testing.T) {
	upstream := 0
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		upstream++
		return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, `{"id":"chatcmpl_1","object":"chat.completion","usage":{"prompt_tokens":3,"completion_tokens":4,"total_tokens":7},"choices":[{"index":0,"message":{"role":"assistant","content":"private answer"},"finish_reason":"stop"}]}`), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Coordinator.OperatorURL = "http://operator.test"
	}, WithHTTPClient(client))
	const account = "acct_idless_scope"
	keyA := createAccountAndKey(t, store, cfg, account)
	keyB, _ := issueKey(t, store, cfg, account)
	const body = `{"model":"llama","max_tokens":20,"messages":[{"role":"user","content":"same question"}]}`
	send := func(key string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+key)
		req.Header.Set("Content-Type", "application/json")
		resp := httptest.NewRecorder()
		h.ServeHTTP(resp, req)
		if resp.Code != http.StatusOK {
			t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
		}
		return resp
	}
	send(keyA)
	if retry := send(keyA); retry.Header().Get(idlessDedupeHeader) != idlessDedupeHeaderValue || upstream != 1 {
		t.Fatalf("same-key retry must replay: dedupe=%q upstream=%d", retry.Header().Get(idlessDedupeHeader), upstream)
	}
	if other := send(keyB); other.Header().Get(idlessDedupeHeader) != "" || upstream != 2 {
		t.Fatalf("another key of the account must not get the stored answer: dedupe=%q upstream=%d", other.Header().Get(idlessDedupeHeader), upstream)
	}
}
