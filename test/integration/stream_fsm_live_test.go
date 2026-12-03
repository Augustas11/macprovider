package integration

import (
	"context"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

// The buyer-visible stream from a real gateway process keeps the provider's
// finish frame ahead of [DONE], and a cancelled read does not stick the next
// request. Line-level transition traces live in the gateway router tests.
func TestLiveStreamFinishPrecedesDoneAndCancelDoesNotStick(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true})
	if len(s.fakeProvs) == 0 {
		t.Fatal("scenario started no provider")
	}
	const finish = `{"id":"chatcmpl-fake-integration","object":"chat.completion.chunk","created":1780000000,"model":"llama-3.2-3b-instruct","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}`
	body := `{"model":"llama-3.2-3b-instruct","stream":true,"max_tokens":32,"messages":[{"role":"user","content":"hi"}]}`

	status, _, respBody := s.chatRequest(map[string]string{
		"X-Request-ID": "33333333-3333-4333-8333-000000000258",
	}, body)
	if status != http.StatusOK {
		t.Fatalf("stream status=%d body=%s", status, respBody)
	}
	assertFinishThenDone(t, string(respBody), finish)

	s.fakeProvs[0].streamDecodeDelay = 800 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.gatewayBaseURL+"/v1/chat/completions", strings.NewReader(body))
	if err != nil {
		t.Fatalf("cancel request: %v", err)
	}
	req.Header.Set("Authorization", "Bearer "+s.apiKey)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Request-ID", "33333333-3333-4333-8333-000000000259")
	client := &http.Client{Timeout: 8 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("cancel stream: %v", err)
	}
	buf := make([]byte, 128)
	_, _ = resp.Body.Read(buf)
	cancel()
	_, _ = io.Copy(io.Discard, resp.Body)
	resp.Body.Close()

	status, _, respBody = s.chatRequest(map[string]string{
		"X-Request-ID": "33333333-3333-4333-8333-000000000260",
	}, body)
	if status != http.StatusOK {
		t.Fatalf("stream after cancel status=%d body=%s", status, respBody)
	}
	assertFinishThenDone(t, string(respBody), finish)
	if s.fakeProvs[0].Hits() < 2 {
		t.Fatalf("provider hits=%d, want the follow-up request to be served", s.fakeProvs[0].Hits())
	}
}

func assertFinishThenDone(t *testing.T, body, finish string) {
	t.Helper()
	finishAt := strings.Index(body, finish)
	doneAt := strings.LastIndex(body, "data: [DONE]")
	if finishAt < 0 || doneAt < 0 || finishAt > doneAt {
		t.Fatalf("finish at %d done at %d body=%s", finishAt, doneAt, body)
	}
	helloAt := strings.Index(body, "hello ")
	if helloAt < 0 || helloAt > finishAt {
		t.Fatalf("content before finish: hello=%d finish=%d", helloAt, finishAt)
	}
	rest := body[doneAt+len("data: [DONE]"):]
	if strings.Contains(rest, "data:") {
		t.Fatalf("data after [DONE]: %q", rest)
	}
}
