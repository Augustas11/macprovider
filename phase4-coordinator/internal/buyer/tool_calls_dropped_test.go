package buyer_test

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/buyer"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
)

// SPEC-018 §3.1.1: an auto tool_choice turn whose tool calls were all dropped
// ends in tool_calls_dropped. The model ran the turn, so it settles like a
// completed reply: the buyer is charged and the provider credited from the
// provider's usage, the attempt is a normal_done with no breaker fault, it is
// never retried, and the buyer sees the provider's message naming the calls.

const droppedCallsMessage = `The model's tool calls were all dropped and it wrote no other content: rm_rf (undeclared_function), "read" (malformed_call). No tool call was returned; the same request may fail the same way.`

const droppedCallsUsage = `{"prompt_tokens":5,"cached_prompt_tokens":0,"completion_tokens":40,"total_tokens":45,"completion_tokens_details":{"reasoning_tokens":30}}`

func droppedCallsEnd(requestID string) providerws.InferenceResponseEnd {
	retry := false
	return providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: requestID, Status: "tool_calls_dropped", Error: droppedCallsMessage, Retryable: &retry, Usage: json.RawMessage(droppedCallsUsage)}
}

type droppedCallsLedger struct {
	status       int64
	prompt       sql.NullInt64
	completion   sql.NullInt64
	estimate     sql.NullInt64
	usageSource  string
	gross        int64
	provider     int64
	faultFlag    string
	terminal     string
	attemptCount int64
}

func queryDroppedCallsLedger(t *testing.T, dbPath string) droppedCallsLedger {
	t.Helper()
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer db.Close()
	var l droppedCallsLedger
	if err := db.QueryRow(`SELECT COUNT(*) FROM ledger_request_credits`).Scan(&l.attemptCount); err != nil {
		t.Fatalf("count ledger: %v", err)
	}
	if err := db.QueryRow(`SELECT status, prompt_tokens, completion_tokens, estimated_completion_tokens, usage_source, gross_credits, provider_credits, fault_flag FROM ledger_request_credits`).
		Scan(&l.status, &l.prompt, &l.completion, &l.estimate, &l.usageSource, &l.gross, &l.provider, &l.faultFlag); err != nil {
		t.Fatalf("query ledger: %v", err)
	}
	if err := db.QueryRow(`SELECT terminal_state FROM settlement_attempt_outputs`).Scan(&l.terminal); err != nil {
		t.Fatalf("query attempt output: %v", err)
	}
	return l
}

func assertDroppedCallsBilled(t *testing.T, l droppedCallsLedger, wantStatus, wantCompletion int64) {
	t.Helper()
	if l.attemptCount != 1 {
		t.Fatalf("ledger rows=%d, want 1: tool_calls_dropped is never retried", l.attemptCount)
	}
	if l.status != wantStatus {
		t.Fatalf("ledger status=%d, want %d", l.status, wantStatus)
	}
	if l.faultFlag != billing.FaultNone {
		t.Fatalf("fault_flag=%q, want none: a dropped-call turn is not a provider fault", l.faultFlag)
	}
	if l.terminal != billing.TerminalStateNormalDone {
		t.Fatalf("terminal_state=%q, want normal_done", l.terminal)
	}
	if !l.prompt.Valid || l.prompt.Int64 != 5 || !l.completion.Valid || l.completion.Int64 != 40 {
		t.Fatalf("ledger usage prompt=%v completion=%v, want the provider's 5/40", l.prompt, l.completion)
	}
	billed := l.completion.Int64
	if l.estimate.Valid && l.estimate.Int64 < billed {
		billed = l.estimate.Int64
	}
	if billed != wantCompletion {
		t.Fatalf("billable completion=%d (estimate %v), want %d", billed, l.estimate, wantCompletion)
	}
	if l.gross <= 0 || l.provider <= 0 {
		t.Fatalf("gross_credits=%d provider_credits=%d, want the buyer charged and the provider credited", l.gross, l.provider)
	}
}

type droppedCallsError struct {
	Error struct {
		Message       string `json:"message"`
		Type          string `json:"type"`
		Code          string `json:"code"`
		Retryable     bool   `json:"retryable"`
		SettlementRan bool   `json:"settlement_ran"`
	} `json:"error"`
	Usage *struct {
		PromptTokens     int64 `json:"prompt_tokens"`
		CompletionTokens int64 `json:"completion_tokens"`
		TotalTokens      int64 `json:"total_tokens"`
	} `json:"usage"`
}

func assertDroppedCallsError(t *testing.T, e droppedCallsError) {
	t.Helper()
	if e.Error.Code != "tool_calls_dropped" || e.Error.Retryable || !e.Error.SettlementRan || e.Error.Type != "upstream_provider_error" {
		t.Fatalf("error=%+v, want non-retryable settled tool_calls_dropped", e.Error)
	}
	if e.Error.Message != droppedCallsMessage {
		t.Fatalf("message=%q, want the provider's message naming the dropped calls", e.Error.Message)
	}
}

func TestWSNonStreamingToolCallsDroppedIsBilledAndNamesTheCalls(t *testing.T) {
	ceiling := buyer.TextCompletionCeilingForTest(droppedCallsMessage)
	want := min(ceiling, 40)
	for name, negotiated := range map[string]bool{"record before write": false, "trailer finality": true} {
		t.Run(name, func(t *testing.T) {
			var dispatches atomic.Int32
			h := newBuyerCancelHarness(t, "tool-calls-dropped-nonstream-catalog", func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream {
				dispatches.Add(1)
				chunks := make(chan providerws.InferenceResponseChunk)
				close(chunks)
				done := make(chan providerws.InferenceResponseEnd, 1)
				done <- droppedCallsEnd(requestID)
				return &providerws.RelayStream{RequestID: requestID, Chunks: chunks, Done: done, Errors: make(chan error, 1)}
			})
			rec := httptest.NewRecorder()
			postNonStreaming(h.server, h.ctx, deliveredOnlyChatBody, rec, negotiated)
			if rec.Code != http.StatusBadGateway {
				t.Fatalf("status=%d body=%s", rec.Code, rec.Body.String())
			}
			var body droppedCallsError
			if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
				t.Fatalf("body %q: %v", rec.Body.String(), err)
			}
			assertDroppedCallsError(t, body)
			if body.Usage == nil || body.Usage.PromptTokens != 5 || body.Usage.CompletionTokens != want || body.Usage.TotalTokens != 5+want {
				t.Fatalf("body usage=%+v, want 5/%d: the gateway debits what the ledger bills", body.Usage, want)
			}
			if got := dispatches.Load(); got != 1 {
				t.Fatalf("dispatches=%d, want 1", got)
			}
			assertDroppedCallsBilled(t, queryDroppedCallsLedger(t, h.dbPath), http.StatusBadGateway, want)
		})
	}
}

func TestWSStreamingToolCallsDroppedAfterReasoningIsBilledAndNamesTheCalls(t *testing.T) {
	reasoning := strings.Repeat("Let me think about which tool to call. ", 20)
	var dispatches atomic.Int32
	h := newBuyerCancelHarness(t, "tool-calls-dropped-stream-catalog", func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream {
		dispatches.Add(1)
		chunks := make(chan providerws.InferenceResponseChunk, 1)
		chunk, _ := json.Marshal(map[string]any{"id": "c", "object": "chat.completion.chunk", "choices": []any{map[string]any{"index": 0, "delta": map[string]any{"reasoning_content": reasoning}}}})
		chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: requestID, Data: "data: " + string(chunk) + "\n\n"}
		close(chunks)
		done := make(chan providerws.InferenceResponseEnd, 1)
		done <- droppedCallsEnd(requestID)
		return &providerws.RelayStream{RequestID: requestID, Chunks: chunks, Done: done, Errors: make(chan error, 1)}
	})
	rr := h.post(t, []byte(strings.Replace(deliveredOnlyChatBody, `"model":"model-a"`, `"model":"model-a","stream":true`, 1)))
	if rr.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", rr.Code, rr.Body.String())
	}
	if got := dispatches.Load(); got != 1 {
		t.Fatalf("dispatches=%d, want 1", got)
	}
	var events []string
	for _, line := range strings.Split(rr.Body.String(), "\n") {
		if data, ok := strings.CutPrefix(line, "data: "); ok {
			events = append(events, data)
		}
	}
	if len(events) < 4 || events[len(events)-1] != "[DONE]" {
		t.Fatalf("events=%q, want reasoning, usage, error, [DONE]", events)
	}
	if !strings.Contains(events[0], "Let me think") {
		t.Fatalf("first event=%q, want the streamed reasoning", events[0])
	}
	var usage struct {
		Choices []any `json:"choices"`
		Usage   struct {
			PromptTokens     int64 `json:"prompt_tokens"`
			CompletionTokens int64 `json:"completion_tokens"`
		} `json:"usage"`
	}
	if err := json.Unmarshal([]byte(events[len(events)-3]), &usage); err != nil || usage.Choices == nil || len(usage.Choices) != 0 {
		t.Fatalf("usage event=%q err=%v, want a choices:[] usage chunk", events[len(events)-3], err)
	}
	if usage.Usage.PromptTokens != 5 || usage.Usage.CompletionTokens != 40 {
		t.Fatalf("stream usage=%+v, want the provider's 5/40 (the streamed reasoning covers it)", usage.Usage)
	}
	var errEvent droppedCallsError
	if err := json.Unmarshal([]byte(events[len(events)-2]), &errEvent); err != nil {
		t.Fatalf("error event=%q: %v", events[len(events)-2], err)
	}
	assertDroppedCallsError(t, errEvent)
	if errEvent.Usage != nil {
		t.Fatalf("error event carries usage; SPEC-006 §17.7.1 keeps the terminal envelope standalone")
	}
	assertDroppedCallsBilled(t, queryDroppedCallsLedger(t, h.dbPath), http.StatusOK, 40)
}

func TestWSStreamingToolCallsDroppedBeforeAnyOutputIsBilledNotRetried(t *testing.T) {
	var dispatches atomic.Int32
	h := newBuyerCancelHarness(t, "tool-calls-dropped-precommit-catalog", func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream {
		dispatches.Add(1)
		chunks := make(chan providerws.InferenceResponseChunk)
		close(chunks)
		done := make(chan providerws.InferenceResponseEnd, 1)
		done <- droppedCallsEnd(requestID)
		return &providerws.RelayStream{RequestID: requestID, Chunks: chunks, Done: done, Errors: make(chan error, 1)}
	})
	rr := h.post(t, []byte(strings.Replace(deliveredOnlyChatBody, `"model":"model-a"`, `"model":"model-a","stream":true`, 1)))
	if rr.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", rr.Code, rr.Body.String())
	}
	if got := dispatches.Load(); got != 1 {
		t.Fatalf("dispatches=%d, want 1", got)
	}
	if !strings.Contains(rr.Body.String(), `"code":"tool_calls_dropped"`) || !strings.Contains(rr.Body.String(), "rm_rf (undeclared_function)") {
		t.Fatalf("body=%s, want the tool_calls_dropped error naming the calls", rr.Body.String())
	}
	want := min(buyer.TextCompletionCeilingForTest(droppedCallsMessage), 40)
	assertDroppedCallsBilled(t, queryDroppedCallsLedger(t, h.dbPath), http.StatusOK, want)
}

// A guaranteed (required/named) selection failure keeps its zero price.
func TestWSNonStreamingToolSelectionFailureStaysUnpriced(t *testing.T) {
	h := newBuyerCancelHarness(t, "tool-selection-unpriced-catalog", func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream {
		chunks := make(chan providerws.InferenceResponseChunk)
		close(chunks)
		done := make(chan providerws.InferenceResponseEnd, 1)
		retry := false
		done <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: requestID, Status: "tool_selection_validation_failed", Error: "required tool call missing", Retryable: &retry, Usage: json.RawMessage(droppedCallsUsage)}
		return &providerws.RelayStream{RequestID: requestID, Chunks: chunks, Done: done, Errors: make(chan error, 1)}
	})
	rec := httptest.NewRecorder()
	postNonStreaming(h.server, h.ctx, deliveredOnlyChatBody, rec, false)
	if rec.Code != http.StatusBadGateway || !strings.Contains(rec.Body.String(), `"code":"tool_selection_validation_failed"`) {
		t.Fatalf("status=%d body=%s", rec.Code, rec.Body.String())
	}
	db, err := sql.Open("sqlite", h.dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer db.Close()
	rows, err := db.Query(`SELECT gross_credits, provider_credits, fault_flag FROM ledger_request_credits`)
	if err != nil {
		t.Fatalf("query ledger: %v", err)
	}
	defer rows.Close()
	for rows.Next() {
		var gross, provider int64
		var fault string
		if err := rows.Scan(&gross, &provider, &fault); err != nil {
			t.Fatalf("scan: %v", err)
		}
		if gross != 0 || provider != 0 || fault != billing.FaultBreakerQualifying {
			t.Fatalf("guaranteed failure priced: gross=%d provider=%d fault=%s", gross, provider, fault)
		}
	}
}
