package router

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

type usageBreakdownBody struct {
	Window      string `json:"window"`
	WindowStart string `json:"window_start"`
	Quota       struct {
		DailyTokensLimit     int64  `json:"daily_tokens_limit"`
		ResetsAt             string `json:"resets_at"`
		ConcurrencyLimit     int    `json:"concurrency_limit"`
		RequestRatePerSecond int    `json:"request_rate_per_second"`
	} `json:"quota"`
	Models []struct {
		Model            string `json:"model"`
		Requests         int64  `json:"requests"`
		FailedRequests   int64  `json:"failed_requests"`
		CompletionTokens int64  `json:"completion_tokens"`
		TotalTokens      int64  `json:"total_tokens"`
	} `json:"models"`
	RecentRequests []map[string]any `json:"recent_requests"`
}

func decodeUsageBreakdown(t *testing.T, raw []byte) usageBreakdownBody {
	t.Helper()
	var body usageBreakdownBody
	if err := json.Unmarshal(raw, &body); err != nil {
		t.Fatalf("usage json: %v: %s", err, raw)
	}
	return body
}

// #2536: /v1/usage reports the SPEC-006 §5.5 limits, the per-model breakdown
// and the buyer's newest requests, failures included, for that buyer only.
func TestUsageReportsLimitsModelsAndRecentRequestsForTheCallerOnly(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Path != "/v1/chat/completions" {
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
		return responseWithBody(http.StatusServiceUnavailable, markedNoProviderHeaders(), noProviderBody()), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_usage_breakdown")
	other := createAccountAndKey(t, store, cfg, "acct_usage_breakdown_other")

	for i := 0; i < 2; i++ {
		resp := postChat(t, h, key, `{"model":"llama","max_tokens":20,"messages":[{"role":"user","content":"secret prompt"}]}`, nil)
		if resp.Code != http.StatusServiceUnavailable {
			t.Fatalf("status=%d want 503 body=%s", resp.Code, resp.Body.String())
		}
	}

	resp := assertStatus(t, h, http.MethodGet, "/v1/usage", key, "", "1.2.3.4", http.StatusOK)
	body := decodeUsageBreakdown(t, resp.Body.Bytes())
	if body.Window != "today" || body.WindowStart != "2026-05-29T00:00:00Z" {
		t.Fatalf("window = %q from %q, want today from the UTC day", body.Window, body.WindowStart)
	}
	if body.Quota.ResetsAt != "2026-05-30T00:00:00Z" {
		t.Fatalf("resets_at = %q, want the next UTC midnight", body.Quota.ResetsAt)
	}
	if body.Quota.ConcurrencyLimit != cfg.Quotas.AccountConcurrency || body.Quota.RequestRatePerSecond != cfg.Quotas.AccountRequestRatePerSecond {
		t.Fatalf("limits = %+v, want the configured account limits", body.Quota)
	}
	if len(body.Models) != 1 || body.Models[0].Model != "llama" || body.Models[0].Requests != 2 || body.Models[0].FailedRequests != 2 {
		t.Fatalf("models = %+v, want two failed llama requests", body.Models)
	}
	if len(body.RecentRequests) != 2 {
		t.Fatalf("recent_requests = %+v, want 2", body.RecentRequests)
	}
	first := body.RecentRequests[0]
	if first["model"] != "llama" || first["result"] != "failure" || first["failure_reason"] != "all_providers_busy" {
		t.Fatalf("recent request = %+v, want the failed llama attempt with its reason", first)
	}
	for _, field := range []string{"request_id", "provider_id", "buyer_hash", "routed_model", "pool_id"} {
		if _, ok := first[field]; ok {
			t.Fatalf("recent request leaks %q: %+v", field, first)
		}
	}
	if strings.Contains(resp.Body.String(), "secret prompt") {
		t.Fatalf("usage echoes prompt text: %s", resp.Body.String())
	}

	otherBody := decodeUsageBreakdown(t, assertStatus(t, h, http.MethodGet, "/v1/usage", other, "", "1.2.3.4", http.StatusOK).Body.Bytes())
	if len(otherBody.Models) != 0 || len(otherBody.RecentRequests) != 0 {
		t.Fatalf("another account sees this buyer's rows: %+v", otherBody)
	}
}

func TestUsageWindowParameter(t *testing.T) {
	h, store, _, cfg := newTestHarness(t, fakeOAuth{})
	key := createAccountAndKey(t, store, cfg, "acct_usage_window")
	week := decodeUsageBreakdown(t, assertStatus(t, h, http.MethodGet, "/v1/usage?window=7d", key, "", "1.2.3.4", http.StatusOK).Body.Bytes())
	if week.Window != "7d" || week.WindowStart != fixedNow().Add(-7*24*time.Hour).Format(time.RFC3339) {
		t.Fatalf("7d window = %q from %q", week.Window, week.WindowStart)
	}
	month := decodeUsageBreakdown(t, assertStatus(t, h, http.MethodGet, "/v1/usage?window=30d", key, "", "1.2.3.4", http.StatusOK).Body.Bytes())
	if month.Window != "30d" || month.WindowStart != fixedNow().Add(-demandTelemetryRetention).Format(time.RFC3339) {
		t.Fatalf("30d window = %q from %q, want it clamped to the kept demand rows", month.Window, month.WindowStart)
	}
	for _, bad := range []string{"1h", "yesterday", "7D"} {
		assertStatus(t, h, http.MethodGet, "/v1/usage?window="+bad, key, "", "1.2.3.4", http.StatusBadRequest)
	}
}
