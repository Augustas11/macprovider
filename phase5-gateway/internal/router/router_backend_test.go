package router

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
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

func TestRouterBackendAuditRemediationSuite(t *testing.T) {
	var upstreamMode atomic.Value
	upstreamMode.Store("normal")
	var upstreamHits atomic.Int32
	var closedMu sync.Mutex
	var closedReqs []routedBillingCloseRequest
	var seenUpBodies []map[string]any
	seenRequests := map[string]int{}

	upstreamSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamHits.Add(1)
		b, _ := io.ReadAll(r.Body)
		var decoded map[string]any
		_ = json.Unmarshal(b, &decoded)
		closedMu.Lock()
		seenUpBodies = append(seenUpBodies, decoded)
		closedMu.Unlock()

		switch upstreamMode.Load().(string) {
		case "null_err_ok":
			writeJSON(w, http.StatusOK, map[string]any{
				"id":                 "up-should-be-replaced",
				"system_fingerprint": "fp-leak",
				"error":              nil,
				"object":             "chat.completion",
				"choices": []any{
					map[string]any{
						"index": 0,
						"message": map[string]any{
							"role":    "assistant",
							"content": nil,
							"tool_calls": []any{
								map[string]any{
									"index":          0,
									"id":             "call_1",
									"type":           "function",
									"internal_trace": "secret-trace",
									"function": map[string]any{
										"name":      "lookup",
										"arguments": "{}",
										"secret":    "drop",
									},
								},
							},
						},
						"finish_reason": "tool_calls",
					},
				},
				"usage": map[string]any{"prompt_tokens": 11, "completion_tokens": 7},
			})
		case "missing_usage":
			writeJSON(w, http.StatusOK, map[string]any{
				"id":      "up-no-usage",
				"object":  "chat.completion",
				"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "hi"}, "finish_reason": "stop"}},
			})
		case "empty_choices":
			writeJSON(w, http.StatusOK, map[string]any{
				"id":      "up-empty-choices",
				"object":  "chat.completion",
				"choices": []any{},
				"usage":   map[string]any{"prompt_tokens": 5, "completion_tokens": 1},
			})
		case "neg_usage":
			writeJSON(w, http.StatusOK, map[string]any{
				"id":      "up-neg-usage",
				"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "ok"}, "finish_reason": "stop"}},
				"usage":   map[string]any{"prompt_tokens": -5, "completion_tokens": 3},
			})
		case "sse_trailing_empty_and_multiline":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, "data: {\"id\":\"u1\",\"error\":null,\"choices\":[{\"index\":0,\n")
			_, _ = io.WriteString(w, "data: \"delta\":{\"content\":\"hi\"}}],\"usage\":{\"prompt_tokens\":14,\"completion_tokens\":6}}\n\n")
			_, _ = io.WriteString(w, "data: {\"id\":\"u2\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{}}\n\n")
			_, _ = io.WriteString(w, "data: [DONE]\n\n")
		case "sse_fail_midstream":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, "data: {bad json}\n\n")
		case "upstream_402":
			writeJSON(w, http.StatusPaymentRequired, map[string]any{
				"error": map[string]any{"message": "upstream vendor account billing delinquent secret-details"},
			})
		case "upstream_400":
			writeJSON(w, http.StatusBadRequest, map[string]any{
				"error": map[string]any{"message": "internal vendor schema trace https://internal.example/x"},
			})
		default:
			writeJSON(w, http.StatusOK, map[string]any{
				"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "ok"}, "finish_reason": "stop"}},
				"usage":   map[string]any{"prompt_tokens": 8, "completion_tokens": 4},
			})
		}
	}))
	defer upstreamSrv.Close()

	var admitErrCode atomic.Value
	var admitStatus atomic.Int32
	admitStatus.Store(0)
	var poolzOverride atomic.Value
	poolzOverride.Store("empty")
	var closeStatus atomic.Int32
	closeStatus.Store(http.StatusOK)

	coordSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/poolz":
			switch poolzOverride.Load().(string) {
			case "error":
				http.Error(w, "down", http.StatusInternalServerError)
			case "coord_serves":
				writeJSON(w, http.StatusOK, map[string]any{
					"pool": []any{
						map[string]any{
							"provider_id":      "p-local-1",
							"model_id":         "deepseek/deepseek-v4.1-flash-uncensored",
							"available":        true,
							"routing_eligible": true,
							"slots_free":       1,
							"slots_total":      1,
						},
					},
				})
			default:
				writeJSON(w, http.StatusOK, map[string]any{"pool": []any{}})
			}
		case "/v1/models":
			writeJSON(w, http.StatusOK, map[string]any{"object": "list", "data": []any{}})
		case "/v1/chat/completions":
			writeJSON(w, http.StatusOK, map[string]any{
				"id": "coord-served", "object": "chat.completion", "model": "deepseek/deepseek-v4.1-flash-uncensored",
				"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "from-coordinator"}, "finish_reason": "stop"}},
				"usage":   map[string]any{"prompt_tokens": 5, "completion_tokens": 2, "total_tokens": 7},
			})
		case "/internal/routed-billing/admit":
			if st := int(admitStatus.Load()); st != 0 {
				code, _ := admitErrCode.Load().(string)
				writeJSON(w, st, map[string]any{"error": map[string]string{"type": "error", "code": code, "message": code}})
				return
			}
			var req routedBillingAdmitRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			closedMu.Lock()
			seenRequests[req.RequestID]++
			cnt := seenRequests[req.RequestID]
			closedMu.Unlock()
			if cnt > 1 {
				writeJSON(w, http.StatusConflict, map[string]any{"error": map[string]string{"type": "invalid_request_error", "code": "routed_hold_conflict", "message": "request_id already admitted"}})
				return
			}
			writeJSON(w, http.StatusOK, routedBillingAdmitResponse{
				HoldID: "rh_" + req.RequestID, AccountID: req.AccountID, RequestID: req.RequestID,
				Model: req.Model, NormalizedModel: req.Model, Funding: "prepaid", Day: "2026-12-06", BoundCredits: 1000,
			})
		case "/internal/routed-billing/close":
			var req routedBillingCloseRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			closedMu.Lock()
			closedReqs = append(closedReqs, req)
			closedMu.Unlock()
			if st := int(closeStatus.Load()); st != http.StatusOK {
				writeJSON(w, st, map[string]any{"error": map[string]string{"type": "invalid_request_error", "code": "bad", "message": "bad"}})
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"gross_credits": 10})
		default:
			writeJSON(w, http.StatusOK, map[string]any{})
		}
	}))
	defer coordSrv.Close()

	jnl, err := journal.Open(journal.Options{Dir: t.TempDir(), Fsync: true})
	if err != nil {
		t.Fatal(err)
	}
	defer jnl.Close()

	cfg := config.Default()
	cfg.Features.RelayBlindRequests.Enabled = false
	cfg.Features.PrivacyClass.Enabled = false
	cfg.Auth.KeyHashSecret = "test-key-hash-secret"
	cfg.Auth.Demo.SigningSecret = "test-demo-secret"
	cfg.Auth.WholesaleAccountIDs = []string{"acct-wholesale"}
	cfg.Coordinator.OperatorKey = "operator-key"
	cfg.Coordinator.ServiceToken = "service-token"
	cfg.Quotas.AccountConcurrency = 1
	testRouterBackendConfig(coordSrv.URL, upstreamSrv.URL)(&cfg)
	cfg.RouterBackend.BreakerFailureThreshold = 2
	cfg.RouterBackend.Models = []config.RouterBackendModelConfig{
		{
			ID:              "deepseek/deepseek-v4.1-flash-uncensored",
			UpstreamID:      "deepseek/deepseek-v4.1-flash-uncensored",
			MaxOutputTokens: 65536, // > default 32768 (M8)
			ContextWindow:   131072,
			Tools:           true,
		},
	}
	dbPath := t.TempDir() + "/gw.db"
	cfg.Storage.DBPath = dbPath
	store, err := sqlite.Open(context.Background(), dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	srv := New(cfg, store, fakeOAuth{}, WithNow(fixedNow), WithSettlementJournal(jnl))
	h := srv.Handler()
	key := createAccountAndKey(t, store, cfg, "acct-suite")
	wholesaleKey := createAccountAndKey(t, store, cfg, "acct-wholesale")
	demoMgr := auth.NewDemoManager(cfg.Auth.Demo.SigningSecret)
	demoTok, _, err := demoMgr.Issue("192.0.2.11", fixedNow(), time.Hour)
	if err != nil {
		t.Fatal(err)
	}

	postChat := func(bearer string, reqID string, headers map[string]string, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+bearer)
		if reqID != "" {
			req.Header.Set("X-Request-ID", reqID)
		}
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}

	// L2: /v1/models omits routed models for demo and wholesale, emits max_context_tokens & capabilities.vision=false for regular buyer.
	for _, tc := range []struct {
		name    string
		bearer  string
		demo    string
		wantHas bool
	}{
		{"regular", key, "", true},
		{"demo", "", demoTok, false},
		{"wholesale", wholesaleKey, "", false},
	} {
		req := httptest.NewRequest(http.MethodGet, "/v1/models", nil)
		if tc.bearer != "" {
			req.Header.Set("Authorization", "Bearer "+tc.bearer)
		} else {
			req.Header.Set("X-Demo-Token", tc.demo)
			req.RemoteAddr = "192.0.2.11:1234"
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		has := strings.Contains(rec.Body.String(), "deepseek/deepseek-v4.1-flash-uncensored")
		if has != tc.wantHas {
			t.Fatalf("/v1/models %s routed visible=%v want %v body=%s", tc.name, has, tc.wantHas, rec.Body.String())
		}
		if tc.wantHas && (!strings.Contains(rec.Body.String(), `"max_context_tokens":131072`) || !strings.Contains(rec.Body.String(), `"vision":false`)) {
			t.Fatalf("/v1/models regular missing max_context_tokens or vision:false: %s", rec.Body.String())
		}
	}

	// C1 + M1 + M8: "error":null allowed, id rewritten, system_fingerprint stripped, tool_calls allowlisted, max_output_tokens 65536 honored, replay X-Request-ID rejected with 409 and 0 second upstream hit.
	upstreamMode.Store("null_err_ok")
	reqUUID := "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
	recOK := postChat(key, reqUUID, nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
	if recOK.Code != http.StatusOK {
		t.Fatalf("null_err_ok status=%d body=%s", recOK.Code, recOK.Body.String())
	}
	if !strings.Contains(recOK.Body.String(), `"id":"chatcmpl-`+reqUUID+`"`) || strings.Contains(recOK.Body.String(), "system_fingerprint") || strings.Contains(recOK.Body.String(), "internal_trace") || strings.Contains(recOK.Body.String(), `"secret":"drop"`) {
		t.Fatalf("response sanitization/id rewrite failed: %s", recOK.Body.String())
	}
	closedMu.Lock()
	mctSent, _ := seenUpBodies[0]["max_completion_tokens"].(float64)
	closedMu.Unlock()
	if int64(mctSent) != 65536 {
		t.Fatalf("max_completion_tokens=%v, want 65536 (M8)", mctSent)
	}
	hitsBeforeReplay := upstreamHits.Load()
	recReplay := postChat(key, reqUUID, nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
	if recReplay.Code != http.StatusConflict || upstreamHits.Load() != hitsBeforeReplay {
		t.Fatalf("C1 replay expected 409 & 0 hits, got status=%d hits=%d->%d body=%s", recReplay.Code, hitsBeforeReplay, upstreamHits.Load(), recReplay.Body.String())
	}
	assertErrorCode(t, recReplay.Body.String(), "duplicate_request_id")

	// C2: missing usage and negative usage settle with UseBound:true ("completed_without_usage"); empty choices rejected as 502.
	for _, modeName := range []string{"missing_usage", "neg_usage"} {
		upstreamMode.Store(modeName)
		rec := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s expected 200 fallback, got %d %s", modeName, rec.Code, rec.Body.String())
		}
		closedMu.Lock()
		last := closedReqs[len(closedReqs)-1]
		closedMu.Unlock()
		if !last.UseBound || last.SettleReason != "completed_without_usage" {
			t.Fatalf("%s expected UseBound completed_without_usage close, got %+v", modeName, last)
		}
	}
	upstreamMode.Store("empty_choices")
	if rec := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`); rec.Code != http.StatusBadGateway {
		t.Fatalf("empty_choices expected 502, got %d", rec.Code)
	}
	srv.routerBackend.recordSuccess(strings.TrimRight(upstreamSrv.URL, "/"))

	// C2 + H2 + H3: Multi-line SSE data + trailing empty usage preserves (14,6), and SQLite demand_events records success.
	upstreamMode.Store("sse_trailing_empty_and_multiline")
	recSSE := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":true,"messages":[{"role":"user","content":"hi"}]}`)
	if recSSE.Code != http.StatusOK {
		t.Fatalf("multiline SSE status=%d body=%s", recSSE.Code, recSSE.Body.String())
	}
	closedMu.Lock()
	lastSSE := closedReqs[len(closedReqs)-1]
	closedMu.Unlock()
	if lastSSE.PromptTokens != 14 || lastSSE.CompletionTokens != 6 || lastSSE.UseBound || lastSSE.SettleReason != "completed" {
		t.Fatalf("SSE trailing {} clobbered tokens: %+v", lastSSE)
	}

	// H2: Failed SSE records valid failure_reason in SQLite demand_events.
	upstreamMode.Store("sse_fail_midstream")
	recSSEFail := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":true,"messages":[{"role":"user","content":"hi"}]}`)
	if recSSEFail.Code != http.StatusOK {
		t.Fatalf("SSE fail header expected 200, got %d", recSSEFail.Code)
	}
	srv.routerBackend.recordSuccess(strings.TrimRight(upstreamSrv.URL, "/"))
	sqlDB, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer sqlDB.Close()
	var succCount, failCount int
	if err := sqlDB.QueryRow(`SELECT COUNT(*) FROM demand_events WHERE terminal_result = 'success'`).Scan(&succCount); err != nil || succCount == 0 {
		t.Fatalf("expected >=1 demand_events success rows, got %d err=%v", succCount, err)
	}
	if err := sqlDB.QueryRow(`SELECT COUNT(*) FROM demand_events WHERE terminal_result = 'failure' AND failure_reason = 'upstream_provider_failure'`).Scan(&failCount); err != nil || failCount == 0 {
		t.Fatalf("expected >=1 demand_events upstream_provider_failure rows, got %d err=%v", failCount, err)
	}

	// M1: Upstream 400 scrubs raw message; upstream 402 converts to 502 routed_backend_unavailable and counts toward breaker.
	upstreamMode.Store("upstream_400")
	rec400 := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
	if rec400.Code != http.StatusBadRequest || strings.Contains(rec400.Body.String(), "internal.example") {
		t.Fatalf("upstream 400 leaked raw message: %d %s", rec400.Code, rec400.Body.String())
	}
	upstreamMode.Store("upstream_402")
	rec402 := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
	if rec402.Code != http.StatusBadGateway || strings.Contains(rec402.Body.String(), "secret-details") {
		t.Fatalf("upstream 402 expected scrubbed 502, got %d %s", rec402.Code, rec402.Body.String())
	}
	srv.routerBackend.recordSuccess(strings.TrimRight(upstreamSrv.URL, "/"))

	// M2 + M4: Swarm header, Engine-Select header, max_tokens:0, and image_url rejected cleanly before admit/upstream.
	hitsBeforeGates := upstreamHits.Load()
	if rec := postChat(key, "", map[string]string{swarmIDHeader: "sw-1"}, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`); rec.Code != http.StatusBadRequest {
		t.Fatalf("swarm header expected 400, got %d", rec.Code)
	}
	if rec := postChat(key, "", map[string]string{engineSelectHeader: "mlx"}, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`); rec.Code != http.StatusForbidden {
		t.Fatalf("engine-select header expected 403, got %d", rec.Code)
	}
	if rec := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","max_tokens":0,"messages":[{"role":"user","content":"hi"}]}`); rec.Code != http.StatusBadRequest {
		t.Fatalf("max_tokens:0 expected 400, got %d", rec.Code)
	}
	if rec := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"https://x.invalid/a.png"}}]}]}`); rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "unsupported_media") {
		t.Fatalf("image_url expected 400 unsupported_media, got %d %s", rec.Code, rec.Body.String())
	}
	if upstreamHits.Load() != hitsBeforeGates {
		t.Fatalf("gate checks hit upstream: %d -> %d", hitsBeforeGates, upstreamHits.Load())
	}

	// M5: Coordinator routed_model_billing_unsupported propagates as 403.
	admitStatus.Store(http.StatusForbidden)
	admitErrCode.Store("routed_model_billing_unsupported")
	recM5 := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
	if recM5.Code != http.StatusForbidden {
		t.Fatalf("M5 expected 403, got %d %s", recM5.Code, recM5.Body.String())
	}
	assertErrorCode(t, recM5.Body.String(), "routed_model_billing_unsupported")
	admitStatus.Store(0)

	// H5: Authoritative coordinator-first precedence on cold/flushed /poolz cache & fail-closed on /poolz outage.
	srv.flushStatusCache()
	poolzOverride.Store("coord_serves")
	recCoordFirst := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
	if recCoordFirst.Code != http.StatusOK || !strings.Contains(recCoordFirst.Body.String(), "from-coordinator") {
		t.Fatalf("H5 expected coordinator-first dispatch, got %d %s", recCoordFirst.Code, recCoordFirst.Body.String())
	}
	srv.flushStatusCache()
	poolzOverride.Store("error")
	recPoolzErr := postChat(key, "", nil, `{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)
	if recPoolzErr.Code != http.StatusServiceUnavailable {
		t.Fatalf("H5 expected fail-closed 503 on /poolz outage, got %d %s", recPoolzErr.Code, recPoolzErr.Body.String())
	}
	poolzOverride.Store("empty")
	srv.flushStatusCache()

	// H1: In-flight routedHoldID skipped by periodic recovery, bypassed on startup, and 400 close quarantines after 10 passes.
	untrack := srv.trackRoutedHold("rh_live_inflight")
	if err := jnl.WriteEffect(journal.Record{
		Version: journal.RecordVersion, Kind: journal.KindEffect,
		AccountID: "acct-suite", RequestID: "req-inflight", Effect: journal.EffectRoutedDispatch,
		WrittenAtUnixMS: fixedNow().Add(-5 * time.Minute).UnixMilli(), RoutedHoldID: "rh_live_inflight",
	}); err != nil {
		t.Fatal(err)
	}
	sumSkip, err := srv.RecoverSettlementJournal(context.Background(), 10)
	if err != nil || sumSkip.Skipped != 1 || sumSkip.Settled != 0 {
		t.Fatalf("H1 in-flight should skip, got %+v err=%v", sumSkip, err)
	}
	untrack()

	if err := jnl.WriteEffect(journal.Record{
		Version: journal.RecordVersion, Kind: journal.KindEffect,
		AccountID: "acct-suite", RequestID: "req-recent-crash", Effect: journal.EffectRoutedDispatch,
		WrittenAtUnixMS: fixedNow().Add(-time.Second).UnixMilli(), RoutedHoldID: "rh_recent_crash",
	}); err != nil {
		t.Fatal(err)
	}
	sumStartup, err := srv.RecoverSettlementJournalStartup(context.Background(), 10)
	if err != nil || sumStartup.Settled < 2 {
		t.Fatalf("H1 startup should settle both holds bypassing grace, got %+v err=%v", sumStartup, err)
	}

	closeStatus.Store(http.StatusBadRequest)
	if err := jnl.WriteEffect(journal.Record{
		Version: journal.RecordVersion, Kind: journal.KindEffect,
		AccountID: "acct-suite", RequestID: "req-q-400", Effect: journal.EffectRoutedDispatch,
		WrittenAtUnixMS: fixedNow().Add(-5 * time.Minute).UnixMilli(), RoutedHoldID: "rh_q_400",
	}); err != nil {
		t.Fatal(err)
	}
	var sumQ SettlementJournalRecoverySummary
	for i := 0; i < settlementJournalMaxConflictAttempts; i++ {
		sumQ, err = srv.RecoverSettlementJournal(context.Background(), 10)
		if err != nil {
			t.Fatal(err)
		}
	}
	if sumQ.Quarantined != 1 {
		t.Fatalf("H1 repeated 400 close should quarantine on attempt %d, got %+v", settlementJournalMaxConflictAttempts, sumQ)
	}
	closeStatus.Store(http.StatusOK)

	// H3: Client disconnect does NOT trip circuit breaker, and pre-response transport failure settles UseBound:false.
	srv.routerBackend.recordSuccess(strings.TrimRight(upstreamSrv.URL, "/"))
	ctxDisc, cancelDisc := context.WithCancel(context.Background())
	cancelDisc()
	reqDisc := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)).WithContext(ctxDisc)
	reqDisc.Header.Set("Content-Type", "application/json")
	reqDisc.Header.Set("Authorization", "Bearer "+key)
	h.ServeHTTP(httptest.NewRecorder(), reqDisc)
	if srv.routerBackend.breakerOpen(strings.TrimRight(upstreamSrv.URL, "/"), fixedNow()) {
		t.Fatal("H3 client disconnect must not open breaker")
	}

	// Pre-response dial error charges 0 credits (UseBound:false).
	srvDial := New(func() config.Config {
		c := cfg
		c.RouterBackend.BaseURL = "http://127.0.0.1:1"
		return c
	}(), store, fakeOAuth{}, WithNow(fixedNow), WithSettlementJournal(jnl))
	closedBeforeDial := len(closedReqs)
	recDial := httptest.NewRecorder()
	reqDial := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`))
	reqDial.Header.Set("Content-Type", "application/json")
	reqDial.Header.Set("Authorization", "Bearer "+key)
	srvDial.Handler().ServeHTTP(recDial, reqDial)
	if recDial.Code != http.StatusBadGateway {
		t.Fatalf("dial error expected 502, got %d", recDial.Code)
	}
	closedMu.Lock()
	dialClose := closedReqs[len(closedReqs)-1]
	if len(closedReqs) <= closedBeforeDial || dialClose.UseBound || dialClose.PromptTokens != 0 || dialClose.CompletionTokens != 0 || dialClose.SettleReason != "upstream_transport_error" {
		closedMu.Unlock()
		t.Fatalf("H3 pre-response dial error expected UseBound:false 0-credit close, got %+v", dialClose)
	}
	closedMu.Unlock()
}

func TestRouterBackendRound2RemediationSuite(t *testing.T) {
	var upstreamMode atomic.Value
	upstreamMode.Store("json_error")
	streamRelease := make(chan struct{})
	streamStarted := make(chan struct{}, 1)

	upstreamSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch upstreamMode.Load().(string) {
		case "json_error":
			writeJSON(w, http.StatusOK, map[string]any{"error": map[string]any{"message": "upstream overloaded"}})
		case "sse_init_error":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, "data: {\"error\":{\"message\":\"overloaded\"}}\n\n")
		case "sse_error_after_content":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hello\"}}]}\n\n")
			_, _ = io.WriteString(w, "data: {\"error\":{\"message\":\"mid-stream fail\"}}\n\n")
		case "sse_trailing_zero_usage":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hello\"}}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":4}}\n\n")
			_, _ = io.WriteString(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}\n\n")
			_, _ = io.WriteString(w, "data: [DONE]\n\n")
		case "sse_leading_zero_usage_then_error":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"}}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}\n\n")
			_, _ = io.WriteString(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"partial\"}}]}\n\n")
			_, _ = io.WriteString(w, "data: {\"error\":{\"message\":\"mid-stream fail\"}}\n\n")
		case "sse_mid_disconnect":
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"chunk1\"}}]}\n\n")
			if fl, ok := w.(http.Flusher); ok {
				fl.Flush()
			}
			select {
			case streamStarted <- struct{}{}:
			default:
			}
			select {
			case <-streamRelease:
			case <-r.Context().Done():
			}
		case "nonstream_ok":
			writeJSON(w, http.StatusOK, map[string]any{
				"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "ok"}, "finish_reason": "stop"}},
				"usage":   map[string]any{"prompt_tokens": 17, "completion_tokens": 9},
			})
		}
	}))
	defer upstreamSrv.Close()
	defer upstreamSrv.CloseClientConnections()
	defer close(streamRelease)

	var closeFailCount atomic.Int32
	var closedMu sync.Mutex
	var closedReqs []routedBillingCloseRequest
	coordSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/poolz":
			writeJSON(w, http.StatusOK, map[string]any{"pool": []any{}})
		case "/internal/routed-billing/admit":
			var req routedBillingAdmitRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			writeJSON(w, http.StatusOK, routedBillingAdmitResponse{
				HoldID: "rh_" + req.RequestID, AccountID: req.AccountID, RequestID: req.RequestID,
				Model: req.Model, NormalizedModel: req.Model, Funding: "prepaid", Day: "2026-12-06", BoundCredits: 500,
			})
		case "/internal/routed-billing/close":
			var req routedBillingCloseRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			closedMu.Lock()
			closedReqs = append(closedReqs, req)
			closedMu.Unlock()
			if closeFailCount.Load() > 0 {
				closeFailCount.Add(-1)
				http.Error(w, "transient down", http.StatusServiceUnavailable)
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"gross_credits": 10})
		default:
			writeJSON(w, http.StatusOK, map[string]any{})
		}
	}))
	defer coordSrv.Close()

	jnl, err := journal.Open(journal.Options{Dir: t.TempDir(), Fsync: true})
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
	key := createAccountAndKey(t, store, cfg, "acct-r2")

	// R2-L3: 2^63 float boundary rejected cleanly by parseOptionalTokenInt.
	if _, _, err := parseOptionalTokenInt(json.RawMessage(`9223372036854775808`)); err == nil {
		t.Fatal("expected parseOptionalTokenInt to reject 2^63 float")
	}

	// R2-L1: Repeated selector header with empty first value still rejected fail-closed with 403.
	reqHdr := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`))
	reqHdr.Header.Set("Content-Type", "application/json")
	reqHdr.Header.Set("Authorization", "Bearer "+key)
	reqHdr.Header.Add(poolSelectHeader, "")
	reqHdr.Header.Add(poolSelectHeader, "pool-secret")
	recHdr := httptest.NewRecorder()
	h.ServeHTTP(recHdr, reqHdr)
	if recHdr.Code != http.StatusForbidden {
		t.Fatalf("R2-L1 expected 403 for repeated pool selector with blank first value, got %d %s", recHdr.Code, recHdr.Body.String())
	}

	// R2-M4: HTTP 200 JSON error and initial SSE error with zero relayed content both settle at 0 credits.
	for _, tc := range []struct {
		mode       string
		stream     bool
		wantUseBnd bool
		wantReason string
	}{
		{"json_error", false, false, "upstream_error_payload"},
		{"sse_init_error", true, false, "upstream_sse_error"},
		{"sse_error_after_content", true, true, "stream_incomplete"},
	} {
		upstreamMode.Store(tc.mode)
		srv.routerBackend.recordSuccess(strings.TrimRight(upstreamSrv.URL, "/"))
		body := `{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":` + map[bool]string{true: "true", false: "false"}[tc.stream] + `,"messages":[{"role":"user","content":"hi"}]}`
		req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+key)
		h.ServeHTTP(httptest.NewRecorder(), req)
		closedMu.Lock()
		last := closedReqs[len(closedReqs)-1]
		closedMu.Unlock()
		if last.UseBound != tc.wantUseBnd || last.SettleReason != tc.wantReason {
			t.Fatalf("R2-M4 %s got close %+v, want UseBound=%v reason=%s", tc.mode, last, tc.wantUseBnd, tc.wantReason)
		}
	}

	// R2-L6: SSE trailing all-zero usage preserves prior chunk's (12, 4).
	srv.routerBackend.recordSuccess(strings.TrimRight(upstreamSrv.URL, "/"))
	upstreamMode.Store("sse_trailing_zero_usage")
	reqZero := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":true,"messages":[{"role":"user","content":"hi"}]}`))
	reqZero.Header.Set("Content-Type", "application/json")
	reqZero.Header.Set("Authorization", "Bearer "+key)
	h.ServeHTTP(httptest.NewRecorder(), reqZero)
	closedMu.Lock()
	lastZero := closedReqs[len(closedReqs)-1]
	closedMu.Unlock()
	if lastZero.PromptTokens != 12 || lastZero.CompletionTokens != 4 {
		t.Fatalf("R2-L6 expected (12,4) preserved, got %+v", lastZero)
	}

	// R2-M3: All 3 inline close attempts failing writes EffectRoutedClose and recovery replays exact measured tokens (NOT UseBound).
	upstreamMode.Store("nonstream_ok")
	closeFailCount.Store(3) // 3 inline attempts fail -> EffectRoutedClose written; next recovery pass sees 0 and succeeds!
	reqCloseRec := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`))
	reqCloseRec.Header.Set("Content-Type", "application/json")
	reqCloseRec.Header.Set("Authorization", "Bearer "+key)
	recCR := httptest.NewRecorder()
	h.ServeHTTP(recCR, reqCloseRec)
	if recCR.Code != http.StatusOK {
		t.Fatalf("R2-M3 expected 200 despite inline close 503, got %d", recCR.Code)
	}
	beforeRecCount := len(closedReqs)
	sumRec, err := srv.RecoverSettlementJournal(context.Background(), 10)
	if err != nil || sumRec.Settled != 1 {
		t.Fatalf("R2-M3 recovery expected Settled=1 from EffectRoutedClose, got %+v err=%v", sumRec, err)
	}
	closedMu.Lock()
	recClose := closedReqs[len(closedReqs)-1]
	closedMu.Unlock()
	if len(closedReqs) <= beforeRecCount || recClose.UseBound || recClose.PromptTokens != 17 || recClose.CompletionTokens != 9 || recClose.SettleReason != "completed" {
		t.Fatalf("R2-M3 recovery did not replay measured close: %+v", recClose)
	}

	// R3-L2: Leading (0,0) SSE usage chunk before content must NOT latch sawUsage=true; mid-stream error settles at UseBound:true.
	srv.routerBackend.recordSuccess(strings.TrimRight(upstreamSrv.URL, "/"))
	upstreamMode.Store("sse_leading_zero_usage_then_error")
	reqLeadZero := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":true,"messages":[{"role":"user","content":"hi"}]}`))
	reqLeadZero.Header.Set("Content-Type", "application/json")
	reqLeadZero.Header.Set("Authorization", "Bearer "+key)
	h.ServeHTTP(httptest.NewRecorder(), reqLeadZero)
	closedMu.Lock()
	lastLeadZero := closedReqs[len(closedReqs)-1]
	closedMu.Unlock()
	if !lastLeadZero.UseBound || lastLeadZero.SettleReason != "stream_incomplete" {
		t.Fatalf("R3-L2 expected UseBound:true (stream_incomplete) after leading 0/0 usage + content + error, got %+v", lastLeadZero)
	}

	// R2-L9: Two mid-stream client disconnects (matching BreakerFailureThreshold=2) must NOT trip breaker and must both settle UseBound:true.
	srv.routerBackend.recordSuccess(strings.TrimRight(upstreamSrv.URL, "/"))
	upstreamMode.Store("sse_mid_disconnect")
	for attempt := 0; attempt < 2; attempt++ {
		beforeMid := len(closedReqs)
		ctxMid, cancelMid := context.WithCancel(context.Background())
		clientSawChunk := make(chan struct{})
		var chunkOnce sync.Once
		nw := &sseChunkNotifier{
			ResponseWriter: httptest.NewRecorder(),
			onWrite: func(p []byte) {
				if bytes.Contains(p, []byte("chunk1")) {
					chunkOnce.Do(func() { close(clientSawChunk) })
				}
			},
		}
		doneCh := make(chan struct{})
		go func() {
			defer close(doneCh)
			reqMid := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":true,"messages":[{"role":"user","content":"hi"}]}`)).WithContext(ctxMid)
			reqMid.Header.Set("Content-Type", "application/json")
			reqMid.Header.Set("Authorization", "Bearer "+key)
			h.ServeHTTP(nw, reqMid)
		}()
		select {
		case <-clientSawChunk:
		case <-time.After(2 * time.Second):
			cancelMid()
			t.Fatalf("attempt %d: timed out waiting for client SSE chunk", attempt)
		}
		cancelMid()
		<-doneCh
		closedMu.Lock()
		if len(closedReqs) <= beforeMid {
			closedMu.Unlock()
			t.Fatalf("attempt %d: expected closeHold record on mid-stream disconnect", attempt)
		}
		lastMid := closedReqs[len(closedReqs)-1]
		closedMu.Unlock()
		if !lastMid.UseBound || lastMid.SettleReason != "client_disconnect_without_usage" {
			t.Fatalf("attempt %d: expected UseBound:true client_disconnect_without_usage, got %+v", attempt, lastMid)
		}
	}
	if srv.routerBackend.breakerOpen(strings.TrimRight(upstreamSrv.URL, "/"), fixedNow()) {
		t.Fatal("mid-stream client disconnects must not open breaker")
	}
}

func TestRouterBackendRound3TimeoutAndStreamCapSuite(t *testing.T) {
	var upstreamMode atomic.Value
	upstreamMode.Store("slow_nonstream_ok")
	reqReceived := make(chan struct{}, 8)
	hangRelease := make(chan struct{})

	upstreamSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch upstreamMode.Load().(string) {
		case "slow_nonstream_ok":
			// Exceeds router_backend.timeout_s (1s) but completes within NonStreamRequestTimeout (3s).
			select {
			case <-time.After(1200 * time.Millisecond):
			case <-r.Context().Done():
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{
				"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "slow-ok"}, "finish_reason": "stop"}},
				"usage":   map[string]any{"prompt_tokens": 11, "completion_tokens": 5},
			})
		case "hang_before_headers":
			select {
			case reqReceived <- struct{}{}:
			default:
			}
			select {
			case <-hangRelease:
			case <-r.Context().Done():
			}
		case "large_sse_stream":
			w.Header().Set("Content-Type", "text/event-stream")
			// Emit ~17 MiB across valid SSE chunks (>16 MiB default cap, <32 MiB scaled cap for max_output_tokens=16384).
			chunkText := strings.Repeat("a", 8192)
			line := "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" + chunkText + "\"}}]}\n\n"
			for i := 0; i < 2200; i++ {
				if _, err := io.WriteString(w, line); err != nil {
					return
				}
			}
			_, _ = io.WriteString(w, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":1000}}\n\n")
			_, _ = io.WriteString(w, "data: [DONE]\n\n")
		}
	}))
	defer upstreamSrv.Close()
	defer upstreamSrv.CloseClientConnections()
	defer close(hangRelease)

	var closedMu sync.Mutex
	var closedReqs []routedBillingCloseRequest
	coordSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/poolz":
			writeJSON(w, http.StatusOK, map[string]any{"pool": []any{}})
		case "/internal/routed-billing/admit":
			var req routedBillingAdmitRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			writeJSON(w, http.StatusOK, routedBillingAdmitResponse{
				HoldID: "rh_" + req.RequestID, AccountID: req.AccountID, RequestID: req.RequestID,
				Model: req.Model, NormalizedModel: req.Model, Funding: "prepaid", Day: "2026-12-06", BoundCredits: 500,
			})
		case "/internal/routed-billing/close":
			var req routedBillingCloseRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			closedMu.Lock()
			closedReqs = append(closedReqs, req)
			closedMu.Unlock()
			writeJSON(w, http.StatusOK, map[string]any{"gross_credits": 10})
		default:
			writeJSON(w, http.StatusOK, map[string]any{})
		}
	}))
	defer coordSrv.Close()

	cfg := config.Default()
	cfg.Features.RelayBlindRequests.Enabled = false
	cfg.Features.PrivacyClass.Enabled = false
	cfg.Auth.KeyHashSecret = "test-key-hash-secret"
	cfg.Auth.Demo.SigningSecret = "test-demo-secret"
	cfg.Coordinator.OperatorKey = "operator-key"
	cfg.Coordinator.ServiceToken = "service-token"
	testRouterBackendConfig(coordSrv.URL, upstreamSrv.URL)(&cfg)
	cfg.RouterBackend.TimeoutSeconds = 1
	cfg.Timeouts.NonStreamRequestSeconds = 2
	cfg.Timeouts.CoordinatorConnectSeconds = 1
	cfg.RouterBackend.BreakerFailureThreshold = 2
	cfg.RouterBackend.Models[0].MaxOutputTokens = 16384
	cfg.Storage.DBPath = t.TempDir() + "/gw.db"
	store, err := sqlite.Open(context.Background(), cfg.Storage.DBPath)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	srv := New(cfg, store, fakeOAuth{}, WithNow(fixedNow))
	h := srv.Handler()
	key := createAccountAndKey(t, store, cfg, "acct-r3")

	// R2-M1: Non-stream generation exceeding timeout_s (1s) succeeds within NonStreamRequestTimeout (3s).
	upstreamMode.Store("slow_nonstream_ok")
	reqSlow := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`))
	reqSlow.Header.Set("Content-Type", "application/json")
	reqSlow.Header.Set("Authorization", "Bearer "+key)
	recSlow := httptest.NewRecorder()
	h.ServeHTTP(recSlow, reqSlow)
	if recSlow.Code != http.StatusOK {
		t.Fatalf("R2-M1 expected 200 for non-stream within NonStreamRequestTimeout, got %d %s", recSlow.Code, recSlow.Body.String())
	}

	// R2-M2: >16 MiB SSE stream succeeds when max_output_tokens scales cap to 32 MiB and settles measured usage.
	upstreamMode.Store("large_sse_stream")
	reqBig := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":true,"max_tokens":16384,"messages":[{"role":"user","content":"hi"}]}`))
	reqBig.Header.Set("Content-Type", "application/json")
	reqBig.Header.Set("Authorization", "Bearer "+key)
	recBig := httptest.NewRecorder()
	h.ServeHTTP(recBig, reqBig)
	if recBig.Code != http.StatusOK || !strings.Contains(recBig.Body.String(), "[DONE]") {
		t.Fatalf("R2-M2 expected 200 + [DONE] for >16 MiB scaled stream, got code=%d body_len=%d", recBig.Code, recBig.Body.Len())
	}
	closedMu.Lock()
	bigClose := closedReqs[len(closedReqs)-1]
	closedMu.Unlock()
	if bigClose.UseBound || bigClose.PromptTokens != 20 || bigClose.CompletionTokens != 1000 {
		t.Fatalf("R2-M2 expected measured (20,1000) close, got %+v", bigClose)
	}

	// R3-M1 (post-dispatch client disconnect): buyer cancels after upstream receives request -> UseBound:true, breaker stays closed even after 2 disconnects.
	upstreamMode.Store("hang_before_headers")
	for attempt := 0; attempt < 2; attempt++ {
		beforeDisc := len(closedReqs)
		ctxDisc, cancelDisc := context.WithCancel(context.Background())
		doneDisc := make(chan struct{})
		go func() {
			defer close(doneDisc)
			reqDisc := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","messages":[{"role":"user","content":"hi"}]}`)).WithContext(ctxDisc)
			reqDisc.Header.Set("Content-Type", "application/json")
			reqDisc.Header.Set("Authorization", "Bearer "+key)
			h.ServeHTTP(httptest.NewRecorder(), reqDisc)
		}()
		select {
		case <-reqReceived:
		case <-time.After(2 * time.Second):
			cancelDisc()
			t.Fatalf("attempt %d: timed out waiting for upstream to receive post-dispatch request", attempt)
		}
		cancelDisc()
		<-doneDisc
		closedMu.Lock()
		if len(closedReqs) <= beforeDisc {
			closedMu.Unlock()
			t.Fatalf("attempt %d: expected closeHold on post-dispatch disconnect", attempt)
		}
		discClose := closedReqs[len(closedReqs)-1]
		closedMu.Unlock()
		if !discClose.UseBound || discClose.SettleReason != "client_disconnect_after_dispatch" {
			t.Fatalf("R3-M1 expected UseBound:true client_disconnect_after_dispatch, got %+v", discClose)
		}
	}
	if srv.routerBackend.breakerOpen(strings.TrimRight(upstreamSrv.URL, "/"), fixedNow()) {
		t.Fatal("post-dispatch client disconnects must not open breaker")
	}

	// R4-M1 (non-stream post-dispatch generation deadline): 2 consecutive slow non-stream timeouts return 504, settle 0 credits, and do NOT strike global breaker.
	for attempt := 0; attempt < 2; attempt++ {
		reqNS := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":false,"messages":[{"role":"user","content":"hi"}]}`))
		reqNS.Header.Set("Content-Type", "application/json")
		reqNS.Header.Set("Authorization", "Bearer "+key)
		recNS := httptest.NewRecorder()
		h.ServeHTTP(recNS, reqNS)
		if recNS.Code != http.StatusGatewayTimeout {
			t.Fatalf("R4-M1 attempt %d expected 504, got %d %s", attempt, recNS.Code, recNS.Body.String())
		}
		closedMu.Lock()
		nsClose := closedReqs[len(closedReqs)-1]
		closedMu.Unlock()
		if nsClose.UseBound || nsClose.PromptTokens != 0 || nsClose.CompletionTokens != 0 || nsClose.SettleReason != "upstream_header_timeout" {
			t.Fatalf("R4-M1 attempt %d expected 0-credit upstream_header_timeout, got %+v", attempt, nsClose)
		}
	}
	if srv.routerBackend.breakerOpen(strings.TrimRight(upstreamSrv.URL, "/"), fixedNow()) {
		t.Fatal("R4-M1 non-stream post-dispatch deadline must not open global breaker")
	}

	// R3-M1 (stream upstream header timeout): 2 consecutive stream=true ResponseHeaderTimeouts return 504, settle 0 credits, and trip global breaker at threshold=2.
	for attempt := 0; attempt < 2; attempt++ {
		reqTO := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"deepseek/deepseek-v4.1-flash-uncensored","stream":true,"messages":[{"role":"user","content":"hi"}]}`))
		reqTO.Header.Set("Content-Type", "application/json")
		reqTO.Header.Set("Authorization", "Bearer "+key)
		recTO := httptest.NewRecorder()
		h.ServeHTTP(recTO, reqTO)
		if recTO.Code != http.StatusGatewayTimeout {
			t.Fatalf("R3-M1 attempt %d expected 504, got %d %s", attempt, recTO.Code, recTO.Body.String())
		}
		closedMu.Lock()
		toClose := closedReqs[len(closedReqs)-1]
		closedMu.Unlock()
		if toClose.UseBound || toClose.PromptTokens != 0 || toClose.CompletionTokens != 0 || toClose.SettleReason != "upstream_header_timeout" {
			t.Fatalf("R3-M1 attempt %d expected 0-credit upstream_header_timeout, got %+v", attempt, toClose)
		}
	}
	if !srv.routerBackend.breakerOpen(strings.TrimRight(upstreamSrv.URL, "/"), fixedNow()) {
		t.Fatal("R3-M1 expected stream upstream header timeouts to trip global breaker at threshold=2")
	}
}

type sseChunkNotifier struct {
	http.ResponseWriter
	onWrite func([]byte)
}

func (n *sseChunkNotifier) Write(p []byte) (int, error) {
	if n.onWrite != nil {
		n.onWrite(p)
	}
	return n.ResponseWriter.Write(p)
}

func (n *sseChunkNotifier) Flush() {
	if f, ok := n.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

func TestRouterBackendPhaseBPerModelAndSpillover(t *testing.T) {
	var hitsA, hitsB atomic.Int32
	var authA, authB atomic.Value
	var modeA atomic.Value
	modeA.Store("ok")

	upstreamA := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hitsA.Add(1)
		authA.Store(r.Header.Get("Authorization"))
		if modeA.Load().(string) == "500" {
			http.Error(w, "upstream A down", http.StatusInternalServerError)
			return
		}
		var req map[string]any
		b, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(b, &req)
		if stream, _ := req["stream"].(bool); stream {
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("data: {\"id\":\"s1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"spilled-sse\"}}]}\n\n"))
			_, _ = w.Write([]byte("data: {\"id\":\"s1\",\"object\":\"chat.completion.chunk\",\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14}}\n\n"))
			_, _ = w.Write([]byte("data: [DONE]\n\n"))
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"id":      "cmpl-a",
			"object":  "chat.completion",
			"model":   req["model"],
			"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "from-A"}, "finish_reason": "stop"}},
			"usage":   map[string]any{"prompt_tokens": 11, "completion_tokens": 3, "total_tokens": 14},
		})
	}))
	defer upstreamA.Close()

	upstreamB := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hitsB.Add(1)
		authB.Store(r.Header.Get("Authorization"))
		writeJSON(w, http.StatusOK, map[string]any{
			"id":      "cmpl-b",
			"object":  "chat.completion",
			"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "from-B"}, "finish_reason": "stop"}},
			"usage":   map[string]any{"prompt_tokens": 9, "completion_tokens": 2, "total_tokens": 11},
		})
	}))
	defer upstreamB.Close()

	var coordChatMode atomic.Value
	coordChatMode.Store("ok")
	var coordAttempt atomic.Int32
	var admitMode atomic.Value
	admitMode.Store("ok")
	var closedMu sync.Mutex
	var closed []routedBillingCloseRequest
	slotHoldCh := make(chan struct{})
	slotEnteredCh := make(chan struct{}, 2)

	coordSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/models":
			writeJSON(w, http.StatusOK, map[string]any{
				"object": "list",
				"data": []any{
					map[string]any{"id": "zai-org/glm-5.3-flash-uncensored", "object": "model"},
				},
			})
		case "/poolz":
			writeJSON(w, http.StatusOK, map[string]any{
				"pool": []any{
					map[string]any{
						"provider_id":      "p-apple-1",
						"model_id":         "zai-org/glm-5.3-flash-uncensored",
						"state":            "ready",
						"routing_eligible": true,
						"slots_free":       1,
						"slots_total":      1,
					},
				},
			})
		case "/internal/routing":
			writeJSON(w, http.StatusOK, map[string]any{"sticky": map[string]any{"enabled": false, "ttl_seconds": 1800}})
		case "/internal/routed-billing/admit":
			var req routedBillingAdmitRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			if admitMode.Load().(string) == "unsupported" {
				writeJSON(w, http.StatusForbidden, map[string]any{"error": map[string]string{"type": "permission_error", "code": "routed_model_billing_unsupported", "message": "unsupported"}})
				return
			}
			writeJSON(w, http.StatusOK, routedBillingAdmitResponse{
				HoldID: "rh_" + req.RequestID, AccountID: req.AccountID, RequestID: req.RequestID,
				Model: req.Model, NormalizedModel: req.Model, Funding: "prepaid", Day: req.Day, BoundCredits: 500,
			})
		case "/internal/routed-billing/close":
			var req routedBillingCloseRequest
			_ = json.NewDecoder(r.Body).Decode(&req)
			closedMu.Lock()
			closed = append(closed, req)
			closedMu.Unlock()
			writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		case "/v1/chat/completions":
			mode := coordChatMode.Load().(string)
			switch mode {
			case "ok":
				writeJSON(w, http.StatusOK, map[string]any{
					"id":      "cmpl-apple",
					"object":  "chat.completion",
					"model":   "zai-org/glm-5.3-flash-uncensored",
					"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "from-apple"}, "finish_reason": "stop"}},
					"usage":   map[string]any{"prompt_tokens": 5, "completion_tokens": 2, "total_tokens": 7},
				})
			case "block_slot":
				slotEnteredCh <- struct{}{}
				<-slotHoldCh
				writeJSON(w, http.StatusOK, map[string]any{
					"id":      "cmpl-apple-slot",
					"object":  "chat.completion",
					"choices": []any{map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": "from-apple"}, "finish_reason": "stop"}},
					"usage":   map[string]any{"prompt_tokens": 5, "completion_tokens": 2, "total_tokens": 7},
				})
			case "503_no_prior":
				w.Header().Set(settlementNoPriorDispatchHeader, "1")
				writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": map[string]any{"type": "service_unavailable", "code": "no_provider_available", "message": "full"}})
			case "429_no_prior":
				w.Header().Set(settlementNoPriorDispatchHeader, "1")
				writeJSON(w, http.StatusTooManyRequests, map[string]any{"error": map[string]any{"type": "rate_limit_exceeded", "code": "no_provider_available", "message": "full"}})
			case "503_missing_marker":
				writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": map[string]any{"type": "service_unavailable", "code": "no_provider_available", "message": "maybe dispatched"}})
			case "503_tier2_mismatch":
				w.Header().Set(settlementNoPriorDispatchHeader, "1")
				writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": map[string]any{"type": "service_unavailable", "code": "tier2_hash_mismatch", "message": "tier2 mismatch"}})
			case "retry_502_then_503":
				if coordAttempt.Add(1) == 1 {
					// First attempt had provider dispatch (no no-prior marker) -> sets priorProviderDispatch=true.
					writeJSON(w, http.StatusBadGateway, map[string]any{"error": map[string]any{"type": "upstream_error", "code": "provider_error", "message": "failed"}})
					return
				}
				// Even if second attempt stamps no-prior marker, priorProviderDispatch=true MUST block spillover.
				w.Header().Set(settlementNoPriorDispatchHeader, "1")
				writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": map[string]any{"type": "service_unavailable", "code": "no_provider_available", "message": "full"}})
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer coordSrv.Close()

	jnl, err := journal.Open(journal.Options{Dir: t.TempDir(), Fsync: true})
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
	cfg.Auth.WholesaleAccountIDs = []string{"acct-wholesale-b"}
	cfg.Retry503.Enabled = true
	cfg.Retry503.MaxAttempts = 2
	cfg.Retry503.BackoffBaseMs = 1
	cfg.Retry503.BackoffMaxMs = 2
	cfg.Limits.ModelSharedConcurrency = map[string]config.ModelSharedConcurrency{
		"zai-org/glm-5.3-flash-uncensored": {MaxInFlight: 1},
	}
	testRouterBackendConfig(coordSrv.URL, upstreamA.URL)(&cfg)
	cfg.RouterBackend.Models = []config.RouterBackendModelConfig{
		{
			ID: "routed/model-a", UpstreamID: "up-a", BaseURL: upstreamA.URL, APIKey: "key-a",
			MaxOutputTokens: 2048, ContextWindow: 131072,
		},
		{
			ID: "routed/model-b", UpstreamID: "up-b", BaseURL: upstreamB.URL, APIKey: "key-b",
			MaxOutputTokens: 2048, ContextWindow: 131072,
		},
		{
			ID: "zai-org/glm-5.3-flash-uncensored", UpstreamID: "glm-5.3-flash-abliterated",
			BaseURL: upstreamA.URL, APIKey: "key-a", AllowSpillover: true,
			MaxOutputTokens: 2048, ContextWindow: 131072,
		},
	}
	dbPath := t.TempDir() + "/gw.db"
	cfg.Storage.DBPath = dbPath
	store, err := sqlite.Open(context.Background(), dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	srv := New(cfg, store, fakeOAuth{}, WithNow(fixedNow), WithSettlementJournal(jnl))
	srv.modelSlotWait = 20 * time.Millisecond
	srv.routerBackend.client = upstreamA.Client()
	h := srv.Handler()

	key := createAccountAndKey(t, store, cfg, "acct-spill")
	key2 := createAccountAndKey(t, store, cfg, "acct-spill-2")
	wsKey := createAccountAndKey(t, store, cfg, "acct-wholesale-b")
	demoMgr := auth.NewDemoManager(cfg.Auth.Demo.SigningSecret)
	demoTok, _, err := demoMgr.Issue("192.0.2.20", fixedNow(), time.Hour)
	if err != nil {
		t.Fatal(err)
	}

	var msgSeq atomic.Int32
	post := func(bearer, demo, model string, stream bool, hdrs map[string]string) *httptest.ResponseRecorder {
		seq := msgSeq.Add(1)
		body := `{"model":"` + model + `","stream":` + map[bool]string{true: "true", false: "false"}[stream] + `,"messages":[{"role":"user","content":"hi-` + string(rune('a'+seq)) + `"}]}`
		req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		if demo != "" {
			req.Header.Set("X-Demo-Token", demo)
			req.RemoteAddr = "192.0.2.20:4321"
		}
		for k, v := range hdrs {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}

	// 1. Per-model endpoint + auth routing and per-upstream breaker isolation.
	if rec := post(key, "", "routed/model-a", false, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "from-A") {
		t.Fatalf("model-a status=%d body=%s", rec.Code, rec.Body.String())
	}
	if got := authA.Load().(string); got != "Bearer key-a" {
		t.Fatalf("upstreamA auth=%q, want Bearer key-a", got)
	}
	modeA.Store("500")
	for i := 0; i < 2; i++ {
		if rec := post(key, "", "routed/model-a", false, nil); rec.Code != http.StatusBadGateway {
			t.Fatalf("model-a fail %d status=%d", i, rec.Code)
		}
	}
	if !srv.routerBackend.breakerOpen(upstreamA.URL, fixedNow()) {
		t.Fatal("expected upstreamA breaker open")
	}
	if rec := post(key, "", "routed/model-b", false, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "from-B") {
		t.Fatalf("model-b must stay isolated when upstreamA breaker is open, got %d %s", rec.Code, rec.Body.String())
	}
	if got := authB.Load().(string); got != "Bearer key-b" {
		t.Fatalf("upstreamB auth=%q, want Bearer key-b", got)
	}
	modeA.Store("ok")
	srv.routerBackend.recordSuccess(upstreamA.URL)

	// 2. Apple Silicon healthy -> stays on coordinator, zero routed calls.
	beforeA := hitsA.Load()
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "from-apple") {
		t.Fatalf("healthy apple expected 200 from-apple, got %d %s", rec.Code, rec.Body.String())
	}
	if hitsA.Load() != beforeA {
		t.Fatalf("healthy apple hit routed upstream: %d -> %d", beforeA, hitsA.Load())
	}

	// 3. Coordinator 503 and 429 with X-MacProvider-Settlement-No-Prior-Dispatch: 1 -> spills over cleanly (non-stream & stream) & refunds local quota.
	coordChatMode.Store("503_no_prior")
	closedMu.Lock()
	closedBefore := len(closed)
	closedMu.Unlock()
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "from-A") {
		t.Fatalf("503 spillover expected 200 from-A, got %d %s", rec.Code, rec.Body.String())
	}
	coordChatMode.Store("429_no_prior")
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", true, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "spilled-sse") || !strings.Contains(rec.Body.String(), "[DONE]") {
		t.Fatalf("429 stream spillover expected 200 spilled-sse, got %d %s", rec.Code, rec.Body.String())
	}
	closedMu.Lock()
	if len(closed) != closedBefore+2 {
		closedMu.Unlock()
		t.Fatalf("expected 2 routed closes after spillover, got %d", len(closed)-closedBefore)
	}
	closedMu.Unlock()
	usedTok, reservedTok, err := store.DailyUsage(context.Background(), "acct-spill", fixedNow().UTC().Format("2006-01-02"))
	if err != nil || usedTok != 7 || reservedTok != 0 {
		t.Fatalf("expected used=7 reserved=0 after spillover refund, got used=%d reserved=%d err=%v", usedTok, reservedTok, err)
	}

	// 4. Double proof: missing no-prior-dispatch header OR priorProviderDispatch=true blocks spillover.
	beforeBlocked := hitsA.Load()
	coordChatMode.Store("503_missing_marker")
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusBadGateway {
		t.Fatalf("missing no-prior marker expected 502 (no spillover), got %d %s", rec.Code, rec.Body.String())
	}
	coordAttempt.Store(0)
	coordChatMode.Store("retry_502_then_503")
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusServiceUnavailable && rec.Code != http.StatusBadGateway {
		t.Fatalf("priorProviderDispatch=true expected 502/503 (no spillover), got %d %s", rec.Code, rec.Body.String())
	}
	if hitsA.Load() != beforeBlocked {
		t.Fatalf("double-proof guard leaked %d routed calls", hitsA.Load()-beforeBlocked)
	}

	// 5. Free/unfunded user (admit returns routed_model_billing_unsupported) + demo + wholesale preserve original 503 (never 403).
	coordChatMode.Store("503_no_prior")
	admitMode.Store("unsupported")
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("unfunded spillover bailout expected original 503, got %d %s", rec.Code, rec.Body.String())
	}
	admitMode.Store("ok")
	if rec := post("", demoTok, "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("demo expected original 503, got %d %s", rec.Code, rec.Body.String())
	}
	if rec := post(wsKey, "", "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusServiceUnavailable && rec.Code != http.StatusTooManyRequests {
		t.Fatalf("wholesale expected original 503/429, got %d %s", rec.Code, rec.Body.String())
	}
	if hitsA.Load() != beforeBlocked {
		t.Fatalf("ineligible callers hit routed upstream: %d -> %d", beforeBlocked, hitsA.Load())
	}

	// 6. Gateway acquireModelSlot capacity saturation spills over cleanly without touching coordinator.
	coordChatMode.Store("block_slot")
	holderDone := make(chan struct{})
	go func() {
		defer close(holderDone)
		_ = post(key, "", "zai-org/glm-5.3-flash-uncensored", false, nil)
	}()
	<-slotEnteredCh
	if rec := post(key2, "", "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "from-A") {
		close(slotHoldCh)
		<-holderDone
		t.Fatalf("model slot saturation expected spillover 200 from-A, got %d %s", rec.Code, rec.Body.String())
	} else {
		// Demand telemetry must preserve served_path = 'routed' and recognized model id.
		spillReqID := rec.Header().Get("X-Request-ID")
		var gotModel, gotServedPath string
		rawDB, err := sql.Open("sqlite", dbPath)
		if err != nil {
			close(slotHoldCh)
			<-holderDone
			t.Fatalf("open sqlite: %v", err)
		}
		err = rawDB.QueryRow(`SELECT requested_model, served_path FROM demand_events WHERE request_id = ?`, spillReqID).Scan(&gotModel, &gotServedPath)
		_ = rawDB.Close()
		if err != nil || gotModel != "zai-org/glm-5.3-flash-uncensored" || gotServedPath != "routed" {
			close(slotHoldCh)
			<-holderDone
			t.Fatalf("Point A demand_events=(%q, %q, err=%v), want (zai-org/glm-5.3-flash-uncensored, routed)", gotModel, gotServedPath, err)
		}
		// 7. Cross-path X-Request-ID double-bill protection: Point A commit blocks Apple Silicon replay (409).
		close(slotHoldCh)
		<-holderDone
		coordChatMode.Store("ok")
		if replay := post(key2, "", "zai-org/glm-5.3-flash-uncensored", false, map[string]string{"X-Request-ID": spillReqID}); replay.Code != http.StatusConflict {
			t.Fatalf("Point A -> Apple Silicon replay with same X-Request-ID expected 409, got %d %s", replay.Code, replay.Body.String())
		}
	}

	// Verify Point B spillover also preserves served_path = 'routed' and scrubs coordinator failure fields.
	coordChatMode.Store("503_no_prior")
	pointBRec := post(key2, "", "zai-org/glm-5.3-flash-uncensored", false, nil)
	if pointBRec.Code != http.StatusOK {
		t.Fatalf("Point B spillover expected 200, got %d %s", pointBRec.Code, pointBRec.Body.String())
	}
	rawDB, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	var pbModel, pbPath, pbFailure string
	err = rawDB.QueryRow(`SELECT requested_model, served_path, failure_reason FROM demand_events WHERE request_id = ?`, pointBRec.Header().Get("X-Request-ID")).Scan(&pbModel, &pbPath, &pbFailure)
	_ = rawDB.Close()
	if err != nil || pbModel != "zai-org/glm-5.3-flash-uncensored" || pbPath != "routed" || pbFailure != "" {
		t.Fatalf("Point B demand_events=(%q, %q, %q, err=%v), want (zai-org/glm-5.3-flash-uncensored, routed, empty failure)", pbModel, pbPath, pbFailure, err)
	}

	// 8. Point B refuses non-capacity error codes (e.g. tier2_hash_mismatch) even with 503 + no-prior marker.
	beforeTier2 := hitsA.Load()
	coordChatMode.Store("503_tier2_mismatch")
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, nil); rec.Code != http.StatusServiceUnavailable || !strings.Contains(rec.Body.String(), "tier2_hash_mismatch") {
		t.Fatalf("503_tier2_mismatch must return original 503 without spillover, got %d %s", rec.Code, rec.Body.String())
	}
	if hitsA.Load() != beforeTier2 {
		t.Fatalf("503_tier2_mismatch spilled to routed upstream (%d -> %d)", beforeTier2, hitsA.Load())
	}

	// 9. Idempotency-Key blocks spillover on Point B and dedupes deterministically on router-only models.
	coordChatMode.Store("503_no_prior")
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, map[string]string{"Idempotency-Key": "idem-no-spill"}); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("Idempotency-Key on Point B expected 503 no spillover, got %d %s", rec.Code, rec.Body.String())
	}
	if rec := post(key, "", "routed/model-a", false, map[string]string{"Idempotency-Key": "idem-router-only"}); rec.Code != http.StatusOK {
		t.Fatalf("first router-only Idempotency-Key expected 200, got %d %s", rec.Code, rec.Body.String())
	}
	if rec := post(key, "", "routed/model-a", false, map[string]string{"Idempotency-Key": "idem-router-only"}); rec.Code != http.StatusConflict {
		t.Fatalf("second router-only Idempotency-Key expected 409, got %d %s", rec.Code, rec.Body.String())
	}

	// 10. Apple Silicon -> Point A replay with same X-Request-ID returns 409 (never double-bills);
	//     uncommitted Point A admission refusal cleans up claim so subsequent retry succeeds.
	coordChatMode.Store("ok")
	const crossAppleID = "11111111-1111-4111-8111-111111111111"
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, map[string]string{"X-Request-ID": crossAppleID}); rec.Code != http.StatusOK {
		t.Fatalf("Apple Silicon request expected 200, got %d %s", rec.Code, rec.Body.String())
	}
	coordChatMode.Store("block_slot")
	slotHoldCh2 := make(chan struct{})
	slotEnteredCh2 := make(chan struct{})
	slotEnteredCh = slotEnteredCh2
	slotHoldCh = slotHoldCh2
	holderDone2 := make(chan struct{})
	go func() {
		defer close(holderDone2)
		_ = post(key2, "", "zai-org/glm-5.3-flash-uncensored", false, nil)
	}()
	<-slotEnteredCh2
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, map[string]string{"X-Request-ID": crossAppleID}); rec.Code != http.StatusConflict {
		close(slotHoldCh2)
		<-holderDone2
		t.Fatalf("Apple Silicon -> Point A replay with same X-Request-ID expected 409, got %d %s", rec.Code, rec.Body.String())
	}
	admitMode.Store("unsupported")
	const uncommitID = "22222222-2222-4222-8222-222222222222"
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, map[string]string{"X-Request-ID": uncommitID}); rec.Code != http.StatusTooManyRequests {
		close(slotHoldCh2)
		<-holderDone2
		t.Fatalf("Point A uncommitted admit failure expected 429 no_provider_available, got %d %s", rec.Code, rec.Body.String())
	}
	admitMode.Store("ok")
	close(slotHoldCh2)
	<-holderDone2
	coordChatMode.Store("ok")
	if rec := post(key, "", "zai-org/glm-5.3-flash-uncensored", false, map[string]string{"X-Request-ID": uncommitID}); rec.Code != http.StatusOK {
		t.Fatalf("retry after uncommitted Point A failure expected 200, got %d %s", rec.Code, rec.Body.String())
	}
}
