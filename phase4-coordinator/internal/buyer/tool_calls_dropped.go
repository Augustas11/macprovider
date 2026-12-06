package buyer

import (
	"encoding/json"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
)

// toolCallsDroppedCode is the provider terminal for an auto tool_choice turn
// whose every tool call was dropped and which wrote no other content
// (SPEC-018 §3.1.1). Unlike the SPEC-019 structured-output codes it is not a
// provider fault: the model ran the turn to its end, so the attempt settles
// like a completed reply, from the provider's usage, with a normal_done
// output, no breaker fault and no retry.
const toolCallsDroppedCode = "tool_calls_dropped"

// toolCallsDroppedMessageMaxBytes bounds the provider message the buyer sees.
// The provider already lists at most 16 calls; this only stops a provider
// from using the field to send an unbounded body.
const toolCallsDroppedMessageMaxBytes = 4096

const toolCallsDroppedFallbackMessage = "The model's tool calls were all dropped and it wrote no other content."

// toolCallsDroppedHonestMessageMaxBytes is the longest message an honest
// provider builds (ModelRuntime.droppedToolCallsError): its fixed text around
// at most 16 named calls, each a function name of at most 64 bytes with the
// longest reason, then the count of the calls not named.
const toolCallsDroppedHonestMessageMaxBytes = len("The model's tool calls were all dropped and it wrote no other content: ") +
	16*(64+len(" (undeclared_function), ")) +
	len(", and 9223372036854775807 more") +
	len(". No tool call was returned; the same request may fail the same way.")

// toolCallsDroppedHonestCeilingText prices that budget at the highest ASCII
// weight per byte (a run of digits); the honest message is ASCII, so its
// ceiling is never above this text's.
var toolCallsDroppedHonestCeilingText = strings.Repeat("0", toolCallsDroppedHonestMessageMaxBytes)

// shouldRetryHeader is the response header the OpenAI and Anthropic SDKs
// read before their status-based retry. A billed tool_calls_dropped reply is
// a 502 those SDKs would otherwise re-send, billing the turn again.
const shouldRetryHeader = "X-Should-Retry"

// toolCallsDroppedEndForRequest keeps a tool_calls_dropped end only for a
// request an honest provider can end that way (SPEC-018 §3.1.1): tools
// declared, auto tool_choice, no structured response_format. For any other
// request the code is a provider fault: a guaranteed selection becomes the
// tool_selection_validation_failed an honest provider sends, anything else an
// error_internal. Neither carries the frame's usage or receipt, so the
// existing fault path settles it.
func toolCallsDroppedEndForRequest(end providerws.InferenceResponseEnd, state *forwardState) providerws.InferenceResponseEnd {
	if end.Status != toolCallsDroppedCode || (state != nil && state.toolCallsDroppedAccepted) {
		return end
	}
	end.Status = "error_internal"
	if state != nil && state.toolSelection != nil {
		end.Status = "tool_selection_validation_failed"
	}
	end.Usage = nil
	end.Receipt = ""
	end.Retryable = nil
	return end
}

// toolCallsDroppedMessage is the provider's message, which names the dropped
// calls, with control characters removed and its length capped. It is passed
// to the buyer JSON-encoded, never spliced into raw SSE.
func toolCallsDroppedMessage(detail string) string {
	if !utf8.ValidString(detail) {
		return toolCallsDroppedFallbackMessage
	}
	detail = strings.TrimSpace(strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) {
			return -1
		}
		return r
	}, detail))
	if len(detail) > toolCallsDroppedMessageMaxBytes {
		cut := toolCallsDroppedMessageMaxBytes
		for cut > 0 && !utf8.RuneStart(detail[cut]) {
			cut--
		}
		detail = detail[:cut]
	}
	if detail == "" {
		return toolCallsDroppedFallbackMessage
	}
	return detail
}

// toolCallsDroppedBilledUsage completes the attempt's usage and returns the
// counts the buyer surface carries, so the gateway debits what the ledger
// records. A missing prompt count takes the request estimate, as a completed
// reply's body does. The completion is bounded by the same ceiling the
// ledger applies (billing.billableCompletion).
func toolCallsDroppedBilledUsage(attempt *requestLogAttempt, state *forwardState, attemptN int) (prompt, billedCached, observedCached, completion int64) {
	if attempt.PromptTokens == nil && state != nil {
		estimate := int64(state.estimatedTokens)
		attempt.PromptTokens = &estimate
	}
	if attempt.PromptTokens != nil {
		prompt = max(*attempt.PromptTokens, 0)
	}
	switch {
	case attempt.CompletionTokens != nil:
		completion = *attempt.CompletionTokens
		if attempt.EstimatedCompTokens != nil && *attempt.EstimatedCompTokens < completion {
			completion = *attempt.EstimatedCompTokens
		}
	case attempt.EstimatedCompTokens != nil:
		completion = *attempt.EstimatedCompTokens
	}
	completion = max(completion, 0)
	billedCached, observedCached = buyerCachedPair(attempt.CachedPromptTokens, attempt.PromptTokens, state, attemptN)
	return prompt, billedCached, observedCached, completion
}

// undeliveredToolCallsDroppedAttempt is the attempt for a non-streaming
// tool_calls_dropped terminal, whose generated text never reached the buyer.
// It bills the provider's usage; the completion is bounded by the delivered
// message, which names the dropped calls, as a completed reply's is bounded
// by its delivered text (SPEC-005 §6.8). It carries the
// provider's normal_done receipt over the empty delivered output, as a
// completed reply carries its receipt (SPEC-022).
func undeliveredToolCallsDroppedAttempt(r *http.Request, end providerws.InferenceResponseEnd, status int, message string, started time.Time) requestLogAttempt {
	terminalTS := time.Now().UTC().UnixMilli()
	if providerTS, ok := trustedProviderTerminalStateTSInt(end.TerminalStateTSUnixMS, started, time.Now().UTC()); ok {
		terminalTS = providerTS
	}
	promptTok, cachedTok, completionTok := tokenPointersFromUsageObject(end.Usage)
	var estimate *int64
	if completionTok != nil {
		estimate = toolCallsDroppedCompletionCeiling(r, message)
	}
	return requestLogAttempt{
		Status:              status,
		Error:               requestLogEndErrorMessage(end),
		ErrorCode:           toolCallsDroppedCode,
		PromptTokens:        promptTok,
		CachedPromptTokens:  cachedTok,
		CompletionTokens:    completionTok,
		EstimatedCompTokens: estimate,
		FaultFlag:           billing.FaultNone,
		SettlementOutput:    settlementOutputForContentAt("", nil, nil, billing.TerminalStateNormalDone, terminalTS),
		SettlementReceipt:   normalizeReceiptHeaderValue(end.Receipt),
	}
}

// toolCallsDroppedCompletionCeiling bounds the completion of a dropped-call
// turn that delivered no generated text: the ceiling of the delivered message,
// never above that of the longest honest message, so padding the
// provider-chosen message does not raise it (R3-SEC-1).
func toolCallsDroppedCompletionCeiling(r *http.Request, message string) *int64 {
	ceiling := reportedCompletionCeiling(r, message)
	if honest := reportedCompletionCeiling(r, toolCallsDroppedHonestCeilingText); *honest < *ceiling {
		return honest
	}
	return ceiling
}

// droppedAfterToolCallAttempt is the attempt for a stream that relayed a
// tool-call delta and then ended tool_calls_dropped (SPEC-018 §3.1.1). The
// buyer received an unusable call, so it pays nothing: no usage, no
// estimate and no receipt, the zero-priced attempt of a buyer cancel that
// delivered nothing. An honest Qwen turn ends this way, so it is no provider
// fault: no breaker and no malformed-stream downgrade.
func droppedAfterToolCallAttempt(status int, output *billing.SettlementOutput) requestLogAttempt {
	return requestLogAttempt{Status: status, Error: "Provider closed before tool-call stream completed", ErrorCode: "tool_call_final_close_failed", FaultFlag: billing.FaultNone, SettlementOutput: output}
}

func toolCallsDroppedError(message, requestID string) map[string]any {
	id := any(nil)
	if strings.TrimSpace(requestID) != "" {
		id = requestID
	}
	return map[string]any{
		"message":        message,
		"type":           spec018ErrorType(toolCallsDroppedCode, "upstream_provider_error"),
		"param":          nil,
		"code":           toolCallsDroppedCode,
		"retryable":      false,
		"request_id":     id,
		"inference_ran":  true,
		"settlement_ran": true,
	}
}

// toolCallsDroppedJSONBody is the non-streaming error body: the error and,
// beside it, the usage the turn settles on.
func toolCallsDroppedJSONBody(message, requestID string, prompt, billedCached, observedCached, completion int64) []byte {
	body, _ := json.Marshal(map[string]any{"error": toolCallsDroppedError(message, requestID)})
	return chatResponseWithCompleteUsage(body, prompt, billedCached, observedCached, completion)
}

// writeSSEToolCallsDropped ends a stream with a usage chunk, then the
// standalone terminal error (SPEC-006 §17.7.1 keeps usage out of the error
// envelope), then [DONE], and flushes. It reports whether the buyer accepted
// every byte, the flush included.
func writeSSEToolCallsDropped(w http.ResponseWriter, message, requestID string, prompt, billedCached, observedCached, completion int64) bool {
	usageChunk := chatResponseWithCompleteUsage([]byte(`{"choices":[]}`), prompt, billedCached, observedCached, completion)
	payload, _ := json.Marshal(map[string]any{"error": toolCallsDroppedError(message, requestID)})
	var out []byte
	out = append(out, "data: "...)
	out = append(out, usageChunk...)
	out = append(out, "\n\ndata: "...)
	out = append(out, payload...)
	out = append(out, "\n\ndata: [DONE]\n\n"...)
	return writeDelivered(w, out)
}

// forwardToolCallsDroppedNonStreaming answers a non-streaming
// tool_calls_dropped terminal. It records and writes in the same order as a
// completed reply, so the settlement finality reaches the gateway the same
// way: in headers before the body, or as trailers after it.
func (s *Server) forwardToolCallsDroppedNonStreaming(w http.ResponseWriter, r *http.Request, requestID string, provider pool.Provider, end providerws.InferenceResponseEnd, logSuccess func(requestLogAttempt) error, declareOutcomeTrailers func(http.Header), state *forwardState, billingAttemptN int, started time.Time) (wsForwardResult, requestLogAttempt) {
	message := toolCallsDroppedMessage(end.Error)
	attempt := undeliveredToolCallsDroppedAttempt(r, end, http.StatusBadGateway, message, started)
	prompt, billedCached, observedCached, completion := toolCallsDroppedBilledUsage(&attempt, state, billingAttemptN)
	body := toolCallsDroppedJSONBody(message, requestID, prompt, billedCached, observedCached, completion)
	if s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
		return wsForwardCancelled, requestLogAttempt{}
	}
	recordBeforeWrite := declareOutcomeTrailers == nil
	if recordBeforeWrite && logSuccess != nil {
		if err := logSuccess(attempt); err != nil {
			writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
			return wsForwardFailed, requestLogAttempt{Logged: true}
		}
		attempt.Logged = true
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
	w.Header().Set(engineResponseHeader, providerEngineClass(provider))
	w.Header().Set("X-MacProvider-Route", provider.AssignedID)
	w.Header().Set(shouldRetryHeader, "false")
	setReceiptHeaderForProvider(w.Header(), attempt.SettlementReceipt, provider)
	if !recordBeforeWrite {
		declareOutcomeTrailers(w.Header())
	}
	w.WriteHeader(http.StatusBadGateway)
	delivered := writeDelivered(w, body)
	if recordBeforeWrite {
		return wsForwardFailed, attempt
	}
	if !delivered {
		// As for a completed reply: the buyer received nothing and
		// nothing bills.
		return wsForwardCancelled, requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during request", SettlementOutput: settlementOutputForContent("", nil, nil, billing.TerminalStateBuyerCancel)}
	}
	if logSuccess != nil {
		if err := logSuccess(attempt); err != nil {
			s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("ws tool_calls_dropped log failed after delivery")
			return wsForwardFailed, requestLogAttempt{Logged: true}
		}
		attempt.Logged = true
	}
	return wsForwardFailed, attempt
}
