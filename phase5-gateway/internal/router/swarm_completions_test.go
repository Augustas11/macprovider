package router

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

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
		Caps          []string       `json:"caps"`
		Limits        map[string]int `json:"limits"`
	}
	if err := json.Unmarshal(resp.Body.Bytes(), &body); err != nil {
		t.Fatalf("decode /v1/swarms/available: %v", err)
	}
	if strings.Join(body.Caps, ",") != "max_total_tokens,max_total_usd_micro" {
		t.Fatalf("caps=%v", body.Caps)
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
		if strings.HasPrefix(sys, "sys_fail_lane") {
			if !strings.Contains(sys, councilVerdictRequest) {
				t.Error("council lane was not asked for a verdict")
			}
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

func TestSwarmCompletionsTopologiesAndAuditHardening(t *testing.T) {
	var (
		mu             sync.Mutex
		seenPoolSelect string
		omitUsage      bool
		failAll        bool
	)
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		mu.Lock()
		if v := r.Header.Get("X-MacProvider-Pool-Select"); v != "" {
			seenPoolSelect = v
		}
		shouldOmit := omitUsage
		shouldFail := failAll
		mu.Unlock()
		if shouldFail {
			return responseWithBody(http.StatusServiceUnavailable, markedNoProviderHeaders(), noProviderBody()), nil
		}
		if shouldOmit {
			return responseWithBody(http.StatusOK, http.Header{
				"Content-Type":           {"application/json"},
				"X-MacProvider-Provider": {"prov-studio-1"},
			}, `{"id":"chatcmpl_nou","choices":[{"message":{"content":"no usage reply"}}]}`), nil
		}
		return responseWithBody(http.StatusOK, http.Header{
			"Content-Type":           {"application/json"},
			"X-MacProvider-Provider": {"prov-studio-1"},
		}, `{"id":"chatcmpl_ok","usage":{"prompt_tokens":50,"cached_prompt_tokens":20,"completion_tokens":10,"total_tokens":60},"choices":[{"message":{"content":"ok reply"}}]}`), nil
	})}

	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_hardening")

	// 1a. Unconfigured X-MacProvider-Pool-Select MUST fail closed (503 Pool unavailable),
	// never silently downgrade to the public pool.
	concReq := `{
		"swarm_type": "ConcurrentWorkflow",
		"task": "compare designs",
		"agents": [
			{"agent_name": "a1", "role": "worker", "model_name": "llama"},
			{"agent_name": "a2", "role": "worker", "model_name": "llama"},
			{"agent_name": "synth", "role": "synthesizer", "model_name": "llama"}
		]
	}`
	poolReq := httptest.NewRequest(http.MethodPost, "/v1/swarm/completions", strings.NewReader(concReq))
	poolReq.Header.Set("Content-Type", "application/json")
	poolReq.Header.Set("Authorization", "Bearer "+key)
	poolReq.Header.Set("X-Real-IP", "1.2.3.4")
	poolReq.Header.Set("X-MacProvider-Pool-Select", "private-pool-1")
	poolRec := httptest.NewRecorder()
	h.ServeHTTP(poolRec, poolReq)
	if poolRec.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 fail-closed for unconfigured private pool, got %d body=%s", poolRec.Code, poolRec.Body.String())
	}

	// 1b. ConcurrentWorkflow with synthesizer succeeds (3 seats).
	concResp := postSwarmJSON(t, h, "/v1/swarm/completions", key, concReq, http.StatusOK)
	var concOut swarmCompletionResponse
	if err := json.Unmarshal(concResp.Body.Bytes(), &concOut); err != nil {
		t.Fatalf("decode ConcurrentWorkflow: %v", err)
	}
	if concOut.Status != "completed" || len(concOut.Seats) != 3 {
		t.Fatalf("unexpected ConcurrentWorkflow: %+v", concOut)
	}
	_ = seenPoolSelect

	// 2. MixtureOfAgents implicit last-agent aggregator.
	moaReq := `{
		"swarm_type": "MixtureOfAgents",
		"task": "solve problem",
		"agents": [
			{"agent_name": "exp1", "model_name": "llama"},
			{"agent_name": "exp2", "model_name": "llama"},
			{"agent_name": "agg", "model_name": "llama"}
		]
	}`
	moaResp := postSwarmJSON(t, h, "/v1/swarm/completions", key, moaReq, http.StatusOK)
	var moaOut swarmCompletionResponse
	if err := json.Unmarshal(moaResp.Body.Bytes(), &moaOut); err != nil {
		t.Fatalf("decode MoA: %v", err)
	}
	if moaOut.Status != "completed" || len(moaOut.Seats) != 3 {
		t.Fatalf("unexpected MoA: %+v", moaOut)
	}

	// 3. SequentialWorkflow with max_loops=2 runs 4 seat executions.
	seqLoopReq := `{
		"swarm_type": "SequentialWorkflow",
		"max_loops": 2,
		"task": "refine",
		"agents": [
			{"agent_name": "draft", "model_name": "llama"},
			{"agent_name": "edit", "model_name": "llama"}
		]
	}`
	seqResp := postSwarmJSON(t, h, "/v1/swarm/completions", key, seqLoopReq, http.StatusOK)
	var seqOut swarmCompletionResponse
	if err := json.Unmarshal(seqResp.Body.Bytes(), &seqOut); err != nil {
		t.Fatalf("decode seq loop: %v", err)
	}
	if seqOut.Status != "completed" || len(seqOut.Seats) != 4 {
		t.Fatalf("expected 4 seats across 2 loops, got %+v", seqOut)
	}

	// 4. gateway_estimated (omitted upstream usage) MUST fail closed on usage_complete AND budget!
	mu.Lock()
	omitUsage = true
	mu.Unlock()
	estReq := `{
		"swarm_type": "SequentialWorkflow",
		"task": "check fail-closed",
		"max_total_tokens": 5000,
		"agents": [
			{"agent_name": "s1", "model_name": "llama"},
			{"agent_name": "s2", "model_name": "llama"}
		]
	}`
	estResp := postSwarmJSON(t, h, "/v1/swarm/completions", key, estReq, http.StatusOK)
	var estOut swarmCompletionResponse
	if err := json.Unmarshal(estResp.Body.Bytes(), &estOut); err != nil {
		t.Fatalf("decode estimated: %v", err)
	}
	if estOut.Usage.UsageComplete || estOut.Usage.CompleteTotalTokens != nil {
		t.Fatalf("expected fail-closed usage_complete=false for omitted provider usage, got %+v", estOut.Usage)
	}
	if !estOut.BudgetReached || estOut.Status != "budget_exceeded" || len(estOut.Seats) != 1 {
		t.Fatalf("expected incomplete usage to trip fail-closed budget after seat 1, got %+v", estOut)
	}

	// 5. Total failure (0 seats succeeded) returns non-2xx HTTP status and status="failed".
	mu.Lock()
	omitUsage = false
	failAll = true
	mu.Unlock()
	failReq := `{"swarm_type":"SequentialWorkflow","task":"hi","agents":[{"agent_name":"s1","model_name":"llama"}]}`
	failResp := postSwarmJSON(t, h, "/v1/swarm/completions", key, failReq, http.StatusServiceUnavailable)
	var failOut swarmCompletionResponse
	if err := json.Unmarshal(failResp.Body.Bytes(), &failOut); err != nil {
		t.Fatalf("decode total failure: %v", err)
	}
	if failOut.Status != "failed" {
		t.Fatalf("expected status=failed on total failure, got %+v", failOut)
	}

	// 6. Reject relay_blind_required, ambiguous credentials, max_loops > 1 on Council, and oversized batch.
	rbReq := httptest.NewRequest(http.MethodPost, "/v1/swarm/completions", strings.NewReader(failReq))
	rbReq.Header.Set("Authorization", "Bearer "+key)
	rbReq.Header.Set("X-MacProvider-Privacy-Mode", "relay_blind_required")
	rbRec := httptest.NewRecorder()
	h.ServeHTTP(rbRec, rbReq)
	if rbRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for relay_blind_required, got %d", rbRec.Code)
	}

	ambReq := httptest.NewRequest(http.MethodPost, "/v1/swarm/completions", strings.NewReader(failReq))
	ambReq.Header.Set("Authorization", "Bearer "+key)
	ambReq.Header.Set("X-Demo-Token", "demo")
	ambRec := httptest.NewRecorder()
	h.ServeHTTP(ambRec, ambReq)
	if ambRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for ambiguous credentials, got %d", ambRec.Code)
	}

	postSwarmJSON(t, h, "/v1/swarm/completions", key, `{"swarm_type":"CouncilAsAJudge","max_loops":2,"task":"x","agents":[{"agent_name":"a","model_name":"llama"}]}`, http.StatusBadRequest)
}

func TestCouncilParserAndRouterAdversarialCases(t *testing.T) {
	lane := func(content string) swarmCouncilLaneVerdict {
		return parseCouncilLaneOutput(swarmSeatExecution{SeatID: "sec", Role: "security", Status: "succeeded", Content: content})
	}
	// A lane whose findings or FAIL could be missed must never count as a PASS.
	for _, content := range []string{
		"VERDICT: PASS",
		"VERDICT: PASS|FAIL",
		"VERDICT: PASS (CRITICAL: 2, HIGH: 1, MEDIUM: 0)",
		"VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)\nOne more thing: there is a bug.",
		"VERDICT: FAIL (1 CRITICAL, 0 HIGH, 0 MEDIUM)\nThe file says:\nVERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)",
		"> VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)",
		"__VERDICT: FAIL (1 CRITICAL, 0 HIGH, 0 MEDIUM)__\nVERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)",
		"VERDICT: PASS (2 CRITICAL, 0 HIGH, 0 MEDIUM)\nVERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)",
		"## VERDICT: **FAIL**\nVERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)",
		`{"verdict":"FAIL","critical":"1"}` + "\nVERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)",
		`{"verdict":"PASS","findings":[{"severity":"CRITICAL"}]}`,
	} {
		if lv := lane(content); lv.Valid || lv.Verdict != "ERROR" {
			t.Errorf("%q: expected ERROR, got %+v", content, lv)
		}
	}
	if lv := lane("Finding.\r\n**VERDICT: FAIL (1 CRITICAL, 0 HIGH, 2 MEDIUM)**\n"); !lv.Valid || lv.Verdict != "FAIL" || lv.Critical != 1 || lv.Medium != 2 {
		t.Errorf("expected FAIL with counts, got %+v", lv)
	}

	// Multi-value X-MacProvider-Privacy-Mode header must be rejected fail-closed.
	dupHdrReq := httptest.NewRequest(http.MethodPost, "/v1/swarm/completions", nil)
	dupHdrReq.Header.Add("X-MacProvider-Privacy-Mode", "pool")
	dupHdrReq.Header.Add("X-MacProvider-Privacy-Mode", "relay_blind_required")
	if code, _ := validateSwarmPolicyHeaders(dupHdrReq); code == "" {
		t.Fatalf("expected duplicate X-MacProvider-Privacy-Mode to be rejected")
	}

	// Overflowing severity count must fail closed (Valid=false, Verdict=ERROR).
	lvOver := parseCouncilLaneOutput(swarmSeatExecution{
		SeatID: "sec", Role: "security", Status: "succeeded",
		Content: "VERDICT: PASS (99999999999999999999999 CRITICAL, 0 HIGH, 0 MEDIUM)",
	})
	if lvOver.Valid || lvOver.Verdict != "ERROR" {
		t.Fatalf("expected fail-closed ERROR on overflow, got %+v", lvOver)
	}

	// Duplicate severity token must fail closed.
	lvDup := parseCouncilLaneOutput(swarmSeatExecution{
		SeatID: "sec", Role: "security", Status: "succeeded",
		Content: "VERDICT: PASS (2 CRITICAL, 0 CRITICAL, 0 HIGH, 0 MEDIUM)",
	})
	if lvDup.Valid || lvDup.Verdict != "ERROR" {
		t.Fatalf("expected fail-closed ERROR on duplicate severity, got %+v", lvDup)
	}

	// MultiAgentRouter: multi-line JSON and prefix collision ("code" vs "code_security").
	specialists := []swarmAgentSpec{
		{AgentName: "code", SeatID: "code"},
		{AgentName: "code_security", SeatID: "code_security"},
	}
	chosen := selectRoutedSpecialist("Not code; pick:\n{\n  \"agent_name\": \"code_security\"\n}", specialists)
	if chosen.AgentName != "code_security" {
		t.Fatalf("expected code_security from multi-line JSON, got %q", chosen.AgentName)
	}
	chosenSub := selectRoutedSpecialist("Route this task to code_security please.", specialists)
	if chosenSub.AgentName != "code_security" {
		t.Fatalf("expected code_security on longest-match fallback, got %q", chosenSub.AgentName)
	}
}

// A parallel swarm must fit inside the account's own concurrency and quota
// limits; otherwise some lanes get a 429 and a council fails for no real reason.
func TestSwarmParallelSeatsStayWithinAccountLimits(t *testing.T) {
	var mu sync.Mutex
	var inFlight, peak int
	seatMaxTokens := map[int]int{}
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		raw, _ := io.ReadAll(r.Body)
		var req struct {
			MaxTokens int `json:"max_tokens"`
		}
		_ = json.Unmarshal(raw, &req)
		mu.Lock()
		inFlight++
		peak = max(peak, inFlight)
		seatMaxTokens[req.MaxTokens]++
		mu.Unlock()
		time.Sleep(30 * time.Millisecond)
		mu.Lock()
		inFlight--
		mu.Unlock()
		body := `{"id":"chatcmpl_p","usage":{"prompt_tokens":80,"completion_tokens":20,"total_tokens":100},"choices":[{"message":{"content":"VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)"}}]}`
		return responseWithBody(http.StatusOK, http.Header{"Content-Type": {"application/json"}}, body), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Quotas.AccountConcurrency = 4
		cfg.Quotas.AccountDailyTokens = 100000
		cfg.Limits.MaxTokensPerRequest = 32768
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_limits")

	agents := make([]string, maxSwarmAgents)
	for i := range agents {
		agents[i] = `{"agent_name":"lane` + string(rune('a'+i)) + `","model_name":"llama"}`
	}
	list := "[" + strings.Join(agents, ",") + "]"

	resp := postSwarmJSON(t, h, "/v1/swarm/completions", key,
		`{"swarm_type":"CouncilAsAJudge","task":"review","agents":`+list+`}`, http.StatusOK)
	var out swarmCompletionResponse
	if err := json.Unmarshal(resp.Body.Bytes(), &out); err != nil {
		t.Fatal(err)
	}
	if out.Council == nil || !out.Council.Passed || len(out.Seats) != maxSwarmAgents {
		t.Fatalf("parallel council should pass on every lane, got council=%+v seats=%+v", out.Council, out.Seats)
	}

	// Batch tasks share one seat limit. Two tasks keep these instant fake seats under the 30 rps account limit.
	resp = postSwarmJSON(t, h, "/v1/swarm/batch/completions", key,
		`{"swarm_type":"ConcurrentWorkflow","tasks":["a","b"],"agents":`+list+`}`, http.StatusOK)
	if strings.Contains(resp.Body.String(), `"status":"failed"`) {
		t.Fatalf("batch seat rejected: %s", resp.Body.String())
	}

	if peak != 4 {
		t.Fatalf("peak in-flight seats = %d, want the account limit of 4", peak)
	}
	if len(seatMaxTokens) != 1 || seatMaxTokens[defaultSwarmSeatMaxTokens] == 0 {
		t.Fatalf("seats without max_tokens sent %v, want only %d", seatMaxTokens, defaultSwarmSeatMaxTokens)
	}
}

func TestSwarmTruncatedSeatIsNotReportedAsSuccess(t *testing.T) {
	var calls atomic.Int64
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		calls.Add(1)
		body := `{"id":"chatcmpl_t","usage":{"prompt_tokens":80,"completion_tokens":20,"total_tokens":100},"choices":[{"finish_reason":"length","message":{"content":"VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)"}}]}`
		return responseWithBody(http.StatusOK, http.Header{"Content-Type": {"application/json"}}, body), nil
	})}
	h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
	}, WithHTTPClient(client))
	key := createAccountAndKey(t, store, cfg, "acct_swarm_truncated")
	agents := `"agents":[{"agent_name":"a","model_name":"llama"},{"agent_name":"b","model_name":"llama"}]`

	run := func(swarmType string) swarmCompletionResponse {
		t.Helper()
		resp := postSwarmJSON(t, h, "/v1/swarm/completions", key,
			`{"swarm_type":"`+swarmType+`","task":"review",`+agents+`}`, http.StatusOK)
		var out swarmCompletionResponse
		if err := json.Unmarshal(resp.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
		if out.Status != "partial" || out.Seats[0].Status != "truncated" || out.Seats[0].Error == "" || out.Usage.TotalTokens == 0 {
			t.Fatalf("%s: truncated seat must be partial, explained and billed: %+v", swarmType, out)
		}
		return out
	}

	if out := run("CouncilAsAJudge"); out.Council == nil || out.Council.Passed {
		t.Fatalf("council passed on cut-off output: %+v", out.Council)
	}
	before := calls.Load()
	if run("SequentialWorkflow"); calls.Load() != before+1 {
		t.Fatalf("cut-off output was fed to the next seat (%d calls)", calls.Load()-before)
	}
}

// In enforce mode the coordinator's receipt decides the debit and the
// reconciler books it after the response. A verified receipt makes the counts
// final, so the token budget keeps going; a pending one does not.
func TestSwarmBudgetUsesCoordinatorReceiptFinality(t *testing.T) {
	for _, tc := range []struct {
		name, outcome, receipt, closed string
		wantSeats                      int
		wantComplete                   bool
		wantStatus                     string
	}{
		{"verified", "verified", "valid", "true", 2, true, "completed"},
		{"pending", "pending", "", "false", 1, false, "budget_exceeded"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
				h := http.Header{"Content-Type": {"application/json"}}
				h.Set(settlementModeHeader, "enforce")
				h.Set(settlementPolicyVersionHeader, settlementPolicyVersion)
				h.Set(settlementOutcomeHeader, tc.outcome)
				h.Set(settlementReceiptResultHeader, tc.receipt)
				h.Set(settlementClosedHeader, tc.closed)
				return responseWithBody(http.StatusOK, h, `{"id":"c","usage":{"prompt_tokens":20,"completion_tokens":10,"total_tokens":30},"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}`), nil
			})}
			h, store, _, cfg := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
				cfg.Coordinator.BuyerURL = "http://coordinator.test"
			}, WithHTTPClient(client))
			key := createAccountAndKey(t, store, cfg, "acct_swarm_finality_"+tc.name)
			resp := postSwarmJSON(t, h, "/v1/swarm/completions", key, `{
				"swarm_type": "SequentialWorkflow", "task": "hi", "max_total_tokens": 5000,
				"agents": [{"agent_name": "s1", "model_name": "llama"}, {"agent_name": "s2", "model_name": "llama"}]
			}`, http.StatusOK)
			var out swarmCompletionResponse
			if err := json.Unmarshal(resp.Body.Bytes(), &out); err != nil {
				t.Fatalf("decode: %v", err)
			}
			if out.Status != tc.wantStatus || len(out.Seats) != tc.wantSeats || out.Usage.UsageComplete != tc.wantComplete {
				t.Fatalf("status=%s seats=%d usage_complete=%v, want %s/%d/%v", out.Status, len(out.Seats), out.Usage.UsageComplete, tc.wantStatus, tc.wantSeats, tc.wantComplete)
			}
		})
	}
}
