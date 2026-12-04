package router

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
)

const (
	maxSwarmSpecBodyBytes       = 256 * 1024
	maxSwarmSeatResponseBody    = 4 * 1024 * 1024
	maxSwarmSeatContentBytes    = 256 * 1024
	maxSwarmChainedPromptBytes  = 128 * 1024
	maxSwarmAgents              = 8
	maxSwarmLoops               = 4
	maxSwarmTaskLen             = 64 * 1024
	maxSwarmBatchTasks          = 32
	maxSwarmBatchConcurrency    = 8
	defaultSwarmBatchConc       = 4
	maxSwarmInFlightSeats       = 8
	maxSwarmBatchSeatExecutions = 64
	// Seats run in parallel, so each must reserve far less quota than a single chat request.
	defaultSwarmSeatMaxTokens = 8192
	// Keep in step with SwarmCouncilEvaluator.verdictRequest in Malibu.app.
	councilVerdictRequest = "End your answer with one line that counts your findings, in exactly this form, using PASS or FAIL: VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM, 0 LOW). Use the word verdict nowhere else."
)

var (
	councilVerdictLineRe = regexp.MustCompile(`^VERDICT: (PASS|FAIL) \((\d+) CRITICAL, (\d+) HIGH, (\d+) MEDIUM(?:, (\d+) LOW)?(?:, (\d+) INFO)?\)$`)
)

type swarmAgentSpec struct {
	AgentName    string   `json:"agent_name"`
	SeatID       string   `json:"seat_id,omitempty"`
	Description  string   `json:"description,omitempty"`
	SystemPrompt string   `json:"system_prompt,omitempty"`
	ModelName    string   `json:"model_name"`
	Role         string   `json:"role,omitempty"`
	MaxTokens    int      `json:"max_tokens,omitempty"`
	Temperature  *float64 `json:"temperature,omitempty"`
}

type swarmCouncilThresholds struct {
	Critical int `json:"critical"`
	High     int `json:"high"`
	Medium   int `json:"medium"`
}

type swarmCompletionRequest struct {
	Name             string                  `json:"name,omitempty"`
	Description      string                  `json:"description,omitempty"`
	SwarmID          string                  `json:"swarm_id,omitempty"`
	SwarmType        string                  `json:"swarm_type"`
	Agents           []swarmAgentSpec        `json:"agents"`
	Task             string                  `json:"task"`
	MaxLoops         int                     `json:"max_loops,omitempty"`
	RearrangeFlow    string                  `json:"rearrange_flow,omitempty"`
	MaxTotalTokens   int64                   `json:"max_total_tokens,omitempty"`
	MaxTotalUSDMicro int64                   `json:"max_total_usd_micro,omitempty"`
	Thresholds       *swarmCouncilThresholds `json:"thresholds,omitempty"`
}

type swarmBatchCompletionRequest struct {
	Name             string                  `json:"name,omitempty"`
	Description      string                  `json:"description,omitempty"`
	SwarmID          string                  `json:"swarm_id,omitempty"`
	SwarmType        string                  `json:"swarm_type"`
	Agents           []swarmAgentSpec        `json:"agents"`
	Tasks            []string                `json:"tasks"`
	MaxLoops         int                     `json:"max_loops,omitempty"`
	RearrangeFlow    string                  `json:"rearrange_flow,omitempty"`
	MaxConcurrency   int                     `json:"max_concurrency,omitempty"`
	MaxTotalTokens   int64                   `json:"max_total_tokens,omitempty"`
	MaxTotalUSDMicro int64                   `json:"max_total_usd_micro,omitempty"`
	Thresholds       *swarmCouncilThresholds `json:"thresholds,omitempty"`
}

type swarmSeatExecution struct {
	SeatID             string `json:"seat_id"`
	AgentName          string `json:"agent_name"`
	Role               string `json:"role"`
	Model              string `json:"model"`
	Stage              int    `json:"stage"`
	Loop               int    `json:"loop"`
	Status             string `json:"status"`
	HTTPStatus         int    `json:"http_status,omitempty"`
	Content            string `json:"content,omitempty"`
	ReceiptID          string `json:"receipt_id,omitempty"`
	PromptTokens       int64  `json:"prompt_tokens"`
	CachedPromptTokens int64  `json:"cached_prompt_tokens"`
	CompletionTokens   int64  `json:"completion_tokens"`
	TotalTokens        int64  `json:"total_tokens"`
	UsageComplete      bool   `json:"usage_complete"`
	USDMicro           *int64 `json:"usd_micro,omitempty"`
	LatencyMS          int64  `json:"latency_ms"`
	Error              string `json:"error,omitempty"`
}

type swarmCouncilLaneVerdict struct {
	SeatID   string `json:"seat_id"`
	Role     string `json:"role"`
	Status   string `json:"status"`
	Valid    bool   `json:"valid"`
	Verdict  string `json:"verdict"`
	Critical int    `json:"critical"`
	High     int    `json:"high"`
	Medium   int    `json:"medium"`
	Low      int    `json:"low"`
	Info     int    `json:"info"`
}

type swarmCouncilSummary struct {
	Passed      bool                      `json:"passed"`
	Verdict     string                    `json:"verdict"`
	LaneCount   int                       `json:"lane_count"`
	PassedLanes int                       `json:"passed_lanes"`
	FailedLanes int                       `json:"failed_lanes"`
	Totals      map[string]int            `json:"totals"`
	Thresholds  swarmCouncilThresholds    `json:"thresholds"`
	Lanes       []swarmCouncilLaneVerdict `json:"lanes"`
}

type swarmRollupSummary struct {
	SeatExecutions        int      `json:"seat_executions"`
	PromptTokens          int64    `json:"prompt_tokens"`
	UncachedPromptTokens  int64    `json:"uncached_prompt_tokens"`
	CachedPromptTokens    int64    `json:"cached_prompt_tokens"`
	CompletionTokens      int64    `json:"completion_tokens"`
	TotalTokens           int64    `json:"total_tokens"`
	CompleteTotalTokens   *int64   `json:"complete_total_tokens"`
	CompleteTotalUSDMicro *int64   `json:"complete_total_usd_micro,omitempty"`
	CacheHitRatio         float64  `json:"cache_hit_ratio"`
	UsageComplete         bool     `json:"usage_complete"`
	ReceiptIDs            []string `json:"receipt_ids"`
}

type swarmCompletionResponse struct {
	SwarmID       string               `json:"swarm_id"`
	SwarmType     string               `json:"swarm_type"`
	Status        string               `json:"status"`
	Output        string               `json:"output"`
	RoutedSeatID  string               `json:"routed_seat_id,omitempty"`
	Council       *swarmCouncilSummary `json:"council,omitempty"`
	Seats         []swarmSeatExecution `json:"seats"`
	Usage         swarmRollupSummary   `json:"usage"`
	BudgetReached bool                 `json:"budget_reached"`
}

type normalizedSwarmSpec struct {
	SwarmID          string
	SwarmType        string
	Agents           []swarmAgentSpec
	AgentByName      map[string]swarmAgentSpec
	FlowStages       [][]string
	Task             string
	MaxLoops         int
	MaxTotalTokens   int64
	MaxTotalUSDMicro int64
	Thresholds       swarmCouncilThresholds
}

func (spec *normalizedSwarmSpec) capped() bool {
	return spec.MaxTotalTokens > 0 || spec.MaxTotalUSDMicro > 0
}

func normalizeSwarmType(raw string) (string, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "sequential", "sequentialworkflow":
		return "SequentialWorkflow", true
	case "concurrent", "concurrentworkflow", "panel":
		return "ConcurrentWorkflow", true
	case "moa", "mixtureofagents", "mixture_of_agents":
		return "MixtureOfAgents", true
	case "flow", "agentrearrange", "agent_rearrange", "rearrange", "dag":
		return "Flow", true
	case "router", "multiagentrouter", "multi_agent_router":
		return "MultiAgentRouter", true
	case "council", "councilasajudge", "council_as_a_judge":
		return "CouncilAsAJudge", true
	default:
		return "", false
	}
}

func sanitizeSeatTag(raw string, fallbackIdx int) string {
	var b strings.Builder
	trimmed := strings.TrimSpace(raw)
	for i := 0; i < len(trimmed) && b.Len() < maxSwarmTagLen; i++ {
		c := trimmed[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-' {
			b.WriteByte(c)
		} else {
			b.WriteByte('_')
		}
	}
	out := strings.Trim(b.String(), "_")
	if out == "" {
		return fmt.Sprintf("seat-%d", fallbackIdx+1)
	}
	return out
}

func compileSwarmFlow(flow string, validNames map[string]struct{}) ([][]string, error) {
	trimmed := strings.TrimSpace(flow)
	if trimmed == "" {
		return nil, errors.New("rearrange_flow must not be empty for Flow swarm_type")
	}
	rawStages := strings.Split(trimmed, "->")
	stages := make([][]string, 0, len(rawStages))
	seen := make(map[string]struct{}, len(validNames))
	for idx, stageStr := range rawStages {
		stageStr = strings.TrimSpace(stageStr)
		if stageStr == "" {
			return nil, fmt.Errorf("rearrange_flow stage %d is empty", idx)
		}
		members := strings.Split(stageStr, ",")
		stage := make([]string, 0, len(members))
		for _, m := range members {
			name := strings.TrimSpace(m)
			if name == "" {
				return nil, fmt.Errorf("rearrange_flow stage %d contains an empty agent name", idx)
			}
			if _, ok := validNames[name]; !ok {
				return nil, fmt.Errorf("rearrange_flow references unknown agent %q", name)
			}
			if _, dup := seen[name]; dup {
				return nil, fmt.Errorf("rearrange_flow references agent %q more than once (cycles are not allowed)", name)
			}
			seen[name] = struct{}{}
			stage = append(stage, name)
		}
		stages = append(stages, stage)
	}
	return stages, nil
}

func validateSwarmPolicyHeaders(r *http.Request) (string, string) {
	if len(r.Header.Values("X-MacProvider-Privacy-Class")) > 0 {
		return "invalid_swarm_spec", "X-MacProvider-Privacy-Class is not supported on plaintext swarm orchestration endpoints"
	}
	privacyModes := r.Header.Values("X-MacProvider-Privacy-Mode")
	if len(privacyModes) > 1 {
		return "invalid_swarm_spec", "X-MacProvider-Privacy-Mode must be provided at most once"
	}
	for _, val := range privacyModes {
		if strings.EqualFold(strings.TrimSpace(val), "relay_blind_required") {
			return "invalid_swarm_spec", "X-MacProvider-Privacy-Mode: relay_blind_required is not supported on plaintext swarm orchestration endpoints"
		}
	}
	return "", ""
}

func hasAmbiguousSwarmCredentials(r *http.Request) bool {
	present := 0
	if strings.TrimSpace(r.Header.Get("Authorization")) != "" {
		present++
	}
	if strings.TrimSpace(r.Header.Get("X-Demo-Token")) != "" {
		present++
	}
	if strings.TrimSpace(r.Header.Get("X-Api-Key")) != "" {
		present++
	}
	return present > 1
}

func validateSwarmSpecCommon(
	swarmIDRaw, swarmTypeRaw string,
	agentsIn []swarmAgentSpec,
	maxLoopsIn int,
	rearrangeFlow string,
	maxTotalTokens, maxTotalUSDMicro int64,
	thresholdsIn *swarmCouncilThresholds,
) (*normalizedSwarmSpec, string, string) {
	swarmType, ok := normalizeSwarmType(swarmTypeRaw)
	if !ok {
		return nil, "invalid_swarm_spec", "Unsupported swarm_type; call GET /v1/swarms/available for supported types"
	}
	swarmID := strings.TrimSpace(swarmIDRaw)
	if swarmID == "" {
		id := strings.ReplaceAll(newUUID(), "-", "")
		if len(id) > 16 {
			id = id[:16]
		}
		swarmID = "swm_" + id
	} else if !validSwarmTag(swarmID) {
		return nil, "invalid_swarm_id", "swarm_id must be 1-64 ASCII characters in [A-Za-z0-9._-]"
	}

	if len(agentsIn) == 0 || len(agentsIn) > maxSwarmAgents {
		return nil, "invalid_swarm_spec", fmt.Sprintf("agents must contain between 1 and %d entries", maxSwarmAgents)
	}
	if maxTotalTokens < 0 {
		return nil, "invalid_swarm_spec", "max_total_tokens must be >= 0"
	}
	if maxTotalUSDMicro < 0 {
		return nil, "invalid_swarm_spec", "max_total_usd_micro must be >= 0"
	}
	maxLoops := maxLoopsIn
	if maxLoops == 0 {
		maxLoops = 1
	}
	if maxLoops < 1 || maxLoops > maxSwarmLoops {
		return nil, "invalid_swarm_spec", fmt.Sprintf("max_loops must be between 1 and %d", maxSwarmLoops)
	}
	if maxLoops > 1 && swarmType != "SequentialWorkflow" && swarmType != "Flow" {
		return nil, "invalid_swarm_spec", fmt.Sprintf("max_loops > 1 is only supported for SequentialWorkflow and Flow, not %s", swarmType)
	}

	agents := make([]swarmAgentSpec, 0, len(agentsIn))
	agentByName := make(map[string]swarmAgentSpec, len(agentsIn))
	validNames := make(map[string]struct{}, len(agentsIn))
	seenSeats := make(map[string]struct{}, len(agentsIn))

	for i, a := range agentsIn {
		a.AgentName = strings.TrimSpace(a.AgentName)
		if a.AgentName == "" {
			return nil, "invalid_swarm_spec", fmt.Sprintf("agents[%d].agent_name is required", i)
		}
		if _, dup := validNames[a.AgentName]; dup {
			return nil, "invalid_swarm_spec", fmt.Sprintf("duplicate agent_name %q", a.AgentName)
		}
		a.ModelName = strings.TrimSpace(a.ModelName)
		if a.ModelName == "" {
			return nil, "invalid_swarm_spec", fmt.Sprintf("agents[%d].model_name is required", i)
		}
		if a.Role = strings.TrimSpace(a.Role); a.Role == "" {
			a.Role = "worker"
		}
		if a.MaxTokens < 0 {
			return nil, "invalid_swarm_spec", fmt.Sprintf("agents[%d].max_tokens must be >= 0", i)
		}
		if a.Temperature != nil && (*a.Temperature < 0 || *a.Temperature > 2) {
			return nil, "invalid_swarm_spec", fmt.Sprintf("agents[%d].temperature must be between 0 and 2", i)
		}
		seatID := strings.TrimSpace(a.SeatID)
		if seatID == "" {
			seatID = sanitizeSeatTag(a.AgentName, i)
		}
		if !validSwarmTag(seatID) {
			return nil, "invalid_swarm_spec", fmt.Sprintf("agents[%d].seat_id must be 1-64 ASCII characters in [A-Za-z0-9._-]", i)
		}
		if _, dup := seenSeats[seatID]; dup {
			return nil, "invalid_swarm_spec", fmt.Sprintf("duplicate seat_id %q", seatID)
		}
		a.SeatID = seatID
		seenSeats[seatID] = struct{}{}
		validNames[a.AgentName] = struct{}{}
		agentByName[a.AgentName] = a
		agents = append(agents, a)
	}

	var stages [][]string
	if swarmType == "Flow" {
		compiled, err := compileSwarmFlow(rearrangeFlow, validNames)
		if err != nil {
			return nil, "invalid_swarm_flow", err.Error()
		}
		stages = compiled
	}
	if swarmType == "MultiAgentRouter" && len(agents) < 2 {
		return nil, "invalid_swarm_spec", "MultiAgentRouter requires at least 2 agents (1 router + 1 specialist)"
	}

	thresholds := swarmCouncilThresholds{}
	if thresholdsIn != nil {
		if thresholdsIn.Critical < 0 || thresholdsIn.High < 0 || thresholdsIn.Medium < 0 {
			return nil, "invalid_swarm_spec", "council thresholds must be >= 0"
		}
		thresholds = *thresholdsIn
	}

	return &normalizedSwarmSpec{
		SwarmID:          swarmID,
		SwarmType:        swarmType,
		Agents:           agents,
		AgentByName:      agentByName,
		FlowStages:       stages,
		MaxLoops:         maxLoops,
		MaxTotalTokens:   maxTotalTokens,
		MaxTotalUSDMicro: maxTotalUSDMicro,
		Thresholds:       thresholds,
	}, "", ""
}

type boundedResponseRecorder struct {
	header     http.Header
	statusCode int
	body       bytes.Buffer
	limit      int
	truncated  bool
}

func newBoundedResponseRecorder(limit int) *boundedResponseRecorder {
	return &boundedResponseRecorder{
		header: make(http.Header),
		limit:  limit,
	}
}

func (r *boundedResponseRecorder) Header() http.Header { return r.header }

func (r *boundedResponseRecorder) WriteHeader(code int) {
	if r.statusCode == 0 {
		r.statusCode = code
	}
}

func (r *boundedResponseRecorder) Write(p []byte) (int, error) {
	if r.statusCode == 0 {
		r.statusCode = http.StatusOK
	}
	if len(p) == 0 {
		return 0, nil
	}
	remaining := r.limit - r.body.Len()
	if remaining > 0 {
		if len(p) <= remaining {
			_, _ = r.body.Write(p)
		} else {
			_, _ = r.body.Write(p[:remaining])
			r.truncated = true
		}
	} else {
		r.truncated = true
	}
	return len(p), nil
}

func clampStringBytes(s string, maxBytes int) string {
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s
	}
	return s[:maxBytes]
}

// executeSwarmSeat runs one seat. The second result is true when the seat could
// cost more than is left of the dollar cap, and did not run.
func (s *Server) executeSwarmSeat(
	ctx context.Context,
	parentReq *http.Request,
	swarmID string,
	agent swarmAgentSpec,
	userContent string,
	stage int,
	loop int,
	seq int64,
	remainingBudget int64,
	usd *swarmUSDBudget,
) (swarmSeatExecution, bool) {
	start := s.now()
	res := swarmSeatExecution{
		SeatID:    agent.SeatID,
		AgentName: agent.AgentName,
		Role:      agent.Role,
		Model:     agent.ModelName,
		Stage:     stage,
		Loop:      loop,
		Status:    "failed",
	}

	if ctx.Err() != nil {
		res.HTTPStatus = http.StatusRequestTimeout
		res.Error = "request canceled"
		res.LatencyMS = s.now().Sub(start).Milliseconds()
		return res, false
	}

	messages := make([]map[string]string, 0, 2)
	if strings.TrimSpace(agent.SystemPrompt) != "" {
		messages = append(messages, map[string]string{
			"role":    "system",
			"content": agent.SystemPrompt,
		})
	}
	messages = append(messages, map[string]string{
		"role":    "user",
		"content": clampStringBytes(userContent, maxSwarmChainedPromptBytes),
	})
	payload := map[string]any{
		"model":    agent.ModelName,
		"messages": messages,
		"stream":   false,
	}
	effectiveMaxTokens := agent.MaxTokens
	if effectiveMaxTokens == 0 && (remainingBudget <= 0 || usd.max > 0) {
		effectiveMaxTokens = int(minInt64(defaultSwarmSeatMaxTokens, s.cfg.Limits.MaxTokensPerRequest))
	}
	if remainingBudget > 0 {
		budgetCap := int(minInt64(remainingBudget, math.MaxInt32))
		if effectiveMaxTokens == 0 || effectiveMaxTokens > budgetCap {
			effectiveMaxTokens = budgetCap
		}
	}
	if effectiveMaxTokens > 0 {
		payload["max_tokens"] = effectiveMaxTokens
	}
	if agent.Temperature != nil {
		payload["temperature"] = *agent.Temperature
	}
	rawBody, err := json.Marshal(payload)
	if err != nil {
		res.Error = "failed to encode seat request"
		res.LatencyMS = s.now().Sub(start).Milliseconds()
		return res, false
	}

	var price swarmSeatPrice
	if usd.max > 0 {
		var status int
		price, status, err = s.swarmSeatPrice(ctx, parentReq, usd, agent.ModelName)
		if err != nil {
			res.HTTPStatus = status
			res.Error = err.Error()
			res.LatencyMS = s.now().Sub(start).Milliseconds()
			return res, false
		}
		maxOutput := minInt64(int64(effectiveMaxTokens), s.cfg.Limits.MaxOutputTokensForModel(agent.ModelName))
		if price.upperBoundUSDMicro(promptCapTokens(rawBody), maxOutput) > usd.max-usd.consumed.Load() {
			return res, true
		}
		usd.card = nil // The next seat reads current prices.
	}

	var (
		obsMu       sync.Mutex
		obsReceived bool
		obsData     swarmSeatUsageObservation
	)
	seatReqID := fmt.Sprintf("%s-s%d", requestID(parentReq), seq)
	subCtx := context.WithValue(ctx, requestIDKey{}, seatReqID)
	// Mark as client-supplied so idlessDedupe never collapses distinct batch or loop seats.
	subCtx = context.WithValue(subCtx, requestIDClassKey{}, retry503RequestIDClassClientSupplied)
	subCtx = withSwarmSeatUsageObserver(subCtx, func(obs swarmSeatUsageObservation) {
		obsMu.Lock()
		obsReceived = true
		obsData = obs
		obsMu.Unlock()
	})
	subReq := parentReq.Clone(subCtx)
	subReq.Method = http.MethodPost
	subReq.URL.Path = "/v1/chat/completions"
	subReq.URL.RawPath = ""
	subReq.URL.RawQuery = ""
	subReq.RequestURI = "/v1/chat/completions"
	subReq.Body = io.NopCloser(bytes.NewReader(rawBody))
	subReq.GetBody = func() (io.ReadCloser, error) { return io.NopCloser(bytes.NewReader(rawBody)), nil }
	subReq.ContentLength = int64(len(rawBody))
	subReq.Header = make(http.Header, 8)
	subReq.Header.Set("Content-Type", "application/json")
	if auth := parentReq.Header.Get("Authorization"); auth != "" {
		subReq.Header.Set("Authorization", auth)
	}
	for _, hdrName := range []string{
		"X-Real-IP",
		"X-MacProvider-Privacy-Mode",
		"X-MacProvider-Pool-Select",
		"X-MacProvider-Engine-Select",
		"X-MacProvider-Engine",
	} {
		for _, val := range parentReq.Header.Values(hdrName) {
			if trimmed := strings.TrimSpace(val); trimmed != "" {
				subReq.Header.Add(hdrName, trimmed)
			}
		}
	}
	subReq.Header.Set(swarmIDHeader, swarmID)
	subReq.Header.Set(seatIDHeader, agent.SeatID)

	// Enforce mid-swarm kill-switch and rollout buyer-hold before dispatching.
	if s.publicPaused("/v1/chat/completions") {
		res.HTTPStatus = http.StatusServiceUnavailable
		res.Error = "Public API is temporarily paused while capacity catches up"
		res.LatencyMS = s.now().Sub(start).Milliseconds()
		return res, false
	}
	if s.buyerHeld(subReq) {
		res.HTTPStatus = http.StatusServiceUnavailable
		res.Error = "Buyer requests are temporarily held during rollout"
		res.LatencyMS = s.now().Sub(start).Milliseconds()
		return res, false
	}

	rec := newBoundedResponseRecorder(maxSwarmSeatResponseBody)
	s.handleChatCompletions(rec, subReq)

	res.LatencyMS = s.now().Sub(start).Milliseconds()
	res.HTTPStatus = rec.statusCode
	if res.HTTPStatus == 0 {
		res.HTTPStatus = http.StatusInternalServerError
	}
	res.ReceiptID = buyerVisibleReceiptHeader(rec.Header().Get("X-MacProvider-Receipt"))

	if rec.truncated {
		res.Error = "seat response exceeded size limit"
		return res, false
	}
	if res.HTTPStatus != http.StatusOK {
		var errEnv struct {
			Error struct {
				Code    string `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		if json.Unmarshal(rec.body.Bytes(), &errEnv) == nil && errEnv.Error.Message != "" {
			res.Error = errEnv.Error.Message
		} else {
			res.Error = fmt.Sprintf("seat request failed with HTTP %d", res.HTTPStatus)
		}
		return res, false
	}

	var chatResp struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
			FinishReason string `json:"finish_reason"`
		} `json:"choices"`
		Usage *struct {
			PromptTokens        int64 `json:"prompt_tokens"`
			CachedPromptTokens  int64 `json:"cached_prompt_tokens"`
			CompletionTokens    int64 `json:"completion_tokens"`
			TotalTokens         int64 `json:"total_tokens"`
			PromptTokensDetails *struct {
				CachedTokens int64 `json:"cached_tokens"`
			} `json:"prompt_tokens_details"`
		} `json:"usage"`
	}
	if err := json.Unmarshal(rec.body.Bytes(), &chatResp); err != nil {
		res.Error = "invalid seat completion JSON"
		return res, false
	}
	if len(chatResp.Choices) == 0 {
		res.Error = "empty seat completion choices"
		return res, false
	}
	res.Content = clampStringBytes(chatResp.Choices[0].Message.Content, maxSwarmSeatContentBytes)

	// Prefer the verified settlement observation emitted by recordSwarmUsage so
	// inline usage_complete matches GET /v1/swarms/{id}/usage fail-closed.
	obsMu.Lock()
	hasObs := obsReceived
	obs := obsData
	obsMu.Unlock()

	if hasObs {
		p := maxInt64(obs.PromptTokens, 0)
		c := minInt64(maxInt64(obs.CachedPromptTokens, 0), p)
		o := maxInt64(obs.CompletionTokens, 0)
		res.PromptTokens = p
		res.CachedPromptTokens = c
		res.CompletionTokens = o
		res.TotalTokens = p + o
		res.UsageComplete = obs.UsageComplete
		if res.ReceiptID == "" && obs.ReceiptID != "" {
			res.ReceiptID = obs.ReceiptID
		}
	} else if chatResp.Usage != nil {
		// Fail closed when no settlement observer ran: record tokens for visibility
		// but keep UsageComplete = false.
		p := maxInt64(chatResp.Usage.PromptTokens, 0)
		c := maxInt64(chatResp.Usage.CachedPromptTokens, 0)
		if c == 0 && chatResp.Usage.PromptTokensDetails != nil {
			c = maxInt64(chatResp.Usage.PromptTokensDetails.CachedTokens, 0)
		}
		if c > p {
			c = p
		}
		o := maxInt64(chatResp.Usage.CompletionTokens, 0)
		res.PromptTokens = p
		res.CachedPromptTokens = c
		res.CompletionTokens = o
		res.TotalTokens = p + o
		res.UsageComplete = false
	}
	if usd.max > 0 && res.UsageComplete {
		cost := price.usdMicro(res.PromptTokens, res.CompletionTokens)
		res.USDMicro = &cost
	}
	res.Status = "succeeded"
	if chatResp.Choices[0].FinishReason == "length" {
		// Billed and returned, but incomplete: never feed it to another seat or a council.
		res.Status = "truncated"
		res.Error = "seat output was cut off at its token limit; raise max_tokens, or max_total_tokens if the swarm has one"
	}
	return res, false
}

func saturatingAddInt(a, b int) int {
	if b > 0 && a > math.MaxInt-b {
		return math.MaxInt
	}
	return a + b
}

func formatAttributedBlock(exec swarmSeatExecution) string {
	return fmt.Sprintf("[%s (%s)]:\n%s", exec.AgentName, exec.Role, strings.TrimSpace(exec.Content))
}

// buildSwarmRollup totals the seats that ran; none is a complete total of zero.
func buildSwarmRollup(execs []swarmSeatExecution, dollarCap bool) swarmRollupSummary {
	var (
		promptSum     int64
		cachedSum     int64
		completionSum int64
		usdMicroSum   int64
		allComplete   = true
		allPriced     = dollarCap
		receiptSeen   = make(map[string]struct{}, len(execs))
		receipts      = make([]string, 0, len(execs))
	)
	for _, e := range execs {
		if !e.UsageComplete {
			allComplete = false
		}
		if e.USDMicro == nil {
			allPriced = false
		} else {
			usdMicroSum = saturatingAddInt64(usdMicroSum, *e.USDMicro)
		}
		p := maxInt64(e.PromptTokens, 0)
		c := maxInt64(e.CachedPromptTokens, 0)
		if c > p {
			c = p
		}
		o := maxInt64(e.CompletionTokens, 0)
		promptSum += p
		cachedSum += c
		completionSum += o
		if e.ReceiptID != "" {
			if _, ok := receiptSeen[e.ReceiptID]; !ok {
				receiptSeen[e.ReceiptID] = struct{}{}
				receipts = append(receipts, e.ReceiptID)
			}
		}
	}
	total := promptSum + completionSum
	var completeTotal *int64
	if allComplete {
		v := total
		completeTotal = &v
	}
	var completeUSDMicro *int64
	if allPriced {
		completeUSDMicro = &usdMicroSum
	}
	ratio := 0.0
	if promptSum > 0 {
		ratio = float64(cachedSum) / float64(promptSum)
	}
	return swarmRollupSummary{
		SeatExecutions:        len(execs),
		PromptTokens:          promptSum,
		UncachedPromptTokens:  promptSum - cachedSum,
		CachedPromptTokens:    cachedSum,
		CompletionTokens:      completionSum,
		TotalTokens:           total,
		CompleteTotalTokens:   completeTotal,
		CompleteTotalUSDMicro: completeUSDMicro,
		CacheHitRatio:         ratio,
		UsageComplete:         allComplete,
		ReceiptIDs:            receipts,
	}
}

func extractBalancedJSONObjects(text string) []string {
	var objs []string
	depth := 0
	inStr := false
	escaped := false
	start := -1
	for i := 0; i < len(text); i++ {
		c := text[i]
		if depth > 0 && inStr {
			if escaped {
				escaped = false
				continue
			}
			if c == '\\' {
				escaped = true
				continue
			}
			if c == '"' {
				inStr = false
			}
			continue
		}
		switch c {
		case '"':
			if depth > 0 {
				inStr = true
			}
		case '{':
			if depth == 0 {
				start = i
			}
			depth++
		case '}':
			if depth > 0 {
				depth--
				if depth == 0 && start >= 0 {
					objs = append(objs, text[start:i+1])
					start = -1
				}
			}
		}
	}
	return objs
}

// parseCouncilLaneOutput reads the verdict from the lane's last line only. A missing
// or incomplete verdict, or a PASS that is not the only verdict, stays ERROR.
func parseCouncilLaneOutput(exec swarmSeatExecution) swarmCouncilLaneVerdict {
	out := swarmCouncilLaneVerdict{
		SeatID:  exec.SeatID,
		Role:    exec.Role,
		Status:  exec.Status,
		Verdict: "ERROR",
	}
	lines := strings.FieldsFunc(strings.Trim(exec.Content, " \t\r\n"), func(r rune) bool {
		return strings.ContainsRune("\n\r\v\f\u0085\u2028\u2029", r)
	})
	if exec.Status != "succeeded" || len(lines) == 0 {
		return out
	}
	m := councilVerdictLineRe.FindStringSubmatch(strings.Trim(lines[len(lines)-1], "*_ \t."))
	if m == nil {
		return out
	}
	verdict := m[1]
	if verdict == "PASS" && strings.Count(strings.ToLower(exec.Content), "verdict") != 1 {
		return out
	}
	var counts [5]int
	for i, raw := range m[2:] {
		if raw == "" {
			continue
		}
		n, err := strconv.Atoi(raw)
		if err != nil {
			return out
		}
		counts[i] = n
	}
	out.Valid, out.Verdict = true, verdict
	out.Critical, out.High, out.Medium, out.Low, out.Info = counts[0], counts[1], counts[2], counts[3], counts[4]
	return out
}

func aggregateSwarmCouncil(execs []swarmSeatExecution, thresholds swarmCouncilThresholds) *swarmCouncilSummary {
	totals := map[string]int{"critical": 0, "high": 0, "medium": 0, "low": 0, "info": 0}
	lanes := make([]swarmCouncilLaneVerdict, 0, len(execs))
	passedLanes := 0
	failedLanes := 0
	allOK := len(execs) > 0

	for _, e := range execs {
		lv := parseCouncilLaneOutput(e)
		lanes = append(lanes, lv)
		totals["critical"] = saturatingAddInt(totals["critical"], lv.Critical)
		totals["high"] = saturatingAddInt(totals["high"], lv.High)
		totals["medium"] = saturatingAddInt(totals["medium"], lv.Medium)
		totals["low"] = saturatingAddInt(totals["low"], lv.Low)
		totals["info"] = saturatingAddInt(totals["info"], lv.Info)
		if lv.Status == "succeeded" && lv.Valid && lv.Verdict == "PASS" {
			passedLanes++
		} else {
			failedLanes++
			allOK = false
		}
	}
	within := totals["critical"] <= thresholds.Critical &&
		totals["high"] <= thresholds.High &&
		totals["medium"] <= thresholds.Medium
	passed := allOK && within
	verdict := "FAIL"
	if passed {
		verdict = "PASS"
	}
	return &swarmCouncilSummary{
		Passed:      passed,
		Verdict:     verdict,
		LaneCount:   len(lanes),
		PassedLanes: passedLanes,
		FailedLanes: failedLanes,
		Totals:      totals,
		Thresholds:  thresholds,
		Lanes:       lanes,
	}
}

func selectRoutedSpecialist(routerOutput string, specialists []swarmAgentSpec) swarmAgentSpec {
	trimmed := strings.TrimSpace(routerOutput)
	// 1. Try structured JSON objects (supports single-line, multi-line, and fenced JSON).
	objs := extractBalancedJSONObjects(trimmed)
	for i := len(objs) - 1; i >= 0; i-- {
		var obj struct {
			Agent     string `json:"agent"`
			AgentName string `json:"agent_name"`
			SeatID    string `json:"seat_id"`
		}
		if json.Unmarshal([]byte(objs[i]), &obj) == nil {
			for _, candidate := range []string{obj.AgentName, obj.Agent, obj.SeatID} {
				cand := strings.TrimSpace(candidate)
				if cand == "" {
					continue
				}
				for _, sp := range specialists {
					if strings.EqualFold(sp.AgentName, cand) || strings.EqualFold(sp.SeatID, cand) {
						return sp
					}
				}
			}
		}
	}
	// 2. Fallback: longest-name-first matching so "code" cannot steal "code_security".
	ordered := append([]swarmAgentSpec(nil), specialists...)
	sort.SliceStable(ordered, func(i, j int) bool {
		li := max(len(ordered[i].AgentName), len(ordered[i].SeatID))
		lj := max(len(ordered[j].AgentName), len(ordered[j].SeatID))
		return li > lj
	})
	lower := strings.ToLower(trimmed)
	for _, sp := range ordered {
		if strings.Contains(lower, strings.ToLower(sp.AgentName)) || strings.Contains(lower, strings.ToLower(sp.SeatID)) {
			return sp
		}
	}
	// 3. Deterministic fallback: first specialist.
	return specialists[0]
}

func acquireSem(ctx context.Context, sem chan struct{}) bool {
	if sem == nil {
		return ctx.Err() == nil
	}
	select {
	case <-ctx.Done():
		return false
	case sem <- struct{}{}:
		if ctx.Err() != nil {
			<-sem
			return false
		}
		return true
	}
}

func (s *Server) runSwarmSpec(
	ctx context.Context,
	parentReq *http.Request,
	spec *normalizedSwarmSpec,
	seqCounter *atomic.Int64,
	sharedBudgetConsumed *atomic.Int64,
	usd *swarmUSDBudget,
	sharedBudgetIncomplete *atomic.Bool,
	seatSem chan struct{},
) swarmCompletionResponse {
	resp := swarmCompletionResponse{
		SwarmID:   spec.SwarmID,
		SwarmType: spec.SwarmType,
		Status:    "completed",
		Seats:     make([]swarmSeatExecution, 0, len(spec.Agents)),
	}

	budgetExceeded := func() bool {
		if !spec.capped() {
			return false
		}
		if sharedBudgetIncomplete != nil && sharedBudgetIncomplete.Load() {
			return true
		}
		if spec.MaxTotalTokens > 0 && sharedBudgetConsumed != nil && sharedBudgetConsumed.Load() >= spec.MaxTotalTokens {
			return true
		}
		return usd.max > 0 && usd.consumed.Load() >= usd.max
	}
	remainingBudget := func() int64 {
		if spec.MaxTotalTokens <= 0 || sharedBudgetConsumed == nil {
			return 0
		}
		rem := spec.MaxTotalTokens - sharedBudgetConsumed.Load()
		if rem < 1 {
			return 1
		}
		return rem
	}
	recordBudget := func(exec swarmSeatExecution) {
		if sharedBudgetConsumed != nil && exec.TotalTokens > 0 {
			sharedBudgetConsumed.Add(exec.TotalTokens)
		}
		if sharedBudgetIncomplete != nil && !exec.UsageComplete {
			sharedBudgetIncomplete.Store(true)
		}
		if exec.USDMicro != nil {
			// A dollar cap runs one seat at a time, so load and store cannot race.
			usd.consumed.Store(saturatingAddInt64(usd.consumed.Load(), *exec.USDMicro))
		}
	}

	runOneSeat := func(agent swarmAgentSpec, prompt string, stage int, loop int) (swarmSeatExecution, bool) {
		if !acquireSem(ctx, seatSem) {
			return swarmSeatExecution{
				SeatID:     agent.SeatID,
				AgentName:  agent.AgentName,
				Role:       agent.Role,
				Model:      agent.ModelName,
				Stage:      stage,
				Loop:       loop,
				Status:     "failed",
				HTTPStatus: http.StatusRequestTimeout,
				Error:      "request canceled",
			}, false
		}
		running := false
		defer func() {
			// A panicking seat may have been billed: stop the caps before the next seat can start.
			if running && sharedBudgetIncomplete != nil {
				sharedBudgetIncomplete.Store(true)
			}
			if seatSem != nil {
				<-seatSem
			}
		}()
		if budgetExceeded() {
			return swarmSeatExecution{}, true
		}
		seq := seqCounter.Add(1)
		running = true
		exec, overCap := s.executeSwarmSeat(ctx, parentReq, spec.SwarmID, agent, prompt, stage, loop, seq, remainingBudget(), usd)
		if !overCap {
			recordBudget(exec)
		}
		running = false
		return exec, overCap
	}

	runParallel := func(agents []swarmAgentSpec, prompt string, stage int, loop int) ([]swarmSeatExecution, bool) {
		out := make([]swarmSeatExecution, len(agents))
		skipped := make([]bool, len(agents))
		var (
			wg        sync.WaitGroup
			hitBudget atomic.Bool
		)
		for i, ag := range agents {
			wg.Add(1)
			go func(idx int, agent swarmAgentSpec) {
				defer wg.Done()
				defer func() {
					if rec := recover(); rec != nil {
						out[idx] = swarmSeatExecution{
							SeatID:     agent.SeatID,
							AgentName:  agent.AgentName,
							Role:       agent.Role,
							Model:      agent.ModelName,
							Stage:      stage,
							Loop:       loop,
							Status:     "failed",
							HTTPStatus: http.StatusInternalServerError,
							Error:      "internal seat execution error",
						}
						if sharedBudgetIncomplete != nil {
							sharedBudgetIncomplete.Store(true)
						}
					}
				}()
				exec, budgetHit := runOneSeat(agent, prompt, stage, loop)
				if budgetHit {
					skipped[idx] = true
					hitBudget.Store(true)
					return
				}
				out[idx] = exec
			}(i, ag)
		}
		wg.Wait()
		executed := make([]swarmSeatExecution, 0, len(agents))
		for i := range out {
			if !skipped[i] {
				executed = append(executed, out[i])
			}
		}
		return executed, hitBudget.Load()
	}

	switch spec.SwarmType {
	case "SequentialWorkflow":
		current := spec.Task
		for loop := 1; loop <= spec.MaxLoops; loop++ {
			for stageIdx, agent := range spec.Agents {
				if ctx.Err() != nil {
					resp.Status = "partial"
					break
				}
				exec, budgetHit := runOneSeat(agent, current, stageIdx, loop)
				if budgetHit {
					resp.BudgetReached = true
					resp.Status = "budget_exceeded"
					break
				}
				resp.Seats = append(resp.Seats, exec)
				if exec.Status != "succeeded" {
					resp.Status = "partial"
					break
				}
				resp.Output = exec.Content
				current = clampStringBytes(
					fmt.Sprintf("Original task:\n%s\n\nPrevious step:\n%s", spec.Task, formatAttributedBlock(exec)),
					maxSwarmChainedPromptBytes,
				)
			}
			if resp.Status != "completed" {
				break
			}
		}

	case "ConcurrentWorkflow":
		var workers []swarmAgentSpec
		var synth *swarmAgentSpec
		for i := range spec.Agents {
			role := strings.ToLower(spec.Agents[i].Role)
			if synth == nil && (role == "synthesizer" || role == "lead") && len(spec.Agents) > 1 {
				ag := spec.Agents[i]
				synth = &ag
			} else {
				workers = append(workers, spec.Agents[i])
			}
		}
		workerExecs, hitBudget := runParallel(workers, spec.Task, 0, 1)
		resp.Seats = append(resp.Seats, workerExecs...)
		if hitBudget {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
		}
		blocks := make([]string, 0, len(workerExecs))
		for _, e := range workerExecs {
			if e.Status != "succeeded" {
				if resp.Status == "completed" {
					resp.Status = "partial"
				}
			} else {
				blocks = append(blocks, formatAttributedBlock(e))
			}
		}
		if synth != nil && len(blocks) > 0 && !hitBudget && ctx.Err() == nil {
			synthPrompt := clampStringBytes(
				fmt.Sprintf("Task:\n%s\n\nSeat outputs:\n%s", spec.Task, strings.Join(blocks, "\n\n---\n\n")),
				maxSwarmChainedPromptBytes,
			)
			synthExec, synthBudgetHit := runOneSeat(*synth, synthPrompt, 1, 1)
			if synthBudgetHit {
				resp.BudgetReached = true
				resp.Status = "budget_exceeded"
			} else {
				resp.Seats = append(resp.Seats, synthExec)
				if synthExec.Status == "succeeded" {
					resp.Output = synthExec.Content
				} else if resp.Status == "completed" {
					resp.Status = "partial"
				}
			}
		} else {
			resp.Output = strings.Join(blocks, "\n\n---\n\n")
		}

	case "MixtureOfAgents":
		var workers []swarmAgentSpec
		var aggregator *swarmAgentSpec
		for i := range spec.Agents {
			if aggregator == nil && strings.EqualFold(spec.Agents[i].Role, "synthesizer") && len(spec.Agents) > 1 {
				ag := spec.Agents[i]
				aggregator = &ag
			} else {
				workers = append(workers, spec.Agents[i])
			}
		}
		if aggregator == nil && len(workers) >= 2 {
			last := workers[len(workers)-1]
			aggregator = &last
			workers = workers[:len(workers)-1]
		}
		workerExecs, hitBudget := runParallel(workers, spec.Task, 0, 1)
		resp.Seats = append(resp.Seats, workerExecs...)
		if hitBudget {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
		}
		blocks := make([]string, 0, len(workerExecs))
		for _, e := range workerExecs {
			if e.Status != "succeeded" {
				if resp.Status == "completed" {
					resp.Status = "partial"
				}
			} else {
				blocks = append(blocks, formatAttributedBlock(e))
			}
		}
		if aggregator != nil && len(blocks) > 0 && !hitBudget && ctx.Err() == nil {
			aggPrompt := clampStringBytes(
				fmt.Sprintf("Synthesize the strongest, most accurate final answer for the task below using the candidate expert responses.\n\nTask:\n%s\n\nCandidate responses:\n%s", spec.Task, strings.Join(blocks, "\n\n---\n\n")),
				maxSwarmChainedPromptBytes,
			)
			aggExec, aggBudgetHit := runOneSeat(*aggregator, aggPrompt, 1, 1)
			if aggBudgetHit {
				resp.BudgetReached = true
				resp.Status = "budget_exceeded"
			} else {
				resp.Seats = append(resp.Seats, aggExec)
				if aggExec.Status == "succeeded" {
					resp.Output = aggExec.Content
				} else if resp.Status == "completed" {
					resp.Status = "partial"
				}
			}
		} else {
			resp.Output = strings.Join(blocks, "\n\n---\n\n")
		}

	case "Flow":
		var history []string
		for loop := 1; loop <= spec.MaxLoops; loop++ {
			for stageIdx, stageNames := range spec.FlowStages {
				if ctx.Err() != nil {
					resp.Status = "partial"
					break
				}
				stageAgents := make([]swarmAgentSpec, 0, len(stageNames))
				for _, name := range stageNames {
					stageAgents = append(stageAgents, spec.AgentByName[name])
				}
				prompt := spec.Task
				if len(history) > 0 {
					prompt = clampStringBytes(
						fmt.Sprintf("Original task:\n%s\n\nUpstream stage outputs:\n%s", spec.Task, strings.Join(history, "\n\n---\n\n")),
						maxSwarmChainedPromptBytes,
					)
				}
				stageExecs, hitBudget := runParallel(stageAgents, prompt, stageIdx, loop)
				resp.Seats = append(resp.Seats, stageExecs...)
				stageBlocks := make([]string, 0, len(stageExecs))
				stageFailed := false
				for _, e := range stageExecs {
					if e.Status != "succeeded" {
						stageFailed = true
					} else {
						stageBlocks = append(stageBlocks, formatAttributedBlock(e))
					}
				}
				history = append(history, stageBlocks...)
				if len(stageBlocks) > 0 {
					resp.Output = strings.Join(stageBlocks, "\n\n---\n\n")
				}
				if hitBudget {
					resp.BudgetReached = true
					resp.Status = "budget_exceeded"
					break
				}
				if stageFailed {
					resp.Status = "partial"
					break
				}
			}
			if resp.Status != "completed" {
				break
			}
		}

	case "MultiAgentRouter":
		routerAgent := spec.Agents[0]
		specialists := spec.Agents[1:]
		for i := range spec.Agents {
			if strings.EqualFold(spec.Agents[i].Role, "router") {
				routerAgent = spec.Agents[i]
				specialists = make([]swarmAgentSpec, 0, len(spec.Agents)-1)
				for j := range spec.Agents {
					if j != i {
						specialists = append(specialists, spec.Agents[j])
					}
				}
				break
			}
		}
		var rosterLines []string
		for _, sp := range specialists {
			desc := sp.Description
			if desc == "" {
				desc = sp.Role
			}
			rosterLines = append(rosterLines, fmt.Sprintf("- %s (seat_id=%s): %s", sp.AgentName, sp.SeatID, desc))
		}
		routerPrompt := clampStringBytes(
			fmt.Sprintf("Select the single best specialist for this task and reply with JSON {\"agent_name\": \"<name>\"}.\n\nSpecialists:\n%s\n\nTask:\n%s", strings.Join(rosterLines, "\n"), spec.Task),
			maxSwarmChainedPromptBytes,
		)
		routerExec, budgetHit := runOneSeat(routerAgent, routerPrompt, 0, 1)
		if budgetHit {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
			break
		}
		resp.Seats = append(resp.Seats, routerExec)
		if routerExec.Status != "succeeded" {
			resp.Status = "partial"
			break
		}
		chosen := selectRoutedSpecialist(routerExec.Content, specialists)
		resp.RoutedSeatID = chosen.SeatID
		chosenExec, budgetHit2 := runOneSeat(chosen, spec.Task, 1, 1)
		if budgetHit2 {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
			break
		}
		resp.Seats = append(resp.Seats, chosenExec)
		if chosenExec.Status == "succeeded" {
			resp.Output = chosenExec.Content
		} else {
			resp.Status = "partial"
		}

	case "CouncilAsAJudge":
		judges := slices.Clone(spec.Agents)
		for i := range judges {
			judges[i].SystemPrompt = strings.TrimSpace(judges[i].SystemPrompt + "\n\n" + councilVerdictRequest)
		}
		laneExecs, hitBudget := runParallel(judges, spec.Task, 0, 1)
		resp.Seats = append(resp.Seats, laneExecs...)
		if hitBudget {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
		}
		council := aggregateSwarmCouncil(laneExecs, spec.Thresholds)
		if hitBudget || len(laneExecs) < len(judges) {
			council.Passed, council.Verdict = false, "FAIL"
		}
		resp.Council = council
		resp.Output = fmt.Sprintf("VERDICT: %s (%d CRITICAL, %d HIGH, %d MEDIUM, %d LOW, %d INFO)",
			council.Verdict, council.Totals["critical"], council.Totals["high"], council.Totals["medium"], council.Totals["low"], council.Totals["info"])
		for _, e := range laneExecs {
			if e.Status != "succeeded" && resp.Status == "completed" {
				resp.Status = "partial"
				break
			}
		}
	}

	// Post-run fail-closed budget check so single-stage/final-stage overshoots
	// are always surfaced to the caller.
	if budgetExceeded() {
		resp.BudgetReached = true
		if resp.Status == "completed" {
			resp.Status = "budget_exceeded"
		}
	}

	// Distinguish total failure (no seat produced output) from partial completion.
	producedCount := 0
	for _, e := range resp.Seats {
		if e.Status != "failed" {
			producedCount++
		}
	}
	if producedCount == 0 && len(resp.Seats) > 0 {
		resp.Status = "failed"
	}

	resp.Usage = buildSwarmRollup(resp.Seats, usd.max > 0)
	return resp
}

func swarmTotalFailureHTTPStatus(seats []swarmSeatExecution) int {
	if len(seats) == 0 {
		return http.StatusBadGateway
	}
	uniform := seats[0].HTTPStatus
	for _, s := range seats[1:] {
		if s.HTTPStatus != uniform {
			return http.StatusBadGateway
		}
	}
	if uniform >= 400 && uniform <= 599 {
		return uniform
	}
	return http.StatusBadGateway
}

func (s *Server) handleSwarmsAvailable(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	setNoStoreHeaders(w.Header())
	writeJSON(w, http.StatusOK, map[string]any{
		"schema_version": "malibu.swarms.v1",
		"swarm_types": []string{
			"SequentialWorkflow",
			"ConcurrentWorkflow",
			"MixtureOfAgents",
			"Flow",
			"MultiAgentRouter",
			"CouncilAsAJudge",
		},
		"caps": []string{"max_total_tokens", "max_total_usd_micro"},
		"limits": map[string]int{
			"max_agents":                maxSwarmAgents,
			"max_loops":                 maxSwarmLoops,
			"max_batch_tasks":           maxSwarmBatchTasks,
			"max_batch_concurrency":     maxSwarmBatchConcurrency,
			"max_in_flight_seats":       maxSwarmInFlightSeats,
			"max_batch_seat_executions": maxSwarmBatchSeatExecutions,
			"default_seat_max_tokens":   defaultSwarmSeatMaxTokens,
		},
	})
}

// swarmSeatLimit keeps a swarm's parallel seats within the concurrency the
// account is allowed, so seats wait for a slot instead of failing with a 429.
func (s *Server) swarmSeatLimit(accountID string) int {
	return max(1, min(maxSwarmInFlightSeats, s.concurrencyLimitForAccount(accountID)))
}

func (s *Server) handleSwarmCompletions(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	setNoStoreHeaders(w.Header())
	w.Header().Add("Vary", "Authorization")

	if hasAmbiguousSwarmCredentials(r) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "ambiguous_credentials", "Provide only one authentication credential header")
		return
	}
	buyer, ok := s.requireBearer(w, r)
	if !ok {
		return
	}
	if errCode, errMsg := validateSwarmPolicyHeaders(r); errCode != "" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", errCode, errMsg)
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, maxSwarmSpecBodyBytes)
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request_too_large", "Swarm request body exceeds maximum size")
			return
		}
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request_body", "Could not read swarm request body")
		return
	}

	var req swarmCompletionRequest
	if err := json.Unmarshal(raw, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request_body", "Invalid JSON body")
		return
	}
	req.Task = strings.TrimSpace(req.Task)
	if req.Task == "" || len(req.Task) > maxSwarmTaskLen {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_swarm_spec", "task must be non-empty and within size limit")
		return
	}

	spec, errCode, errMsg := validateSwarmSpecCommon(
		req.SwarmID, req.SwarmType, req.Agents, req.MaxLoops, req.RearrangeFlow, req.MaxTotalTokens, req.MaxTotalUSDMicro, req.Thresholds,
	)
	if errCode != "" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", errCode, errMsg)
		return
	}
	spec.Task = req.Task

	// Serialize seat execution when a cap is set so parallel seats cannot
	// overshoot it via concurrent TOCTOU.
	semSize := s.swarmSeatLimit(buyer.AccountID)
	if spec.capped() {
		semSize = 1
	}
	seatSem := make(chan struct{}, semSize)

	var seq atomic.Int64
	var consumed atomic.Int64
	usd := swarmUSDBudget{max: spec.MaxTotalUSDMicro}
	var incomplete atomic.Bool
	result := s.runSwarmSpec(r.Context(), r, spec, &seq, &consumed, &usd, &incomplete, seatSem)
	httpStatus := http.StatusOK
	if result.Status == "failed" {
		httpStatus = swarmTotalFailureHTTPStatus(result.Seats)
	}
	writeJSON(w, httpStatus, result)
}

func (s *Server) handleSwarmBatchCompletions(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	setNoStoreHeaders(w.Header())
	w.Header().Add("Vary", "Authorization")

	if hasAmbiguousSwarmCredentials(r) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "ambiguous_credentials", "Provide only one authentication credential header")
		return
	}
	buyer, ok := s.requireBearer(w, r)
	if !ok {
		return
	}
	if errCode, errMsg := validateSwarmPolicyHeaders(r); errCode != "" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", errCode, errMsg)
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, maxSwarmSpecBodyBytes)
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request_too_large", "Swarm batch request body exceeds maximum size")
			return
		}
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request_body", "Could not read swarm batch request body")
		return
	}

	var req swarmBatchCompletionRequest
	if err := json.Unmarshal(raw, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request_body", "Invalid JSON body")
		return
	}
	if len(req.Tasks) == 0 || len(req.Tasks) > maxSwarmBatchTasks {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_swarm_spec", fmt.Sprintf("tasks must contain between 1 and %d items", maxSwarmBatchTasks))
		return
	}
	for i, task := range req.Tasks {
		trimmed := strings.TrimSpace(task)
		if trimmed == "" || len(trimmed) > maxSwarmTaskLen {
			writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_swarm_spec", fmt.Sprintf("tasks[%d] must be non-empty and within size limit", i))
			return
		}
		req.Tasks[i] = trimmed
	}

	baseSpec, errCode, errMsg := validateSwarmSpecCommon(
		req.SwarmID, req.SwarmType, req.Agents, req.MaxLoops, req.RearrangeFlow, req.MaxTotalTokens, req.MaxTotalUSDMicro, req.Thresholds,
	)
	if errCode != "" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", errCode, errMsg)
		return
	}

	// Bound total seat executions per batch request to prevent amplification DoS.
	totalPlannedSeats := len(req.Tasks) * len(baseSpec.Agents) * baseSpec.MaxLoops
	if totalPlannedSeats > maxSwarmBatchSeatExecutions {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_swarm_spec",
			fmt.Sprintf("batch plan (%d seat executions) exceeds max_batch_seat_executions (%d)", totalPlannedSeats, maxSwarmBatchSeatExecutions))
		return
	}

	conc := req.MaxConcurrency
	if conc == 0 {
		conc = defaultSwarmBatchConc
	}
	if conc < 1 || conc > maxSwarmBatchConcurrency {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_swarm_spec", fmt.Sprintf("max_concurrency must be between 1 and %d", maxSwarmBatchConcurrency))
		return
	}
	seatSemSize := s.swarmSeatLimit(buyer.AccountID)
	if baseSpec.capped() {
		conc = 1
		seatSemSize = 1
	}

	results := make([]swarmCompletionResponse, len(req.Tasks))
	var (
		seq        atomic.Int64
		consumed   atomic.Int64
		usd        = swarmUSDBudget{max: baseSpec.MaxTotalUSDMicro}
		incomplete atomic.Bool
		taskSem    = make(chan struct{}, conc)
		seatSem    = make(chan struct{}, seatSemSize)
		wg         sync.WaitGroup
	)
	for i, task := range req.Tasks {
		if !acquireSem(r.Context(), taskSem) {
			results[i] = swarmCompletionResponse{
				SwarmID:   baseSpec.SwarmID,
				SwarmType: baseSpec.SwarmType,
				Status:    "failed",
				Seats:     []swarmSeatExecution{},
				Usage:     swarmRollupSummary{ReceiptIDs: []string{}},
			}
			continue
		}
		wg.Add(1)
		go func(idx int, taskStr string) {
			defer wg.Done()
			defer func() { <-taskSem }()
			defer func() {
				if rec := recover(); rec != nil {
					results[idx] = swarmCompletionResponse{
						SwarmID:   baseSpec.SwarmID,
						SwarmType: baseSpec.SwarmType,
						Status:    "failed",
						Seats:     []swarmSeatExecution{},
						Usage:     swarmRollupSummary{ReceiptIDs: []string{}},
					}
					incomplete.Store(true)
				}
			}()
			specCopy := *baseSpec
			specCopy.Task = taskStr
			results[idx] = s.runSwarmSpec(r.Context(), r, &specCopy, &seq, &consumed, &usd, &incomplete, seatSem)
		}(i, task)
	}
	wg.Wait()

	allExecs := make([]swarmSeatExecution, 0, totalPlannedSeats)
	budgetReached := false
	completedTasks := 0
	partialTasks := 0
	for _, res := range results {
		allExecs = append(allExecs, res.Seats...)
		if res.BudgetReached {
			budgetReached = true
		}
		if res.Status == "completed" {
			completedTasks++
		} else if res.Status == "partial" {
			partialTasks++
		}
	}
	status := "completed"
	if budgetReached {
		status = "budget_exceeded"
	} else if completedTasks == 0 && partialTasks == 0 {
		status = "failed"
	} else if completedTasks < len(results) {
		status = "partial"
	}

	usage := buildSwarmRollup(allExecs, usd.max > 0)
	if incomplete.Load() {
		// A task that panicked lists no seats, but one may have been billed.
		usage.UsageComplete, usage.CompleteTotalTokens, usage.CompleteTotalUSDMicro = false, nil, nil
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"swarm_id":       baseSpec.SwarmID,
		"swarm_type":     baseSpec.SwarmType,
		"status":         status,
		"budget_reached": budgetReached,
		"task_count":     len(req.Tasks),
		"results":        results,
		"usage":          usage,
	})
}
