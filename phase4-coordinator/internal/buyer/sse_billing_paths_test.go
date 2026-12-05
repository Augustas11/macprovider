package buyer

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
	"github.com/rs/zerolog"
)

// Cancel-fix audit R4 and the unified-billing audit: every SSE path bills
// from one delivered-events accounting. Each scenario is driven through the
// HTTP incremental, HTTP buffered, WS incremental, and WS buffered paths (the
// buffered paths also run tool-call materialization) in LF and CRLF framing,
// and through the JSON-to-SSE tool-call rendering where a JSON body can carry
// it, and must bill identically.

const (
	sseE1   = `data: {"id":"c","choices":[{"delta":{"content":"Hello"}}]}`
	sseE2   = `data: {"id":"c","choices":[{"delta":{"content":" world"},"finish_reason":"stop"}]}`
	sseU52  = `data: {"id":"c","choices":[],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}`
	sseU53  = `data: {"id":"c","choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}}`
	sseE1U  = `data: {"id":"c","choices":[{"delta":{"content":"Hello"}}],"usage":{"prompt_tokens":5,"completion_tokens":1,"total_tokens":6}}`
	sseE2U  = `data: {"id":"c","choices":[{"delta":{"content":" world"},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}}`
	sseT1   = `data: {"id":"c","choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_0123456789abcdef","type":"function","function":{"name":"read","arguments":"{\"path\":\"Makefile\"}"}}]}}]}`
	sseTF   = `data: {"id":"c","choices":[{"delta":{},"finish_reason":"tool_calls"}]}`
	sseDONE = `data: [DONE]`
)

type sseBillingScenario struct {
	name     string
	events   []string // terminated provider events
	tail     string   // an unterminated final provider event, if any
	endUsage string   // the WS provider end frame's usage (provider-side)
	stall    bool     // the provider stalls after events; the buyer cancels
	until    string   // the buyer accepts through the event holding this; "" is unlimited
	// expected billing (identical on every path)
	prompt, completion int64 // -1: none
	// expected settled content per path class
	incrementalContent, bufferedContent, jsonContent string
	toolCalls                                        int
}

type sseBillingPath struct {
	name     string
	buffered bool
	json     bool // a JSON body answers; only complete streams apply
	run      func(t *testing.T, sc sseBillingScenario, nl string) requestLogAttempt
}

func sseFrame(sc sseBillingScenario, nl string) (events []string, tail string) {
	for _, e := range sc.events {
		events = append(events, e+nl+nl)
	}
	if sc.tail != "" {
		tail = sc.tail + nl
	}
	return events, tail
}

// budgetWriter is a buyer connection that accepts bytes through the
// terminator of the first event holding until, then resets. An empty until
// accepts everything.
type budgetWriter struct {
	*httptest.ResponseRecorder
	until    string
	accepted []byte
	reset    bool
}

func (w *budgetWriter) Write(p []byte) (int, error) {
	if w.until == "" {
		return w.ResponseRecorder.Write(p)
	}
	if w.reset {
		return 0, errors.New("buyer connection reset")
	}
	all := append(append([]byte(nil), w.accepted...), p...)
	limit := len(all)
	if at := bytes.Index(all, []byte(w.until)); at >= 0 {
		offset := 0
		for _, line := range bytes.SplitAfter(all, []byte("\n")) {
			offset += len(line)
			if offset > at && isSSEBlankLine(line) {
				limit, w.reset = offset, true
				break
			}
		}
	}
	n := limit - len(w.accepted)
	_, _ = w.ResponseRecorder.Write(p[:n])
	w.accepted = append(w.accepted, p[:n]...)
	if n < len(p) {
		return n, errors.New("buyer connection reset")
	}
	return n, nil
}

func sseBillingWriter(sc sseBillingScenario, nl string) *budgetWriter {
	return &budgetWriter{ResponseRecorder: httptest.NewRecorder(), until: sc.until}
}

var (
	sseBillingBody      = []byte(`{"model":"llama","stream":true,"messages":[{"role":"user","content":"hi"}]}`)
	sseBillingToolsBody = []byte(`{"model":"llama","stream":true,"tools":[{"type":"function","function":{"name":"read","parameters":{"type":"object"}}}],"messages":[{"role":"user","content":"hi"}]}`)
)

// sseScenarioJSON is the chat.completion a JSON-answering provider returns
// for a scenario's terminated events.
func sseScenarioJSON(t *testing.T, sc sseBillingScenario) []byte {
	t.Helper()
	content := ""
	var finish any
	var usage json.RawMessage
	var calls []map[string]any
	for _, e := range sc.events {
		data := strings.TrimPrefix(e, "data: ")
		if data == "[DONE]" {
			continue
		}
		var chunk struct {
			Choices []struct {
				Delta struct {
					Content   string `json:"content"`
					ToolCalls []struct {
						ID       string `json:"id"`
						Type     string `json:"type"`
						Function struct {
							Name      string `json:"name"`
							Arguments string `json:"arguments"`
						} `json:"function"`
					} `json:"tool_calls"`
				} `json:"delta"`
				FinishReason *string `json:"finish_reason"`
			} `json:"choices"`
			Usage json.RawMessage `json:"usage"`
		}
		if err := json.Unmarshal([]byte(data), &chunk); err != nil {
			t.Fatalf("scenario event %q: %v", e, err)
		}
		for _, choice := range chunk.Choices {
			content += choice.Delta.Content
			for _, call := range choice.Delta.ToolCalls {
				calls = append(calls, map[string]any{"id": call.ID, "type": call.Type, "function": map[string]any{"name": call.Function.Name, "arguments": call.Function.Arguments}})
			}
			if choice.FinishReason != nil {
				finish = *choice.FinishReason
			}
		}
		if len(chunk.Usage) > 0 {
			usage = chunk.Usage
		}
	}
	message := map[string]any{"role": "assistant", "content": content}
	if len(calls) > 0 {
		message["content"] = nil
		message["tool_calls"] = calls
	}
	body := map[string]any{"id": "c", "object": "chat.completion", "choices": []any{map[string]any{"index": 0, "message": message, "finish_reason": finish}}}
	if usage != nil {
		body["usage"] = usage
	}
	raw, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func sseBillingPaths() []sseBillingPath {
	return []sseBillingPath{
		{name: "http-incremental", run: func(t *testing.T, sc sseBillingScenario, nl string) requestLogAttempt {
			events, tail := sseFrame(sc, nl)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write([]byte(strings.Join(events, "") + tail))
				w.(http.Flusher).Flush()
				if sc.stall {
					_, _ = w.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":" wor`))
					w.(http.Flusher).Flush()
					<-r.Context().Done()
				}
			}))
			defer upstream.Close()
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			if sc.stall {
				go func() { time.Sleep(150 * time.Millisecond); cancel() }()
			}
			server := NewServer(pool.NewRegistry(nil), zerolog.Nop(), time.Now())
			server.tier2.OutputBytesPerTokenCeiling = 16
			req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{}`)).WithContext(ctx)
			provider := pool.Provider{ProviderID: "provider-1", AssignedID: "route-1", EndpointURL: upstream.URL}
			_, _, attempt := server.forwardStreaming(sseBillingWriter(sc, nl), req, "req-1", sseBillingBody, provider, "llama", 5*time.Second, nil, &forwardState{}, 0)
			return attempt
		}},
		{name: "http-buffered", buffered: true, run: func(t *testing.T, sc sseBillingScenario, nl string) requestLogAttempt {
			events, tail := sseFrame(sc, nl)
			var body io.Reader = strings.NewReader(strings.Join(events, "") + tail)
			if sc.stall {
				// A buffered upstream read that ends with the buyer gone.
				body = io.MultiReader(body, errReader{context.Canceled})
			}
			server := NewServer(pool.NewRegistry(nil), zerolog.Nop(), time.Now())
			server.tier2.OutputBytesPerTokenCeiling = 16
			resp := &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(body), Trailer: http.Header{}}
			req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil)
			_, _, attempt := server.forwardStreamingBuffered(sseBillingWriter(sc, nl), req, "req-1", resp, pool.Provider{ProviderID: "provider-1"}, "llama", streamingModeBufferedKillSwitch, "buyer", &forwardState{}, 0)
			return attempt
		}},
		{name: "ws-incremental", run: func(t *testing.T, sc sseBillingScenario, nl string) requestLogAttempt {
			relay, ctx, cancel := sseBillingRelay(sc, nl, false)
			defer cancel()
			req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil).WithContext(ctx)
			_, attempt := (&Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}).forwardWSStreaming(sseBillingWriter(sc, nl), req, "req-ws", pool.Provider{ProviderID: "provider-a"}, relay, &forwardState{}, 0)
			return attempt
		}},
		{name: "ws-buffered", buffered: true, run: func(t *testing.T, sc sseBillingScenario, nl string) requestLogAttempt {
			relay, ctx, cancel := sseBillingRelay(sc, nl, true)
			defer cancel()
			req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil).WithContext(ctx)
			_, attempt := (&Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}).forwardWSStreamingBuffered(sseBillingWriter(sc, nl), req, "req-ws", pool.Provider{ProviderID: "provider-a"}, relay, streamingModeBufferedKillSwitch, "buyer", &forwardState{}, 0)
			return attempt
		}},
		{name: "http-json-sse", json: true, run: func(t *testing.T, sc sseBillingScenario, nl string) requestLogAttempt {
			body := sseScenarioJSON(t, sc)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				_, _ = w.Write(body)
			}))
			defer upstream.Close()
			server := NewServer(pool.NewRegistry(nil), zerolog.Nop(), time.Now())
			server.tier2.OutputBytesPerTokenCeiling = 16
			req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{}`))
			provider := pool.Provider{ProviderID: "provider-1", AssignedID: "route-1", EndpointURL: upstream.URL}
			_, _, attempt := server.forwardStreaming(sseBillingWriter(sc, nl), req, "req-1", sseBillingToolsBody, provider, "llama", 5*time.Second, nil, &forwardState{}, 0)
			return attempt
		}},
	}
}

type errReader struct{ err error }

func (r errReader) Read([]byte) (int, error) { return 0, r.err }

func sseBillingRelay(sc sseBillingScenario, nl string, buffered bool) (*providerws.RelayStream, context.Context, context.CancelFunc) {
	events, tail := sseFrame(sc, nl)
	chunks := make(chan providerws.InferenceResponseChunk, len(events)+2)
	done := make(chan providerws.InferenceResponseEnd, 1)
	ctx, cancel := context.WithCancel(context.Background())
	seq := 0
	send := func(data string) {
		chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: "req-ws", Seq: seq, Data: data}
		seq++
	}
	go func() {
		for _, e := range events {
			send(e)
		}
		if tail != "" {
			send(tail)
		}
		if sc.stall {
			time.Sleep(100 * time.Millisecond)
			cancel()
			return
		}
		if buffered {
			close(chunks)
		}
		time.Sleep(50 * time.Millisecond)
		end := providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: "req-ws", Status: "complete", ChunksSent: seq}
		if sc.endUsage != "" {
			end.Usage = []byte(sc.endUsage)
		}
		if !buffered {
			close(chunks)
		}
		done <- end
	}()
	return &providerws.RelayStream{RequestID: "req-ws", Chunks: chunks, Done: done, Errors: make(chan error, 1)}, ctx, cancel
}

func sseBillingScenarios() []sseBillingScenario {
	return []sseBillingScenario{
		{name: "clean completion", events: []string{sseE1, sseE2, sseU52, sseDONE}, endUsage: `{"prompt_tokens":5,"completion_tokens":2}`,
			prompt: 5, completion: 2, incrementalContent: "Hello world", bufferedContent: "Hello world", jsonContent: "Hello world"},
		{name: "cancel mid-event", events: []string{sseE1}, stall: true,
			prompt: -1, completion: -1, incrementalContent: "Hello", bufferedContent: ""},
		{name: "torn write", events: []string{sseE1, sseU52, sseDONE}, until: "Hello", endUsage: `{"prompt_tokens":5,"completion_tokens":2}`,
			prompt: -1, completion: -1, incrementalContent: "Hello", bufferedContent: "Hello", jsonContent: "Hello"},
		{name: "unterminated tail with usage", events: []string{sseE1}, tail: sseE2U, endUsage: `{"prompt_tokens":5,"completion_tokens":3}`,
			prompt: -1, completion: -1, incrementalContent: "Hello", bufferedContent: "Hello"},
		{name: "usage only in the tail", events: []string{sseE1, sseE2}, tail: sseU52, endUsage: `{"prompt_tokens":5,"completion_tokens":2}`,
			prompt: -1, completion: -1, incrementalContent: "Hello world", bufferedContent: "Hello world"},
		{name: "earlier delivered usage then unterminated tail", events: []string{sseE1U}, tail: sseE2U, endUsage: `{"prompt_tokens":5,"completion_tokens":3}`,
			prompt: 5, completion: 1, incrementalContent: "Hello", bufferedContent: "Hello"},
		// Unified-billing audit MEDIUM: in one multi-event render the usage
		// binds to the event that carries it, so a buyer that accepted
		// through that event but not [DONE] is billed its delivered usage.
		{name: "usage accepted mid-render", events: []string{sseE1, sseE2, sseU52, sseDONE}, until: `"completion_tokens":2`, endUsage: `{"prompt_tokens":5,"completion_tokens":2}`,
			prompt: 5, completion: 2, incrementalContent: "Hello world", bufferedContent: "Hello world", jsonContent: "Hello world"},
		{name: "tool-call completion", events: []string{sseT1, sseTF, sseU53, sseDONE}, endUsage: `{"prompt_tokens":5,"completion_tokens":3}`,
			prompt: 5, completion: 3, toolCalls: 1},
	}
}

func assertSSEBillingTokens(t *testing.T, what string, got *int64, want int64) {
	t.Helper()
	switch {
	case want < 0 && got != nil:
		t.Errorf("%s=%d, want none", what, *got)
	case want >= 0 && (got == nil || *got != want):
		t.Errorf("%s=%v, want %d", what, got, want)
	}
}

func TestSSEBillingIsIdenticalAcrossPaths(t *testing.T) {
	for _, sc := range sseBillingScenarios() {
		for _, framing := range []struct{ name, nl string }{{"LF", "\n"}, {"CRLF", "\r\n"}} {
			for _, path := range sseBillingPaths() {
				if path.json && (sc.stall || sc.tail != "") {
					continue // a JSON body is whole: no stall or unterminated tail to carry
				}
				sc, framing, path := sc, framing, path
				t.Run(sc.name+"/"+framing.name+"/"+path.name, func(t *testing.T) {
					attempt := path.run(t, sc, framing.nl)
					assertSSEBillingTokens(t, "prompt_tokens", attempt.PromptTokens, sc.prompt)
					assertSSEBillingTokens(t, "completion_tokens", attempt.CompletionTokens, sc.completion)
					if sc.stall && path.name == "http-buffered" {
						return // a buffered upstream read never reaches the buyer
					}
					out := attempt.SettlementOutput
					if out == nil {
						t.Fatalf("no settlement output")
					}
					want := sc.incrementalContent
					switch {
					case path.json:
						want = sc.jsonContent
					case path.buffered:
						want = sc.bufferedContent
					}
					if out.Content != want {
						t.Errorf("settled content=%q, want %q", out.Content, want)
					}
					if len(out.ToolCalls) != sc.toolCalls {
						t.Errorf("settled tool calls=%d, want %d", len(out.ToolCalls), sc.toolCalls)
					}
				})
			}
		}
	}
}

// Independent review LOW: once content was delivered, the prompt of a usage
// event the buyer began to receive is kept even when its terminator never
// arrived; the completion is not.
func TestDeliveredSSEAccountingKeepsPromptOfPartlyDeliveredUsageEvent(t *testing.T) {
	a := newDeliveredSSEAccounting()
	feed := func(b string, accepted int) {
		a.provider([]byte(b))
		a.render([]byte(b))
		a.written([]byte(b)[:accepted])
	}
	e1 := sseE1 + "\n\n"
	feed(e1, len(e1))
	usageLine := sseU52 + "\n"
	feed(usageLine, len(usageLine))
	feed("\n", 0) // the terminator write fails
	u := a.billableUsage()
	if u.prompt == nil || *u.prompt != 5 {
		t.Fatalf("prompt=%v, want 5", u.prompt)
	}
	if u.completion != nil {
		t.Fatalf("completion=%d, want none: its event was not delivered", *u.completion)
	}
}

// The recorded ceiling clamps both the provider credit and the buyer debit,
// so on every path it must cover an honest count, however the provider frames
// its output.
func TestCompletedStreamCeilingCoversHonestCompletionOnEveryPath(t *testing.T) {
	usage := func(completion string) string {
		return `data: {"id":"c","choices":[],"usage":{"prompt_tokens":5,"completion_tokens":` + completion + `,"total_tokens":9}}`
	}
	var reasoning []string
	for i := 0; i < 300; i++ {
		reasoning = append(reasoning, `data: {"id":"c","choices":[{"delta":{"reasoning_content":"hm"}}]}`)
	}
	big := strings.Repeat("a b ", 1000)
	scenarios := []sseBillingScenario{
		{name: "held text", events: []string{`data: {"id":"c","choices":[{"delta":{"content":"` + big + `"},"finish_reason":"stop"}]}`, usage("2000"), sseDONE}, completion: 2000},
		{name: "held tool call", events: []string{strings.Replace(sseT1, "Makefile", big, 1), sseTF, usage("2000"), sseDONE}, completion: 2000},
		{name: "held reasoning", events: []string{`data: {"id":"c","choices":[{"delta":{"reasoning_content":"` + big + `"}}]}`, sseE1, usage("2001"), sseDONE}, completion: 2001},
		{name: "held reasoning then tool call", events: []string{`data: {"id":"c","choices":[{"delta":{"reasoning_content":"` + big + `"}}]}`, sseT1, sseTF, usage("2045"), sseDONE}, completion: 2045},
		{name: "reasoning then tool call", events: append(reasoning, sseT1, sseTF, usage("345"), sseDONE), completion: 345},
	}
	for _, sc := range scenarios {
		for _, path := range sseBillingPaths() {
			if path.json {
				continue // a JSON body has its own body-length ceiling
			}
			t.Run(sc.name+"/"+path.name, func(t *testing.T) {
				attempt := path.run(t, sc, "\n")
				assertSSEBillingTokens(t, "completion_tokens", attempt.CompletionTokens, sc.completion)
				if attempt.EstimatedCompTokens == nil || *attempt.EstimatedCompTokens < sc.completion {
					t.Fatalf("ceiling=%v, below the honest completion %d", attempt.EstimatedCompTokens, sc.completion)
				}
			})
		}
	}
}

// A cancel that reaches the provider after it completed settles the stream as
// completed, with the same ceiling.
func TestLateCancelCeilingCoversHonestCompletion(t *testing.T) {
	const honest = 2000
	chunks := make(chan providerws.InferenceResponseChunk)
	errs := make(chan error, 1)
	terminal := make(chan providerws.InferenceResponseEnd, 1)
	terminal <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: "req-ws", Status: "complete", ChunksSent: 2}
	relay := providerws.NewRelayStreamForTest(providerws.RelayStream{
		RequestID: "req-ws", Chunks: chunks, Done: make(chan providerws.InferenceResponseEnd), Errors: errs, CancelTerminal: terminal,
	}, func(string, *int64) {})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: "req-ws", Data: `data: {"id":"c","choices":[{"delta":{"content":"` + strings.Repeat("a b ", 1000) + `"},"finish_reason":"stop"}]}` + "\n\n" +
			`data: {"id":"c","choices":[],"usage":{"prompt_tokens":5,"completion_tokens":2000,"total_tokens":2005}}` + "\n\n" + sseDONE + "\n\n"}
		// Taken only once the [DONE] block was written.
		chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: "req-ws", Seq: 1}
		cancel()
		errs <- providerws.ErrRelayClosed
	}()
	req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil).WithContext(ctx)
	server := &Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}
	result, attempt := server.forwardWSStreaming(httptest.NewRecorder(), req, "req-ws", pool.Provider{ProviderID: "provider-a"}, relay, &forwardState{}, 0)
	if result != wsForwardCancelled {
		t.Fatalf("result=%v, want the late-cancel path", result)
	}
	assertSSEBillingTokens(t, "completion_tokens", attempt.CompletionTokens, honest)
	if attempt.EstimatedCompTokens == nil || *attempt.EstimatedCompTokens < honest {
		t.Fatalf("ceiling=%v, below the honest completion %d", attempt.EstimatedCompTokens, honest)
	}
}

func TestCompletionEstimateBasis(t *testing.T) {
	s := &Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}
	a := newDeliveredSSEAccounting()
	event := []byte(sseE1 + "\n\n")
	a.provider(event)
	a.render(event)
	a.written(event)
	r := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil)
	r.Header.Set(effectiveMaxOutputTokensHeader, "4096")
	base := *s.observedCompletionTokensFromBytes(a.deliveredBytes())
	reported := int64(100000)
	if got := *a.completionEstimate(s, r, &forwardState{}, nil); got != base {
		t.Fatalf("unreported completion estimate=%d, want the byte estimate %d", got, base)
	}
	if got := *a.completionEstimate(s, r, &forwardState{}, &reported); got != completionCeilingAllowance+2 {
		t.Fatalf("text ceiling=%d, want the delivered text's", got)
	}
	// A cancelled stream's delivered count is bounded the same way.
	var cancelled requestLogAttempt
	a.applyUsage(s, r, &forwardState{}, &cancelled, sseUsage{completion: &reported})
	if cancelled.EstimatedCompTokens == nil || *cancelled.EstimatedCompTokens != completionCeilingAllowance+2 {
		t.Fatalf("cancelled ceiling=%v", cancelled.EstimatedCompTokens)
	}
	// A held tool selection sends no reasoning: the delivered text plus the
	// held-reasoning allowance bounds it, in every mode, below the output limit.
	for _, mode := range []string{"none", "required", "named"} {
		got := *a.completionEstimate(s, r, &forwardState{toolSelection: &toolSelectionPolicy{mode: mode}}, &reported)
		if want := int64(completionCeilingAllowance + 2 + heldReasoningAllowance); got != want {
			t.Fatalf("%s tool-selection ceiling=%d, want %d", mode, got, want)
		}
	}
	// A held stream cut off after delivering text is bounded the same way.
	var heldCancelled requestLogAttempt
	a.applyUsage(s, r, &forwardState{toolSelection: &toolSelectionPolicy{mode: "required"}}, &heldCancelled, sseUsage{completion: &reported})
	if want := int64(completionCeilingAllowance + 2 + heldReasoningAllowance); heldCancelled.EstimatedCompTokens == nil || *heldCancelled.EstimatedCompTokens != want {
		t.Fatalf("held cancelled ceiling=%v, want %d", heldCancelled.EstimatedCompTokens, want)
	}
	// The output limit still caps the sum.
	r.Header.Set(effectiveMaxOutputTokensHeader, "512")
	if got := *a.completionEstimate(s, r, &forwardState{toolSelection: &toolSelectionPolicy{mode: "required"}}, &reported); got != 512 {
		t.Fatalf("tool-selection ceiling=%d, want the output limit 512", got)
	}
}

// A held tool call is bounded by its name and arguments plus the
// held-reasoning allowance, not by the request's output limit.
func TestHeldToolCallCeilingFollowsCallText(t *testing.T) {
	s := &Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}
	a := newDeliveredSSEAccounting()
	events := []byte(sseT1 + "\n\n" + sseTF + "\n\n")
	a.provider(events)
	a.render(events)
	a.written(events)
	r := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil)
	r.Header.Set(effectiveMaxOutputTokensHeader, "32768")
	reported := int64(32768)
	state := &forwardState{toolSelection: &toolSelectionPolicy{mode: "named", name: "read"}}
	got := *a.completionEstimate(s, r, state, &reported)
	want := *reportedCompletionCeiling(nil, toolCallMarkup+`read{"path":"Makefile"}`) + heldReasoningAllowance
	if got != want {
		t.Fatalf("held tool-call ceiling=%d, want %d", got, want)
	}
	if got >= reported {
		t.Fatalf("held tool-call ceiling=%d, want it below the output limit %d", got, reported)
	}
}

// Audit R4 SECURITY M3: tool-call materialization keeps the provider's usage
// for the buyer.
func TestConsolidatedToolCallSSEKeepsUsageEvent(t *testing.T) {
	raw := strings.Join([]string{sseT1, sseTF, sseU53, sseDONE}, "\n\n") + "\n\n"
	out, err := consolidatedToolCallSSE([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(out, []byte(`"completion_tokens":3`)) {
		t.Fatalf("materialized stream dropped the usage event: %q", out)
	}
}

// Independent review 2 MEDIUM: with continuous usage (every chunk carries
// usage) and a final chunk carrying both finish_reason and usage,
// materialization emits one synthesized usage-only event. Re-emitting the
// provider's usage-carrying lines doubled every argument fragment and sent a
// second finish event.
func TestConsolidatedToolCallSSEDoesNotRepeatDeltas(t *testing.T) {
	raw := strings.Join([]string{
		`data: {"id":"c","choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_0123456789abcdef","type":"function","function":{"name":"read","arguments":""}}]}}],"usage":{"prompt_tokens":5,"completion_tokens":1,"total_tokens":6}}`,
		`data: {"id":"c","choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":"}}]}}],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}`,
		`data: {"id":"c","choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Makefile\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}}`,
		sseDONE,
	}, "\n\n") + "\n\n"
	out, err := consolidatedToolCallSSE([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	if n := bytes.Count(out, []byte(`"finish_reason":"tool_calls"`)); n != 1 {
		t.Fatalf("finish events=%d, want 1: %s", n, out)
	}
	if n := bytes.Count(out, []byte("Makefile")); n != 1 {
		t.Fatalf("argument fragments repeated (%d copies): %s", n, out)
	}
	tracker := newSettlementStreamOutputTracker()
	if err := tracker.observeBlock(out); err != nil {
		t.Fatal(err)
	}
	settled := tracker.output("normal_done")
	if len(settled.ToolCalls) != 1 || settled.ToolCalls[0].Arguments != `{"path":"Makefile"}` {
		t.Fatalf("settled tool calls=%+v, want one read call with {\"path\":\"Makefile\"}", settled.ToolCalls)
	}
	a := newDeliveredSSEAccounting()
	a.provider([]byte(raw))
	a.render(out)
	a.written(out)
	u := a.completionUsage(nil)
	if u.prompt == nil || *u.prompt != 5 || u.completion == nil || *u.completion != 3 {
		t.Fatalf("usage=(%v,%v), want (5,3) from the synthesized usage event", u.prompt, u.completion)
	}
}

// A torn SSE line (a provider or buyer cut mid-event) must not hang the
// duplicate-key scan: an unterminated JSON array element consumed nothing
// and the scan looped forever (pre-existing on origin/main).
func TestHasDuplicateJSONKeysReturnsOnTruncatedArray(t *testing.T) {
	done := make(chan bool, 1)
	go func() { done <- hasDuplicateJSONKeys([]byte(`{"id":"c","choices":[{"delta":{"content":" wor`)) }()
	select {
	case dup := <-done:
		if dup {
			t.Fatal("truncated input reported a duplicate key")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("duplicate-key scan did not return on a truncated array")
	}
}

// Under a tool-selection policy, provider output the rendering dropped (a
// repeated call name, hidden reasoning) does not raise the ceiling; delivered
// reasoning replaces the held-reasoning allowance.
func TestHeldSelectionCeilingIgnoresUndeliveredProviderText(t *testing.T) {
	s := &Server{tier2: config.Tier2Config{OutputBytesPerTokenCeiling: 16}}
	r := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil)
	r.Header.Set(effectiveMaxOutputTokensHeader, "32768")
	reported := int64(32768)
	state := &forwardState{toolSelection: &toolSelectionPolicy{mode: "named", name: "read"}}
	delivered := []byte(sseT1 + "\n\n" + sseTF + "\n\n")
	want := *reportedCompletionCeiling(nil, toolCallMarkup+`read{"path":"Makefile"}`) + heldReasoningAllowance

	repeatedName := `data: {"id":"c","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"read"}}]}}]}` + "\n\n"
	hidden := `data: {"id":"c","choices":[{"index":0,"delta":{"reasoning_content":"` + strings.Repeat("x ", 30000) + `"}}]}` + "\n\n"
	for name, padding := range map[string]string{"repeated_name": strings.Repeat(repeatedName, 2000), "hidden_reasoning": hidden} {
		a := newDeliveredSSEAccounting()
		a.provider([]byte(padding))
		a.provider(delivered)
		a.render(delivered)
		a.written(delivered)
		if !a.fullyDelivered() {
			t.Fatalf("%s: stream not fully delivered", name)
		}
		if got := *a.completionEstimate(s, r, state, &reported); got != want {
			t.Fatalf("%s: held ceiling=%d, want %d from the delivered calls", name, got, want)
		}
	}

	// Reasoning the buyer received is counted as text, without the allowance.
	reasoning := []byte(`data: {"id":"c","choices":[{"index":0,"delta":{"reasoning_content":"hm"}}]}` + "\n\n" + sseE1 + "\n\n")
	a := newDeliveredSSEAccounting()
	a.provider(reasoning)
	a.render(reasoning)
	a.written(reasoning)
	none := &forwardState{toolSelection: &toolSelectionPolicy{mode: "none"}}
	if got, want := *a.completionEstimate(s, r, none, &reported), *reportedCompletionCeiling(nil, "hmHello"); got != want {
		t.Fatalf("delivered reasoning ceiling=%d, want %d without the allowance", got, want)
	}
}
