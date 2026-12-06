package buyer

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
)

// A buffered stream delivered none of the turn's text: it settles like a
// non-streaming tool_calls_dropped (SPEC-018 §3.1.1).
func TestWSBufferedToolCallsDroppedIsBilled(t *testing.T) {
	const message = "The model's tool calls were all dropped and it wrote no other content: rm_rf (undeclared_function)."
	chunks := make(chan providerws.InferenceResponseChunk, 1)
	chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: "req-ws", Data: "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"thinking\"}}]}\n\n"}
	close(chunks)
	done := make(chan providerws.InferenceResponseEnd, 1)
	done <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: "req-ws", Status: toolCallsDroppedCode, Error: message, Usage: json.RawMessage(`{"prompt_tokens":5,"completion_tokens":40,"total_tokens":45}`), Receipt: "tuple.sig"}
	relay := &providerws.RelayStream{RequestID: "req-ws", Chunks: chunks, Done: done, Errors: make(chan error, 1)}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req := httptest.NewRequest("POST", "/v1/chat/completions", nil).WithContext(ctx)
	rec := httptest.NewRecorder()
	result, attempt := (&Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}).forwardWSStreamingBuffered(rec, req, "req-ws", pool.Provider{ProviderID: "provider-a"}, relay, streamingModeBufferedKillSwitch, "buyer", &forwardState{toolCallsDroppedAccepted: true}, 0)
	if result != wsForwardComplete {
		t.Fatalf("result=%q, want complete: a dropped-call turn is not failed over", result)
	}
	if attempt.ErrorCode != toolCallsDroppedCode || attempt.FaultFlag != billing.FaultNone || attempt.SettlementOutput == nil || attempt.SettlementOutput.TerminalState != billing.TerminalStateNormalDone {
		t.Fatalf("attempt=%+v, want a billed normal_done tool_calls_dropped", attempt)
	}
	if attempt.PromptTokens == nil || *attempt.PromptTokens != 5 || attempt.CompletionTokens == nil || *attempt.CompletionTokens != 40 {
		t.Fatalf("attempt usage prompt=%v completion=%v, want 5/40", attempt.PromptTokens, attempt.CompletionTokens)
	}
	// R2-SEC-1: the provider's receipt goes to the verifier with the attempt.
	if attempt.SettlementReceipt != "tuple.sig" {
		t.Fatalf("settlement receipt=%q, want the end frame's", attempt.SettlementReceipt)
	}
	want := min(*reportedCompletionCeiling(req, message), 40)
	if attempt.EstimatedCompTokens == nil || *attempt.EstimatedCompTokens != *reportedCompletionCeiling(req, message) {
		t.Fatalf("estimate=%v, want the delivered message's ceiling", attempt.EstimatedCompTokens)
	}
	body := rec.Body.String()
	if !strings.Contains(body, `"completion_tokens":`+strconv.FormatInt(want, 10)) || !strings.Contains(body, `"code":"tool_calls_dropped"`) || !strings.Contains(body, "rm_rf (undeclared_function)") || !strings.HasSuffix(body, "data: [DONE]\n\n") {
		t.Fatalf("body=%s, want usage %d, the named error and [DONE]", body, want)
	}
	if strings.Contains(body, "thinking") {
		t.Fatalf("body=%s: the undelivered buffered reasoning must not be sent after the error decision", body)
	}
}

func TestToolCallsDroppedMessageIsSanitizedAndCapped(t *testing.T) {
	if got := toolCallsDroppedMessage("a\x1b[31mb\nc\u0085d"); got != "a[31mbcd" {
		t.Fatalf("control characters kept: %q", got)
	}
	if got := toolCallsDroppedMessage(""); got != toolCallsDroppedFallbackMessage {
		t.Fatalf("empty message=%q", got)
	}
	if got := toolCallsDroppedMessage("\xff"); got != toolCallsDroppedFallbackMessage {
		t.Fatalf("invalid UTF-8 message=%q", got)
	}
	long := toolCallsDroppedMessage(strings.Repeat("é", 5000))
	if len(long) > toolCallsDroppedMessageMaxBytes || !utf8.ValidString(long) {
		t.Fatalf("long message len=%d valid=%v", len(long), utf8.ValidString(long))
	}
}

// The usage the buyer surface carries is the ledger's billable usage.
func TestToolCallsDroppedBilledUsageMatchesTheLedgerClamp(t *testing.T) {
	five, forty, ten := int64(5), int64(40), int64(10)
	attempt := requestLogAttempt{PromptTokens: &five, CompletionTokens: &forty, EstimatedCompTokens: &ten}
	if p, _, _, c := toolCallsDroppedBilledUsage(&attempt, &forwardState{}, 0); p != 5 || c != 10 {
		t.Fatalf("usage=%d/%d, want 5/10", p, c)
	}
	missing := requestLogAttempt{EstimatedCompTokens: &ten}
	if p, _, _, c := toolCallsDroppedBilledUsage(&missing, &forwardState{estimatedTokens: 7}, 0); p != 7 || c != 10 || missing.PromptTokens == nil || *missing.PromptTokens != 7 {
		t.Fatalf("usage=%d/%d prompt=%v, want the request estimate recorded and returned", p, c, missing.PromptTokens)
	}
}

// R2-SEC-4: a buffered dropped-call reply the buyer did not receive is a
// buyer_cancel over the empty prefix, as a buffered completed reply is.
func TestWSBufferedToolCallsDroppedWriteFailureIsABuyerCancel(t *testing.T) {
	chunks := make(chan providerws.InferenceResponseChunk)
	close(chunks)
	done := make(chan providerws.InferenceResponseEnd, 1)
	done <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: "req-ws", Status: toolCallsDroppedCode, Error: "dropped", Usage: json.RawMessage(`{"prompt_tokens":5,"completion_tokens":40,"total_tokens":45}`), Receipt: "tuple.sig"}
	relay := &providerws.RelayStream{RequestID: "req-ws", Chunks: chunks, Done: done, Errors: make(chan error, 1)}
	req := httptest.NewRequest("POST", "/v1/chat/completions", nil)
	w := &failingWriter{ResponseRecorder: httptest.NewRecorder(), accept: 0}
	result, attempt := (&Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}).forwardWSStreamingBuffered(w, req, "req-ws", pool.Provider{ProviderID: "provider-a"}, relay, streamingModeBufferedKillSwitch, "buyer", &forwardState{toolCallsDroppedAccepted: true}, 0)
	if result != wsForwardCancelled {
		t.Fatalf("result=%q, want cancelled", result)
	}
	out := attempt.SettlementOutput
	if out == nil || out.TerminalState != billing.TerminalStateBuyerCancel || out.Content != "" {
		t.Fatalf("settlement output=%+v, want buyer_cancel over the empty prefix", out)
	}
	if attempt.ErrorCode == toolCallsDroppedCode || attempt.SettlementReceipt != "" || attempt.FaultFlag != billing.FaultNone {
		t.Fatalf("attempt=%+v, want an unbilled buyer cancel with no normal_done receipt", attempt)
	}
}

// R2-SEC-2: the code is accepted only for a declared-tools, auto, non-
// structured request; otherwise it takes the existing fault path with no
// usage, receipt or retry override.
func TestToolCallsDroppedEndForRequestGate(t *testing.T) {
	retry := false
	end := providerws.InferenceResponseEnd{Status: toolCallsDroppedCode, Error: "dropped", Usage: json.RawMessage(`{"prompt_tokens":5}`), Receipt: "a.b", Retryable: &retry}
	if got := toolCallsDroppedEndForRequest(end, &forwardState{toolCallsDroppedAccepted: true}); got.Status != toolCallsDroppedCode || got.Receipt != "a.b" {
		t.Fatalf("accepted end rewritten: %+v", got)
	}
	got := toolCallsDroppedEndForRequest(end, &forwardState{})
	if got.Status != "error_internal" || got.Usage != nil || got.Receipt != "" || got.Retryable != nil {
		t.Fatalf("rejected end=%+v, want a bare error_internal", got)
	}
	got = toolCallsDroppedEndForRequest(end, &forwardState{toolSelection: &toolSelectionPolicy{}})
	if got.Status != "tool_selection_validation_failed" || got.Usage != nil || got.Receipt != "" {
		t.Fatalf("guaranteed-mode end=%+v, want tool_selection_validation_failed", got)
	}
	other := providerws.InferenceResponseEnd{Status: "complete", Receipt: "a.b"}
	if got := toolCallsDroppedEndForRequest(other, &forwardState{}); got.Status != "complete" || got.Receipt != "a.b" {
		t.Fatalf("other status rewritten: %+v", got)
	}
}
