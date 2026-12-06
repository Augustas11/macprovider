package buyer_test

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/buyer"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
)

// SPEC-018 §3.1.1: an auto tool_choice turn whose tool calls were all dropped
// ends in tool_calls_dropped. The model ran the turn, so it settles like a
// completed reply: the buyer is charged and the provider credited from the
// provider's usage, the attempt is a normal_done with no breaker fault, it is
// never retried, and the buyer sees the provider's message naming the calls.

const droppedCallsMessage = `The model's tool calls were all dropped and it wrote no other content: rm_rf (undeclared_function), "read" (malformed_call). No tool call was returned; the same request may fail the same way.`

const droppedCallsUsage = `{"prompt_tokens":5,"cached_prompt_tokens":0,"completion_tokens":40,"total_tokens":45,"completion_tokens_details":{"reasoning_tokens":30}}`

// droppedCallsModel has a tool grammar, so a request declaring tools routes.
const droppedCallsModel = "qwen3-dropped-calls"

// The coordinator accepts the code only for a request that declared tools,
// with tool_choice auto and no structured response_format (R2-SEC-2).
const droppedToolsChatBody = `{"model":"qwen3-dropped-calls","messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"read_file","parameters":{"type":"object","properties":{"path":{"type":"string"}}}}}],"temperature":0.000001,"top_p":0.5,"presence_penalty":0,"frequency_penalty":0}`

func droppedToolsBody(extra string) string {
	return strings.Replace(droppedToolsChatBody, `"model":"qwen3-dropped-calls"`, `"model":"qwen3-dropped-calls"`+extra, 1)
}

func droppedCallsUsageWith(completion int64) string {
	return strings.Replace(droppedCallsUsage, `"completion_tokens":40,"total_tokens":45`, `"completion_tokens":`+strconv.FormatInt(completion, 10)+`,"total_tokens":`+strconv.FormatInt(5+completion, 10), 1)
}

// droppedCallsReceipt is the provider's normal_done receipt for a dropped-
// call turn: the billed usage over the content the buyer received (SPEC-015
// §N.5; reasoning is not content, and the error body is not output).
type droppedCallsReceipt func(t *testing.T, h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, terminalTS int64) string

func signedDroppedCallsReceipt(completion int64) droppedCallsReceipt {
	return func(t *testing.T, h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, terminalTS int64) string {
		return signedNormalDoneReceipt(t, h.key, meta, "", 5, completion, terminalTS)
	}
}

func noDroppedCallsReceipt(*testing.T, *buyerCancelHarness, *providerws.SettlementReceiptMetadata, int64) string {
	return ""
}

// droppedCallsHarness answers every dispatch with the given chunks, then a
// tool_calls_dropped end frame carrying the usage and the receipt.
func droppedCallsHarness(t *testing.T, catalogID string, chunks []string, completion int64, receipt droppedCallsReceipt, dispatches *atomic.Int32) *buyerCancelHarness {
	t.Helper()
	caps := []pool.ToolSelectionCapability{{ModelID: droppedCallsModel, Runtime: "mlx_cache", Modes: []string{"none", "required", "named"}, Validation: "schema-holdback-v1", SchemaProfiles: []string{"ordinary-parameters-v1"}}}
	return newBuyerCancelHarnessForModel(t, catalogID, droppedCallsModel, caps, func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream {
		dispatches.Add(1)
		out := make(chan providerws.InferenceResponseChunk, len(chunks))
		for _, data := range chunks {
			out <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: requestID, Data: data}
		}
		close(out)
		retry := false
		terminalTS := time.Now().UTC().UnixMilli()
		done := make(chan providerws.InferenceResponseEnd, 1)
		done <- providerws.InferenceResponseEnd{
			Type: "inference_response_end", RequestID: requestID, Status: "tool_calls_dropped", Error: droppedCallsMessage,
			Retryable: &retry, Usage: json.RawMessage(droppedCallsUsageWith(completion)),
			TerminalStateTSUnixMS: terminalTS, Receipt: receipt(t, h, meta, terminalTS),
		}
		return &providerws.RelayStream{RequestID: requestID, Chunks: out, Done: done, Errors: make(chan error, 1)}
	})
}

// assertDroppedCallsVerified: under enforce settlement the receipt verifies,
// so the buyer is debited and the provider paid the billed usage (R2-SEC-1).
func assertDroppedCallsVerified(t *testing.T, h *buyerCancelHarness, wantCompletion int64) {
	t.Helper()
	ev := queryBuyerCancelEvidence(t, h.dbPath)
	if ev.settlementOutcome != billing.SettlementOutcomeVerified || ev.receiptResult != billing.SettlementReceiptResultValid || !ev.closed {
		t.Fatalf("verdict=(%s,%s,closed=%v), want verified valid closed", ev.settlementOutcome, ev.receiptResult, ev.closed)
	}
	if gross, provider := payableCredits(t, h.dbPath); gross <= 0 || provider <= 0 {
		t.Fatalf("payable gross=%d provider=%d, want the buyer debited and the provider paid", gross, provider)
	}
	finality := buyerCancelFinality(t, h)
	if finality.Outcome != billing.SettlementOutcomeVerified || finality.PromptTokens != 5 || finality.CompletionTokens != wantCompletion {
		t.Fatalf("finality=%+v, want verified 5/%d for the gateway debit", finality, wantCompletion)
	}
}

// ledgerPriced sums the ledger's buyer and provider credits.
func ledgerPriced(t *testing.T, dbPath string) (gross, provider int64) {
	t.Helper()
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer db.Close()
	if err := db.QueryRow(`SELECT COALESCE(SUM(gross_credits),0), COALESCE(SUM(provider_credits),0) FROM ledger_request_credits`).Scan(&gross, &provider); err != nil {
		t.Fatalf("sum ledger: %v", err)
	}
	return gross, provider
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

func assertDroppedCallsBilled(t *testing.T, l droppedCallsLedger, wantStatus, reported, wantCompletion int64) {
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
	if !l.prompt.Valid || l.prompt.Int64 != 5 || !l.completion.Valid || l.completion.Int64 != reported {
		t.Fatalf("ledger usage prompt=%v completion=%v, want the provider's 5/%d", l.prompt, l.completion, reported)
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

// ADV2-4: the provider reports a completion of 5000, far above what the
// delivered message can justify, so the ceiling is what is billed and debited.
func TestWSNonStreamingToolCallsDroppedIsBilledAndNamesTheCalls(t *testing.T) {
	const reported = 5000
	ceiling := buyer.TextCompletionCeilingForTest(droppedCallsMessage)
	if ceiling >= reported {
		t.Fatalf("ceiling=%d, want below the reported %d so the clamp is observable", ceiling, reported)
	}
	want := ceiling
	for name, negotiated := range map[string]bool{"record before write": false, "trailer finality": true} {
		t.Run(name, func(t *testing.T) {
			var dispatches atomic.Int32
			h := droppedCallsHarness(t, "tool-calls-dropped-nonstream-catalog", nil, reported, signedDroppedCallsReceipt(reported), &dispatches)
			rec := httptest.NewRecorder()
			postNonStreaming(h.server, h.ctx, droppedToolsChatBody, rec, negotiated)
			if rec.Code != http.StatusBadGateway {
				t.Fatalf("status=%d body=%s", rec.Code, rec.Body.String())
			}
			if got := rec.Header().Get("X-Should-Retry"); got != "false" {
				t.Fatalf("X-Should-Retry=%q, want false: SDKs must not resend a billed turn (N2)", got)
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
			assertDroppedCallsBilled(t, queryDroppedCallsLedger(t, h.dbPath), http.StatusBadGateway, reported, want)
			assertDroppedCallsVerified(t, h, want)
		})
	}
}

func TestWSStreamingToolCallsDroppedAfterReasoningIsBilledAndNamesTheCalls(t *testing.T) {
	reasoning := strings.Repeat("Let me think about which tool to call. ", 20)
	chunk, _ := json.Marshal(map[string]any{"id": "c", "object": "chat.completion.chunk", "choices": []any{map[string]any{"index": 0, "delta": map[string]any{"reasoning_content": reasoning}}}})
	var dispatches atomic.Int32
	h := droppedCallsHarness(t, "tool-calls-dropped-stream-catalog", []string{"data: " + string(chunk) + "\n\n"}, 40, signedDroppedCallsReceipt(40), &dispatches)
	rr := h.post(t, []byte(droppedToolsBody(`,"stream":true`)))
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
	assertDroppedCallsBilled(t, queryDroppedCallsLedger(t, h.dbPath), http.StatusOK, 40, 40)
	assertDroppedCallsVerified(t, h, 40)
}

func TestWSStreamingToolCallsDroppedBeforeAnyOutputIsBilledNotRetried(t *testing.T) {
	var dispatches atomic.Int32
	h := droppedCallsHarness(t, "tool-calls-dropped-precommit-catalog", nil, 40, signedDroppedCallsReceipt(40), &dispatches)
	rr := h.post(t, []byte(droppedToolsBody(`,"stream":true`)))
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
	assertDroppedCallsBilled(t, queryDroppedCallsLedger(t, h.dbPath), http.StatusOK, 40, want)
	assertDroppedCallsVerified(t, h, want)
}

// A missing receipt, or one that does not bind what the buyer received,
// never verifies: the attempt fails safe and the gateway debits nothing
// final for it (R2-SEC-1).
func TestWSToolCallsDroppedWithoutAValidReceiptFailsSafe(t *testing.T) {
	cases := map[string]droppedCallsReceipt{
		"missing": noDroppedCallsReceipt,
		"wrong output": func(t *testing.T, h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return signedNormalDoneReceipt(t, h.key, meta, "not what the buyer received", 5, 40, ts)
		},
		"wrong usage": func(t *testing.T, h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return signedNormalDoneReceipt(t, h.key, meta, "", 5, 41, ts)
		},
	}
	for name, receipt := range cases {
		t.Run(name, func(t *testing.T) {
			var dispatches atomic.Int32
			h := droppedCallsHarness(t, "tool-calls-dropped-badreceipt-catalog", nil, 40, receipt, &dispatches)
			rec := httptest.NewRecorder()
			postNonStreaming(h.server, h.ctx, droppedToolsChatBody, rec, false)
			if rec.Code != http.StatusBadGateway || !strings.Contains(rec.Body.String(), `"code":"tool_calls_dropped"`) {
				t.Fatalf("status=%d body=%s", rec.Code, rec.Body.String())
			}
			ev := queryBuyerCancelEvidence(t, h.dbPath)
			if ev.settlementOutcome == billing.SettlementOutcomeVerified {
				t.Fatalf("verdict=(%s,%s), want the attempt unverified", ev.settlementOutcome, ev.receiptResult)
			}
			if finality := buyerCancelFinality(t, h); finality.Outcome == billing.SettlementOutcomeVerified {
				t.Fatalf("finality=%+v, want no verified debit", finality)
			}
		})
	}
}

// R2-SEC-2: the code is billed only for a request that declared tools with
// tool_choice auto and no structured response_format. Any other request takes
// the existing fault path: no billed reply, no dropped-call code.
func TestWSToolCallsDroppedOutsideAutoToolsTakesTheFaultPath(t *testing.T) {
	cases := map[string]struct {
		body     string
		wantCode string
	}{
		"no tools":         {body: strings.Replace(deliveredOnlyChatBody, `"model-a"`, `"`+droppedCallsModel+`"`, 1), wantCode: "provider_error"},
		"tool_choice none": {body: droppedToolsBody(`,"tool_choice":"none"`), wantCode: "tool_selection_validation_failed"},
		"required":         {body: droppedToolsBody(`,"tool_choice":"required","max_tokens":256`), wantCode: "tool_selection_validation_failed"},
		"json_object":      {body: droppedToolsBody(`,"response_format":{"type":"json_object"}`), wantCode: "provider_error"},
		"json_schema":      {body: droppedToolsBody(`,"response_format":{"type":"json_schema","json_schema":{"name":"o","strict":true,"schema":{"type":"object","properties":{"a":{"type":"string"}},"required":["a"],"additionalProperties":false}}}`), wantCode: "provider_error"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			var dispatches atomic.Int32
			h := droppedCallsHarness(t, "tool-calls-dropped-gate-catalog", nil, 40, signedDroppedCallsReceipt(40), &dispatches)
			rec := httptest.NewRecorder()
			postNonStreaming(h.server, h.ctx, tc.body, rec, false)
			if rec.Code == http.StatusOK || strings.Contains(rec.Body.String(), `"tool_calls_dropped"`) {
				t.Fatalf("status=%d body=%s, want the fault path, never a billed dropped-call reply", rec.Code, rec.Body.String())
			}
			if !strings.Contains(rec.Body.String(), `"code":"`+tc.wantCode+`"`) {
				t.Fatalf("body=%s, want code %s", rec.Body.String(), tc.wantCode)
			}
			if rec.Header().Get("X-Should-Retry") != "" {
				t.Fatalf("X-Should-Retry=%q on a fault reply", rec.Header().Get("X-Should-Retry"))
			}
			if gross, provider := ledgerPriced(t, h.dbPath); gross != 0 || provider != 0 {
				t.Fatalf("ledger gross=%d provider=%d, want nothing billed", gross, provider)
			}
		})
	}
}

// ADV3-4 (R3-SEC-3): the same gate holds on the streaming and buffered
// paths, after a reasoning chunk was relayed.
func TestWSStreamingToolCallsDroppedOutsideAutoToolsTakesTheFaultPath(t *testing.T) {
	chunk := `data: {"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"reasoning_content":"thinking about tools"}}]}` + "\n\n"
	cases := map[string]string{
		"tool_choice none": droppedToolsBody(`,"stream":true,"tool_choice":"none"`),
		"required":         droppedToolsBody(`,"stream":true,"tool_choice":"required","max_tokens":256`),
		"json_object":      droppedToolsBody(`,"stream":true,"response_format":{"type":"json_object"}`),
	}
	for _, buffered := range []bool{false, true} {
		for name, body := range cases {
			t.Run(name+map[bool]string{false: "/incremental", true: "/buffered"}[buffered], func(t *testing.T) {
				if buffered {
					t.Setenv("COORDINATOR_STREAMING_FORCE_BUFFERED", "1")
				}
				var dispatches atomic.Int32
				h := droppedCallsHarness(t, "tool-calls-dropped-stream-gate-catalog", []string{chunk}, 40, signedDroppedCallsReceipt(40), &dispatches)
				rr := h.post(t, []byte(body))
				if strings.Contains(rr.Body.String(), `"code":"tool_calls_dropped"`) || rr.Header().Get("X-Should-Retry") != "" {
					t.Fatalf("status=%d body=%s, want the fault path, never a billed dropped-call reply", rr.Code, rr.Body.String())
				}
				if gross, provider := ledgerPriced(t, h.dbPath); gross != 0 || provider != 0 {
					t.Fatalf("ledger gross=%d provider=%d, want nothing billed", gross, provider)
				}
			})
		}
	}
}

// R3-1: a buffered turn delivers its buffered whitespace content before the
// error, and the provider's receipt over that content verifies.
func TestWSBufferedToolCallsDroppedAfterWhitespaceContentVerifies(t *testing.T) {
	t.Setenv("COORDINATOR_STREAMING_FORCE_BUFFERED", "1")
	reasoning, _ := json.Marshal(map[string]any{"id": "c", "object": "chat.completion.chunk", "choices": []any{map[string]any{"index": 0, "delta": map[string]any{"reasoning_content": strings.Repeat("Let me think about which tool to call. ", 20)}}}})
	content := `data: {"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"\n"}}]}` + "\n\n"
	receipt := func(t *testing.T, h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
		return signedNormalDoneReceipt(t, h.key, meta, "\n", 5, 40, ts)
	}
	var dispatches atomic.Int32
	h := droppedCallsHarness(t, "tool-calls-dropped-buffered-catalog", []string{"data: " + string(reasoning) + "\n\n", content}, 40, receipt, &dispatches)
	rr := h.post(t, []byte(droppedToolsBody(`,"stream":true`)))
	body := rr.Body.String()
	if rr.Code != http.StatusOK || rr.Header().Get("X-MacProvider-Streaming-Mode") != "buffered_kill_switch" {
		t.Fatalf("status=%d headers=%v body=%s", rr.Code, rr.Header(), body)
	}
	if c, e := strings.Index(body, `"content":"\n"`), strings.Index(body, `"code":"tool_calls_dropped"`); c < 0 || e < c {
		t.Fatalf("body=%s, want the buffered content, then the error", body)
	}
	assertDroppedCallsBilled(t, queryDroppedCallsLedger(t, h.dbPath), http.StatusOK, 40, 40)
	assertDroppedCallsVerified(t, h, 40)
}

// ADV3-1 / R3-2: a streamed dropped-call turn that relayed a tool-call delta
// ends in the tool-final error and is free to the buyer, even with a signed
// receipt. An honest Qwen turn does this, so it is no provider fault: no
// breaker-qualifying fault and no malformed-stream downgrade, so the buyer's
// later streams stay incremental.
func TestWSStreamingToolCallsDroppedAfterAnOpenedCallIsFreeAndNoFault(t *testing.T) {
	opened := `data: {"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"pa"}}]}}]}` + "\n\n"
	var dispatches atomic.Int32
	h := droppedCallsHarness(t, "tool-calls-dropped-opened-catalog", []string{opened}, 40, signedDroppedCallsReceipt(40), &dispatches)
	for i := 0; i < 4; i++ {
		rr := h.post(t, []byte(droppedToolsBody(`,"stream":true`)))
		body := rr.Body.String()
		if !strings.Contains(body, `"tool_call_final_close_failed"`) || strings.Contains(body, `"code":"tool_calls_dropped"`) {
			t.Fatalf("request %d: status=%d body=%s, want the tool_call_final_close_failed error", i, rr.Code, body)
		}
		if mode := rr.Header().Get("X-MacProvider-Streaming-Mode"); mode != "incremental" {
			t.Fatalf("request %d: streaming mode=%q, want incremental: no malformed-stream downgrade", i, mode)
		}
	}
	if gross, provider := ledgerPriced(t, h.dbPath); gross != 0 || provider != 0 {
		t.Fatalf("ledger gross=%d provider=%d, want nothing billed despite the signed receipt", gross, provider)
	}
	db, err := sql.Open("sqlite", h.dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer db.Close()
	var faulted int
	if err := db.QueryRow(`SELECT COUNT(*) FROM ledger_request_credits WHERE fault_flag = ?`, billing.FaultBreakerQualifying).Scan(&faulted); err != nil {
		t.Fatalf("query ledger: %v", err)
	}
	if faulted != 0 {
		t.Fatalf("breaker-qualifying rows=%d, want none", faulted)
	}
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
