package router

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/auth"
	"github.com/augstar/macprovider-gateway/internal/config"
	"github.com/augstar/macprovider-gateway/internal/settlement/journal"
	"github.com/augstar/macprovider-gateway/internal/storage"
	"github.com/augstar/macprovider-gateway/internal/storage/sqlite"
)

func testRouterBackendConfig(coordinatorURL, upstreamURL string) func(*config.Config) {
	return func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = coordinatorURL
		cfg.Coordinator.OperatorURL = coordinatorURL
		cfg.Settlement.JournalRecoveryGraceSeconds = 10
		cfg.Features.AnthropicMessagesEnabled = true
		cfg.Features.ResponsesAPIEnabled = true
		cfg.RouterBackend = config.RouterBackendConfig{
			Enabled:                 true,
			BaseURL:                 upstreamURL,
			APIKey:                  "router-secret-key",
			TimeoutSeconds:          10,
			MaxConcurrency:          4,
			PerModelConcurrency:     2,
			CacheKeySecret:          "router-cache-secret",
			BreakerFailureThreshold: 2,
			BreakerCooldownSeconds:  30,
			Models: []config.RouterBackendModelConfig{
				{
					ID:              "deepseek/deepseek-v4.1-flash-uncensored",
					UpstreamID:      "deepseek/deepseek-v4.1-flash-uncensored",
					OwnedBy:         "deepseek",
					MaxOutputTokens: 2048,
					ContextWindow:   131072,
					Reasoning:       true,
					Tools:           true,
					ResponseFormat:  true,
				},
			},
		}
	}
}

func TestRouterBackendModelsMergeAndStatusCoordinatorOnly(t *testing.T) {
	coordSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/models":
			writeJSON(w, http.StatusOK, map[string]any{
				"object": "list",
				"data": []any{
					map[string]any{"id": "qwen/qwen3-8b", "object": "model", "owned_by": "macprovider"},
				},
			})
		case "/internal/routing":
			writeJSON(w, http.StatusOK, map[string]any{"sticky": map[string]any{"enabled": false, "ttl_seconds": 1800}})
		case "/poolz":
			writeJSON(w, http.StatusOK, map[string]any{"pool": []any{}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer coordSrv.Close()

	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, testRouterBackendConfig(coordSrv.URL, "http://127.0.0.1:1"))
	key := createAccountAndKey(t, store, cfg, "acct-models")

	req := httptest.NewRequest(http.MethodGet, "/v1/models", nil)
	req.Header.Set("Authorization", "Bearer "+key)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("/v1/models status=%d body=%s", rec.Code, rec.Body.String())
	}
	var modelsBody map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &modelsBody); err != nil {
		t.Fatal(err)
	}
	data, _ := modelsBody["data"].([]any)
	if len(data) != 2 {
		t.Fatalf("expected 2 merged models, got %d (%s)", len(data), rec.Body.String())
	}
	var foundRouted bool
	for _, item := range data {
		m, _ := item.(map[string]any)
		if m["id"] == "deepseek/deepseek-v4.1-flash-uncensored" && m["routed"] == true {
			foundRouted = true
			if maxOut, _ := m["max_output_tokens"].(float64); int64(maxOut) != 2048 {
				t.Fatalf("routed max_output_tokens=%v, want 2048", m["max_output_tokens"])
			}
		}
	}
	if !foundRouted {
		t.Fatalf("routed model missing from /v1/models: %s", rec.Body.String())
	}
	disc, _ := modelsBody["tier1_disclosure"].(map[string]any)
	if rb, _ := disc["routed_backend"].(map[string]any); rb == nil || rb["plaintext_to_router"] != true || rb["receipts"] != "none" {
		t.Fatalf("missing routed_backend disclosure: %v", disc["routed_backend"])
	}

	// /v1/status stays coordinator-only (does not list router-only models).
	stReq := httptest.NewRequest(http.MethodGet, "/v1/status", nil)
	stRec := httptest.NewRecorder()
	h.ServeHTTP(stRec, stReq)
	if stRec.Code != http.StatusOK {
		t.Fatalf("/v1/status status=%d body=%s", stRec.Code, stRec.Body.String())
	}
	if strings.Contains(stRec.Body.String(), "deepseek-v4.1-flash-uncensored") {
		t.Fatalf("/v1/status must stay coordinator-only: %s", stRec.Body.String())
	}
}

func TestRouterBackendRefusalsAndFailClosedBilling(t *testing.T) {
	var upstreamHits atomic.Int32
	upstreamSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamHits.Add(1)
		http.Error(w, "should not be called", http.StatusInternalServerError)
	}))
	defer upstreamSrv.Close()

	var admitStatus atomic.Int32
	var admitCode atomic.Value
	admitStatus.Store(http.StatusNotFound)
	admitCode.Store("not_found")

	coordSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/internal/routed-billing/admit":
			st := int(admitStatus.Load())
			code, _ := admitCode.Load().(string)
			writeJSON(w, st, map[string]any{"error": map[string]string{"type": "error", "code": code, "message": code}})
		default:
			writeJSON(w, http.StatusOK, map[string]any{})
		}
	}))
	defer coordSrv.Close()

	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(c *config.Config) {
		testRouterBackendConfig(coordSrv.URL, upstreamSrv.URL)(c)
		c.Auth.WholesaleAccountIDs = []string{"acct-wholesale"}
	})
	normalKey := createAccountAndKey(t, store, cfg, "acct-normal")
	wholesaleKey := createAccountAndKey(t, store, cfg, "acct-wholesale")
	demoMgr := auth.NewDemoManager(cfg.Auth.Demo.SigningSecret)
	demoTok, _, err := demoMgr.Issue("192.0.2.10", fixedNow(), time.Hour)
	if err != nil {
		t.Fatal(err)
	}

	routedReq := func(path, bearer, demo, privacy string) *httptest.ResponseRecorder {
		var body []byte
		if path == "/v1/messages" {
			body = []byte(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","max_tokens":32,"messages":[{"role":"user","content":"hi"}]}`)
		} else if path == "/v1/responses" {
			body = []byte(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","input":"hi"}`)
		} else {
			body = []byte(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
		}
		req := httptest.NewRequest(http.MethodPost, path, bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		if demo != "" {
			req.Header.Set("X-Demo-Token", demo)
			req.RemoteAddr = "192.0.2.10:1234"
		}
		if privacy != "" {
			req.Header.Set("X-MacProvider-Privacy-Mode", privacy)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}

	if rec := routedReq("/v1/chat/completions", "", demoTok, ""); rec.Code != http.StatusForbidden {
		t.Fatalf("demo expected 403, got %d %s", rec.Code, rec.Body.String())
	}
	assertErrorCode(t, routedReq("/v1/chat/completions", "", demoTok, "").Body.String(), "routed_model_demo_forbidden")

	if rec := routedReq("/v1/chat/completions", wholesaleKey, "", ""); rec.Code != http.StatusForbidden {
		t.Fatalf("wholesale expected 403, got %d %s", rec.Code, rec.Body.String())
	}
	assertErrorCode(t, routedReq("/v1/chat/completions", wholesaleKey, "", "").Body.String(), "routed_model_billing_unsupported")

	if rec := routedReq("/v1/messages", normalKey, "", ""); rec.Code != http.StatusBadRequest {
		t.Fatalf("/v1/messages expected 400, got %d %s", rec.Code, rec.Body.String())
	}
	assertErrorCode(t, routedReq("/v1/messages", normalKey, "", "").Body.String(), "routed_model_endpoint_unsupported")

	if rec := routedReq("/v1/responses", normalKey, "", ""); rec.Code != http.StatusBadRequest {
		t.Fatalf("/v1/responses expected 400, got %d %s", rec.Code, rec.Body.String())
	}

	// Coordinator 404 on admit -> fail closed 503 routed_billing_unavailable.
	rec404 := routedReq("/v1/chat/completions", normalKey, "", "")
	if rec404.Code != http.StatusServiceUnavailable {
		t.Fatalf("admit 404 expected 503, got %d %s", rec404.Code, rec404.Body.String())
	}
	assertErrorCode(t, rec404.Body.String(), "routed_billing_unavailable")

	// Coordinator 402 -> pass through insufficient_balance.
	admitStatus.Store(http.StatusPaymentRequired)
	admitCode.Store("insufficient_balance")
	rec402 := routedReq("/v1/chat/completions", normalKey, "", "")
	if rec402.Code != http.StatusPaymentRequired {
		t.Fatalf("admit 402 expected 402, got %d %s", rec402.Code, rec402.Body.String())
	}
	assertErrorCode(t, rec402.Body.String(), "insufficient_balance")

	if upstreamHits.Load() != 0 {
		t.Fatalf("upstreamHits=%d, expected 0 on refused requests", upstreamHits.Load())
	}
}

func TestRouterBackendNonStreamingAllowlistScrubbingAndCacheKeyIsolation(t *testing.T) {
	var seenHeaders []http.Header
	var seenBodies []map[string]any
	var closedReq routedBillingCloseRequest

	upstreamSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		bodyBytes, _ := io.ReadAll(r.Body)
		var parsed map[string]any
		_ = json.Unmarshal(bodyBytes, &parsed)
		seenHeaders = append(seenHeaders, r.Header.Clone())
		seenBodies = append(seenBodies, parsed)

		w.Header().Set("X-Supplier-Host", "secret-node-12")
		writeJSON(w, http.StatusOK, map[string]any{
			"id":                 "chatcmpl-upstream-1",
			"object":             "chat.completion",
			"model":              "internal-vendor-alias",
			"x_internal_routing": "secret",
			"choices": []any{
				map[string]any{
					"index": 0,
					"message": map[string]any{
						"role":            "assistant",
						"content":         "hello routed",
						"internal_metric": 42,
					},
					"finish_reason": "stop",
				},
			},
			"usage": map[string]any{
				"prompt_tokens":        120,
				"cached_prompt_tokens": 99,
				"completion_tokens":    30,
				"total_tokens":         150,
				"prompt_tokens_details": map[string]any{
					"cached_tokens": 99,
				},
			},
		})
	}))
	defer upstreamSrv.Close()

	coordSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/internal/routed-billing/admit":
			writeJSON(w, http.StatusOK, routedBillingAdmitResponse{
				HoldID: "rh_test_1", AccountID: "acct-scrub", RequestID: "r1",
				Model: "deepseek/deepseek-v4.1-flash-uncensored", NormalizedModel: "deepseek/deepseek-v4.1-flash-uncensored",
				Funding: "prepaid", Day: "2026-12-06", BoundCredits: 500,
			})
		case "/internal/routed-billing/close":
			_ = json.NewDecoder(r.Body).Decode(&closedReq)
			writeJSON(w, http.StatusOK, map[string]any{"gross_credits": 25})
		default:
			writeJSON(w, http.StatusOK, map[string]any{})
		}
	}))
	defer coordSrv.Close()

	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, testRouterBackendConfig(coordSrv.URL, upstreamSrv.URL))
	if err := store.CreateAccount(context.Background(), storage.Account{
		AccountID:        "acct-scrub",
		Status:           "active",
		QuotaClass:       "default",
		ConcurrencyClass: "default",
		CreatedAt:        fixedNow(),
	}); err != nil {
		t.Fatal(err)
	}
	key1, _ := issueKey(t, store, cfg, "acct-scrub")
	key2, _ := issueKey(t, store, cfg, "acct-scrub")

	callWith := func(apiKey string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{
			"model":"deepseek/deepseek-v4.1-flash-uncensored",
			"max_tokens":999999,
			"user":"alice-end-user",
			"prompt_cache_key":"buyer-supplied-tag",
			"messages":[{"role":"user","content":"hello","extra_msg_key":"strip-me"}]
		}`))
		req.Header.Set("Authorization", "Bearer "+apiKey)
		req.Header.Set("X-Secret-Client-Header", "do-not-forward")
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}

	rec1 := callWith(key1)
	if rec1.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", rec1.Code, rec1.Body.String())
	}
	if rec1.Header().Get("X-Supplier-Host") != "" {
		t.Fatalf("leaked upstream header: %q", rec1.Header().Get("X-Supplier-Host"))
	}
	var out map[string]any
	if err := json.Unmarshal(rec1.Body.Bytes(), &out); err != nil {
		t.Fatal(err)
	}
	if out["model"] != "deepseek/deepseek-v4.1-flash-uncensored" {
		t.Fatalf("model=%v, want canonical requested model", out["model"])
	}
	if _, leaked := out["x_internal_routing"]; leaked {
		t.Fatal("non-allowlisted top-level field survived")
	}
	usage, _ := out["usage"].(map[string]any)
	if _, leaked := usage["cached_prompt_tokens"]; leaked {
		t.Fatal("cached_prompt_tokens leaked in usage")
	}
	details, _ := usage["prompt_tokens_details"].(map[string]any)
	if cached, _ := details["cached_tokens"].(float64); cached != 0 {
		t.Fatalf("cached_tokens=%v, want 0", details["cached_tokens"])
	}
	if closedReq.PromptTokens != 120 || closedReq.CompletionTokens != 30 || closedReq.SettleReason != "completed" {
		t.Fatalf("unexpected close request: %+v", closedReq)
	}

	// Second API key on same account gets a distinct opaque prompt_cache_key.
	rec2 := callWith(key2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("second call failed: %d %s", rec2.Code, rec2.Body.String())
	}
	if len(seenBodies) != 2 {
		t.Fatalf("expected 2 upstream requests, got %d", len(seenBodies))
	}
	b1, b2 := seenBodies[0], seenBodies[1]
	if _, hasUser := b1["user"]; hasUser {
		t.Fatal("user leaked upstream")
	}
	if b1["store"] != false {
		t.Fatalf("store=%v want false", b1["store"])
	}
	if maxTok, _ := b1["max_completion_tokens"].(float64); int64(maxTok) != 2048 {
		t.Fatalf("max_completion_tokens=%v want clamped 2048", b1["max_completion_tokens"])
	}
	if b1["prompt_cache_key"] == b2["prompt_cache_key"] || b1["prompt_cache_key"] == "buyer-supplied-tag" {
		t.Fatalf("cache keys not isolated: k1=%v k2=%v", b1["prompt_cache_key"], b2["prompt_cache_key"])
	}
	if seenHeaders[0].Get("X-Secret-Client-Header") != "" {
		t.Fatal("client header forwarded upstream")
	}
}

func TestRouterBackendStreamingSSEZeroRetriesNoRedirectAndCrashRecovery(t *testing.T) {
	var mode atomic.Value
	mode.Store("sse")
	var upstreamHits atomic.Int32
	var closedCh = make(chan routedBillingCloseRequest, 10)

	upstreamSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamHits.Add(1)
		switch mode.Load().(string) {
		case "redirect":
			http.Redirect(w, r, "/other", http.StatusFound)
		case "fail500":
			http.Error(w, "upstream down", http.StatusInternalServerError)
		case "sse":
			w.Header().Set("Content-Type", "text/event-stream")
			w.Header().Set("X-Upstream-Secret", "drop-me")
			_, _ = io.WriteString(w, "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"internal-model\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hi\"}}]}\n\n")
			_, _ = io.WriteString(w, "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"internal-model\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15,\"prompt_tokens_details\":{\"cached_tokens\":8}}}\n\n")
			_, _ = io.WriteString(w, "data: [DONE]\n\n")
		}
	}))
	defer upstreamSrv.Close()

	coordSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/internal/routed-billing/admit":
			writeJSON(w, http.StatusOK, routedBillingAdmitResponse{
				HoldID: "rh_stream_1", AccountID: "acct-sse", RequestID: "r-sse",
				Model: "deepseek/deepseek-v4.1-flash-uncensored", NormalizedModel: "deepseek/deepseek-v4.1-flash-uncensored",
				Funding: "prepaid", Day: "2026-12-06", BoundCredits: 300,
			})
		case "/internal/routed-billing/close":
			var req routedBillingCloseRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			closedCh <- req
			writeJSON(w, http.StatusOK, map[string]any{"gross_credits": 15})
		default:
			writeJSON(w, http.StatusOK, map[string]any{})
		}
	}))
	defer coordSrv.Close()

	jDir := t.TempDir()
	jnl, err := journal.Open(journal.Options{Dir: jDir, Fsync: true})
	if err != nil {
		t.Fatal(err)
	}
	defer jnl.Close()

	cfg := config.Default()
	cfg.Features.RelayBlindRequests.Enabled = false
	cfg.Features.PrivacyClass.Enabled = false
	cfg.Auth.KeyHashSecret = "test-key-hash-secret"
	cfg.Auth.Demo.SigningSecret = "test-demo-secret"
	cfg.Coordinator.OperatorKey = "operator-key"
	cfg.Coordinator.ServiceToken = "service-token"
	testRouterBackendConfig(coordSrv.URL, upstreamSrv.URL)(&cfg)
	cfg.Storage.DBPath = t.TempDir() + "/gw.db"
	store, err := sqlite.Open(context.Background(), cfg.Storage.DBPath)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	srv := New(cfg, store, fakeOAuth{}, WithNow(fixedNow), WithSettlementJournal(jnl))
	h := srv.Handler()
	key := createAccountAndKey(t, store, cfg, "acct-sse")

	// 1. Streaming SSE succeeds, strips headers & cached_tokens, closes with usage.
	req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{
		"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":true,"messages":[{"role":"user","content":"hi"}]
	}`))
	req.Header.Set("Authorization", "Bearer "+key)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("SSE status=%d body=%s", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("X-Upstream-Secret") != "" {
		t.Fatal("SSE leaked upstream header")
	}
	if strings.Contains(rec.Body.String(), `"cached_tokens":8`) || !strings.Contains(rec.Body.String(), `"cached_tokens":0`) {
		t.Fatalf("SSE failed to scrub cached_tokens: %s", rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), `"model":"deepseek/deepseek-v4.1-flash-uncensored"`) {
		t.Fatalf("SSE failed to restore canonical model: %s", rec.Body.String())
	}
	select {
	case c := <-closedCh:
		if c.PromptTokens != 10 || c.CompletionTokens != 5 || c.SettleReason != "completed" {
			t.Fatalf("unexpected SSE close: %+v", c)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for SSE close")
	}

	// 2. Redirect is never followed.
	upstreamHits.Store(0)
	mode.Store("redirect")
	reqRedir := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{
		"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]
	}`))
	reqRedir.Header.Set("Authorization", "Bearer "+key)
	recRedir := httptest.NewRecorder()
	h.ServeHTTP(recRedir, reqRedir)
	if recRedir.Code != http.StatusBadGateway || upstreamHits.Load() != 1 {
		t.Fatalf("redirect expected 502 with 1 upstream hit, got status=%d hits=%d", recRedir.Code, upstreamHits.Load())
	}
	<-closedCh

	// 3. Zero retries on 500 and breaker opens after 2 failures.
	mode.Store("fail500")
	req500 := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{
		"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]
	}`))
	req500.Header.Set("Authorization", "Bearer "+key)
	rec500 := httptest.NewRecorder()
	h.ServeHTTP(rec500, req500)
	if rec500.Code != http.StatusBadGateway {
		t.Fatalf("expected 502 on upstream 500, got %d", rec500.Code)
	}
	<-closedCh
	// Redirect was failure #1, fail500 was failure #2 -> breaker now open, next call hits 0 upstream!
	hitsBefore := upstreamHits.Load()
	reqBreaker := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{
		"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]
	}`))
	reqBreaker.Header.Set("Authorization", "Bearer "+key)
	recBreaker := httptest.NewRecorder()
	h.ServeHTTP(recBreaker, reqBreaker)
	if recBreaker.Code != http.StatusServiceUnavailable || upstreamHits.Load() != hitsBefore {
		t.Fatalf("breaker expected 503 with 0 new hits, got status=%d hits %d->%d", recBreaker.Code, hitsBefore, upstreamHits.Load())
	}

	// 4. Write-ahead journal crash recovery closes unsealed routed_dispatch at bound.
	if err := jnl.WriteEffect(journal.Record{
		Version:            journal.RecordVersion,
		Kind:               journal.KindEffect,
		AccountID:          "acct-sse",
		RequestID:          "req-crash-1",
		Effect:             journal.EffectRoutedDispatch,
		WrittenAtUnixMS:    fixedNow().Add(-time.Minute).UnixMilli(),
		RoutedHoldID:       "rh_crashed_1",
		RoutedBoundCredits: 900,
		RoutedModel:        "deepseek/deepseek-v4.1-flash-uncensored",
	}); err != nil {
		t.Fatal(err)
	}
	sum, err := srv.RecoverSettlementJournal(context.Background(), 10)
	if err != nil || sum.Settled != 1 {
		t.Fatalf("RecoverSettlementJournal sum=%+v err=%v", sum, err)
	}
	select {
	case c := <-closedCh:
		if c.HoldID != "rh_crashed_1" || !c.UseBound || c.SettleReason != "crash_recovery" {
			t.Fatalf("unexpected crash recovery close: %+v", c)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for crash recovery close")
	}
}
