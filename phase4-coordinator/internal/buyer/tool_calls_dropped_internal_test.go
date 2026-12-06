package buyer

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
)

func bufferedToolCallsDroppedRelay(data ...string) *providerws.RelayStream {
	chunks := make(chan providerws.InferenceResponseChunk, len(data))
	for _, d := range data {
		chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: "req-ws", Data: d}
	}
	close(chunks)
	done := make(chan providerws.InferenceResponseEnd, 1)
	done <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: "req-ws", Status: toolCallsDroppedCode, Error: "The model's tool calls were all dropped and it wrote no other content: rm_rf (undeclared_function).", Usage: json.RawMessage(`{"prompt_tokens":5,"completion_tokens":40,"total_tokens":45}`), Receipt: "tuple.sig"}
	return &providerws.RelayStream{RequestID: "req-ws", Chunks: chunks, Done: done, Errors: make(chan error, 1)}
}

const (
	bufferedDroppedReasoning = "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"thinking\"}}]}\n\n"
	bufferedDroppedNewline   = "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\\n\"}}]}\n\n"
)

// A buffered stream delivers what it buffered (reasoning and whitespace
// content), then the error, as the incremental path does, and binds that
// delivered content to the normal_done output the provider's receipt signs
// (SPEC-018 §3.1.1, R3-1).
func TestWSBufferedToolCallsDroppedIsBilled(t *testing.T) {
	relay := bufferedToolCallsDroppedRelay(bufferedDroppedReasoning, bufferedDroppedNewline)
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
	if out := attempt.SettlementOutput; out.Content != "\n" || out.OutputPrefixEndByte != 1 {
		t.Fatalf("settlement output content=%q end=%d body=%s, want the delivered whitespace content the receipt signs", out.Content, out.OutputPrefixEndByte, rec.Body.String())
	}
	if attempt.PromptTokens == nil || *attempt.PromptTokens != 5 || attempt.CompletionTokens == nil || *attempt.CompletionTokens != 40 {
		t.Fatalf("attempt usage prompt=%v completion=%v, want 5/40", attempt.PromptTokens, attempt.CompletionTokens)
	}
	// R2-SEC-1: the provider's receipt goes to the verifier with the attempt.
	if attempt.SettlementReceipt != "tuple.sig" {
		t.Fatalf("settlement receipt=%q, want the end frame's", attempt.SettlementReceipt)
	}
	if attempt.EstimatedCompTokens == nil {
		t.Fatalf("estimate missing")
	}
	want := min(*attempt.EstimatedCompTokens, 40)
	body := rec.Body.String()
	reasoning, content, errAt := strings.Index(body, "thinking"), strings.Index(body, `"content":"\n"`), strings.Index(body, `"code":"tool_calls_dropped"`)
	if reasoning < 0 || content < reasoning || errAt < content {
		t.Fatalf("body=%s, want the buffered reasoning and content, then the error", body)
	}
	if !strings.Contains(body, `"completion_tokens":`+strconv.FormatInt(want, 10)) || !strings.Contains(body, "rm_rf (undeclared_function)") || !strings.HasSuffix(body, "data: [DONE]\n\n") {
		t.Fatalf("body=%s, want usage %d, the named error and [DONE]", body, want)
	}
}

// With nothing buffered, the completion is bounded by the delivered message.
func TestWSBufferedToolCallsDroppedWithNothingBufferedIsBoundedByTheMessage(t *testing.T) {
	relay := bufferedToolCallsDroppedRelay()
	req := httptest.NewRequest("POST", "/v1/chat/completions", nil)
	rec := httptest.NewRecorder()
	result, attempt := (&Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}).forwardWSStreamingBuffered(rec, req, "req-ws", pool.Provider{ProviderID: "provider-a"}, relay, streamingModeBufferedKillSwitch, "buyer", &forwardState{toolCallsDroppedAccepted: true}, 0)
	message := "The model's tool calls were all dropped and it wrote no other content: rm_rf (undeclared_function)."
	if result != wsForwardComplete || attempt.EstimatedCompTokens == nil || *attempt.EstimatedCompTokens != *reportedCompletionCeiling(req, message) {
		t.Fatalf("result=%q estimate=%v, want complete bounded by the message ceiling", result, attempt.EstimatedCompTokens)
	}
	if out := attempt.SettlementOutput; out == nil || out.Content != "" || out.TerminalState != billing.TerminalStateNormalDone {
		t.Fatalf("settlement output=%+v, want normal_done over the empty delivered output", out)
	}
}

// ADV3-1 / R3-2: a buffered dropped-call turn that opened a tool call sends
// nothing of it and is free: no usage, no receipt, no breaker-qualifying
// fault and no malformed-stream downgrade (an honest Qwen turn ends so).
func TestWSBufferedToolCallsDroppedAfterAnOpenedCallIsFreeAndNoFault(t *testing.T) {
	opened := "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"pa\"}}]}}]}\n\n"
	server := &Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}, streamingDowngrade: newStreamingDowngradeStore(), now: time.Now}
	for i := 0; i < 3; i++ {
		req := httptest.NewRequest("POST", "/v1/chat/completions", nil)
		rec := httptest.NewRecorder()
		result, attempt := server.forwardWSStreamingBuffered(rec, req, "req-ws", pool.Provider{ProviderID: "provider-a"}, bufferedToolCallsDroppedRelay(opened), streamingModeBufferedKillSwitch, "buyer", &forwardState{toolCallsDroppedAccepted: true}, 0)
		if result != wsForwardFailed || attempt.ErrorCode != "tool_call_final_close_failed" || attempt.FaultFlag != billing.FaultNone {
			t.Fatalf("result=%q attempt=%+v, want the tool_call_final_close_failed attempt with no fault", result, attempt)
		}
		if attempt.SettlementReceipt != "" || attempt.PromptTokens != nil || attempt.CompletionTokens != nil || attempt.EstimatedCompTokens != nil {
			t.Fatalf("attempt=%+v, want no receipt and no usage: the buyer pays nothing", attempt)
		}
		if rec.Body.Len() != 0 {
			t.Fatalf("body=%s, want nothing sent", rec.Body.String())
		}
	}
	if server.streamingDowngrade.isDowngraded("buyer", "provider-a", time.Now()) {
		t.Fatalf("buyer downgraded: the turn must not count as a malformed stream")
	}
}

// R3-SEC-2: a buffered dropped-call reply whose flush fails did not reach
// the buyer: a buyer_cancel, never the provider's normal_done.
func TestWSBufferedToolCallsDroppedFlushFailureIsABuyerCancel(t *testing.T) {
	relay := bufferedToolCallsDroppedRelay()
	req := httptest.NewRequest("POST", "/v1/chat/completions", nil)
	w := failingFlushWriter{ResponseRecorder: httptest.NewRecorder()}
	result, attempt := (&Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}).forwardWSStreamingBuffered(w, req, "req-ws", pool.Provider{ProviderID: "provider-a"}, relay, streamingModeBufferedKillSwitch, "buyer", &forwardState{toolCallsDroppedAccepted: true}, 0)
	if result != wsForwardCancelled {
		t.Fatalf("result=%q, want cancelled", result)
	}
	if out := attempt.SettlementOutput; out == nil || out.TerminalState != billing.TerminalStateBuyerCancel {
		t.Fatalf("settlement output=%+v, want buyer_cancel", out)
	}
	if attempt.ErrorCode == toolCallsDroppedCode || attempt.SettlementReceipt != "" || attempt.FaultFlag != billing.FaultNone {
		t.Fatalf("attempt=%+v, want an unbilled buyer cancel with no normal_done receipt", attempt)
	}
}

// R3-SEC-1: the completion ceiling of an undelivered dropped-call turn does
// not grow with provider padding past the longest honest message, and the
// longest honest message is never clipped.
func TestToolCallsDroppedCeilingIgnoresMessagePadding(t *testing.T) {
	req := httptest.NewRequest("POST", "/v1/chat/completions", nil)
	names := make([]string, 16)
	for i := range names {
		names[i] = strings.Repeat("9", 64) + " (undeclared_function)"
	}
	// The Swift provider's longest message (droppedToolCallsError).
	honest := "The model's tool calls were all dropped and it wrote no other content: " + strings.Join(names, ", ") + ", and 9223372036854775807 more. No tool call was returned; the same request may fail the same way."
	if len(honest) > toolCallsDroppedHonestMessageMaxBytes {
		t.Fatalf("honest message %d bytes, budget %d", len(honest), toolCallsDroppedHonestMessageMaxBytes)
	}
	if got, full := *toolCallsDroppedCompletionCeiling(req, honest), *reportedCompletionCeiling(req, honest); got != full {
		t.Fatalf("honest ceiling=%d, want the unclipped %d", got, full)
	}
	bound := *reportedCompletionCeiling(req, toolCallsDroppedHonestCeilingText)
	padded := toolCallsDroppedMessage("rm_rf (undeclared_function)" + strings.Repeat(" a", 4096))
	if len(padded) != toolCallsDroppedMessageMaxBytes {
		t.Fatalf("padded message %d bytes, want %d", len(padded), toolCallsDroppedMessageMaxBytes)
	}
	if unbounded := *reportedCompletionCeiling(req, padded); unbounded <= bound {
		t.Fatalf("padded text ceiling=%d, want above the bound %d so the clamp is observable", unbounded, bound)
	}
	end := providerws.InferenceResponseEnd{Status: toolCallsDroppedCode, Error: padded, Usage: json.RawMessage(`{"prompt_tokens":5,"completion_tokens":100000,"total_tokens":100005}`)}
	attempt := undeliveredToolCallsDroppedAttempt(req, end, 502, padded, time.Now())
	if attempt.EstimatedCompTokens == nil || *attempt.EstimatedCompTokens != bound {
		t.Fatalf("estimate=%v, want the fixed honest bound %d", attempt.EstimatedCompTokens, bound)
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
