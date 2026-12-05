package router

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

const (
	slotModel  = "zai-org/glm-5.3-flash-uncensored"
	slotAnswer = `{"id":"c","object":"chat.completion","usage":{"prompt_tokens":3,"completion_tokens":1,"total_tokens":4},"choices":[{"index":0,"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]}`
)

// slotHarness has a coordinator that reports each chat request on started and
// answers it after one receive from finish. Streams get headers and a first
// chunk at once, and end after that receive.
type slotHarness struct {
	t       *testing.T
	s       *Server
	h       http.Handler
	store   *reservationCaptureStore
	cfg     config.Config
	started chan string
	finish  chan struct{}
}

func newSlotHarness(t *testing.T, maxInFlight int, wait time.Duration) *slotHarness {
	t.Helper()
	sh := &slotHarness{t: t, started: make(chan string, 64), finish: make(chan struct{})}
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Path != "/v1/chat/completions" {
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
		body, _ := io.ReadAll(r.Body)
		sh.started <- r.Header.Get("X-MacProvider-Account")
		if strings.Contains(string(body), `"stream":true`) {
			pr, pw := io.Pipe()
			go func() {
				_, _ = io.WriteString(pw, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n")
				<-sh.finish
				_, _ = io.WriteString(pw, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":1,\"total_tokens\":4}}\n\ndata: [DONE]\n\n")
				_ = pw.Close()
			}()
			return &http.Response{StatusCode: http.StatusOK, Header: http.Header{"Content-Type": []string{"text/event-stream"}}, Body: pr}, nil
		}
		select {
		case <-sh.finish:
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, slotAnswer), nil
		case <-r.Context().Done():
			return nil, r.Context().Err()
		}
	})}
	_, sqliteStore, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Quotas.AccountDailyTokens = 10_000_000
		cfg.Quotas.DemoDailyTokensPerIP = 100_000
		cfg.Quotas.AccountConcurrency = 8
		cfg.Features.ResponsesAPIEnabled = true
		cfg.Features.AnthropicMessagesEnabled = true
		if maxInFlight > 0 {
			cfg.Limits.ModelSharedConcurrency = map[string]config.ModelSharedConcurrency{
				slotModel: {MaxInFlight: maxInFlight, ExemptAccountIDs: []string{"acct_listed"}},
			}
		}
	})
	sh.cfg = cfg
	sh.store = &reservationCaptureStore{Store: sqliteStore}
	sh.s = New(cfg, sh.store, fakeOAuth{}, WithNow(fixedNow), WithHTTPClient(client))
	sh.s.modelSlotWait = wait
	sh.h = sh.s.Handler()
	return sh
}

func (sh *slotHarness) key(account string) string {
	return createAccountAndKey(sh.t, sh.store.Store, sh.cfg, account)
}

func (sh *slotHarness) send(ctx context.Context, path, key, body string, headers map[string]string) <-chan *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body)).WithContext(ctx)
	if key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	req.Header.Set("Content-Type", "application/json")
	for name, value := range distinctRequestID(headers) {
		req.Header.Set(name, value)
	}
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		resp := httptest.NewRecorder()
		sh.h.ServeHTTP(resp, req)
		done <- resp
	}()
	return done
}

func (sh *slotHarness) chat(key, model string) <-chan *httptest.ResponseRecorder {
	return sh.send(context.Background(), "/v1/chat/completions", key, slotChatBody(model, false), nil)
}

func slotChatBody(model string, stream bool) string {
	return fmt.Sprintf(`{"model":%q,"max_tokens":8,"stream":%t,"messages":[{"role":"user","content":"hi"}]}`, model, stream)
}

func slotRecv[T any](t *testing.T, ch <-chan T, what string) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(20 * time.Second):
		t.Fatalf("timed out: %s", what)
		panic("unreachable")
	}
}

func (sh *slotHarness) waitStarted(n int) {
	sh.t.Helper()
	for range n {
		slotRecv(sh.t, sh.started, "request did not reach the coordinator")
	}
}

func (sh *slotHarness) finishOK(responses ...<-chan *httptest.ResponseRecorder) {
	sh.t.Helper()
	for range responses {
		select {
		case sh.finish <- struct{}{}:
		case <-time.After(20 * time.Second):
			sh.t.Fatal("no request to finish")
		}
	}
	for _, done := range responses {
		if resp := slotRecv(sh.t, done, "response"); resp.Code != http.StatusOK {
			sh.t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
		}
	}
}

// waitFree waits until every place is released.
func (sh *slotHarness) waitFree() {
	sh.t.Helper()
	places := sh.s.modelSlots[config.NormalizeModelKey(slotModel)].places
	for deadline := time.Now().Add(20 * time.Second); len(places) != 0; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			sh.t.Fatalf("%d places leaked", len(places))
		}
	}
}

func (sh *slotHarness) reservations() int {
	sh.store.mu.Lock()
	defer sh.store.mu.Unlock()
	return len(sh.store.requested)
}

func TestModelSlotsKeepListedAccountServed(t *testing.T) {
	sh := newSlotHarness(t, 2, 50*time.Millisecond)
	listed, a, b := sh.key("acct_listed"), sh.key("acct_a"), sh.key("acct_b")

	var others []<-chan *httptest.ResponseRecorder
	for i := range 10 {
		others = append(others, sh.chat([]string{a, b}[i%2], slotModel))
	}
	sh.waitStarted(2)
	var running []<-chan *httptest.ResponseRecorder
	for range 4 {
		running = append(running, sh.chat(listed, slotModel))
	}
	// The other eight have nowhere to go: every further start is the listed account.
	for range 4 {
		if got := slotRecv(t, sh.started, "listed account blocked"); got != "acct_listed" {
			t.Fatalf("account %q took a reserved slot", got)
		}
	}
	refused := 0
	for _, done := range others {
		select {
		case resp := <-done:
			assertGatewayCapacityShed(t, resp.Code, resp.Header(), resp.Body.String())
			refused++
		case <-time.After(2 * time.Second):
			running = append(running, done)
		}
	}
	if refused != 8 {
		t.Fatalf("refused=%d want 8", refused)
	}
	if got := sh.reservations(); got != 6 {
		t.Fatalf("quota reservations=%d want 6: refused requests must not reserve", got)
	}
	sh.finishOK(running...)
	sh.waitFree()
}

// Every spelling and every plaintext route shares the one limit.
func TestModelSlotsCoverAliasesAndRoutes(t *testing.T) {
	sh := newSlotHarness(t, 1, 20*time.Millisecond)
	key := sh.key("acct_a")
	demo := issueDemoToken(t, sh.h, "1.2.3.4")
	holder := sh.chat(key, slotModel)
	sh.waitStarted(1)

	for _, model := range []string{
		"ZAI-ORG/GLM-5.3-Flash-Uncensored",
		"glm-5.3-flash-uncensored",
		"z-ai/glm-5.3-flash-uncensored-free",
		"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
		"zai-org/glm-5.3-flaſh-uncenſored",
	} {
		resp := slotRecv(t, sh.chat(key, model), model)
		assertGatewayCapacityShed(t, resp.Code, resp.Header(), resp.Body.String())
	}
	for _, tc := range []struct {
		path, key, body string
		headers         map[string]string
	}{
		{path: "/v1/responses", key: key, body: `{"model":"` + slotModel + `","input":"hi","store":false}`},
		{path: "/v1/messages", key: key, body: `{"model":"` + slotModel + `","max_tokens":8,"messages":[{"role":"user","content":"hi"}]}`},
		{path: "/v1/chat/completions", body: slotChatBody(slotModel, false), headers: map[string]string{"X-Demo-Token": demo, "X-Real-IP": "1.2.3.4"}},
	} {
		resp := slotRecv(t, sh.send(context.Background(), tc.path, tc.key, tc.body, tc.headers), tc.path)
		if resp.Code != http.StatusTooManyRequests || resp.Header().Get("Retry-After") != "1" {
			t.Fatalf("%s status=%d Retry-After=%q body=%s", tc.path, resp.Code, resp.Header().Get("Retry-After"), resp.Body.String())
		}
	}
	other := sh.chat(key, "llama")
	sh.waitStarted(1)
	sh.finishOK(holder, other)
	sh.waitFree()
}

func TestModelSlotsWaiterAdmittedWhenPlaceFrees(t *testing.T) {
	for _, stream := range []bool{false, true} {
		t.Run(fmt.Sprintf("stream=%t", stream), func(t *testing.T) {
			sh := newSlotHarness(t, 1, 20*time.Second)
			key := sh.key("acct_a")
			first := sh.send(context.Background(), "/v1/chat/completions", key, slotChatBody(slotModel, stream), nil)
			sh.waitStarted(1)
			second := sh.chat(key, slotModel)
			select {
			case <-sh.started:
				t.Fatal("second request ran before the first one ended")
			case <-time.After(100 * time.Millisecond):
			}
			sh.finishOK(first)
			sh.waitStarted(1)
			sh.finishOK(second)
			sh.waitFree()
		})
	}
}

func TestModelSlotsClientCancel(t *testing.T) {
	sh := newSlotHarness(t, 1, time.Hour)
	key := sh.key("acct_a")
	runCtx, cancelRun := context.WithCancel(context.Background())
	running := sh.send(runCtx, "/v1/chat/completions", key, slotChatBody(slotModel, false), nil)
	sh.waitStarted(1)

	waitCtx, cancelWait := context.WithCancel(context.Background())
	waiting := sh.send(waitCtx, "/v1/chat/completions", key, slotChatBody(slotModel, false), nil)
	time.Sleep(50 * time.Millisecond)
	cancelWait()
	slotRecv(t, waiting, "cancelled waiter did not return")
	if got := sh.reservations(); got != 1 {
		t.Fatalf("quota reservations=%d want 1", got)
	}
	cancelRun()
	slotRecv(t, running, "cancelled request did not return")
	sh.waitFree()
}

func TestModelSlotsReleasedOnErrorAndPanic(t *testing.T) {
	for _, mode := range []string{"error", "panic"} {
		t.Run(mode, func(t *testing.T) {
			sh := newSlotHarness(t, 1, time.Second)
			sh.s.client = &http.Client{Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
				if mode == "panic" {
					panic("coordinator client")
				}
				return nil, errors.New("coordinator down")
			})}
			key := sh.key("acct_a")
			for range 2 {
				if resp := slotRecv(t, sh.chat(key, slotModel), mode); resp.Code < 500 {
					t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
				}
				sh.waitFree()
			}
		})
	}
}

func TestModelSlotsSwarmSeatsWaitTheirTurn(t *testing.T) {
	// Every seat runs longer than the wait an ordinary request gets.
	sh := newSlotHarness(t, 1, 10*time.Millisecond)
	key := sh.key("acct_a")
	agent := func(name string) string {
		return fmt.Sprintf(`{"agent_name":%q,"model_name":%q,"max_tokens":8}`, name, slotModel)
	}
	body := fmt.Sprintf(`{"swarm_type":"ConcurrentWorkflow","task":"hi","agents":[%s,%s,%s]}`, agent("a"), agent("b"), agent("c"))
	done := sh.send(context.Background(), "/v1/swarm/completions", key, body, nil)
	for range 3 {
		sh.waitStarted(1)
		select {
		case <-sh.started:
			t.Fatal("two seats ran at once")
		case <-time.After(50 * time.Millisecond):
		}
		sh.finish <- struct{}{}
	}
	resp := slotRecv(t, done, "swarm")
	if resp.Code != http.StatusOK || strings.Count(resp.Body.String(), `"status":"succeeded"`) < 3 {
		t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
	}
	sh.waitFree()
}

func TestModelSlotsOneAccountCannotFillTheQueue(t *testing.T) {
	sh := newSlotHarness(t, 1, 20*time.Second)
	flood := sh.key("acct_a")
	var admitted []<-chan *httptest.ResponseRecorder
	admitted = append(admitted, sh.chat(flood, slotModel))
	sh.waitStarted(1)
	slots := sh.s.modelSlots[config.NormalizeModelKey(slotModel)]
	pending := func(want int) {
		t.Helper()
		for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
			slots.mu.Lock()
			n := slots.accounts["acct_a"]
			slots.mu.Unlock()
			if n == want {
				return
			}
			if time.Now().After(deadline) {
				t.Fatalf("acct_a has %d requests, want %d", n, want)
			}
		}
	}
	for range 7 {
		admitted = append(admitted, sh.chat(flood, slotModel))
	}
	pending(8) // newSlotHarness sets AccountConcurrency to 8.
	refused := slotRecv(t, sh.chat(flood, slotModel), "request over the account limit")
	if refused.Code != http.StatusTooManyRequests || !strings.Contains(refused.Body.String(), "account_concurrency_exceeded") {
		t.Fatalf("status=%d body=%s", refused.Code, refused.Body.String())
	}
	if sh.reservations() != 1 {
		t.Fatalf("reservations=%d, want only the running request's", sh.reservations())
	}
	admitted = append(admitted, sh.chat(sh.key("acct_b"), slotModel))
	for i := range admitted {
		if i > 0 {
			sh.waitStarted(1)
		}
		sh.finish <- struct{}{}
	}
	for _, done := range admitted {
		if resp := slotRecv(t, done, "admitted request"); resp.Code != http.StatusOK {
			t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
		}
	}
	pending(0)
}

func TestModelSlotsSwarmSeatsDoNotKeepOthersOut(t *testing.T) {
	sh := newSlotHarness(t, 1, 2*time.Second)
	hold, err := sh.s.acquireModelSlot(context.Background(), slotModel, "acct_a", 8)
	if err != nil {
		t.Fatal(err)
	}
	order := make(chan string, 2)
	wait := func(ctx context.Context, name string) {
		release, err := sh.s.acquireModelSlot(ctx, slotModel, name, 8)
		if err != nil {
			order <- name + " refused"
			return
		}
		order <- name
		release()
	}
	go wait(withSwarmSeatUsageObserver(context.Background(), func(swarmSeatUsageObservation) {}), "seat")
	time.Sleep(time.Second)
	go wait(context.Background(), "ordinary")
	time.Sleep(1500 * time.Millisecond) // The seat's first wait has ended, the ordinary one has not.
	hold()
	if first, second := slotRecv(t, order, "first"), slotRecv(t, order, "second"); first != "ordinary" || second != "seat" {
		t.Fatalf("served %q then %q, want the ordinary request first", first, second)
	}
}

func TestModelSlotsRelayBlindRefusedBeforeConsume(t *testing.T) {
	res, _ := pilotReservationFixture(t, false)
	raw := pilotEnvelopeFixture(t, res)
	_, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(c *config.Config) {
		c.Features.RelayBlindRequests.Enabled = true
		c.Coordinator.BuyerURL = "http://coordinator.test"
		c.Limits.ModelSharedConcurrency = map[string]config.ModelSharedConcurrency{
			"test-model": {MaxInFlight: 1, ExemptAccountIDs: []string{"acct_listed"}},
		}
	})
	s := New(cfg, store, fakeOAuth{}, WithNow(fixedNow), WithHTTPClient(&http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		t.Errorf("refused envelope reached %s", r.URL.Path)
		return responseWithBody(http.StatusNotFound, nil, `{}`), nil
	})}))
	s.modelSlotWait = 10 * time.Millisecond
	release, err := s.acquireModelSlot(context.Background(), "test-model", "acct_b", 1)
	if err != nil {
		t.Fatal("first place refused")
	}
	defer release()
	resp := postChat(t, s.Handler(), createAccountAndKey(t, store, cfg, "acct_a"), string(raw),
		map[string]string{"X-Request-ID": "123e4567-e89b-42d3-a456-426614174088"})
	assertGatewayCapacityShed(t, resp.Code, resp.Header(), resp.Body.String())
}

func TestModelSlotsUnlimitedWithoutConfig(t *testing.T) {
	sh := newSlotHarness(t, 0, 0)
	key := sh.key("acct_a")
	var running []<-chan *httptest.ResponseRecorder
	for range 6 {
		running = append(running, sh.chat(key, slotModel))
	}
	sh.waitStarted(6)
	sh.finishOK(running...)
}
