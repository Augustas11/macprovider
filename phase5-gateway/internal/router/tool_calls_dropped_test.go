package router

import (
	"database/sql"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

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
				var response *httptest.ResponseRecorder
				switch endpoint {
				case "chat":
					response = postChat(t, h, key, `{"model":"m","stream":`+streamJSON+`,"max_tokens":32,"messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"lookup","parameters":{"type":"object"}}}]}`, nil)
				case "responses":
					response = postResponses(t, h, key, `{"model":"m","stream":`+streamJSON+`,"store":false,"max_output_tokens":32,"input":"hi","tools":[{"type":"function","name":"lookup","parameters":{"type":"object"}}]}`, nil)
				case "messages":
					response = postAnthropicMessages(t, h, key, `{"model":"m","stream":`+streamJSON+`,"max_tokens":32,"messages":[{"role":"user","content":"hi"}],"tools":[{"name":"lookup","input_schema":{"type":"object"}}]}`, nil)
				}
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
