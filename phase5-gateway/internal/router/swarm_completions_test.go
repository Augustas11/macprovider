package router

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/augstar/macprovider-gateway/internal/config"
)

func postSwarmJSON(t *testing.T, h http.Handler, path, bearer, body string, want int) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	req.Header.Set("X-Real-IP", "1.2.3.4")
	resp := httptest.NewRecorder()
	h.ServeHTTP(resp, req)
	if resp.Code != want {
		t.Fatalf("POST %s status=%d want=%d body=%s", path, resp.Code, want, resp.Body.String())
	}
	return resp
}

func TestSwarmsAvailableDiscovery(t *testing.T) {
	h, _, _, _ := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	})
	resp := assertStatus(t, h, http.MethodGet, "/v1/swarms/available", "", "", "1.2.3.4", http.StatusOK)
	var body struct {
		SchemaVersion string         `json:"schema_version"`
		SwarmTypes    []string       `json:"swarm_types"`
		Limits        map[string]int `json:"limits"`
	}
	if err := json.Unmarshal(resp.Body.Bytes(), &body); err != nil {
		t.Fatalf("decode /v1/swarms/available: %v", err)
	}
	if body.SchemaVersion != "malibu.swarms.v1" || len(body.SwarmTypes) < 6 {
		t.Fatalf("unexpected discovery payload: %+v", body)
	}
	if body.Limits["max_agents"] != maxSwarmAgents || body.Limits["max_batch_tasks"] != maxSwarmBatchTasks {
		t.Fatalf("unexpected limits: %+v", body.Limits)
	}
}

func TestSwarmCompletionsFlowAffinityAttributionAndRollup(t *testing.T) {
	var (
		mu          sync.Mutex
		affinitySet = map[string]int{}
		seenPrompts = map[string]string{}
		callIdx     int
	)
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Path != "/v1/chat/completions" {
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
		raw, _ := io.ReadAll(r.Body)
		var req struct {
			Messages []struct {
				Role    string `json:"role"`
				Content string `json:"content"`
			} `json:"messages"`
		}
		_ = json.Unmarshal(raw, &req)
		userMsg := ""
		sysMsg := ""
		for _, m := range req.Messages {
			if m.Role == "system" {
				sysMsg = m.Content
			}
			if m.Role == "user" {
				userMsg = m.Content
			}
		}

		mu.Lock()
		callIdx++
		idx := callIdx
		affinitySet[r.Header.Get(internalSwarmHeader)]++
		seenPrompts[sysMsg] = userMsg
		mu.Unlock()

		reply := "done:" + sysMsg
		cached := 0
		if idx > 1 {
			cached = 60
		}
		hdr := http.Header{
			"Content-Type":           {"application/json"},
			"X-MacProvider-Provider": {"prov-studio-1"},
			"X-MacProvider-Receipt":  {"rcpt_flow_" + itoa(idx)},
		}
		body := `{"id":"chatcmpl_f","usage":{"prompt_tokens":100,"cached_prompt_tokens":` + itoa(cached) + `,"completion_tokens":20,"total_tokens":120},"choices":[{"message":{"content":` + itoaString(reply) + `}}]}`
		return responseWithBody(http.StatusOK, hdr, body), nil
	})}

	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_flow")

	reqBody := `{
		"swarm_id": "flow-demo-1",
		"swarm_type": "Flow",
		"rearrange_flow": "research -> coder_a, coder_b -> reviewer",
		"task": "design cache layer",
		"agents": [
			{"agent_name": "research", "role": "researcher", "model_name": "llama", "system_prompt": "sys_research"},
			{"agent_name": "coder_a", "role": "coder", "model_name": "llama", "system_prompt": "sys_coder_a"},
			{"agent_name": "coder_b", "role": "coder", "model_name": "llama", "system_prompt": "sys_coder_b"},
			{"agent_name": "reviewer", "role": "reviewer", "model_name": "llama", "system_prompt": "sys_reviewer"}
		]
	}`
	resp := postSwarmJSON(t, h, "/v1/swarm/completions", key, reqBody, http.StatusOK)

	var out swarmCompletionResponse
	if err := json.Unmarshal(resp.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode swarm response: %v body=%s", err, resp.Body.String())
	}
	if out.Status != "completed" || out.SwarmID != "flow-demo-1" || len(out.Seats) != 4 {
		t.Fatalf("unexpected flow response: %+v", out)
	}
	if !out.Usage.UsageComplete || out.Usage.CompleteTotalTokens == nil || *out.Usage.CompleteTotalTokens != 480 {
		t.Fatalf("expected complete_total_tokens=480, got %+v", out.Usage)
	}
	if len(out.Usage.ReceiptIDs) != 4 {
		t.Fatalf("expected 4 receipts, got %v", out.Usage.ReceiptIDs)
	}

	// All 4 seats must share one HMAC swarm:* affinity key.
	mu.Lock()
	defer mu.Unlock()
	if len(affinitySet) != 1 {
		t.Fatalf("expected all 4 seats to share 1 swarm affinity key, got %v", affinitySet)
	}
	for k, cnt := range affinitySet {
		if !strings.HasPrefix(k, "swarm:") || cnt != 4 {
			t.Fatalf("unexpected affinity key %q count=%d", k, cnt)
		}
	}
	// Reviewer prompt must include explicit speaker attribution from upstream stages.
	revPrompt := seenPrompts["sys_reviewer"]
	if !strings.Contains(revPrompt, "[research (researcher)]:") || !strings.Contains(revPrompt, "[coder_a (coder)]:") {
		t.Fatalf("expected speaker-attributed upstream outputs in reviewer prompt, got %q", revPrompt)
	}

	// Persistent /v1/swarms/flow-demo-1/usage endpoint must reflect all 4 seat requests.
	usageResp := assertStatus(t, h, http.MethodGet, "/v1/swarms/flow-demo-1/usage", key, "", "1.2.3.4", http.StatusOK)
	var rollup struct {
		Requests            int64  `json:"requests"`
		SeatCount           int    `json:"seat_count"`
		UsageComplete       bool   `json:"usage_complete"`
		CompleteTotalTokens *int64 `json:"complete_total_tokens"`
	}
	if err := json.Unmarshal(usageResp.Body.Bytes(), &rollup); err != nil {
		t.Fatalf("decode /v1/swarms/flow-demo-1/usage: %v", err)
	}
	if rollup.Requests != 4 || rollup.SeatCount != 4 || !rollup.UsageComplete || rollup.CompleteTotalTokens == nil || *rollup.CompleteTotalTokens != 480 {
		t.Fatalf("unexpected persisted swarm usage rollup: %+v", rollup)
	}
}

func TestSwarmCompletionsMultiAgentRouterSavesTokens(t *testing.T) {
	var (
		mu          sync.Mutex
		calledRoles []string
	)
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		raw, _ := io.ReadAll(r.Body)
		var req struct {
			Messages []struct {
				Role    string `json:"role"`
				Content string `json:"content"`
			} `json:"messages"`
		}
		_ = json.Unmarshal(raw, &req)
		sys := ""
		for _, m := range req.Messages {
			if m.Role == "system" {
				sys = m.Content
			}
		}
		mu.Lock()
		calledRoles = append(calledRoles, sys)
		mu.Unlock()
		reply := "specialist answer"
		if sys == "sys_router" {
			reply = `{"agent_name": "security_expert"}`
		}
		body := `{"id":"chatcmpl_r","usage":{"prompt_tokens":40,"cached_prompt_tokens":0,"completion_tokens":10,"total_tokens":50},"choices":[{"message":{"content":` + itoaString(reply) + `}}]}`
		return responseWithBody(http.StatusOK, http.Header{"Content-Type": {"application/json"}}, body), nil
	})}

	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_router")

	reqBody := `{
		"swarm_type": "MultiAgentRouter",
		"task": "audit jwt verification",
		"agents": [
			{"agent_name": "dispatcher", "role": "router", "model_name": "llama", "system_prompt": "sys_router"},
			{"agent_name": "billing_expert", "role": "worker", "model_name": "llama", "system_prompt": "sys_billing"},
			{"agent_name": "security_expert", "role": "worker", "model_name": "llama", "system_prompt": "sys_security"}
		]
	}`
	resp := postSwarmJSON(t, h, "/v1/swarm/completions", key, reqBody, http.StatusOK)
	var out swarmCompletionResponse
	if err := json.Unmarshal(resp.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode router response: %v", err)
	}
	if out.RoutedSeatID != "security_expert" || out.Output != "specialist answer" || len(out.Seats) != 2 {
		t.Fatalf("expected only router + security_expert, got %+v", out)
	}
	mu.Lock()
	defer mu.Unlock()
	for _, r := range calledRoles {
		if r == "sys_billing" {
			t.Fatalf("billing_expert should not have been called: %v", calledRoles)
		}
	}
}

func TestSwarmCompletionsCouncilAndBudgetEnforcement(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		raw, _ := io.ReadAll(r.Body)
		var req struct {
			Messages []struct {
				Role    string `json:"role"`
				Content string `json:"content"`
			} `json:"messages"`
		}
		_ = json.Unmarshal(raw, &req)
		sys := ""
		for _, m := range req.Messages {
			if m.Role == "system" {
				sys = m.Content
			}
		}
		reply := "VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)"
		if sys == "sys_fail_lane" {
			reply = "VERDICT: PASS (0 CRITICAL, 0 HIGH, 1 MEDIUM)"
		}
		body := `{"id":"chatcmpl_c","usage":{"prompt_tokens":80,"cached_prompt_tokens":40,"completion_tokens":20,"total_tokens":100},"choices":[{"message":{"content":` + itoaString(reply) + `}}]}`
		return responseWithBody(http.StatusOK, http.Header{"Content-Type": {"application/json"}}, body), nil
	})}

	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_council")

	// Council FAIL due to 1 MEDIUM finding.
	councilReq := `{
		"swarm_type": "CouncilAsAJudge",
		"task": "review diff",
		"agents": [
			{"agent_name": "code", "role": "code", "model_name": "llama", "system_prompt": "sys_pass"},
			{"agent_name": "security", "role": "security", "model_name": "llama", "system_prompt": "sys_fail_lane"}
		]
	}`
	resp := postSwarmJSON(t, h, "/v1/swarm/completions", key, councilReq, http.StatusOK)
	var out swarmCompletionResponse
	if err := json.Unmarshal(resp.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode council response: %v", err)
	}
	if out.Council == nil || out.Council.Passed || out.Council.Verdict != "FAIL" || out.Council.Totals["medium"] != 1 {
		t.Fatalf("expected fail-closed council FAIL with 1 medium, got %+v", out.Council)
	}

	// Sequential with max_total_tokens=100 stops before stage 2.
	budgetReq := `{
		"swarm_type": "SequentialWorkflow",
		"task": "step by step",
		"max_total_tokens": 100,
		"agents": [
			{"agent_name": "step1", "model_name": "llama", "system_prompt": "sys_pass"},
			{"agent_name": "step2", "model_name": "llama", "system_prompt": "sys_pass"}
		]
	}`
	bResp := postSwarmJSON(t, h, "/v1/swarm/completions", key, budgetReq, http.StatusOK)
	var bOut swarmCompletionResponse
	if err := json.Unmarshal(bResp.Body.Bytes(), &bOut); err != nil {
		t.Fatalf("decode budget response: %v", err)
	}
	if !bOut.BudgetReached || bOut.Status != "budget_exceeded" || len(bOut.Seats) != 1 {
		t.Fatalf("expected budget_exceeded after 1 seat, got %+v", bOut)
	}
}

func TestSwarmBatchCompletionsAndValidationErrors(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		body := `{"id":"chatcmpl_b","usage":{"prompt_tokens":30,"cached_prompt_tokens":10,"completion_tokens":10,"total_tokens":40},"choices":[{"message":{"content":"batch_ok"}}]}`
		return responseWithBody(http.StatusOK, http.Header{"Content-Type": {"application/json"}}, body), nil
	})}

	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_batch")

	batchReq := `{
		"swarm_id": "batch-eval-1",
		"swarm_type": "SequentialWorkflow",
		"max_concurrency": 2,
		"tasks": ["task 1", "task 2", "task 3"],
		"agents": [
			{"agent_name": "worker", "model_name": "llama"}
		]
	}`
	resp := postSwarmJSON(t, h, "/v1/swarm/batch/completions", key, batchReq, http.StatusOK)
	var out struct {
		SwarmID   string                    `json:"swarm_id"`
		Status    string                    `json:"status"`
		TaskCount int                       `json:"task_count"`
		Results   []swarmCompletionResponse `json:"results"`
		Usage     swarmRollupSummary        `json:"usage"`
	}
	if err := json.Unmarshal(resp.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode batch response: %v", err)
	}
	if out.Status != "completed" || out.TaskCount != 3 || len(out.Results) != 3 {
		t.Fatalf("unexpected batch output: %+v", out)
	}
	if !out.Usage.UsageComplete || out.Usage.CompleteTotalTokens == nil || *out.Usage.CompleteTotalTokens != 120 {
		t.Fatalf("expected batch total tokens 120, got %+v", out.Usage)
	}

	// Cyclic Flow rejected with 400.
	cyclicReq := `{
		"swarm_type": "Flow",
		"rearrange_flow": "a -> b -> a",
		"task": "hi",
		"agents": [
			{"agent_name": "a", "model_name": "llama"},
			{"agent_name": "b", "model_name": "llama"}
		]
	}`
	postSwarmJSON(t, h, "/v1/swarm/completions", key, cyclicReq, http.StatusBadRequest)
	// Unauthenticated rejected with 401.
	postSwarmJSON(t, h, "/v1/swarm/completions", "", cyclicReq, http.StatusUnauthorized)
}

func itoaString(s string) string {
	b, _ := json.Marshal(s)
	return string(b)
}
