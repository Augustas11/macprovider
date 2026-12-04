package integration

import (
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

type swarmIntegrationResult struct {
	Status        string `json:"status"`
	BudgetReached bool   `json:"budget_reached"`
	Seats         []struct {
		HTTPStatus int    `json:"http_status"`
		USDMicro   *int64 `json:"usd_micro"`
		Error      string `json:"error"`
	} `json:"seats"`
	Usage struct {
		CompleteTotalUSDMicro *int64 `json:"complete_total_usd_micro"`
	} `json:"usage"`
}

func (s *scenario) postSwarm(path, body string, want int) swarmIntegrationResult {
	s.t.Helper()
	status, _, raw := s.jsonRequest(http.MethodPost, path, nil, body)
	if status != want {
		s.t.Fatalf("POST %s status=%d want %d body=%s", path, status, want, raw)
	}
	var out swarmIntegrationResult
	if err := json.Unmarshal(raw, &out); err != nil {
		s.t.Fatalf("decode %s: %v body=%s", path, err, raw)
	}
	return out
}

// SPEC-006-R029 across the real gateway and coordinator: seats are priced from
// the coordinator's served rate card and settled by verified receipts.
func TestSwarmDollarCapAndSeatLatencyEndToEnd(t *testing.T) {
	s := newScenario(t, scenarioOpts{
		seedAccount:                        true,
		settlementReceiptProvider:          true,
		settlementEnforceMode:              true,
		settlementReconcileIntervalSeconds: 1,
	})
	agents := fmt.Sprintf(`[{"agent_name":"one","model_name":%q,"max_tokens":1000},{"agent_name":"two","model_name":%q,"max_tokens":1000}]`,
		settlementFixtureModelID, settlementFixtureModelID)

	// 1000 output tokens can cost 27 micro-dollars, so 20 starts nothing.
	out := s.postSwarm("/v1/swarm/completions", `{"swarm_id":"e2e-small","swarm_type":"ConcurrentWorkflow","task":"hi","max_total_usd_micro":20,"agents":`+agents+`}`, http.StatusOK)
	if !out.BudgetReached || out.Status != "budget_exceeded" || len(out.Seats) != 0 || s.fakeProv.Hits() != 0 {
		t.Fatalf("a 20 micro-dollar cap let a seat start: hits=%d out=%+v", s.fakeProv.Hits(), out)
	}

	out = s.postSwarm("/v1/swarm/completions", `{"swarm_id":"e2e-swarm","swarm_type":"ConcurrentWorkflow","task":"hi","max_total_usd_micro":1000,"agents":`+agents+`}`, http.StatusOK)
	if out.Status != "completed" || len(out.Seats) != 2 || s.fakeProv.Hits() != 2 {
		t.Fatalf("a 1000 micro-dollar cap must run both seats: hits=%d out=%+v", s.fakeProv.Hits(), out)
	}
	if got := out.Usage.CompleteTotalUSDMicro; got == nil || *got != 2 {
		t.Fatalf("complete_total_usd_micro=%v, want 1 per seat", got)
	}

	// The cap spans the batch. A seat could cost about 30 and costs 1, so a cap
	// of 33 pays for a few of the eight tasks and then stops.
	batch := s.postSwarm("/v1/swarm/batch/completions", fmt.Sprintf(`{"swarm_id":"e2e-batch","swarm_type":"SequentialWorkflow","tasks":["a","b","c","d","e","f","g","h"],"max_concurrency":8,"max_total_usd_micro":33,"agents":[{"agent_name":"one","model_name":%q,"max_tokens":1000}]}`, settlementFixtureModelID), http.StatusOK)
	if ran := s.fakeProv.Hits() - 2; !batch.BudgetReached || ran < 1 || ran > 7 {
		t.Fatalf("batch ran %d of 8 tasks, want some and not all: %+v", ran, batch)
	}

	status, _, raw := s.jsonRequest(http.MethodGet, "/v1/swarms/e2e-swarm/usage", nil, "")
	var usage struct {
		UsageComplete bool `json:"usage_complete"`
		Seats         []struct {
			LatencyMS *int64 `json:"latency_ms"`
		} `json:"seats"`
	}
	if err := json.Unmarshal(raw, &usage); status != http.StatusOK || err != nil {
		t.Fatalf("usage status=%d err=%v body=%s", status, err, raw)
	}
	if !usage.UsageComplete || len(usage.Seats) != 2 || usage.Seats[0].LatencyMS == nil || usage.Seats[1].LatencyMS == nil {
		t.Fatalf("usage=%s, want two complete seats with latency_ms", raw)
	}

	other := s.seedSecondBuyerKey()
	status, _, raw = s.jsonRequest(http.MethodGet, "/v1/swarms/e2e-swarm/usage", map[string]string{"Authorization": "Bearer " + other}, "")
	if status != http.StatusNotFound {
		t.Fatalf("another account read the swarm: status=%d body=%s", status, raw)
	}
}

func TestSwarmDollarCapRefusesUnpricedModelEndToEnd(t *testing.T) {
	s := newScenario(t, scenarioOpts{seedAccount: true})
	out := s.postSwarm("/v1/swarm/completions",
		`{"swarm_type":"SequentialWorkflow","task":"hi","max_total_usd_micro":1000000,"agents":[{"agent_name":"one","model_name":"llama-3.2-3b-instruct"}]}`, http.StatusBadRequest)
	if len(out.Seats) != 1 || !strings.Contains(out.Seats[0].Error, "no rate-card price") || s.fakeProv.Hits() != 0 {
		t.Fatalf("want one seat refused for its missing price: hits=%d out=%+v", s.fakeProv.Hits(), out)
	}
}

func (s *scenario) seedSecondBuyerKey() string {
	s.t.Helper()
	db, err := sql.Open("sqlite", s.gatewayDB+"?_pragma=busy_timeout(10000)")
	if err != nil {
		s.t.Fatal(err)
	}
	defer db.Close()
	accountID, now := "acct_"+randHex(s.t, 8), time.Now().UTC().Format(time.RFC3339Nano)
	if _, err := db.Exec(`INSERT INTO accounts(account_id, status, quota_class, concurrency_class, created_at) VALUES(?, 'active', 'default', 'default', ?)`, accountID, now); err != nil {
		s.t.Fatalf("seed second account: %v", err)
	}
	fullKey := "mp_" + base64.RawURLEncoding.EncodeToString([]byte(randHex(s.t, 16)))
	if _, err := db.Exec(`INSERT INTO api_keys(key_id, account_id, key_hash, key_hash_prefix, status, created_at) VALUES(?, ?, ?, ?, 'active', ?)`,
		"key_"+randHex(s.t, 16), accountID, hmacSHA256([]byte(s.keyHashSecret), []byte(fullKey)), fullKey[:12], now); err != nil {
		s.t.Fatalf("seed second api key: %v", err)
	}
	return fullKey
}
