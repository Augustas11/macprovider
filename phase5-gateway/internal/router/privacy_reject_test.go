package router

import (
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"

	"github.com/augstar/macprovider-gateway/internal/config"
	"github.com/augstar/macprovider-relayblind"
)

// captureSlog routes the default slog logger to a buffer for one test.
func captureSlog(t *testing.T) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewJSONHandler(&buf, nil)))
	t.Cleanup(func() { slog.SetDefault(previous) })
	return &buf
}

func privacyRouteEvents(t *testing.T, logs *bytes.Buffer) []map[string]any {
	t.Helper()
	var events []map[string]any
	for _, line := range bytes.Split(logs.Bytes(), []byte("\n")) {
		var event map[string]any
		if len(line) == 0 || json.Unmarshal(line, &event) != nil || event["event"] != "privacy_route_rejected" {
			continue
		}
		events = append(events, event)
	}
	return events
}

// SPEC-049-R030: the gateway records the coordinator's closed reason for a
// refused privacy request, counts it, and never forwards the internal header
// or the reason to the buyer.
func TestPrivacyGatewayRecordsUpstreamRejectReason(t *testing.T) {
	for _, tc := range []struct {
		name, header, want string
		headers            []string
	}{
		{name: "closed reason", headers: []string{relayblind.PrivacyRejectPostureExpired}, want: relayblind.PrivacyRejectPostureExpired},
		{name: "unknown reason", headers: []string{"provider-123-is-quarantined"}, want: relayblind.PrivacyRejectOther},
		{name: "repeated header", headers: []string{relayblind.PrivacyRejectPostureExpired, relayblind.PrivacyRejectSlotUnavailable}, want: relayblind.PrivacyRejectOther},
		{name: "missing header", want: relayblind.PrivacyRejectOther},
	} {
		t.Run(tc.name, func(t *testing.T) {
			res, _ := pilotReservationFixture(t, false)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				for _, value := range tc.headers {
					w.Header().Add(relayblind.PrivacyRejectReasonHeader, value)
				}
				w.WriteHeader(http.StatusServiceUnavailable)
				io.WriteString(w, `{"error":{"code":"privacy_class_unavailable","message":"Privacy class is unavailable"}}`)
			}))
			defer upstream.Close()
			h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(c *config.Config) {
				enablePrivacy(c)
				c.Coordinator.BuyerURL = upstream.URL
			})
			key := createAccountAndKey(t, store, cfg, "privacy-reject-reason")
			logs := captureSlog(t)
			body := privacyReservationBody(t, relayblind.ReservationResponse{Model: res.Model, Stream: res.Stream, MaxOutputTokens: res.MaxOutputTokens, InputTokenUpperBound: res.InputTokenUpperBound})
			resp := postPrivacy(h, key, "/v1/relay-blind/route-reservations", body, map[string]string{privacyClassHeader: privacyClassV1})
			if resp.Code != http.StatusServiceUnavailable {
				t.Fatalf("status %d %s", resp.Code, resp.Body.String())
			}
			assertPrivacyError(t, resp.Body.String(), resp.Code, privacyClassUnavailable, "none", "")
			if got := resp.Header().Values(relayblind.PrivacyRejectReasonHeader); len(got) != 0 {
				t.Fatalf("reason header forwarded to the buyer: %v", got)
			}
			for _, leaked := range []string{relayblind.PrivacyRejectPostureExpired, "provider-123"} {
				if strings.Contains(resp.Body.String(), leaked) {
					t.Fatalf("buyer body carries %q: %s", leaked, resp.Body.String())
				}
			}
			events := privacyRouteEvents(t, logs)
			if len(events) != 1 || events[0]["phase"] != relayblind.PrivacyRejectPhaseReservation || events[0]["reason"] != tc.want || events[0]["code"] != privacyClassUnavailable {
				t.Fatalf("events=%v", events)
			}
			if strings.Contains(logs.String(), "provider-123") || strings.Contains(logs.String(), key) {
				t.Fatalf("log carries an unvetted value: %s", logs.String())
			}
			line := `gateway_privacy_route_rejections_total{phase="reservation",reason="` + tc.want + `"} 1`
			loopback := httptest.NewRequest(http.MethodGet, "/metrics", nil)
			loopback.RemoteAddr = "127.0.0.1:9100"
			metrics := httptest.NewRecorder()
			h.ServeHTTP(metrics, loopback)
			if !strings.Contains(metrics.Body.String(), line) {
				t.Fatalf("metric %q missing from %s", line, metrics.Body.String())
			}
			operator := httptest.NewRequest(http.MethodGet, "/metrics", nil)
			operator.Header.Set("Authorization", "Bearer operator-key")
			metrics = httptest.NewRecorder()
			h.ServeHTTP(metrics, operator)
			if !strings.Contains(metrics.Body.String(), line) {
				t.Fatal("operator bearer did not see the privacy counters")
			}
			for _, outside := range []func(*http.Request){
				func(r *http.Request) {},
				func(r *http.Request) { r.RemoteAddr = "127.0.0.1:9100"; r.Header.Set("X-Forwarded-For", "203.0.113.9") },
			} {
				public := httptest.NewRequest(http.MethodGet, "/metrics", nil)
				outside(public)
				metrics = httptest.NewRecorder()
				h.ServeHTTP(metrics, public)
				if strings.Contains(metrics.Body.String(), "gateway_privacy_route_rejections_total") {
					t.Fatal("privacy counters served to a non-loopback, unauthenticated scraper")
				}
			}
		})
	}
}

// A plain relay-blind refusal is not a privacy event.
func TestRelayBlindGatewayRefusalIsNotPrivacyEvent(t *testing.T) {
	res, _ := pilotReservationFixture(t, false)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set(relayblind.PrivacyRejectReasonHeader, relayblind.PrivacyRejectSlotUnavailable)
		w.WriteHeader(http.StatusServiceUnavailable)
		io.WriteString(w, `{"error":{"code":"relay_blind_provider_unsupported"}}`)
	}))
	defer upstream.Close()
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(c *config.Config) {
		c.Features.RelayBlindRequests.Enabled = true
		c.Coordinator.BuyerURL = upstream.URL
	})
	key := createAccountAndKey(t, store, cfg, "relay-blind-reject")
	logs := captureSlog(t)
	body := privacyReservationBody(t, relayblind.ReservationResponse{Model: res.Model, Stream: res.Stream, MaxOutputTokens: res.MaxOutputTokens, InputTokenUpperBound: res.InputTokenUpperBound})
	resp := postPrivacy(h, key, "/v1/relay-blind/route-reservations", body, nil)
	if resp.Code != http.StatusServiceUnavailable || len(resp.Header().Values(relayblind.PrivacyRejectReasonHeader)) != 0 {
		t.Fatalf("status %d headers %v", resp.Code, resp.Header())
	}
	if events := privacyRouteEvents(t, logs); len(events) != 0 {
		t.Fatalf("relay-blind refusal logged as privacy: %v", events)
	}
}

// SPEC-041-R007 (#2355): a reservation the coordinator refuses with the
// retryable relay_blind_provider_unsupported 503 (for example a MiniMax model
// with no declaring provider) reaches the buyer as retryable, with a
// Retry-After and a new-reservation retry action. A permanent relay-blind
// code stays non-retryable and keeps its do-not-reuse message.
func TestRelayBlindProviderUnsupportedReachesBuyerAsRetryable(t *testing.T) {
	for _, tc := range []struct {
		code       string
		status     int
		retryable  bool
		retryAfter string
		message    string
	}{
		{"relay_blind_provider_unsupported", http.StatusServiceUnavailable, true, "1", "Relay-blind transaction rejected; retry with a new reservation and envelope"},
		{"relay_blind_replay", http.StatusConflict, false, "", "Relay-blind transaction rejected; do not reuse its envelope"},
	} {
		t.Run(tc.code, func(t *testing.T) {
			res, _ := pilotReservationFixture(t, false)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(tc.status)
				io.WriteString(w, `{"error":{"code":"`+tc.code+`","message":"upstream detail","retryable":`+strconv.FormatBool(tc.retryable)+`}}`)
			}))
			defer upstream.Close()
			h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(c *config.Config) {
				c.Features.RelayBlindRequests.Enabled = true
				c.Coordinator.BuyerURL = upstream.URL
			})
			key := createAccountAndKey(t, store, cfg, "relay-blind-"+tc.code)
			body := privacyReservationBody(t, relayblind.ReservationResponse{Model: res.Model, Stream: res.Stream, MaxOutputTokens: res.MaxOutputTokens, InputTokenUpperBound: res.InputTokenUpperBound})
			resp := postPrivacy(h, key, "/v1/relay-blind/route-reservations", body, nil)
			if resp.Code != tc.status {
				t.Fatalf("status %d, want %d: %s", resp.Code, tc.status, resp.Body.String())
			}
			var got struct {
				Error struct {
					Code        string `json:"code"`
					Message     string `json:"message"`
					Retryable   bool   `json:"retryable"`
					Macprovider *struct {
						RetryAction string `json:"retry_action"`
					} `json:"macprovider"`
				} `json:"error"`
			}
			if err := json.Unmarshal(resp.Body.Bytes(), &got); err != nil {
				t.Fatalf("body %s: %v", resp.Body.String(), err)
			}
			if got.Error.Code != tc.code || got.Error.Retryable != tc.retryable || got.Error.Message != tc.message {
				t.Fatalf("error %+v, want code %q retryable %v message %q", got.Error, tc.code, tc.retryable, tc.message)
			}
			if strings.Contains(resp.Body.String(), "upstream detail") {
				t.Fatalf("upstream message leaked: %s", resp.Body.String())
			}
			if resp.Header().Get("Retry-After") != tc.retryAfter {
				t.Fatalf("Retry-After %q, want %q", resp.Header().Get("Retry-After"), tc.retryAfter)
			}
			if got.Error.Macprovider == nil {
				t.Fatalf("no macprovider metadata: %s", resp.Body.String())
			}
			want := "do_not_resubmit"
			if tc.retryable {
				want = "new_reservation_and_envelope"
			}
			if got.Error.Macprovider.RetryAction != want {
				t.Fatalf("retry_action %q, want %q", got.Error.Macprovider.RetryAction, want)
			}
		})
	}
}

// A refusal at consume is recorded at the consume phase.
func TestPrivacyGatewayRecordsConsumePhase(t *testing.T) {
	res := privacyReservationFixture(t, false)
	raw := pilotEnvelopeFixture(t, res)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set(relayblind.PrivacyRejectReasonHeader, relayblind.PrivacyRejectPostureExpired)
		w.WriteHeader(http.StatusServiceUnavailable)
		io.WriteString(w, `{"error":{"code":"privacy_class_posture_stale"}}`)
	}))
	defer upstream.Close()
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(c *config.Config) {
		enablePrivacy(c)
		c.Coordinator.BuyerURL = upstream.URL
	})
	key := createAccountAndKey(t, store, cfg, "privacy-reject-consume")
	logs := captureSlog(t)
	resp := postPrivacy(h, key, "/v1/chat/completions", raw, privacyChatHeaders())
	if resp.Code != http.StatusServiceUnavailable || len(resp.Header().Values(relayblind.PrivacyRejectReasonHeader)) != 0 {
		t.Fatalf("status %d headers %v", resp.Code, resp.Header())
	}
	events := privacyRouteEvents(t, logs)
	if len(events) != 1 || events[0]["phase"] != relayblind.PrivacyRejectPhaseConsume || events[0]["reason"] != relayblind.PrivacyRejectPostureExpired {
		t.Fatalf("events=%v", events)
	}
}
