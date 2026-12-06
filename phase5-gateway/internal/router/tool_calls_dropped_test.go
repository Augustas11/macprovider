package router

import (
	"database/sql"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

// SPEC-018 §3.1.1: tool_calls_dropped is a completed, billed turn. The gateway
// passes the coordinator's error (which names the dropped calls) through and
// debits the usage the coordinator sent with it, on every surface, without a
// retry. tool_selection_validation_failed stays refunded.

const gatewayDroppedCallsMessage = `The model's tool calls were all dropped and it wrote no other content: rm_rf (undeclared_function).`

const gatewayDroppedCallsError = `{"error":{"message":"` + gatewayDroppedCallsMessage + `","type":"upstream_provider_error","param":null,"code":"tool_calls_dropped","retryable":false,"request_id":null,"inference_ran":true,"settlement_ran":true}`

type droppedCallsUsageEvent struct {
	prompt, completion int64
	source, outcome    string
}

func droppedCallsUsageEvents(t *testing.T, dbPath, accountID string) []droppedCallsUsageEvent {
	t.Helper()
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer db.Close()
	rows, err := db.Query(`SELECT prompt_tokens, completion_tokens, token_source, outcome FROM usage_events WHERE account_id = ?`, accountID)
	if err != nil {
		t.Fatalf("query usage_events: %v", err)
	}
	defer rows.Close()
	var out []droppedCallsUsageEvent
	for rows.Next() {
		var e droppedCallsUsageEvent
		if err := rows.Scan(&e.prompt, &e.completion, &e.source, &e.outcome); err != nil {
			t.Fatalf("scan usage_events: %v", err)
		}
		out = append(out, e)
	}
	return out
}

func TestToolCallsDroppedIsPassedThroughAndBilled(t *testing.T) {
	for _, stream := range []bool{false, true} {
		for _, endpoint := range []string{"chat", "responses", "messages"} {
			label := endpoint + "/stream=" + map[bool]string{false: "false", true: "true"}[stream]
			t.Run(label, func(t *testing.T) {
				hits := 0
				client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
					hits++
					if stream {
						body := "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"thinking about tools\"}}]}\n\n" +
							"data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":11,\"total_tokens\":18}}\n\n" +
							"data: " + gatewayDroppedCallsError + "}\n\n" +
							"data: [DONE]\n\n"
						return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"text/event-stream"}}, body), nil
					}
					body := strings.TrimSuffix(gatewayDroppedCallsError, "}") + `},"usage":{"prompt_tokens":7,"completion_tokens":11,"total_tokens":18}}`
					return responseWithBody(http.StatusBadGateway, http.Header{"Content-Type": []string{"application/json"}}, body), nil
				})}
				h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
					cfg.Coordinator.BuyerURL = "http://coordinator.test"
					cfg.Features.AnthropicMessagesEnabled = true
					cfg.Features.ResponsesAPIEnabled = true
				}, WithHTTPClient(client))
				key := createAccountAndKey(t, store, cfg, "acct_dropped_calls")
				streamJSON := map[bool]string{false: "false", true: "true"}[stream]
				post := func() *httptest.ResponseRecorder {
					switch endpoint {
					case "chat":
						return postChat(t, h, key, `{"model":"m","stream":`+streamJSON+`,"max_tokens":32,"messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"lookup","parameters":{"type":"object"}}}]}`, nil)
					case "responses":
						return postResponses(t, h, key, `{"model":"m","stream":`+streamJSON+`,"store":false,"max_output_tokens":32,"input":"hi","tools":[{"type":"function","name":"lookup","parameters":{"type":"object"}}]}`, nil)
					default:
						return postAnthropicMessages(t, h, key, `{"model":"m","stream":`+streamJSON+`,"max_tokens":32,"messages":[{"role":"user","content":"hi"}],"tools":[{"name":"lookup","input_schema":{"type":"object"}}]}`, nil)
					}
				}
				response := post()
				body := response.Body.String()
				if hits != 1 {
					t.Fatalf("hits=%d, want 1: tool_calls_dropped is never retried", hits)
				}
				if !strings.Contains(body, "tool_calls_dropped") || !strings.Contains(body, "rm_rf (undeclared_function)") {
					t.Fatalf("status=%d body=%s, want the coordinator's error naming the dropped calls", response.Code, body)
				}
				if !stream && response.Code != http.StatusBadGateway {
					t.Fatalf("status=%d, want 502", response.Code)
				}
				if !stream {
					// N2: SDKs that honour x-should-retry do not resend a
					// billed turn.
					if got := response.Header().Get("X-Should-Retry"); got != "false" {
						t.Fatalf("X-Should-Retry=%q, want false", got)
					}
					// AR2-3: the billed usage rides on every surface's body.
					wantUsage := map[string]string{"chat": `"prompt_tokens":7`, "responses": `"prompt_tokens":7`, "messages": `"input_tokens":7`}[endpoint]
					if !strings.Contains(body, `"usage"`) || !strings.Contains(body, wantUsage) {
						t.Fatalf("body=%s, want the billed usage (%s)", body, wantUsage)
					}
				}
				for _, success := range []string{"response.completed", "event: message_stop", `"finish_reason":"stop"`, `"finish_reason":"tool_calls"`} {
					if strings.Contains(body, success) {
						t.Fatalf("failure included a successful end: %s", body)
					}
				}
				snapshot := gatewaySettlementSnapshot(t, dbPath, "acct_dropped_calls")
				if snapshot.settledRows != 1 || snapshot.refundedRows != 0 || snapshot.activeRows != 0 {
					t.Fatalf("want one settled reservation, got %+v", snapshot)
				}
				events := droppedCallsUsageEvents(t, dbPath, "acct_dropped_calls")
				if len(events) != 1 || events[0].prompt != 7 || events[0].completion != 11 || events[0].source != "provider_reported" || events[0].outcome != "tool_calls_dropped" {
					t.Fatalf("usage events=%+v, want one provider_reported 7/11 tool_calls_dropped debit", events)
				}
				// N2: an identical id-less retry is the same billed turn: it is
				// replayed (or refused as the durable duplicate), never re-run
				// or billed again.
				retry := post()
				if hits != 1 {
					t.Fatalf("hits=%d after an identical retry, want 1", hits)
				}
				if !stream {
					// ADV3-3/ADV3-4: every surface replays the billed error,
					// with its X-Should-Retry: false, not a duplicate 409.
					if retry.Code != http.StatusBadGateway || !strings.Contains(retry.Body.String(), "rm_rf (undeclared_function)") {
						t.Fatalf("retry status=%d body=%s, want the billed error replayed", retry.Code, retry.Body.String())
					}
					if got := retry.Header().Get("X-Should-Retry"); got != "false" {
						t.Fatalf("retry X-Should-Retry=%q, want false", got)
					}
				}
				if events := droppedCallsUsageEvents(t, dbPath, "acct_dropped_calls"); len(events) != 1 {
					t.Fatalf("usage events after retry=%+v, want still one debit", events)
				}
				if snapshot := gatewaySettlementSnapshot(t, dbPath, "acct_dropped_calls"); snapshot.settledRows != 1 || snapshot.activeRows != 0 {
					t.Fatalf("reservations after retry=%+v, want the one settled reservation", snapshot)
				}
			})
		}
	}
}

// The Messages stream ends at the error, like a failed guaranteed selection:
// no end_turn message_stop after it.
func TestAnthropicStreamToolCallsDroppedEndsAtTheError(t *testing.T) {
	rec := httptest.NewRecorder()
	a := newAnthropicMessagesAdapter(rec, "request", nil)
	a.stream = true
	a.WriteHeader(http.StatusOK)
	a.handleChatStreamLine(`data: {"id":"c","choices":[{"index":0,"delta":{"content":""}}]}`)
	a.handleChatStreamLine(`data: ` + gatewayDroppedCallsError + `}`)
	a.handleChatStreamLine("data: [DONE]")
	a.finish()
	body := rec.Body.String()
	if !strings.Contains(body, "event: error") || !strings.Contains(body, "rm_rf (undeclared_function)") {
		t.Fatalf("body=%s, want the error naming the calls", body)
	}
	if strings.Contains(body, "event: message_stop") || strings.Contains(body, "end_turn") {
		t.Fatalf("body=%s, want no message_stop after the error", body)
	}
}

// ADV2-4: a streamed tool_calls_dropped settles at EOF, after the
// coordinator's finality trailers arrive, never from the usage chunk alone:
// a verified finality holds the reservation for the reconciler with the
// reported 7/11 tool_calls_dropped candidate; a pending one holds it too. In
// neither case is it refunded or debited before the coordinator's verdict. A
// quarantined finality refunds it, which only settlement at EOF can do.
func TestStreamingToolCallsDroppedSettlesAfterFinalityTrailers(t *testing.T) {
	stream := "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"thinking about tools\"}}]}\n\n" +
		"data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":11,\"total_tokens\":18}}\n\n" +
		"data: " + gatewayDroppedCallsError + "}\n\n" +
		"data: [DONE]\n\n"
	for name, tc := range map[string]struct {
		outcome, result, closed, reason string
		pending, refunded               bool
	}{
		"verified": {outcome: "verified", result: "valid", closed: "true", reason: "receipt_verified"},
		"pending":  {outcome: "pending", result: "missing", closed: "false", reason: "receipt_pending", pending: true},
		// Settled at EOF from the trailer, this refunds; settled early from
		// the usage chunk it would be a missing-trailer hold.
		"quarantined": {outcome: "quarantined", result: "invalid", closed: "true", reason: "receipt_invalid", refunded: true},
	} {
		t.Run(name, func(t *testing.T) {
			account := "acct_dropped_calls_trailer_" + name
			client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
				h := http.Header{"Content-Type": []string{"text/event-stream; charset=utf-8"}}
				h.Set("Trailer", strings.Join(settlementFinalityHeaderNamesForTest(), ", "))
				var deadline []int64
				if tc.pending {
					deadline = append(deadline, time.Now().Add(5*time.Minute).UnixMilli())
				}
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     h,
					Body:       io.NopCloser(strings.NewReader(stream)),
					Trailer:    settlementFinalityTrailerForTest("enforce", settlementPolicyVersion, tc.outcome, tc.result, tc.closed, tc.reason, deadline...),
				}, nil
			})}
			h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
				cfg.Coordinator.BuyerURL = "http://coordinator.test"
			}, WithHTTPClient(client))
			key := createAccountAndKey(t, store, cfg, account)
			resp := postChat(t, h, key, `{"model":"m","stream":true,"max_tokens":32,"messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"lookup","parameters":{"type":"object"}}}]}`, nil)
			if resp.Code != http.StatusOK || !strings.Contains(resp.Body.String(), "tool_calls_dropped") {
				t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
			}
			snapshot := gatewaySettlementSnapshot(t, dbPath, account)
			if tc.refunded {
				if snapshot.settledRows != 0 || snapshot.refundedRows != 1 || snapshot.heldRows != 0 {
					t.Fatalf("reservations=%+v, want the trailer's refund applied at EOF", snapshot)
				}
				if events := droppedCallsUsageEvents(t, dbPath, account); len(events) != 0 {
					t.Fatalf("usage events=%+v, want no debit for a quarantined turn", events)
				}
				return
			}
			if snapshot.settledRows != 0 || snapshot.refundedRows != 0 || snapshot.heldRows != 1 {
				t.Fatalf("reservations=%+v, want one hold awaiting the coordinator's verdict", snapshot)
			}
			if events := droppedCallsUsageEvents(t, dbPath, account); len(events) != 0 {
				t.Fatalf("usage events=%+v, want none before the reconciler applies the finality", events)
			}
			if tc.pending {
				return
			}
			db, err := sql.Open("sqlite", dbPath)
			if err != nil {
				t.Fatalf("open sqlite: %v", err)
			}
			defer db.Close()
			var prompt, completion int64
			var source, outcome string
			if err := db.QueryRow(`SELECT prompt_tokens, completion_tokens, token_source, outcome FROM settlement_fallback_candidates WHERE account_id = ?`, account).
				Scan(&prompt, &completion, &source, &outcome); err != nil {
				t.Fatalf("query reconcile candidate: %v", err)
			}
			if prompt != 7 || completion != 11 || source != "provider_reported" || outcome != "tool_calls_dropped" {
				t.Fatalf("candidate=%d/%d %s %s, want the reported 7/11 tool_calls_dropped", prompt, completion, source, outcome)
			}
		})
	}
}
