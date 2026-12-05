package buyer

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
	"github.com/rs/zerolog"
)

const (
	providerCancelPartialToolCall = `data: {"id":"c","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_0123456789abcdef","type":"function","function":{"name":"transfer","arguments":"{\"amount\":"}}]}}]}` + "\n\n"
	providerCancelPlainText       = `data: {"id":"c","choices":[{"index":0,"delta":{"content":"Hello there"}}]}` + "\n\n"
	providerCancelHonestUsage     = `{"prompt_tokens":5,"completion_tokens":300,"total_tokens":305}`
	providerCancelForgedUsage     = `{"prompt_tokens":900000,"completion_tokens":5000000,"total_tokens":5900000}`
)

// providerCancelServer is a bare Server whose breaker trips on one fault, so a
// recorded fault is visible as the session leaving the ready state.
func providerCancelServer(t *testing.T) (*Server, *pool.Registry) {
	t.Helper()
	registry := pool.NewRegistry(nil)
	registry.Register(&pool.Provider{
		ProviderID: "provider-a", AssignedID: "session-a", ModelID: "model-a",
		MaxContextTokens: 8192, MaxConcurrency: 1, SlotsFree: 1, SlotsTotal: 1,
		State: pool.StateReady, LastHeartbeatAt: time.Now().UTC(), ConnectedAt: time.Now().UTC(),
	}, nil)
	return &Server{pool: registry, breakerThreshold: 1, log: zerolog.Nop(), now: func() time.Time { return time.Now().UTC() }}, registry
}

// forgedCancelReceipt is an unsigned receipt tuple claiming deliveredBytes,
// the only receipt field withProviderCancelTerminal reads before adopting
// usage.
func forgedCancelReceipt(deliveredBytes int64) string {
	tuple := `{"terminal_state":"buyer_cancel","usage":{"delivered_output_bytes":` + strconv.FormatInt(deliveredBytes, 10) + `}}`
	return base64.StdEncoding.EncodeToString([]byte(tuple)) + "." + base64.StdEncoding.EncodeToString([]byte("sig"))
}

type providerCancelRun struct {
	chunks        []string
	usage         string
	receipt       string
	runtimeSource string
	ctx           context.Context
	afterChunks   func()
}

func runProviderCancel(t *testing.T, server *Server, run providerCancelRun) (wsForwardResult, requestLogAttempt, *httptest.ResponseRecorder, providerws.InferenceResponseEnd) {
	t.Helper()
	requestID := "req-provider-cancel"
	chunks := make(chan providerws.InferenceResponseChunk)
	done := make(chan providerws.InferenceResponseEnd, 1)
	end := providerws.InferenceResponseEnd{
		Type: "inference_response_end", RequestID: requestID, Status: "cancelled",
		ChunksSent: len(run.chunks), Usage: json.RawMessage(run.usage), Receipt: run.receipt, TerminalStateTSUnixMS: time.Now().UTC().UnixMilli(),
	}
	go func() {
		for i, data := range run.chunks {
			chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: requestID, Seq: i, Data: data}
		}
		if run.afterChunks != nil {
			run.afterChunks()
		}
		done <- end
	}()
	ctx := run.ctx
	if ctx == nil {
		ctx = context.Background()
	}
	relay := &providerws.RelayStream{RequestID: requestID, Chunks: chunks, Done: done, Errors: make(chan error, 1)}
	req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil).WithContext(ctx)
	rec := httptest.NewRecorder()
	result, attempt := server.forwardWSStreaming(rec, req, requestID, pool.Provider{ProviderID: "provider-a", AssignedID: "session-a", RuntimeSource: run.runtimeSource}, relay, &forwardState{}, 0)
	return result, attempt, rec, end
}

// priceAttempt prices an attempt the way the hot path does.
func priceAttempt(attempt requestLogAttempt) billing.BilledRow {
	source := billing.UsageProviderReported
	if attempt.CompletionTokens == nil {
		source = billing.UsageByteEstimated
	}
	rate := billing.RateCardEntry{PromptCreditsPerMtok: 1_000_000, CompletionCreditsPerMtok: 4_000_000}
	return billing.ComputeCreditsWithCache(attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens, attempt.EstimatedCompTokens, source, attempt.FaultFlag, rate, 1_000_000, 8_000)
}

func assertProviderAbandon(t *testing.T, registry *pool.Registry, attempt requestLogAttempt, rec *httptest.ResponseRecorder) {
	t.Helper()
	if attempt.SettlementOutput == nil || attempt.SettlementOutput.TerminalState != billing.TerminalStateProviderError {
		t.Fatalf("settlement output=%+v, want provider_error", attempt.SettlementOutput)
	}
	if attempt.FaultFlag != billing.FaultBreakerQualifying || attempt.ErrorCode != "provider_cancelled" {
		t.Fatalf("fault=%q code=%q, want breaker_qualifying provider_cancelled", attempt.FaultFlag, attempt.ErrorCode)
	}
	if attempt.PromptTokens != nil || attempt.CompletionTokens != nil || attempt.SettlementReceipt != "" {
		t.Fatalf("provider usage or receipt adopted: prompt=%v completion=%v receipt=%q", attempt.PromptTokens, attempt.CompletionTokens, attempt.SettlementReceipt)
	}
	priced := priceAttempt(attempt)
	if priced.GrossCredits != 0 || priced.ProviderCredits != 0 || priced.OperatorCredits != 0 {
		t.Fatalf("priced gross=%d provider=%d operator=%d, want all zero", priced.GrossCredits, priced.ProviderCredits, priced.OperatorCredits)
	}
	if session, _ := registry.Resolve("provider-a", "session-a"); session.State == pool.StateReady {
		t.Fatalf("session state=%s, want a recorded breaker fault", session.State)
	}
}

// assertProviderCancelFrame checks a committed stream ended with the
// provider failure frame.
func assertProviderCancelFrame(t *testing.T, rec *httptest.ResponseRecorder) {
	t.Helper()
	if body := rec.Body.String(); !strings.Contains(body, `"reason":"provider_cancelled"`) {
		t.Fatalf("buyer stream lacks the provider failure frame: %s", body)
	}
}

// lateCancelContext is a buyer context whose cancel is observed only through
// Err: Done never closes, so the handler cannot take its buyer-gone select
// branch and must read the provider's end frame with the buyer already gone.
type lateCancelContext struct {
	context.Context
	gone atomic.Bool
}

func newLateCancelContext() *lateCancelContext {
	return &lateCancelContext{Context: context.Background()}
}

func (c *lateCancelContext) Done() <-chan struct{} { return nil }

func (c *lateCancelContext) Err() error {
	if c.gone.Load() {
		return context.Canceled
	}
	return nil
}

// The repro: the provider streams an unfinalized tool-call delta and then
// ends the stream "cancelled" while the buyer stays connected.
func TestProviderCancelOnPartialToolCallIsProviderFault(t *testing.T) {
	server, registry := providerCancelServer(t)
	result, attempt, rec, _ := runProviderCancel(t, server, providerCancelRun{chunks: []string{providerCancelPartialToolCall}, usage: providerCancelHonestUsage})
	if result != wsForwardComplete {
		t.Fatalf("result=%q", result)
	}
	assertProviderAbandon(t, registry, attempt, rec)
	assertProviderCancelFrame(t, rec)
	if attempt.EstimatedCompTokens == nil || *attempt.EstimatedCompTokens != 0 {
		t.Fatalf("estimate=%v, want 0 for an unfinalized tool call", attempt.EstimatedCompTokens)
	}
}

// A large reported usage with a receipt that claims exactly the delivered
// prefix (so it passes the delivered-bytes gate of the buyer-cancel path) is
// still not adopted, on a native and on a loopback (BYOM) runtime.
func TestProviderCancelForgedUsageNotAdopted(t *testing.T) {
	for _, source := range []string{"", "ollama_loopback"} {
		for _, data := range []string{providerCancelPartialToolCall, providerCancelPlainText} {
			probe, _ := providerCancelServer(t)
			_, probed, _, _ := runProviderCancel(t, probe, providerCancelRun{chunks: []string{data}, usage: providerCancelForgedUsage, runtimeSource: source})
			delivered := probed.SettlementOutput.OutputPrefixEndByte - probed.SettlementOutput.OutputPrefixStartByte
			receipt := forgedCancelReceipt(delivered)
			if got, ok := receiptDeliveredOutputBytes(receipt); !ok || got != delivered {
				t.Fatalf("control: forged receipt bytes=%d ok=%v, want %d", got, ok, delivered)
			}

			server, registry := providerCancelServer(t)
			run := providerCancelRun{chunks: []string{data}, usage: providerCancelForgedUsage, receipt: receipt, runtimeSource: source}
			_, attempt, rec, _ := runProviderCancel(t, server, run)
			assertProviderAbandon(t, registry, attempt, rec)
			assertProviderCancelFrame(t, rec)
		}
	}
}

// A provider cancel after plain text takes the mid-stream provider-error rule:
// breaker-qualifying, priced at zero for both parties.
func TestProviderCancelAfterPlainTextFollowsProviderErrorRule(t *testing.T) {
	server, registry := providerCancelServer(t)
	_, attempt, rec, _ := runProviderCancel(t, server, providerCancelRun{chunks: []string{providerCancelPlainText}, usage: providerCancelHonestUsage})
	assertProviderAbandon(t, registry, attempt, rec)
	assertProviderCancelFrame(t, rec)
	if got := attempt.SettlementOutput.Content; got != "Hello there" {
		t.Fatalf("delivered content=%q", got)
	}
}

// A provider that cancels before sending anything is the same fault, and
// because nothing was committed the request fails over: the handler returns
// wsForwardFailed without writing to the buyer.
func TestProviderCancelWithNothingDelivered(t *testing.T) {
	server, registry := providerCancelServer(t)
	result, attempt, rec, _ := runProviderCancel(t, server, providerCancelRun{usage: providerCancelHonestUsage, receipt: forgedCancelReceipt(0)})
	if result != wsForwardFailed {
		t.Fatalf("result=%q, want failed (pre-commit provider failure)", result)
	}
	assertProviderAbandon(t, registry, attempt, rec)
	if attempt.SettlementOutput.Content != "" {
		t.Fatalf("delivered content=%q, want empty", attempt.SettlementOutput.Content)
	}
	if rec.Body.Len() != 0 || rec.Header().Get("Content-Type") != "" {
		t.Fatalf("buyer response was committed: headers=%v body=%q", rec.Header(), rec.Body.String())
	}
	if tr := classifyStreamResult(result, statusForForwardResult(result), attempt); !tr.retryable || tr.committed {
		t.Fatalf("classified %+v, want a retryable uncommitted failure", tr)
	}
}

// End to end: the first provider cancels before any byte; the request fails
// over and the second provider serves it.
func TestProviderCancelBeforeFirstByteFailsOverToSecondProvider(t *testing.T) {
	registry := pool.NewRegistry(nil)
	registerWSStreamingTestProvider(registry, "p1", "s1", "model-a")
	registerWSStreamingTestProvider(registry, "p2", "s2", "model-a")
	var calls []string
	s := NewServer(registry, zerolog.Nop(), time.Unix(1716768000, 0),
		WithBreakerConfig(1, time.Minute),
		WithRoutingConfig(config.RoutingConfig{MaxRetries: 1, RetryPerAttemptTimeoutS: 5, StickyTTLS: 1800, StickyMaxEntries: 10000}),
		WithRelay(func(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool) (*providerws.RelayStream, error) {
			calls = append(calls, provider.ProviderID)
			chunks := make(chan providerws.InferenceResponseChunk, 2)
			done := make(chan providerws.InferenceResponseEnd, 1)
			if len(calls) == 1 {
				close(chunks)
				done <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: requestID, Status: "cancelled", Usage: json.RawMessage(providerCancelForgedUsage), Receipt: forgedCancelReceipt(0)}
			} else {
				chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: requestID, Seq: 0, Data: providerCancelPlainText}
				chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: requestID, Seq: 1, Data: `data: {"id":"c","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}` + "\n\n" + "data: [DONE]\n\n"}
				close(chunks)
				done <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: requestID, Status: "complete", ChunksSent: 2}
			}
			return &providerws.RelayStream{RequestID: requestID, Chunks: chunks, Done: done, Errors: make(chan error, 1)}, nil
		}, 10*time.Second),
	)
	req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"model-a","messages":[{"role":"user","content":"hello"}],"stream":true}`))
	req.Header.Set("X-MacProvider-Retry", "1")
	rr := httptest.NewRecorder()
	s.Handler().ServeHTTP(rr, req)

	if len(calls) != 2 || calls[0] == calls[1] {
		t.Fatalf("relay calls=%v, want the request to fail over to the other provider (status=%d body=%s)", calls, rr.Code, rr.Body.String())
	}
	if rr.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", rr.Code, rr.Body.String())
	}
	body := rr.Body.String()
	if !strings.Contains(body, "Hello there") || strings.Contains(body, "provider_cancelled") || strings.Contains(body, `"error"`) {
		t.Fatalf("body=%s, want the second provider's stream with no error frame", body)
	}
	if rr.Header().Get("X-MacProvider-Provider") != calls[1] {
		t.Fatalf("served by %q, want %q", rr.Header().Get("X-MacProvider-Provider"), calls[1])
	}
	for _, p := range registry.Snapshot() {
		if p.ProviderID == calls[0] && p.State == pool.StateReady {
			t.Fatalf("cancelling provider %s still ready, want a breaker fault", p.ProviderID)
		}
		if p.ProviderID == calls[1] && p.State != pool.StateReady {
			t.Fatalf("serving provider %s state=%s, want ready", p.ProviderID, p.State)
		}
	}
}

// providerCancelRelay is a relay whose provider ends "cancelled" with forged
// usage and a receipt that passes the delivered-bytes gate (nothing was
// delivered). gone, when set, marks the buyer gone before the end frame.
func providerCancelRelay(requestID string, gone *lateCancelContext) *providerws.RelayStream {
	chunks := make(chan providerws.InferenceResponseChunk)
	done := make(chan providerws.InferenceResponseEnd, 1)
	if gone != nil {
		gone.gone.Store(true)
	}
	done <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: requestID, Status: "cancelled",
		Usage: json.RawMessage(providerCancelForgedUsage), Receipt: forgedCancelReceipt(0), TerminalStateTSUnixMS: time.Now().UTC().UnixMilli()}
	return &providerws.RelayStream{RequestID: requestID, Chunks: chunks, Done: done, Errors: make(chan error, 1)}
}

// The non-streaming path books a provider-sent cancel the same way: a
// provider_error with a breaker fault, priced at zero, no usage or receipt
// adopted, and a provider_error response instead of an empty 200.
func TestProviderCancelNonStreamingIsProviderFault(t *testing.T) {
	for _, source := range []string{"", "ollama_loopback"} {
		server, registry := providerCancelServer(t)
		requestID := "req-provider-cancel-nonstream"
		req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil)
		rec := httptest.NewRecorder()
		provider := pool.Provider{ProviderID: "provider-a", AssignedID: "session-a", RuntimeSource: source}
		result, attempt := server.forwardWSNonStreaming(rec, req, requestID, provider, providerCancelRelay(requestID, nil), nil, nil, &forwardState{}, 0)
		if result != wsForwardFailed {
			t.Fatalf("source=%q result=%q, want failed", source, result)
		}
		assertProviderAbandon(t, registry, attempt, rec)
		if rec.Code != http.StatusBadGateway || !strings.Contains(rec.Body.String(), `"provider_error"`) {
			t.Fatalf("source=%q response=%d %s, want 502 provider_error", source, rec.Code, rec.Body.String())
		}
	}
}

// The buffered stream path books a provider-sent cancel the same way and,
// with nothing written, fails over.
func TestProviderCancelBufferedStreamIsProviderFault(t *testing.T) {
	for _, source := range []string{"", "ollama_loopback"} {
		server, registry := providerCancelServer(t)
		requestID := "req-provider-cancel-buffered"
		req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil)
		rec := httptest.NewRecorder()
		provider := pool.Provider{ProviderID: "provider-a", AssignedID: "session-a", RuntimeSource: source}
		result, attempt := server.forwardWSStreamingBuffered(rec, req, requestID, provider, providerCancelRelay(requestID, nil), streamingModeBufferedKillSwitch, "buyer", &forwardState{}, 0)
		if result != wsForwardFailed {
			t.Fatalf("source=%q result=%q, want failed", source, result)
		}
		assertProviderAbandon(t, registry, attempt, rec)
		if rec.Body.Len() != 0 {
			t.Fatalf("source=%q buffered stream wrote %q, want nothing", source, rec.Body.String())
		}
	}
}

// A "cancelled" end that arrives after the buyer left stays a buyer_cancel on
// the non-streaming and buffered paths: no breaker fault, no provider_error.
func TestBuyerGoneCancelNonStreamingAndBufferedStayBuyerCancel(t *testing.T) {
	paths := map[string]func(*Server, *httptest.ResponseRecorder, *http.Request, *providerws.RelayStream) (wsForwardResult, requestLogAttempt){
		"non_streaming": func(s *Server, rec *httptest.ResponseRecorder, req *http.Request, relay *providerws.RelayStream) (wsForwardResult, requestLogAttempt) {
			return s.forwardWSNonStreaming(rec, req, relay.RequestID, pool.Provider{ProviderID: "provider-a", AssignedID: "session-a"}, relay, nil, nil, &forwardState{}, 0)
		},
		"buffered": func(s *Server, rec *httptest.ResponseRecorder, req *http.Request, relay *providerws.RelayStream) (wsForwardResult, requestLogAttempt) {
			return s.forwardWSStreamingBuffered(rec, req, relay.RequestID, pool.Provider{ProviderID: "provider-a", AssignedID: "session-a"}, relay, streamingModeBufferedKillSwitch, "buyer", &forwardState{}, 0)
		},
	}
	for name, forward := range paths {
		server, registry := providerCancelServer(t)
		ctx := newLateCancelContext()
		relay := providerCancelRelay("req-buyer-gone-"+name, ctx)
		req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil).WithContext(ctx)
		_, attempt := forward(server, httptest.NewRecorder(), req, relay)
		if attempt.SettlementOutput == nil || attempt.SettlementOutput.TerminalState != billing.TerminalStateBuyerCancel {
			t.Fatalf("%s: settlement output=%+v, want buyer_cancel", name, attempt.SettlementOutput)
		}
		if attempt.ErrorCode == "provider_cancelled" {
			t.Fatalf("%s: buyer-gone cancel booked as a provider cancel", name)
		}
		if session, _ := registry.Resolve("provider-a", "session-a"); session.State != pool.StateReady {
			t.Fatalf("%s: session state=%s, want no breaker fault", name, session.State)
		}
	}
}

// A buyer that disconnected is still a buyer_cancel over the delivered prefix,
// with no breaker fault, when the provider's "cancelled" end reaches this
// handler. The buyer context reports the cancel only through Err, so the
// handler deterministically reads the end frame with the buyer already gone
// instead of racing its buyer-gone branch.
func TestBuyerCancelStillSettlesDeliveredPrefix(t *testing.T) {
	server, registry := providerCancelServer(t)
	ctx := newLateCancelContext()
	// The trailing comment is a sync point: its send returns only after the
	// handler wrote the text, so the buyer disconnects after receiving it and
	// before the end frame is sent.
	result, attempt, _, _ := runProviderCancel(t, server, providerCancelRun{chunks: []string{providerCancelPlainText, ": ping\n\n"}, usage: providerCancelHonestUsage, ctx: ctx, afterChunks: func() { ctx.gone.Store(true) }})
	if result != wsForwardComplete {
		t.Fatalf("result=%q, want complete (end frame read with the buyer gone)", result)
	}
	if attempt.SettlementOutput == nil || attempt.SettlementOutput.TerminalState != billing.TerminalStateBuyerCancel {
		t.Fatalf("settlement output=%+v, want buyer_cancel", attempt.SettlementOutput)
	}
	if attempt.SettlementOutput.Content != "Hello there" {
		t.Fatalf("delivered content=%q", attempt.SettlementOutput.Content)
	}
	if attempt.FaultFlag == billing.FaultBreakerQualifying {
		t.Fatalf("buyer cancel recorded a provider fault")
	}
	if attempt.EstimatedCompTokens == nil || *attempt.EstimatedCompTokens <= 0 {
		t.Fatalf("estimate=%v, want the delivered prefix billable", attempt.EstimatedCompTokens)
	}
	if priced := priceAttempt(attempt); priced.GrossCredits <= 0 {
		t.Fatalf("priced gross=%d, want the delivered prefix billed", priced.GrossCredits)
	}
	if session, _ := registry.Resolve("provider-a", "session-a"); session.State != pool.StateReady {
		t.Fatalf("session state=%s, want no breaker fault", session.State)
	}
}
