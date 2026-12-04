package router

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

// One token costs one micro-dollar on this card.
const swarmTestRateCard = `{"usd_per_million_credits":1.0,"rows":{"llama":{"prompt_rate_per_mtok":1000000,"completion_rate_per_mtok":1000000,"global_multiplier_ppm":1000000}}}`

// swarmCostUpstream answers the rate card and chat seats of 10 prompt and 90
// completion tokens, and records how many seats ran and how many overlapped.
// Like the coordinator, it answers ten quick rate-card reads and then 429.
type swarmCostUpstream struct {
	mu             sync.Mutex
	card           string
	cardStatus     int
	cardReads      atomic.Int64
	onCard         func()
	content        string
	maxTokens      atomic.Int64
	outcome        string
	onSeat         func()
	seats          atomic.Int64
	inFlight, peak int
}

func (u *swarmCostUpstream) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Path == "/v1/rate-card" {
		if u.onCard != nil {
			u.onCard()
		}
		if u.cardReads.Add(1) > 10 {
			return responseWithBody(http.StatusTooManyRequests, nil, `{}`), nil
		}
		return responseWithBody(u.cardStatus, http.Header{"Content-Type": {"application/json"}, "Location": {"/moved-card"}}, u.card), nil
	}
	if r.URL.Path == "/moved-card" { // A followed redirect would find a valid card here.
		return responseWithBody(http.StatusOK, nil, u.card), nil
	}
	if r.URL.Path != "/v1/chat/completions" {
		return responseWithBody(http.StatusNotFound, nil, `{}`), nil
	}
	var req struct {
		MaxTokens int64 `json:"max_tokens"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		return nil, err
	}
	u.maxTokens.Store(req.MaxTokens)
	u.seats.Add(1)
	u.mu.Lock()
	u.inFlight++
	u.peak = max(u.peak, u.inFlight)
	u.mu.Unlock()
	time.Sleep(5 * time.Millisecond)
	if u.onSeat != nil {
		u.onSeat()
	}
	u.mu.Lock()
	u.inFlight--
	u.mu.Unlock()
	if err := r.Context().Err(); err != nil {
		return nil, err
	}
	receipt, closed := "valid", "true"
	if u.outcome != "verified" {
		receipt, closed = "", "false"
	}
	h := http.Header{"Content-Type": {"application/json"}}
	h.Set(settlementModeHeader, "enforce")
	h.Set(settlementPolicyVersionHeader, settlementPolicyVersion)
	h.Set(settlementOutcomeHeader, u.outcome)
	h.Set(settlementReceiptResultHeader, receipt)
	h.Set(settlementClosedHeader, closed)
	return responseWithBody(http.StatusOK, h, `{"id":"c","usage":{"prompt_tokens":10,"completion_tokens":90,"total_tokens":100},"choices":[{"message":{"content":`+itoaString(u.content)+`},"finish_reason":"stop"}]}`), nil
}

func newSwarmCostHarness(t *testing.T) (http.Handler, *swarmCostUpstream, string) {
	t.Helper()
	up := &swarmCostUpstream{card: swarmTestRateCard, cardStatus: http.StatusOK, outcome: "verified", content: "ok"}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Quotas.AccountConcurrency = 4
		cfg.Quotas.AccountDailyTokens = 100000
	}, WithHTTPClient(&http.Client{Transport: up}))
	return h, up, createAccountAndKey(t, store, cfg, "acct_swarm_cost")
}

func swarmCostAgents(n int, model string) string {
	agents := make([]string, n)
	for i := range agents {
		agents[i] = fmt.Sprintf(`{"agent_name":"a%d","model_name":%q,"max_tokens":100}`, i, model)
	}
	return "[" + strings.Join(agents, ",") + "]"
}

func decodeSwarmCost(t *testing.T, resp *httptest.ResponseRecorder) swarmCompletionResponse {
	t.Helper()
	var out swarmCompletionResponse
	if err := json.Unmarshal(resp.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode: %v body=%s", err, resp.Body.String())
	}
	return out
}

// A seat could cost about 190 micro-dollars and costs 100, so a 500 cap admits some
// of eight parallel seats and never more than it can pay for.
func TestSwarmDollarCapHoldsAcrossParallelSeatsAndBatches(t *testing.T) {
	for _, tc := range []struct{ name, path, body string }{
		{"parallel seats", "/v1/swarm/completions", `{"swarm_type":"ConcurrentWorkflow","task":"hi","max_total_usd_micro":500,"agents":` + swarmCostAgents(8, "llama") + `}`},
		{"batch tasks", "/v1/swarm/batch/completions", `{"swarm_type":"SequentialWorkflow","tasks":["a","b","c","d","e","f","g","h"],"max_concurrency":8,"max_total_usd_micro":500,"agents":` + swarmCostAgents(1, "llama") + `}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h, up, key := newSwarmCostHarness(t)
			out := decodeSwarmCost(t, postSwarmJSON(t, h, tc.path, key, tc.body, http.StatusOK))
			if !out.BudgetReached || out.Status != "budget_exceeded" {
				t.Fatalf("status=%s budget_reached=%v", out.Status, out.BudgetReached)
			}
			if up.seats.Load() < 1 || up.seats.Load() > 4 || up.peak != 1 {
				t.Fatalf("seats=%d peak=%d, want 1-4 seats one at a time", up.seats.Load(), up.peak)
			}
			if got := out.Usage.CompleteTotalUSDMicro; got == nil || *got != 100*up.seats.Load() {
				t.Fatalf("complete_total_usd_micro=%v, want %d", got, 100*up.seats.Load())
			}
		})
	}
}

func TestSwarmDollarCapTooSmallRunsNothing(t *testing.T) {
	h, up, key := newSwarmCostHarness(t)
	body := `{"swarm_type":"SequentialWorkflow","task":"hi","max_total_usd_micro":%d,"agents":` + swarmCostAgents(2, "llama") + `}`
	// The seat would cost 100, but it could cost more.
	out := decodeSwarmCost(t, postSwarmJSON(t, h, "/v1/swarm/completions", key, fmt.Sprintf(body, 101), http.StatusOK))
	if up.seats.Load() != 0 || len(out.Seats) != 0 || !out.BudgetReached || out.Status != "budget_exceeded" {
		t.Fatalf("seats=%d out=%+v", up.seats.Load(), out)
	}
	out = decodeSwarmCost(t, postSwarmJSON(t, h, "/v1/swarm/completions", key, fmt.Sprintf(body, 100000), http.StatusOK))
	if up.seats.Load() != 2 || out.Status != "completed" || out.BudgetReached || out.Seats[0].USDMicro == nil || *out.Seats[0].USDMicro != 100 {
		t.Fatalf("seats=%d out=%+v", up.seats.Load(), out)
	}
	// Without the cap the response keeps its earlier fields only.
	plain := postSwarmJSON(t, h, "/v1/swarm/completions", key, fmt.Sprintf(body, 0), http.StatusOK)
	if strings.Contains(plain.Body.String(), "usd_micro") {
		t.Fatalf("uncapped response gained a cost field: %s", plain.Body.String())
	}
}

func TestSwarmDollarCapRefusesUnknownPrice(t *testing.T) {
	row := `{"prompt_rate_per_mtok":1000000,"completion_rate_per_mtok":1000000,"global_multiplier_ppm":1000000}`
	for _, tc := range []struct {
		name, model, card string
		cardStatus, want  int
	}{
		{"only the default row", "llama", `{"usd_per_million_credits":1.0,"rows":{"default":` + row + `}}`, 200, 400},
		{"model that normalizes to default", "openai/default", `{"usd_per_million_credits":1.0,"rows":{"default":` + row + `}}`, 200, 400},
		{"no dollar rate", "llama", `{"rows":{"llama":` + row + `}}`, 200, 400},
		{"zero dollar rate", "llama", `{"usd_per_million_credits":0,"rows":{"llama":` + row + `}}`, 200, 400},
		{"exponent dollar rate", "llama", `{"usd_per_million_credits":1e999999999,"rows":{"llama":` + row + `}}`, 200, 400},
		{"missing completion rate", "llama", `{"usd_per_million_credits":1.0,"rows":{"llama":{"prompt_rate_per_mtok":1,"global_multiplier_ppm":1000000}}}`, 200, 400},
		{"unreadable card", "llama", `not json`, 200, 503},
		{"rate card refused", "llama", swarmTestRateCard, 429, 503},
		{"rate card redirected", "llama", swarmTestRateCard, 302, 503},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h, up, key := newSwarmCostHarness(t)
			up.card, up.cardStatus = tc.card, tc.cardStatus
			out := decodeSwarmCost(t, postSwarmJSON(t, h, "/v1/swarm/completions", key,
				`{"swarm_type":"SequentialWorkflow","task":"hi","max_total_usd_micro":1000000,"agents":`+swarmCostAgents(2, tc.model)+`}`, tc.want))
			if up.seats.Load() != 0 || out.Status != "failed" || len(out.Seats) != 1 || out.Seats[0].Error == "" {
				t.Fatalf("dispatched=%d out=%+v", up.seats.Load(), out)
			}
		})
	}
}

func TestSwarmDollarCapStopsOnIncompleteUsage(t *testing.T) {
	h, up, key := newSwarmCostHarness(t)
	up.outcome = "pending"
	out := decodeSwarmCost(t, postSwarmJSON(t, h, "/v1/swarm/completions", key,
		`{"swarm_type":"ConcurrentWorkflow","task":"hi","max_total_usd_micro":1000000,"agents":`+swarmCostAgents(3, "llama")+`}`, http.StatusOK))
	if up.seats.Load() != 1 || out.Status != "budget_exceeded" || out.Usage.CompleteTotalUSDMicro != nil || out.Seats[0].USDMicro != nil {
		t.Fatalf("seats=%d out=%+v", up.seats.Load(), out)
	}
}

func TestSwarmDollarCapDuplicateRequestAndCancellation(t *testing.T) {
	body := `{"swarm_type":"ConcurrentWorkflow","task":"hi","max_total_usd_micro":1000000,"agents":` + swarmCostAgents(3, "llama") + `}`
	post := func(ctx context.Context, h http.Handler, key string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/v1/swarm/completions", strings.NewReader(body)).WithContext(ctx)
		req.Header.Set("Authorization", "Bearer "+key)
		req.Header.Set("X-Request-ID", "26010000-0000-4000-8000-000000000001")
		resp := httptest.NewRecorder()
		h.ServeHTTP(resp, req)
		return resp
	}

	h, up, key := newSwarmCostHarness(t)
	if resp := post(context.Background(), h, key); resp.Code != http.StatusOK || up.seats.Load() != 3 {
		t.Fatalf("first: status=%d seats=%d body=%s", resp.Code, up.seats.Load(), resp.Body.String())
	}
	if resp := post(context.Background(), h, key); resp.Code != http.StatusConflict || up.seats.Load() != 3 {
		t.Fatalf("retry: status=%d seats=%d body=%s", resp.Code, up.seats.Load(), resp.Body.String())
	}

	h, up, key = newSwarmCostHarness(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	up.onSeat = cancel
	post(ctx, h, key)
	if up.seats.Load() != 1 {
		t.Fatalf("cancelled swarm dispatched %d seats, want 1", up.seats.Load())
	}
}

func TestSwarmDollarCapValidation(t *testing.T) {
	h, _, key := newSwarmCostHarness(t)
	for _, limit := range []string{"-1", "0.5", `"5"`, "9223372036854775808"} {
		postSwarmJSON(t, h, "/v1/swarm/completions", key,
			`{"swarm_type":"SequentialWorkflow","task":"hi","max_total_usd_micro":`+limit+`,"agents":`+swarmCostAgents(1, "llama")+`}`, http.StatusBadRequest)
		postSwarmJSON(t, h, "/v1/swarm/batch/completions", key,
			`{"swarm_type":"SequentialWorkflow","tasks":["hi"],"max_total_usd_micro":`+limit+`,"agents":`+swarmCostAgents(1, "llama")+`}`, http.StatusBadRequest)
	}
}

func TestSwarmSeatPriceRoundsUpAndSaturates(t *testing.T) {
	price := func(prompt, completion, ppm int64, peg string) swarmSeatPrice {
		r, ok := new(big.Rat).SetString(peg)
		if !ok {
			t.Fatalf("bad peg %q", peg)
		}
		return swarmSeatPrice{promptRate: prompt, completionRate: completion, multiplierPPM: ppm, usdPerMillionCredits: r}
	}
	for _, tc := range []struct {
		name               string
		price              swarmSeatPrice
		prompt, completion int64
		want               int64
	}{
		{"fraction rounds up", price(13500, 27000, 1000000, "1.0"), 8, 12, 1},
		{"exact stays exact", price(1000000, 2000000, 1000000, "1.0"), 8, 12, 32},
		{"multiplier", price(1000000, 2000000, 1500000, "1.0"), 8, 12, 48},
		{"peg rounds up", price(1000000, 1000000, 1000000, "0.3"), 1, 0, 1},
		{"no tokens", price(1000000, 1000000, 1000000, "1.0"), 0, 0, 0},
		{"saturates", price(math.MaxInt64, math.MaxInt64, 1000000, "1.0"), math.MaxInt64, math.MaxInt64, math.MaxInt64},
	} {
		if got := tc.price.usdMicro(tc.prompt, tc.completion); got != tc.want {
			t.Errorf("%s: usdMicro=%d want %d", tc.name, got, tc.want)
		}
	}
	// Output tokens may settle as prompt tokens, so the dearer rate bounds them.
	if got := price(3000000, 1000000, 1000000, "1.0").upperBoundUSDMicro(10, 10); got != 60 {
		t.Errorf("upper bound=%d want 60", got)
	}
}

func TestSwarmUsageReportsSeatLatencyPerAccount(t *testing.T) {
	var elapsed atomic.Int64
	up := &swarmCostUpstream{outcome: "verified", content: "ok", onSeat: func() { elapsed.Add(int64(1234 * time.Millisecond)) }}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(&http.Client{Transport: up}), WithNow(func() time.Time { return fixedNow().Add(time.Duration(elapsed.Load())) }))
	owner := createAccountAndKey(t, store, cfg, "acct_latency_owner")
	other := createAccountAndKey(t, store, cfg, "acct_latency_other")
	postSwarmJSON(t, h, "/v1/swarm/completions", owner,
		`{"swarm_id":"latency-1","swarm_type":"SequentialWorkflow","task":"hi","agents":`+swarmCostAgents(2, "llama")+`}`, http.StatusOK)

	resp := assertStatus(t, h, http.MethodGet, "/v1/swarms/latency-1/usage", owner, "", "1.2.3.4", http.StatusOK)
	var usage struct {
		Seats []struct {
			LatencyMS int64 `json:"latency_ms"`
		} `json:"seats"`
	}
	if err := json.Unmarshal(resp.Body.Bytes(), &usage); err != nil {
		t.Fatal(err)
	}
	if len(usage.Seats) != 2 || usage.Seats[0].LatencyMS != 1234 || usage.Seats[1].LatencyMS != 1234 {
		t.Fatalf("want latency_ms 1234 for both seats: %s", resp.Body.String())
	}
	assertStatus(t, h, http.MethodGet, "/v1/swarms/latency-1/usage", other, "", "1.2.3.4", http.StatusNotFound)
}

// Refused seats share one rate-card read, so a large batch under a small cap
// never trips the coordinator's read limit.
func TestSwarmDollarCapRefusalsShareOneRateCardRead(t *testing.T) {
	tasks := `["hi"` + strings.Repeat(`,"hi"`, 31) + `]`
	for _, tc := range []struct{ limit, seats, reads int64 }{
		{1, 0, 1},
		{250, 1, 2}, // Pays for one seat, which is then followed by a fresh read.
	} {
		h, up, key := newSwarmCostHarness(t)
		out := decodeSwarmCost(t, postSwarmJSON(t, h, "/v1/swarm/batch/completions", key,
			fmt.Sprintf(`{"swarm_type":"SequentialWorkflow","tasks":%s,"max_total_usd_micro":%d,"agents":%s}`, tasks, tc.limit, swarmCostAgents(1, "llama")), http.StatusOK))
		if up.seats.Load() != tc.seats || int64(out.Usage.SeatExecutions) != tc.seats || up.cardReads.Load() != tc.reads || out.Status != "budget_exceeded" {
			t.Fatalf("cap %d: seats=%d reads=%d out=%+v", tc.limit, up.seats.Load(), up.cardReads.Load(), out)
		}
		tokens, cost := out.Usage.CompleteTotalTokens, out.Usage.CompleteTotalUSDMicro
		if !out.Usage.UsageComplete || tokens == nil || *tokens != 100*tc.seats || cost == nil || *cost != 100*tc.seats {
			t.Fatalf("cap %d: totals must stay complete: %+v", tc.limit, out.Usage)
		}
	}
}

func TestSwarmCouncilFailsWhenACapSkipsJudges(t *testing.T) {
	for _, tc := range []struct {
		name, limit string
		wantPass    bool
	}{
		{"no cap", `"max_total_tokens":0`, true},
		{"token cap", `"max_total_tokens":100`, false},
		{"dollar cap", `"max_total_usd_micro":800`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h, up, key := newSwarmCostHarness(t)
			up.content = "VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)"
			out := decodeSwarmCost(t, postSwarmJSON(t, h, "/v1/swarm/completions", key,
				`{"swarm_type":"CouncilAsAJudge","task":"hi",`+tc.limit+`,"agents":`+swarmCostAgents(8, "llama")+`}`, http.StatusOK))
			c := out.Council
			if c == nil || c.PassedLanes < 1 || c.PassedLanes != len(out.Seats) || (len(out.Seats) == 8) != tc.wantPass {
				t.Fatalf("council=%+v seats=%d", c, len(out.Seats))
			}
			verdict := map[bool]string{true: "PASS", false: "FAIL"}[tc.wantPass]
			if c.Passed != tc.wantPass || c.Verdict != verdict || !strings.HasPrefix(out.Output, "VERDICT: "+verdict) {
				t.Fatalf("council=%+v output=%q, want %s", c, out.Output, verdict)
			}
		})
	}
}

func TestSwarmDollarCapDefaultSeatOutputLimit(t *testing.T) {
	for tokenCap, want := range map[int]int64{0: 8192, 20000: 8192, 5000: 5000} {
		h, up, key := newSwarmCostHarness(t)
		postSwarmJSON(t, h, "/v1/swarm/completions", key,
			fmt.Sprintf(`{"swarm_type":"SequentialWorkflow","task":"hi","max_total_tokens":%d,"max_total_usd_micro":1000000,"agents":[{"agent_name":"a","model_name":"llama"}]}`, tokenCap), http.StatusOK)
		if got := up.maxTokens.Load(); got != want {
			t.Errorf("max_total_tokens=%d: seat max_tokens=%d want %d", tokenCap, got, want)
		}
	}
}

// Outside runParallel nothing else marks the call before the seat slot is freed.
func TestSwarmPanickingSeatStopsTheCap(t *testing.T) {
	_, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	})
	up := &swarmCostUpstream{onCard: func() { panic("seat") }}
	srv := New(cfg, store, fakeOAuth{}, WithNow(fixedNow), WithHTTPClient(&http.Client{Transport: up}))
	spec, code, msg := validateSwarmSpecCommon("", "SequentialWorkflow", []swarmAgentSpec{{AgentName: "a", ModelName: "llama"}}, 1, "", 0, 1000, nil)
	if code != "" {
		t.Fatal(code, msg)
	}
	var (
		seq, consumed atomic.Int64
		incomplete    atomic.Bool
		panicked      bool
		seatSem       = make(chan struct{}, 1)
		usd           = swarmUSDBudget{max: spec.MaxTotalUSDMicro}
	)
	func() {
		defer func() { panicked = recover() != nil }()
		srv.runSwarmSpec(context.Background(), httptest.NewRequest(http.MethodPost, "/v1/swarm/completions", nil), spec, &seq, &consumed, &usd, &incomplete, seatSem)
	}()
	if !panicked || !incomplete.Load() || len(seatSem) != 0 {
		t.Fatalf("panicked=%v incomplete=%v held slots=%d", panicked, incomplete.Load(), len(seatSem))
	}
}
