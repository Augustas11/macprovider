package router

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
	"github.com/augstar/macprovider-relayblind"
)

// ---- unit: the derived streaming ceiling -----------------------------------

// TestStreamCeilingNeverBelowLegacyWall pins the monotonicity invariant that
// makes removing the flat wall safe: whatever max_tokens a buyer asks for, the
// derived ceiling is never SHORTER than coordinator_request_seconds, so #760
// can only let a request live longer than it does today — never cut one that
// survives today.
func TestStreamCeilingNeverBelowLegacyWall(t *testing.T) {
	cfg := config.Default()
	legacy := cfg.CoordinatorTimeout()
	max := time.Duration(cfg.Timeouts.StreamCeilingMaxSeconds) * time.Second

	var previous time.Duration
	for _, maxTokens := range []int64{1, 16, 128, 512, 1024, 4096, 65536, 1 << 40, 1<<63 - 1} {
		got := streamCeiling(maxTokens, 0, cfg)
		if got < legacy {
			t.Fatalf("streamCeiling(max_tokens=%d)=%s is BELOW the legacy wall %s", maxTokens, got, legacy)
		}
		if got > max {
			t.Fatalf("streamCeiling(max_tokens=%d)=%s exceeds stream_ceiling_max_seconds %s", maxTokens, got, max)
		}
		if got < previous {
			t.Fatalf("streamCeiling is not monotonic in max_tokens: %d -> %s after %s", maxTokens, got, previous)
		}
		previous = got
	}

	// The formula itself, on a value that lands strictly between the clamps:
	// floor 60s + 2000 * 250ms = 560s (below the 900s max, above the 300s
	// legacy floor).
	if got, want := streamCeiling(2000, 0, cfg), 560*time.Second; got != want {
		t.Fatalf("streamCeiling(2000)=%s want %s (floor + max_tokens*per_token)", got, want)
	}
	// Below the crossover the legacy floor dominates — that IS the
	// monotonicity guarantee, not a bug.
	if got, want := streamCeiling(512, 0, cfg), legacy; got != want {
		t.Fatalf("streamCeiling(512)=%s want the legacy floor %s", got, want)
	}
	// A legacy wall raised above the derived value floors the result.
	raised := cfg
	raised.Timeouts.CoordinatorRequestSeconds = 600
	if got, want := streamCeiling(1, 0, raised), 600*time.Second; got != want {
		t.Fatalf("streamCeiling with coordinator_request_seconds=600 returned %s want %s", got, want)
	}
}

func TestAdaptiveDecodeIdleTimeoutExtendsSlowModelClasses(t *testing.T) {
	cfg := config.Default()
	cfg.Timeouts.StreamingIdleMS = 500
	cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 0 // isolate legacy decode-rate classes

	if got, want := adaptiveDecodeIdleTimeout("llama", cfg, 0), 500*time.Millisecond; got != want {
		t.Fatalf("unknown model idle timeout=%s want configured %s", got, want)
	}

	unbounded := cfg
	unbounded.Timeouts.StreamingIdleMS = 0
	if got := adaptiveDecodeIdleTimeout("mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit", unbounded, 200000); got != 0 {
		t.Fatalf("unbounded 30B idle timeout=%s want no timeout sentinel", got)
	}

	got := adaptiveDecodeIdleTimeout("mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit", cfg, 0)
	if got <= cfg.StreamingIdleTimeout() {
		t.Fatalf("30B idle timeout=%s want greater than configured %s", got, cfg.StreamingIdleTimeout())
	}
	if got > decodeIdleSlowModelMax {
		t.Fatalf("30B idle timeout=%s exceeds cap %s", got, decodeIdleSlowModelMax)
	}
}

// Context-based allowance covers a concurrent prefill, including models whose
// IDs carry no parameter count. Legacy decode-only values remain unchanged.
func TestAdaptiveDecodeIdleTimeoutSharedPrefill(t *testing.T) {
	cfg := config.Default()
	cfg.Timeouts.StreamingIdleMS = 10000
	for _, tc := range []struct {
		model   string
		context int64
		want    time.Duration
	}{
		{"zai-org/GLM-5.3-Flash", 200000, 60 * time.Second},
		{"zai-org/GLM-5.3-Flash-abliterated", 200000, 60 * time.Second},
		{"future-model-with-no-size-in-id", 100000, 60 * time.Second},
		{"llama", 1, 10 * time.Second},
		{"model-20b", 1, 10 * time.Second},
		{"model-24b", 1, 10 * time.Second},
		{"model-30b", 1, 20 * time.Second},
		{"model-32b", 1, 20 * time.Second},
		{"model-70b", 1, 29411764710 * time.Nanosecond},
		{"model-72b", 1, 29411764710 * time.Nanosecond},
		{"model-30b", 200000, 60 * time.Second},
		{"unknown", 2501, 26 * time.Second},
		{"unknown", 1<<63 - 1, 60 * time.Second},
		{"unknown", -1, 60 * time.Second},
		{"unknown", 0, 60 * time.Second},
	} {
		t.Run(tc.model+"/"+strconv.FormatInt(tc.context, 10), func(t *testing.T) {
			if got := adaptiveDecodeIdleTimeout(tc.model, cfg, tc.context); got != tc.want {
				t.Fatalf("idle=%s want %s", got, tc.want)
			}
		})
	}
	cfg.Timeouts.StreamingIdleMS = 90000
	if got := adaptiveDecodeIdleTimeout("unknown", cfg, 200000); got != 90*time.Second {
		t.Fatalf("configured floor lost: %s", got)
	}
	cfg.Timeouts.StreamingIdleMS = 0
	if got := adaptiveDecodeIdleTimeout("unknown", cfg, 200000); got != 0 {
		t.Fatalf("unbounded sentinel lost: %s", got)
	}
	cfg.Timeouts.StreamingIdleMS = 10000
	cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 0
	if got := adaptiveDecodeIdleTimeout("unknown", cfg, 200000); got != 10*time.Second {
		t.Fatalf("invalid rate must not remove idle bound: %s", got)
	}

	// The shared-prefill allowance has its own knob (#2196 audit): 0 restores
	// streaming_idle_ms without turning off first-token prompt scaling, and a
	// larger cap is honoured instead of the fixed slow-model ceiling.
	cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 100
	cfg.Timeouts.DecodeIdleSharedPrefillMaxMS = 0
	if got := adaptiveDecodeIdleTimeout("zai-org/GLM-5.3-Flash", cfg, 200000); got != 10*time.Second {
		t.Fatalf("disabled shared-prefill allowance idle=%s want streaming_idle_ms", got)
	}
	if got := cfg.FirstTokenTimeoutForPrompt(100000); got <= cfg.FirstTokenTimeout() {
		t.Fatalf("first-token scaling must stay on when the shared-prefill allowance is off: %s", got)
	}
	cfg.Timeouts.DecodeIdleSharedPrefillMaxMS = 120000
	if got := adaptiveDecodeIdleTimeout("zai-org/GLM-5.3-Flash", cfg, 200000); got != 120*time.Second {
		t.Fatalf("raised shared-prefill cap idle=%s want 120s", got)
	}
	if got := adaptiveDecodeIdleTimeout("zai-org/GLM-5.3-Flash", cfg, 3000); got != 30*time.Second {
		t.Fatalf("context below the cap idle=%s want 30s", got)
	}
}

func TestSharedPrefillIdleAllowanceUsesServingContextAndStillCutsDeadStream(t *testing.T) {
	for _, dead := range []bool{false, true} {
		t.Run(strconv.FormatBool(dead), func(t *testing.T) {
			client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
				_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":"x"}}]}` + "\n\n"))
				if dead {
					endlessFrameStream(40*time.Millisecond, `: keepalive`+"\n\n")(pw, ctx)
					return
				}
				select {
				case <-ctx.Done():
					_ = pw.CloseWithError(ctx.Err())
					return
				case <-time.After(800 * time.Millisecond):
				}
				_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":"after prefill"}}]}` + "\n\n"))
				_, _ = pw.Write([]byte("data: [DONE]\n\n"))
				_ = pw.Close()
			})
			// A short prompt on one row must inherit the larger serving grant:
			// another row may prefill it. Scale the rate for a two-second test.
			h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
				cfg.Timeouts.StreamingIdleMS = 400
				cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 100000
			}, WithHTTPClient(client), func(s *Server) {
				s.poolz.body.ServingMaxContextTokens = map[string]int{"zai-org/GLM-5.3-Flash": 200000}
			})
			key := createAccountAndKey(t, store, cfg, "acct_shared_prefill")
			started := time.Now()
			resp := postChat(t, h, key, `{"model":"zai-org/GLM-5.3-Flash","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
			body := resp.Body.String()
			if dead {
				if !strings.Contains(body, `"code":"provider_timeout"`) || time.Since(started) > 5*time.Second {
					t.Fatalf("dead stream must be cut within bounded allowance: %.600q", body)
				}
			} else if !strings.Contains(body, "after prefill") || strings.Contains(body, "provider_timeout") {
				t.Fatalf("healthy decode stall exceeded base but should survive: %.600q", body)
			}
		})
	}
}

func TestSharedPrefillIdleAllowanceWithoutStatusMetadata(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":"x"}}]}` + "\n\n"))
		select {
		case <-ctx.Done():
			_ = pw.CloseWithError(ctx.Err())
			return
		case <-time.After(800 * time.Millisecond):
		}
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":"after prefill"}}]}` + "\n\n"))
		_, _ = pw.Write([]byte("data: [DONE]\n\n"))
		_ = pw.Close()
	})
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Timeouts.StreamingIdleMS = 400
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_shared_prefill_no_status")
	resp := postChat(t, h, key, `{"model":"zai-org/GLM-5.3-Flash","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
	if body := resp.Body.String(); !strings.Contains(body, "after prefill") || strings.Contains(body, "provider_timeout") {
		t.Fatalf("missing status metadata must allow shared prefill stall: %.600q", body)
	}
}

// TestStreamCeilingGrantsPromptPrefillTime pins the SPEC-006 §17.5.1 prefill
// term. A 122K-token cold prompt with max_tokens 8 used to get the 300 s floor
// while its first-token phase allowed 300 + 1220 s, so the ceiling cut the
// stream mid-prefill. The ceiling now adds the same prefill allowance.
func TestStreamCeilingGrantsPromptPrefillTime(t *testing.T) {
	cfg := config.Default()
	cfg.Timeouts.CoordinatorRequestSeconds = 300
	cfg.Timeouts.FirstTokenSeconds = 300
	cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 100
	cfg.Timeouts.StreamCeilingMaxSeconds = 3600

	// No prompt estimate: the bound is exactly the max_tokens formula.
	if got, want := streamCeiling(8, 0, cfg), 300*time.Second; got != want {
		t.Fatalf("streamCeiling(8, 0)=%s want %s", got, want)
	}
	// 122,000 tokens at 100 tok/s = 1220 s on top of the 300 s floor.
	const prompt = 122_000
	got := streamCeiling(8, prompt, cfg)
	if want := 1520 * time.Second; got != want {
		t.Fatalf("streamCeiling(8, %d)=%s want %s", prompt, got, want)
	}
	// The same prefill allowance the first-token phase grants. The two clocks
	// start at different moments (first byte vs header commit), so this
	// compares budgets, not deadlines.
	if first := cfg.FirstTokenTimeoutForPrompt(prompt); got-300*time.Second != first-cfg.FirstTokenTimeout() {
		t.Fatalf("ceiling prefill term %s differs from the first-token prefill term %s", got-300*time.Second, first-cfg.FirstTokenTimeout())
	}
	// Rounded up per started second: 101 tokens at 100 tok/s is 2 s.
	if got, want := streamCeiling(8, 101, cfg), 302*time.Second; got != want {
		t.Fatalf("streamCeiling(8, 101)=%s want %s", got, want)
	}
	// Above the floor the prefill term adds to the max_tokens term:
	// 60 s + 2000*250 ms = 560 s, plus 100 s of prefill.
	if got, want := streamCeiling(2000, 10_000, cfg), 660*time.Second; got != want {
		t.Fatalf("streamCeiling(2000, 10000)=%s want %s", got, want)
	}
	// The maximum still binds, including for absurd estimates.
	max := time.Duration(cfg.Timeouts.StreamCeilingMaxSeconds) * time.Second
	for _, p := range []int64{1_000_000, 1 << 40, 1<<63 - 1} {
		if got := streamCeiling(8, p, cfg); got != max {
			t.Fatalf("streamCeiling(8, %d)=%s want the maximum %s", p, got, max)
		}
		if got := streamCeiling(1<<63-1, p, cfg); got != max {
			t.Fatalf("streamCeiling(max, %d)=%s want the maximum %s", p, got, max)
		}
	}
	// Monotonic in the prompt.
	var previous time.Duration
	for _, p := range []int64{0, 1, 100, 10_000, 100_000, 300_000, 1_000_000} {
		got := streamCeiling(512, p, cfg)
		if got < previous {
			t.Fatalf("streamCeiling not monotonic in prompt: %d -> %s after %s", p, got, previous)
		}
		previous = got
	}
	// Scaling disabled: the prompt has no effect.
	off := cfg
	off.Timeouts.FirstTokenPrefillTokensPerSecond = 0
	if got, want := streamCeiling(8, prompt, off), 300*time.Second; got != want {
		t.Fatalf("streamCeiling with scaling off=%s want %s", got, want)
	}
	// Structured streams keep the SPEC-019 300 s bound whatever the prompt.
	s := &Server{cfg: cfg}
	if got := s.effectiveStreamCeiling(8, prompt, true); got != spec019StructuredStreamingCeiling {
		t.Fatalf("structured ceiling with a long prompt=%s want %s", got, spec019StructuredStreamingCeiling)
	}
	// A relay-blind envelope sizes the prefill term from its validated
	// input_token_upper_bound.
	env := relayblind.Envelope{MaxOutputTokens: 8, InputTokenUpperBound: prompt}
	if got, want := s.relayBlindStreamCeiling(env), 1520*time.Second; got != want {
		t.Fatalf("relay-blind ceiling=%s want %s", got, want)
	}
	huge := relayblind.Envelope{MaxOutputTokens: 8, InputTokenUpperBound: 1<<63 - 9}
	if got := s.relayBlindStreamCeiling(huge); got != max {
		t.Fatalf("relay-blind ceiling for a huge bound=%s want the maximum %s", got, max)
	}
}

// TestEffectiveStreamCeilingClampsStructuredOutput pins the deliberate
// conservative choice in #760: SPEC-019 v0.2.4 §AC-V2-9 normatively fixes the
// structured-output streaming budget at 300s, so structured streams keep that
// sub-ceiling until the spec is amended (contract_change stays "none").
func TestEffectiveStreamCeilingClampsStructuredOutput(t *testing.T) {
	s := &Server{cfg: config.Default()}
	plain := s.effectiveStreamCeiling(4096, 0, false)
	if plain <= spec019StructuredStreamingCeiling {
		t.Fatalf("precondition: plain ceiling %s must exceed the SPEC-019 bound %s for this test to mean anything",
			plain, spec019StructuredStreamingCeiling)
	}
	if got := s.effectiveStreamCeiling(4096, 0, true); got != spec019StructuredStreamingCeiling {
		t.Fatalf("structured streaming ceiling=%s want the SPEC-019 pinned %s", got, spec019StructuredStreamingCeiling)
	}
	// The sub-ceiling only ever shortens: a small request stays on its own
	// (already shorter) derived ceiling.
	short := config.Default()
	short.Timeouts.StreamCeilingFloorSeconds = 10
	short.Timeouts.StreamCeilingPerTokenMS = 1
	short.Timeouts.CoordinatorRequestSeconds = 10
	shortServer := &Server{cfg: short}
	if got, want := shortServer.effectiveStreamCeiling(16, 0, true), 10016*time.Millisecond; got != want {
		t.Fatalf("structured ceiling=%s want %s (derived value already below the SPEC-019 bound)", got, want)
	}
}

// ---- unit: the cancellation-cause contract ---------------------------------

// TestPhaseDeadlineExceededDistinguishesPlainCancellation guards the silent
// regression #760 could have introduced. The upstream context is now
// cancel-WITH-CAUSE, so ctx.Err() reports context.Canceled even when a phase
// budget expired: every call site had to move off
// errors.Is(ctx.Err(), context.DeadlineExceeded). This test fails if
// phaseDeadlineExceeded ever starts confusing the two.
func TestPhaseDeadlineExceededDistinguishesPlainCancellation(t *testing.T) {
	expired := newRequestDeadlines(context.Background())
	defer expired.Stop()
	expired.armPhase(deadlinePhaseFirstToken, time.Millisecond)
	select {
	case <-expired.Context().Done():
	case <-time.After(2 * time.Second):
		t.Fatal("phase timer never fired")
	}
	if !errors.Is(expired.Context().Err(), context.Canceled) {
		t.Fatalf("ctx.Err()=%v; a cause-cancelled context reports context.Canceled — the legacy DeadlineExceeded check is exactly what this test forbids", expired.Context().Err())
	}
	if errors.Is(expired.Context().Err(), context.DeadlineExceeded) {
		t.Fatal("ctx.Err() reported DeadlineExceeded; the legacy check would have masked the migration")
	}
	phase, ok := phaseDeadlineExceeded(expired.Context())
	if !ok || phase != deadlinePhaseFirstToken {
		t.Fatalf("phaseDeadlineExceeded=(%q,%v) want (%q,true)", phase, ok, deadlinePhaseFirstToken)
	}
	if got := expired.expiredPhase(); got != deadlinePhaseFirstToken {
		t.Fatalf("expiredPhase=%q want %q", got, deadlinePhaseFirstToken)
	}

	// A plain cancel (buyer disconnect, gateway-side abort) is NOT a phase
	// deadline and must not be reported as one.
	plain := newRequestDeadlines(context.Background())
	plain.Cancel()
	if phase, ok := phaseDeadlineExceeded(plain.Context()); ok {
		t.Fatalf("plain cancellation reported phase %q", phase)
	}
	if got := plain.expiredPhase(); got != "" {
		t.Fatalf("expiredPhase=%q want empty for a plain cancellation", got)
	}
	plain.Stop()

	// The ceiling is armed at most once: a second arm must not extend it.
	ceiling := newRequestDeadlines(context.Background())
	defer ceiling.Stop()
	ceiling.armCeiling(50 * time.Millisecond)
	ceiling.armCeiling(time.Hour)
	select {
	case <-ceiling.Context().Done():
	case <-time.After(2 * time.Second):
		t.Fatal("ceiling was re-armed and never fired")
	}
	if got := ceiling.expiredPhase(); got != deadlinePhaseStreamCeiling {
		t.Fatalf("expiredPhase=%q want %q", got, deadlinePhaseStreamCeiling)
	}
}

// ---- streaming: each phase ends the request on its own clock ---------------

// endlessContentStream emits a content-bearing delta every `every` until the
// upstream request context is cancelled, i.e. a generation that never stalls.
func endlessContentStream(every time.Duration) func(*io.PipeWriter, context.Context) {
	return endlessFrameStream(every, `data: {"id":"c","choices":[{"delta":{"content":"x"}}]}`+"\n\n")
}

func endlessFrameStream(every time.Duration, frame string) func(*io.PipeWriter, context.Context) {
	return func(pw *io.PipeWriter, ctx context.Context) {
		for {
			if _, err := pw.Write([]byte(frame)); err != nil {
				return
			}
			select {
			case <-ctx.Done():
				_ = pw.CloseWithError(ctx.Err())
				return
			case <-time.After(every):
			}
		}
	}
}

// TestStreamCeilingFiresOnEndlessStream is the safety half of #760: removing
// the flat wall must not make a runaway generation unbounded. A stream that
// keeps emitting real content forever is still cut, by the max_tokens-derived
// ceiling. The buyer sees request_timeout (not provider_disconnected, and not
// provider_timeout: the provider never stalled), and the usage row settles as
// provider_timeout (SPEC-006 §17.7.1 named mapping).
func TestStreamCeilingFiresOnEndlessStream(t *testing.T) {
	var upstreamDeadline string
	stream := seamStreamingUpstreamCtx(endlessContentStream(50 * time.Millisecond))
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		upstreamDeadline = r.Header.Get(gatewayStreamDeadlineHeader)
		return stream.Transport.RoundTrip(r)
	})}
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		// Ceiling = clamp(1s + 20*1ms, >=1s, <=1s) = 1s. The idle timer and
		// the first-token phase are left long so the ceiling is the only
		// clock that can fire.
		cfg.Timeouts.CoordinatorRequestSeconds = 1
		cfg.Timeouts.StreamCeilingFloorSeconds = 1
		cfg.Timeouts.StreamCeilingPerTokenMS = 1
		cfg.Timeouts.StreamCeilingMaxSeconds = 1
		cfg.Timeouts.StreamingIdleMS = 30000
		cfg.Timeouts.FirstTokenSeconds = 300
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_ceiling")

	start := time.Now()
	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":20,"messages":[{"role":"user","content":"hi"}]}`, nil)
	elapsed := time.Since(start)

	if elapsed > 5*time.Second {
		t.Fatalf("endless stream ran %s — the ceiling did not bound it", elapsed)
	}
	body := resp.Body.String()
	if strings.Contains(body, "provider_disconnected") || strings.Contains(body, `"code":"provider_timeout"`) {
		t.Fatalf("ceiling expiry must surface as request_timeout only; body=%.400q", body)
	}
	terminal := lastSSEDataFrameBeforeDone(t, body)
	var envelope struct {
		Error struct {
			Message   string `json:"message"`
			Type      string `json:"type"`
			Code      string `json:"code"`
			Retryable *bool  `json:"retryable"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(terminal), &envelope); err != nil {
		t.Fatalf("terminal frame is not standalone JSON: %v frame=%q", err, terminal)
	}
	if envelope.Error.Code != requestTimeoutCode || envelope.Error.Type != "api_error" ||
		envelope.Error.Retryable == nil || *envelope.Error.Retryable ||
		!strings.Contains(envelope.Error.Message, "streaming time limit of 1 s") {
		t.Fatalf("terminal envelope=%+v want api_error request_timeout, retryable=false, the 1 s limit in the message", envelope.Error)
	}
	if outcome, _ := usageEventOutcome(t, dbPath, "acct_ceiling"); outcome != "provider_timeout" {
		t.Fatalf("usage outcome=%q want provider_timeout", outcome)
	}
	// The coordinator labels its request_log row from this deadline: it is
	// the gateway's armed ceiling, gateway first byte + 1 s.
	deadlineMS, err := strconv.ParseInt(upstreamDeadline, 10, 64)
	if err != nil {
		t.Fatalf("upstream %s=%q want Unix ms", gatewayStreamDeadlineHeader, upstreamDeadline)
	}
	if got := time.UnixMilli(deadlineMS); got.Before(start.Add(900*time.Millisecond)) || got.After(start.Add(1100*time.Millisecond)) {
		t.Fatalf("upstream stream deadline=%s want start+1s (start=%s)", got, start)
	}
}

// TestStreamCeilingArmedWithPromptPrefillTime drives the handler end to end:
// the armed ceiling, the coordinator deadline header and the buyer-visible
// limit all include the prompt's prefill allowance (SPEC-006 §17.5.1).
func TestStreamCeilingArmedWithPromptPrefillTime(t *testing.T) {
	var upstreamDeadline string
	// 100 ms per one-byte chunk keeps the content estimate near 11 tokens at
	// the ~4 s ceiling. At 50 ms it reached ceil(81/4) = 21 > max_tokens 20
	// and the stream_output_exceeded terminal won the race.
	stream := seamStreamingUpstreamCtx(endlessContentStream(100 * time.Millisecond))
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		upstreamDeadline = r.Header.Get(gatewayStreamDeadlineHeader)
		return stream.Transport.RoundTrip(r)
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		// Without the prompt: clamp(1s + 20*1ms, >=1s) = 1.02s. The prompt
		// below estimates to about 2,000 tokens; at 1,000 tok/s that adds 2 s
		// or 3 s (rounded up per started second), so the ceiling is 3-4 s.
		cfg.Timeouts.CoordinatorRequestSeconds = 1
		cfg.Timeouts.StreamCeilingFloorSeconds = 1
		cfg.Timeouts.StreamCeilingPerTokenMS = 1
		cfg.Timeouts.StreamCeilingMaxSeconds = 60
		cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 1000
		cfg.Timeouts.StreamingIdleMS = 30000
		cfg.Timeouts.FirstTokenSeconds = 300
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_ceiling_prompt")

	body := `{"model":"llama","stream":true,"max_tokens":20,"messages":[{"role":"user","content":"` + strings.Repeat("a", 8000) + `"}]}`
	want := streamCeiling(20, estimatePromptTokens([]byte(body)), cfg)
	if want < 3*time.Second || want > 4100*time.Millisecond {
		t.Fatalf("precondition: ceiling for the test prompt=%s want 3-4.1 s", want)
	}
	start := time.Now()
	resp := postChat(t, h, key, body, nil)
	elapsed := time.Since(start)
	if elapsed < want-200*time.Millisecond || elapsed > want+3*time.Second {
		t.Fatalf("stream ran %s; want it cut at the prompt-sized ceiling %s", elapsed, want)
	}
	deadlineMS, err := strconv.ParseInt(upstreamDeadline, 10, 64)
	if err != nil {
		t.Fatalf("upstream %s=%q want Unix ms", gatewayStreamDeadlineHeader, upstreamDeadline)
	}
	if got := time.UnixMilli(deadlineMS); got.Before(start.Add(want-100*time.Millisecond)) || got.After(start.Add(want+100*time.Millisecond)) {
		t.Fatalf("upstream stream deadline=%s want start+%s (start=%s)", got, want, start)
	}
	terminal := lastSSEDataFrameBeforeDone(t, resp.Body.String())
	if !strings.Contains(terminal, requestTimeoutCode) || !strings.Contains(terminal, fmt.Sprintf("streaming time limit of %d s", int64(want/time.Second))) {
		t.Fatalf("terminal frame=%q want request_timeout naming the %s limit", terminal, want)
	}
}

// lastSSEDataFrameBeforeDone parses the body as SSE events (a blank line ends
// an event; its data fields join with "\n", as a client sees them) and returns
// the data of the event before `[DONE]`, failing unless the stream ends with
// [DONE].
func lastSSEDataFrameBeforeDone(t *testing.T, body string) string {
	t.Helper()
	var events []string
	var data []string
	for _, line := range strings.Split(body, "\n") {
		if strings.TrimSpace(line) == "" {
			if len(data) > 0 {
				events = append(events, strings.Join(data, "\n"))
				data = nil
			}
			continue
		}
		field, ok := strings.CutPrefix(line, "data: ")
		if !ok {
			t.Fatalf("stream line %q is not a data field; body=%.600q", line, body)
		}
		data = append(data, field)
	}
	if len(data) > 0 {
		events = append(events, strings.Join(data, "\n"))
	}
	if len(events) < 2 || events[len(events)-1] != "[DONE]" {
		t.Fatalf("stream does not end with a terminal event and [DONE]; body=%.600q", body)
	}
	return events[len(events)-2]
}

// TestStreamCeilingDropsTornFrame: the ceiling cancels the upstream mid-read.
// A frame the coordinator had only half sent must not reach the buyer, or the
// request_timeout envelope is spliced onto it and no client can parse either.
func TestStreamCeilingDropsTornFrame(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"reasoning_content":"think"}}]}` + "\n\n"))
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"reasoning_content":"tor`))
		<-ctx.Done()
		_ = pw.CloseWithError(ctx.Err())
	})
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.CoordinatorRequestSeconds = 1
		cfg.Timeouts.StreamCeilingFloorSeconds = 1
		cfg.Timeouts.StreamCeilingPerTokenMS = 1
		cfg.Timeouts.StreamCeilingMaxSeconds = 1
		cfg.Timeouts.StreamingIdleMS = 30000
		cfg.Timeouts.FirstTokenSeconds = 300
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_ceiling_torn")

	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":20,"messages":[{"role":"user","content":"hi"}]}`, nil)
	body := resp.Body.String()
	if strings.Contains(body, `"tor`) {
		t.Fatalf("torn frame reached the buyer; body=%q", body)
	}
	terminal := lastSSEDataFrameBeforeDone(t, body)
	if code := terminalSSEErrorCode(terminal); code != requestTimeoutCode {
		t.Fatalf("terminal frame code=%q want %s; body=%q", code, requestTimeoutCode, body)
	}
	if outcome, _ := usageEventOutcome(t, dbPath, "acct_ceiling_torn"); outcome != "provider_timeout" {
		t.Fatalf("usage outcome=%q want provider_timeout", outcome)
	}
}

// TestStreamCeilingClosesAnOpenEvent: the ceiling fires after a complete data
// line but before its blank separator. The terminal must not join that event.
func TestStreamCeilingClosesAnOpenEvent(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"reasoning_content":"think"}}]}` + "\n\n"))
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"reasoning_content":"open"}}]}` + "\n"))
		<-ctx.Done()
		_ = pw.CloseWithError(ctx.Err())
	})
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.CoordinatorRequestSeconds = 1
		cfg.Timeouts.StreamCeilingFloorSeconds = 1
		cfg.Timeouts.StreamCeilingPerTokenMS = 1
		cfg.Timeouts.StreamCeilingMaxSeconds = 1
		cfg.Timeouts.StreamingIdleMS = 30000
		cfg.Timeouts.FirstTokenSeconds = 300
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_ceiling_open_event")

	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":20,"messages":[{"role":"user","content":"hi"}]}`, nil)
	body := resp.Body.String()
	terminal := lastSSEDataFrameBeforeDone(t, body)
	if code := terminalSSEErrorCode(terminal); code != requestTimeoutCode {
		t.Fatalf("terminal event code=%q want %s (it joined the open event?); body=%q", code, requestTimeoutCode, body)
	}
	if outcome, _ := usageEventOutcome(t, dbPath, "acct_ceiling_open_event"); outcome != "provider_timeout" {
		t.Fatalf("usage outcome=%q want provider_timeout", outcome)
	}
}

// TestStreamCeilingOverMaxTokensNamesTheSettledOutcome: content past max_tokens
// (but under the 8-byte hard guard) settles as stream_output_exceeded, so the
// terminal at the ceiling names that outcome, not request_timeout.
func TestStreamCeilingOverMaxTokensNamesTheSettledOutcome(t *testing.T) {
	client := seamStreamingUpstreamCtx(endlessFrameStream(50*time.Millisecond,
		`data: {"id":"c","choices":[{"delta":{"content":"xxxxxx"}}]}`+"\n\n"))
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.CoordinatorRequestSeconds = 1
		cfg.Timeouts.StreamCeilingFloorSeconds = 1
		cfg.Timeouts.StreamCeilingPerTokenMS = 1
		cfg.Timeouts.StreamCeilingMaxSeconds = 1
		cfg.Timeouts.StreamingIdleMS = 30000
		cfg.Timeouts.FirstTokenSeconds = 300
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_ceiling_overflow")

	// max_tokens 20: overflow above 80 content bytes, hard guard above 160.
	// About 20 frames of 6 bytes arrive before the 1 s ceiling.
	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":20,"messages":[{"role":"user","content":"hi"}]}`, nil)
	terminal := lastSSEDataFrameBeforeDone(t, resp.Body.String())
	outcome, _ := usageEventOutcome(t, dbPath, "acct_ceiling_overflow")
	if code := terminalSSEErrorCode(terminal); code != outcome || code != "stream_output_exceeded" {
		t.Fatalf("terminal code=%q settled outcome=%q, want both stream_output_exceeded", code, outcome)
	}
}

// TestStreamCeilingAnthropicMessagesErrorEvent: the /v1/messages facade turns
// the request_timeout envelope into an Anthropic `event: error` frame.
func TestStreamCeilingAnthropicMessagesErrorEvent(t *testing.T) {
	client := seamStreamingUpstreamCtx(endlessContentStream(50 * time.Millisecond))
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Features.AnthropicMessagesEnabled = true
		cfg.Timeouts.CoordinatorRequestSeconds = 1
		cfg.Timeouts.StreamCeilingFloorSeconds = 1
		cfg.Timeouts.StreamCeilingPerTokenMS = 1
		cfg.Timeouts.StreamCeilingMaxSeconds = 1
		cfg.Timeouts.StreamingIdleMS = 30000
		cfg.Timeouts.FirstTokenSeconds = 300
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_ceiling_anthropic")

	resp := postAnthropicMessages(t, h, key, `{"model":"llama","stream":true,"max_tokens":20,"messages":[{"role":"user","content":"hi"}]}`, nil)
	body := resp.Body.String()
	idx := strings.Index(body, "event: error\n")
	if idx < 0 {
		t.Fatalf("no Anthropic error event; body=%.600q", body)
	}
	data, _, _ := strings.Cut(strings.TrimPrefix(body[idx:], "event: error\n"), "\n")
	var event struct {
		Type  string `json:"type"`
		Error struct {
			Type      string `json:"type"`
			Code      string `json:"code"`
			Retryable *bool  `json:"retryable"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(strings.TrimPrefix(data, "data: ")), &event); err != nil {
		t.Fatalf("error event data=%q: %v", data, err)
	}
	if event.Type != "error" || event.Error.Type != "api_error" || event.Error.Code != requestTimeoutCode ||
		event.Error.Retryable == nil || *event.Error.Retryable {
		t.Fatalf("error event=%+v want api_error request_timeout retryable=false", event)
	}
	if outcome, _ := usageEventOutcome(t, dbPath, "acct_ceiling_anthropic"); outcome != "provider_timeout" {
		t.Fatalf("usage outcome=%q want provider_timeout", outcome)
	}
}

// TestStreamDeadlineHeaderOnlyOnPlainStreams: non-streaming requests have no
// stream ceiling, and structured streams keep SPEC-019's provider_timeout, so
// neither tells the coordinator to label a cut as request_timeout.
func TestStreamDeadlineHeaderOnlyOnPlainStreams(t *testing.T) {
	var seen []string
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		seen = append(seen, r.Header.Get(gatewayStreamDeadlineHeader))
		return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}},
			`{"id":"c","object":"chat.completion","created":1,"model":"llama","usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2},"choices":[{"index":0,"message":{"role":"assistant","content":"{}"},"finish_reason":"stop"}]}`), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_deadline_header")

	_ = postChat(t, h, key, `{"model":"llama","max_tokens":20,"messages":[{"role":"user","content":"hi"}]}`, nil)
	_ = postChat(t, h, key, structuredStreamingRequestBody(), nil)
	if len(seen) != 2 {
		t.Fatalf("upstream calls=%d want 2", len(seen))
	}
	for i, v := range seen {
		if v != "" {
			t.Fatalf("call %d carried %s=%q; only plain streams carry it", i, gatewayStreamDeadlineHeader, v)
		}
	}
}

// TestHeartbeatOnlyStreamDiesAtFirstToken pins the #760 guard after #1570
// moved decode-idle behind the first content frame: a provider that keeps the
// socket warm with role-only frames and never produces content is still cut,
// now by the first-token phase rather than decode-idle. Role-only frames
// neither disarm first-token nor arm decode-idle.
func TestHeartbeatOnlyStreamDiesAtFirstToken(t *testing.T) {
	// A role-only delta: real SSE traffic, zero generated content.
	// streamingCompletionDeltaBytes excludes role/id/type/name, so this must
	// NOT count as progress.
	client := seamStreamingUpstreamCtx(endlessFrameStream(40*time.Millisecond,
		`data: {"id":"c","choices":[{"delta":{"role":"assistant"}}]}`+"\n\n"))
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.StreamingIdleMS = 400
		cfg.Timeouts.FirstTokenSeconds = 1
		// Every other clock is left long: only the first-token budget can
		// end this stream.
		cfg.Timeouts.CoordinatorRequestSeconds = 300
		cfg.Timeouts.StreamCeilingFloorSeconds = 300
		cfg.Timeouts.StreamCeilingMaxSeconds = 900
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_heartbeat")

	start := time.Now()
	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
	elapsed := time.Since(start)

	if elapsed > 5*time.Second {
		t.Fatalf("heartbeat-only stream ran %s — role-only frames disarmed the first-token phase", elapsed)
	}
	if elapsed < 900*time.Millisecond {
		t.Fatalf("heartbeat-only stream ended after %s, before the 1s first-token budget — decode-idle is still armed before first content", elapsed)
	}
	if !strings.Contains(resp.Body.String(), `"code":"provider_timeout"`) {
		t.Fatalf("want provider_timeout terminal after %s; body=%.400q", elapsed, resp.Body.String())
	}
	if outcome, _ := usageEventOutcome(t, dbPath, "acct_heartbeat"); outcome != "provider_timeout" {
		t.Fatalf("usage outcome=%q want provider_timeout", outcome)
	}
}

// TestWedgedAfterContentDiesAtDecodeIdle: once content has started, a
// provider that degrades to role-only frames is cut by decode-idle, which
// #1570 arms on the first content frame.
func TestWedgedAfterContentDiesAtDecodeIdle(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		if _, err := pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":"x"}}]}` + "\n\n")); err != nil {
			return
		}
		endlessFrameStream(40*time.Millisecond, `data: {"id":"c","choices":[{"delta":{"role":"assistant"}}]}`+"\n\n")(pw, ctx)
	})
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.StreamingIdleMS = 400
		cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 0 // isolate content/decode-only deadline
		cfg.Timeouts.FirstTokenSeconds = 300
		cfg.Timeouts.CoordinatorRequestSeconds = 300
		cfg.Timeouts.StreamCeilingFloorSeconds = 300
		cfg.Timeouts.StreamCeilingMaxSeconds = 900
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_wedged_after_content")

	start := time.Now()
	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
	elapsed := time.Since(start)

	if elapsed > 5*time.Second {
		t.Fatalf("wedged stream ran %s — decode-idle did not arm on first content", elapsed)
	}
	if !strings.Contains(resp.Body.String(), `"code":"provider_timeout"`) {
		t.Fatalf("want provider_timeout terminal after %s; body=%.400q", elapsed, resp.Body.String())
	}
	if outcome, _ := usageEventOutcome(t, dbPath, "acct_wedged_after_content"); outcome != "provider_timeout" {
		t.Fatalf("usage outcome=%q want provider_timeout", outcome)
	}
}

// TestLongPrefillLongerThanDecodeIdleSucceeds is the #1570 regression: a
// provider that commits headers, emits a role frame and then spends longer
// than the decode-idle budget in prefill before its first content must not be
// cut as decode_idle. Prefill belongs to the first-token phase.
func TestLongPrefillLongerThanDecodeIdleSucceeds(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		if _, err := pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"role":"assistant"}}]}` + "\n\n")); err != nil {
			return
		}
		select {
		case <-ctx.Done():
			_ = pw.CloseWithError(ctx.Err())
			return
		case <-time.After(1500 * time.Millisecond): // prefill, 3x the idle budget
		}
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":"hello"}}]}` + "\n\n"))
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":1,"total_tokens":4}}` + "\n\n"))
		_, _ = pw.Write([]byte(`data: [DONE]` + "\n\n"))
		_ = pw.Close()
	})
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.StreamingIdleMS = 500
		cfg.Timeouts.FirstTokenSeconds = 30
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_long_prefill")

	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
	body := resp.Body.String()
	if !strings.Contains(body, `"content":"hello"`) || !strings.Contains(body, "data: [DONE]") || strings.Contains(body, "provider_timeout") {
		t.Fatalf("a prefill longer than decode-idle was cut; body=%.600q", body)
	}
}

// TestUnknownDeltaKeyDoesNotCountAsProgress pins the #760 security-lane fix:
// the delta classifier is an ALLOWLIST of generated-output keys, so a provider
// emitting frames with unknown keys (delta:{"foo":"x"}) cannot reset the
// content-progress timer, disarm the first-token phase, or hold a slot to the
// stream ceiling while shipping nothing a client consumes.
func TestUnknownDeltaKeyDoesNotCountAsProgress(t *testing.T) {
	cases := []struct {
		name    string
		account string
		frame   string
	}{
		{"flat_unknown_key", "acct_unknown_delta",
			`data: {"id":"c","choices":[{"delta":{"foo":"x"}}]}` + "\n\n"},
		// R2 bypass class: allowlisted leaf smuggled under an unknown
		// container must not count either.
		{"allowlisted_leaf_under_unknown_container", "acct_nested_delta",
			`data: {"id":"c","choices":[{"delta":{"foo":{"content":"x"}}}]}` + "\n\n"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			client := seamStreamingUpstreamCtx(endlessFrameStream(40*time.Millisecond, tc.frame))
			h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
				cfg.Coordinator.BuyerURL = "http://coordinator.test"
				cfg.Timeouts.StreamingIdleMS = 400
				// #1570: before first content only the first-token budget can
				// end this stream; unknown keys must not disarm it.
				cfg.Timeouts.CoordinatorRequestSeconds = 300
				cfg.Timeouts.FirstTokenSeconds = 1
				cfg.Timeouts.StreamCeilingFloorSeconds = 300
				cfg.Timeouts.StreamCeilingMaxSeconds = 900
			}, WithHTTPClient(client))
			key := createAccountAndKey(t, store, cfg, tc.account)

			start := time.Now()
			resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
			elapsed := time.Since(start)

			if elapsed > 5*time.Second {
				t.Fatalf("non-content delta stream ran %s — the classifier is counting "+
					"non-output paths as generated output, so a provider can fabricate progress", elapsed)
			}
			if !strings.Contains(resp.Body.String(), `"code":"provider_timeout"`) {
				t.Fatalf("want provider_timeout terminal after %s; body=%.400q", elapsed, resp.Body.String())
			}
			if outcome, _ := usageEventOutcome(t, dbPath, tc.account); outcome != "provider_timeout" {
				t.Fatalf("usage outcome=%q want provider_timeout", outcome)
			}
		})
	}
}

// TestStructuredTimeoutDuringRetryBackoff pins the #760 code-lane fix: when
// the admission budget expires during retry backoff, doCoordinatorChatWithRetry
// returns its last retryable 503 with err == nil. A structured-streaming buyer
// must still receive the SPEC-019 provider_timeout SSE terminal — not the raw
// JSON 503 pass-through.
func TestStructuredTimeoutDuringRetryBackoff(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		return responseWithBody(http.StatusServiceUnavailable, markedNoProviderHeaders(), noProviderBody()), nil
	})}
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Retry503.Enabled = true
		cfg.Retry503.RetryNoProviderAvailable = true
		cfg.Retry503.MaxAttempts = 3
		// Backoff (3s) straddles the 1s admission budget: the phase expires
		// while the retry loop sleeps, exercising the stale-resp return path.
		cfg.Retry503.BackoffBaseMs = 3000
		cfg.Retry503.BackoffMaxMs = 3000
		cfg.Timeouts.CoordinatorAdmissionSeconds = 1
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_structured_backoff")

	start := time.Now()
	resp := postChat(t, h, key, structuredStreamingRequestBody(), nil)
	elapsed := time.Since(start)

	body := resp.Body.String()
	if !strings.Contains(body, `"code":"provider_timeout"`) {
		t.Fatalf("structured buyer got a non-timeout terminal after admission expiry in backoff "+
			"(%s); body=%.400q", elapsed, body)
	}
	if strings.Contains(body, "no_provider_available") || strings.Contains(body, "coordinator_unavailable") {
		t.Fatalf("raw JSON 503 passed through to a structured-streaming buyer; body=%.400q", body)
	}
	if outcome, _ := usageEventOutcome(t, dbPath, "acct_structured_backoff"); outcome != "provider_timeout" {
		t.Fatalf("usage outcome=%q want provider_timeout", outcome)
	}
}

// TestDeltaClassifierAllowlist unit-pins which delta keys count as generated
// output for both billing estimation and (since #760) deadline progress.
func TestDeltaClassifierAllowlist(t *testing.T) {
	cases := []struct {
		name string
		data string
		want int64
	}{
		{"content", `{"choices":[{"delta":{"content":"abcd"}}]}`, 4},
		{"reasoning_content", `{"choices":[{"delta":{"reasoning_content":"abc"}}]}`, 3},
		{"refusal", `{"choices":[{"delta":{"refusal":"no"}}]}`, 2},
		{"tool_call_arguments", `{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"f","arguments":"{\"a\":1}"}}]}}]}`, 7},
		{"function_call_arguments", `{"choices":[{"delta":{"function_call":{"name":"f","arguments":"{\"a\":1}"}}}]}`, 7},
		{"unknown_key", `{"choices":[{"delta":{"foo":"xxxxxxxx"}}]}`, 0},
		{"role_only", `{"choices":[{"delta":{"role":"assistant"}}]}`, 0},
		{"nested_unknown", `{"choices":[{"delta":{"metadata":{"blob":"xxxxxxxx"}}}]}`, 0},
		// R2 bypass class: an allowlisted LEAF under an unknown container must
		// not count — the classifier is path-aware, not key-aware.
		{"allowlisted_leaf_under_unknown_container", `{"choices":[{"delta":{"foo":{"content":"xxxxxxxx"}}}]}`, 0},
		{"arguments_under_unknown_container", `{"choices":[{"delta":{"metadata":{"arguments":"xxxxxxxx"}}}]}`, 0},
		{"content_under_unknown_array", `{"choices":[{"delta":{"foo":[{"text":"xxxxxxxx"}]}}]}`, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, _, ok := streamingCompletionDeltaBytes(tc.data)
			if !ok {
				t.Fatalf("classifier rejected valid frame %q", tc.data)
			}
			if got != tc.want {
				t.Fatalf("deltaBytes=%d want %d for %q", got, tc.want, tc.data)
			}
		})
	}
}

// TestContentProgressKeepsStreamAliveAcrossIdleBudget is the control for the
// test above: the same idle budget, but frames that DO carry content. The
// stream must survive well past the budget, proving the timer measures
// progress rather than elapsed time.
func TestContentProgressKeepsStreamAliveAcrossIdleBudget(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		for i := 0; i < 10; i++ {
			if _, err := pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":"x"}}]}` + "\n\n")); err != nil {
				return
			}
			select {
			case <-ctx.Done():
				_ = pw.CloseWithError(ctx.Err())
				return
			case <-time.After(100 * time.Millisecond):
			}
		}
		_, _ = pw.Write([]byte(`data: [DONE]` + "\n\n"))
		_ = pw.Close()
	})
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		// 400ms of idle budget, 1s+ of streaming: only per-frame content
		// progress can carry it to [DONE].
		cfg.Timeouts.StreamingIdleMS = 400
		cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 0 // isolate content-progress resets
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_progress")

	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
	body := resp.Body.String()
	if !strings.Contains(body, "data: [DONE]") || strings.Contains(body, "provider_timeout") {
		t.Fatalf("a content-progressing stream was cut by the idle budget; body=%.400q", body)
	}
}

func TestSlowThirtyBContentProgressUsesAdaptiveDecodeIdleBudget(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		frames := []string{
			`data: {"id":"c","choices":[{"delta":{"content":"slow"}}]}` + "\n\n",
			`data: {"id":"c","choices":[{"delta":{"content":" token"}}]}` + "\n\n",
			`data: [DONE]` + "\n\n",
		}
		for i, frame := range frames {
			if _, err := pw.Write([]byte(frame)); err != nil {
				return
			}
			if i == len(frames)-1 {
				break
			}
			select {
			case <-ctx.Done():
				_ = pw.CloseWithError(ctx.Err())
				return
			case <-time.After(750 * time.Millisecond):
			}
		}
		_ = pw.Close()
	})
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.StreamingIdleMS = 500
		cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 0 // isolate content/decode-only deadline
		cfg.Timeouts.FirstTokenSeconds = 30
		cfg.Timeouts.CoordinatorRequestSeconds = 30
		cfg.Timeouts.StreamCeilingFloorSeconds = 30
		cfg.Timeouts.StreamCeilingMaxSeconds = 60
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_slow_30b")

	resp := postChat(t, h, key, `{"model":"mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
	body := resp.Body.String()
	if !strings.Contains(body, "data: [DONE]") || strings.Contains(body, "provider_timeout") {
		t.Fatalf("slow 30B content-progressing stream was cut by decode idle; body=%.400q", body)
	}
}

// TestFirstTokenDeadlineFiresBeforeCeiling covers the gap between "headers
// committed" and "first token": the coordinator accepted the request and then
// produced nothing. The idle timer and the ceiling are both left long, so only
// the first-token phase can end this request.
func TestFirstTokenDeadlineFiresBeforeCeiling(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		<-ctx.Done() // headers committed, then silence
		_ = pw.CloseWithError(ctx.Err())
	})
	h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.FirstTokenSeconds = 1
		cfg.Timeouts.StreamingIdleMS = 30000
		cfg.Timeouts.CoordinatorRequestSeconds = 300
		cfg.Timeouts.StreamCeilingFloorSeconds = 300
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_first_token")

	start := time.Now()
	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
	elapsed := time.Since(start)

	if elapsed > 5*time.Second {
		t.Fatalf("silent post-header stream ran %s — the first-token phase did not fire", elapsed)
	}
	if !strings.Contains(resp.Body.String(), `"code":"provider_timeout"`) {
		t.Fatalf("want provider_timeout terminal after %s; body=%.400q", elapsed, resp.Body.String())
	}
	if strings.Contains(resp.Body.String(), "provider_disconnected") {
		t.Fatalf("first-token expiry must not surface as a provider disconnect; body=%.400q", resp.Body.String())
	}
	if outcome, _ := usageEventOutcome(t, dbPath, "acct_first_token"); outcome != "provider_timeout" {
		t.Fatalf("usage outcome=%q want provider_timeout", outcome)
	}
}

// TestStructuredStreamingTimeoutUsesCause is the regression tripwire for the
// riskiest edit in #760: the two
// errors.Is(upstreamCtx.Err(), context.DeadlineExceeded) checks that used to
// select the SPEC-019 structured-output timeout envelope. Cause-based
// cancellation makes ctx.Err() report context.Canceled, so a missed migration
// would silently downgrade this buyer-visible terminal to
// provider_disconnected / stream_truncated with no compile error.
func TestStructuredStreamingTimeoutUsesCause(t *testing.T) {
	t.Run("mid_stream", func(t *testing.T) {
		client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
			// A committed but content-less frame: headers are up, the
			// first-token phase is still armed.
			_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{},"finish_reason":null}]}` + "\n\n"))
			<-ctx.Done()
			_ = pw.CloseWithError(ctx.Err())
		})
		h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
			cfg.Coordinator.BuyerURL = "http://coordinator.test"
			cfg.Timeouts.FirstTokenSeconds = 1
			cfg.Timeouts.StreamingIdleMS = 30000
		}, WithHTTPClient(client))
		key := createAccountAndKey(t, store, cfg, "acct_structured_cause_mid")

		resp := postChat(t, h, key, structuredStreamingRequestBody(), nil)
		body := resp.Body.String()
		if !strings.Contains(body, `"code":"provider_timeout"`) || !strings.Contains(body, `"settlement_ran":true`) {
			t.Fatalf("structured mid-stream timeout lost its SPEC-019 envelope; body=%.400q", body)
		}
		if strings.Contains(body, "provider_disconnected") || strings.Contains(body, "stream_truncated") {
			t.Fatalf("structured mid-stream timeout downgraded to a disconnect envelope; body=%.400q", body)
		}
		if outcome, _ := usageEventOutcome(t, dbPath, "acct_structured_cause_mid"); outcome != "provider_timeout" {
			t.Fatalf("usage outcome=%q want provider_timeout", outcome)
		}
	})

	t.Run("pre_header", func(t *testing.T) {
		client := hangingCoordinatorClient()
		h, store, dbPath, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
			cfg.Coordinator.BuyerURL = "http://coordinator.test"
			cfg.Timeouts.CoordinatorAdmissionSeconds = 1
		}, WithHTTPClient(client))
		key := createAccountAndKey(t, store, cfg, "acct_structured_cause_pre")

		resp := postChat(t, h, key, structuredStreamingRequestBody(), nil)
		body := resp.Body.String()
		if !strings.Contains(body, `"code":"provider_timeout"`) {
			t.Fatalf("structured pre-header timeout lost its SPEC-019 envelope; body=%.400q", body)
		}
		if strings.Contains(body, "coordinator_unavailable") {
			t.Fatalf("structured pre-header timeout fell through to the generic 503; body=%.400q", body)
		}
		if outcome, _ := usageEventOutcome(t, dbPath, "acct_structured_cause_pre"); outcome != "provider_timeout" {
			t.Fatalf("usage outcome=%q want provider_timeout", outcome)
		}
	})
}

// SPEC-006-R026 / SPEC-001-R015: while the provider holds a tool call, the
// coordinator sends decode-progress comment lines. They re-base an armed
// decode-idle deadline, the buyer never sees them, and the gateway asks for
// them on every streaming request. Without them the same hold is cut.
func TestDecodeProgressKeepsHeldToolCallAliveAndIsNotForwarded(t *testing.T) {
	for _, withProgress := range []bool{true, false} {
		t.Run(strconv.FormatBool(withProgress), func(t *testing.T) {
			var capability string
			stream := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
				_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"reasoning_content":"plan"}}]}` + "\n\n"))
				// A 1.2 s hold against a 400 ms decode-idle budget.
				for i := 0; i < 8; i++ {
					select {
					case <-ctx.Done():
						_ = pw.CloseWithError(ctx.Err())
						return
					case <-time.After(150 * time.Millisecond):
					}
					if withProgress {
						if _, err := pw.Write([]byte(": macprovider-decode-progress\n")); err != nil {
							return
						}
					}
				}
				_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"lookup","arguments":"{\"city\":\"A\"}"}}]}}]}` + "\n\n"))
				_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{},"finish_reason":"tool_calls"}]}` + "\n\n"))
				_, _ = pw.Write([]byte("data: [DONE]\n\n"))
				_ = pw.Close()
			})
			client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
				capability = r.Header.Get(decodeProgressCapabilityHeader)
				return stream.Transport.RoundTrip(r)
			})}
			h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
				cfg.Coordinator.BuyerURL = "http://coordinator.test"
				cfg.Timeouts.StreamingIdleMS = 400
				cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 0 // isolate the decode-only deadline
				cfg.Timeouts.FirstTokenSeconds = 300
				cfg.Timeouts.CoordinatorRequestSeconds = 300
				cfg.Timeouts.StreamCeilingFloorSeconds = 300
				cfg.Timeouts.StreamCeilingMaxSeconds = 900
			}, WithHTTPClient(client))
			key := createAccountAndKey(t, store, cfg, "acct_decode_progress_"+strconv.FormatBool(withProgress))
			resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
			body := resp.Body.String()
			if capability != "1" {
				t.Fatalf("streaming request must opt in to decode progress; header=%q", capability)
			}
			if strings.Contains(body, "macprovider-decode-progress") {
				t.Fatalf("decode progress reached the buyer: %.600q", body)
			}
			if withProgress {
				if !strings.Contains(body, `"name":"lookup"`) || strings.Contains(body, "provider_timeout") {
					t.Fatalf("held tool call with progress must complete: %.600q", body)
				}
				return
			}
			if !strings.Contains(body, `"code":"provider_timeout"`) {
				t.Fatalf("a silent hold past decode idle must still be cut: %.600q", body)
			}
		})
	}
}

// Decode progress is not content: before the first content frame it arms no
// decode-idle deadline, so the first-token phase alone governs prefill.
func TestDecodeProgressBeforeContentArmsNoDecodeIdle(t *testing.T) {
	client := seamStreamingUpstreamCtx(func(pw *io.PipeWriter, ctx context.Context) {
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"role":"assistant","content":""}}]}` + "\n\n"))
		_, _ = pw.Write([]byte(": macprovider-decode-progress\n"))
		select {
		case <-ctx.Done():
			_ = pw.CloseWithError(ctx.Err())
			return
		case <-time.After(900 * time.Millisecond):
		}
		_, _ = pw.Write([]byte(`data: {"id":"c","choices":[{"delta":{"content":"done"}}]}` + "\n\n"))
		_, _ = pw.Write([]byte("data: [DONE]\n\n"))
		_ = pw.Close()
	})
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Timeouts.StreamingIdleMS = 400
		cfg.Timeouts.FirstTokenPrefillTokensPerSecond = 0
		cfg.Timeouts.FirstTokenSeconds = 300
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_decode_progress_prefill")
	resp := postChat(t, h, key, `{"model":"llama","stream":true,"max_tokens":500,"messages":[{"role":"user","content":"hi"}]}`, nil)
	if body := resp.Body.String(); !strings.Contains(body, `"content":"done"`) || strings.Contains(body, "provider_timeout") || strings.Contains(body, "macprovider-decode-progress") {
		t.Fatalf("progress before content must not arm decode idle or reach the buyer: %.600q", body)
	}
}
