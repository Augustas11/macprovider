package router

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
)

const (
	maxSwarmSpecBodyBytes    = 256 * 1024
	maxSwarmSeatResponseBody = 4 * 1024 * 1024
	maxSwarmAgents           = 8
	maxSwarmLoops            = 4
	maxSwarmTaskLen          = 64 * 1024
	maxSwarmBatchTasks       = 32
	maxSwarmBatchConcurrency = 8
	defaultSwarmBatchConc    = 4
)

var (
	councilVerdictLineRe = regexp.MustCompile(`(?i)\bVERDICT\s*:\s*(PASS|FAIL)\b`)
	councilSeverityRe    = regexp.MustCompile(`(?i)\b(\d+)\s+(CRITICAL|HIGH|MEDIUM|LOW|INFO)\b`)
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
	Name           string                  `json:"name,omitempty"`
	Description    string                  `json:"description,omitempty"`
	SwarmID        string                  `json:"swarm_id,omitempty"`
	SwarmType      string                  `json:"swarm_type"`
	Agents         []swarmAgentSpec        `json:"agents"`
	Task           string                  `json:"task"`
	MaxLoops       int                     `json:"max_loops,omitempty"`
	RearrangeFlow  string                  `json:"rearrange_flow,omitempty"`
	MaxTotalTokens int64                   `json:"max_total_tokens,omitempty"`
	Thresholds     *swarmCouncilThresholds `json:"thresholds,omitempty"`
}

type swarmBatchCompletionRequest struct {
	Name           string                  `json:"name,omitempty"`
	Description    string                  `json:"description,omitempty"`
	SwarmID        string                  `json:"swarm_id,omitempty"`
	SwarmType      string                  `json:"swarm_type"`
	Agents         []swarmAgentSpec        `json:"agents"`
	Tasks          []string                `json:"tasks"`
	MaxLoops       int                     `json:"max_loops,omitempty"`
	RearrangeFlow  string                  `json:"rearrange_flow,omitempty"`
	MaxConcurrency int                     `json:"max_concurrency,omitempty"`
	MaxTotalTokens int64                   `json:"max_total_tokens,omitempty"`
	Thresholds     *swarmCouncilThresholds `json:"thresholds,omitempty"`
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
	SeatExecutions       int      `json:"seat_executions"`
	PromptTokens         int64    `json:"prompt_tokens"`
	UncachedPromptTokens int64    `json:"uncached_prompt_tokens"`
	CachedPromptTokens   int64    `json:"cached_prompt_tokens"`
	CompletionTokens     int64    `json:"completion_tokens"`
	TotalTokens          int64    `json:"total_tokens"`
	CompleteTotalTokens  *int64   `json:"complete_total_tokens"`
	CacheHitRatio        float64  `json:"cache_hit_ratio"`
	UsageComplete        bool     `json:"usage_complete"`
	ReceiptIDs           []string `json:"receipt_ids"`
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
	SwarmID        string
	SwarmType      string
	Agents         []swarmAgentSpec
	AgentByName    map[string]swarmAgentSpec
	FlowStages     [][]string
	Task           string
	MaxLoops       int
	MaxTotalTokens int64
	Thresholds     swarmCouncilThresholds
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

func validateSwarmSpecCommon(
	swarmIDRaw, swarmTypeRaw string,
	agentsIn []swarmAgentSpec,
	maxLoopsIn int,
	rearrangeFlow string,
	maxTotalTokens int64,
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
	maxLoops := maxLoopsIn
	if maxLoops == 0 {
		maxLoops = 1
	}
	if maxLoops < 1 || maxLoops > maxSwarmLoops {
		return nil, "invalid_swarm_spec", fmt.Sprintf("max_loops must be between 1 and %d", maxSwarmLoops)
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
		SwarmID:        swarmID,
		SwarmType:      swarmType,
		Agents:         agents,
		AgentByName:    agentByName,
		FlowStages:     stages,
		MaxLoops:       maxLoops,
		MaxTotalTokens: maxTotalTokens,
		Thresholds:     thresholds,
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

func (s *Server) executeSwarmSeat(
	ctx context.Context,
	parentReq *http.Request,
	swarmID string,
	agent swarmAgentSpec,
	userContent string,
	stage int,
	loop int,
	seq int64,
) swarmSeatExecution {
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

	messages := make([]map[string]string, 0, 2)
	if strings.TrimSpace(agent.SystemPrompt) != "" {
		messages = append(messages, map[string]string{
			"role":    "system",
			"content": agent.SystemPrompt,
		})
	}
	messages = append(messages, map[string]string{
		"role":    "user",
		"content": userContent,
	})
	payload := map[string]any{
		"model":    agent.ModelName,
		"messages": messages,
		"stream":   false,
	}
	if agent.MaxTokens > 0 {
		payload["max_tokens"] = agent.MaxTokens
	}
	if agent.Temperature != nil {
		payload["temperature"] = *agent.Temperature
	}
	rawBody, err := json.Marshal(payload)
	if err != nil {
		res.Error = "failed to encode seat request"
		res.LatencyMS = s.now().Sub(start).Milliseconds()
		return res
	}

	seatReqID := fmt.Sprintf("%s-s%d", requestID(parentReq), seq)
	subCtx := context.WithValue(ctx, requestIDKey{}, seatReqID)
	subReq, err := http.NewRequestWithContext(subCtx, http.MethodPost, "/v1/chat/completions", bytes.NewReader(rawBody))
	if err != nil {
		res.Error = "failed to build seat request"
		res.LatencyMS = s.now().Sub(start).Milliseconds()
		return res
	}
	subReq.RemoteAddr = parentReq.RemoteAddr
	subReq.Header.Set("Content-Type", "application/json")
	if auth := parentReq.Header.Get("Authorization"); auth != "" {
		subReq.Header.Set("Authorization", auth)
	}
	subReq.Header.Set(swarmIDHeader, swarmID)
	subReq.Header.Set(seatIDHeader, agent.SeatID)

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
		return res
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
		return res
	}

	var chatResp struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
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
		return res
	}
	if len(chatResp.Choices) > 0 {
		res.Content = chatResp.Choices[0].Message.Content
	}
	if chatResp.Usage != nil {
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
		res.UsageComplete = true
	}
	res.Status = "succeeded"
	return res
}

func formatAttributedBlock(exec swarmSeatExecution) string {
	return fmt.Sprintf("[%s (%s)]:\n%s", exec.AgentName, exec.Role, strings.TrimSpace(exec.Content))
}

func buildSwarmRollup(execs []swarmSeatExecution) swarmRollupSummary {
	if len(execs) == 0 {
		return swarmRollupSummary{ReceiptIDs: []string{}}
	}
	var (
		promptSum     int64
		cachedSum     int64
		completionSum int64
		allComplete   = true
		receiptSeen   = make(map[string]struct{}, len(execs))
		receipts      = make([]string, 0, len(execs))
	)
	for _, e := range execs {
		if e.Status != "succeeded" || !e.UsageComplete {
			allComplete = false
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
	ratio := 0.0
	if promptSum > 0 {
		ratio = float64(cachedSum) / float64(promptSum)
	}
	return swarmRollupSummary{
		SeatExecutions:       len(execs),
		PromptTokens:         promptSum,
		UncachedPromptTokens: promptSum - cachedSum,
		CachedPromptTokens:   cachedSum,
		CompletionTokens:     completionSum,
		TotalTokens:          total,
		CompleteTotalTokens:  completeTotal,
		CacheHitRatio:        ratio,
		UsageComplete:        allComplete,
		ReceiptIDs:           receipts,
	}
}

func parseCouncilLaneOutput(exec swarmSeatExecution) swarmCouncilLaneVerdict {
	out := swarmCouncilLaneVerdict{
		SeatID:  exec.SeatID,
		Role:    exec.Role,
		Status:  exec.Status,
		Valid:   false,
		Verdict: "ERROR",
	}
	if exec.Status != "succeeded" {
		return out
	}
	lines := strings.Split(exec.Content, "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		line := strings.TrimSpace(lines[i])
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "{") {
			var obj struct {
				Verdict  string `json:"verdict"`
				Critical int    `json:"critical"`
				High     int    `json:"high"`
				Medium   int    `json:"medium"`
				Low      int    `json:"low"`
				Info     int    `json:"info"`
			}
			if json.Unmarshal([]byte(line), &obj) == nil {
				v := strings.ToUpper(strings.TrimSpace(obj.Verdict))
				if (v == "PASS" || v == "FAIL") && obj.Critical >= 0 && obj.High >= 0 && obj.Medium >= 0 && obj.Low >= 0 && obj.Info >= 0 {
					out.Valid = true
					out.Verdict = v
					out.Critical = obj.Critical
					out.High = obj.High
					out.Medium = obj.Medium
					out.Low = obj.Low
					out.Info = obj.Info
					return out
				}
			}
		}
		if m := councilVerdictLineRe.FindStringSubmatch(line); len(m) == 2 {
			out.Valid = true
			out.Verdict = strings.ToUpper(m[1])
			for _, sm := range councilSeverityRe.FindAllStringSubmatch(line, -1) {
				n, err := strconv.Atoi(sm[1])
				if err != nil || n < 0 {
					continue
				}
				switch strings.ToUpper(sm[2]) {
				case "CRITICAL":
					out.Critical = n
				case "HIGH":
					out.High = n
				case "MEDIUM":
					out.Medium = n
				case "LOW":
					out.Low = n
				case "INFO":
					out.Info = n
				}
			}
			return out
		}
	}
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
		totals["critical"] += lv.Critical
		totals["high"] += lv.High
		totals["medium"] += lv.Medium
		totals["low"] += lv.Low
		totals["info"] += lv.Info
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
	// 1. Try structured JSON {"agent": "..."} or {"agent_name": "..."} or {"seat_id": "..."}.
	for _, line := range strings.Split(trimmed, "\n") {
		l := strings.TrimSpace(line)
		if !strings.HasPrefix(l, "{") {
			continue
		}
		var obj struct {
			Agent     string `json:"agent"`
			AgentName string `json:"agent_name"`
			SeatID    string `json:"seat_id"`
		}
		if json.Unmarshal([]byte(l), &obj) == nil {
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
	// 2. Fallback: exact substring match on agent name or seat ID.
	lower := strings.ToLower(trimmed)
	for _, sp := range specialists {
		if strings.Contains(lower, strings.ToLower(sp.AgentName)) || strings.Contains(lower, strings.ToLower(sp.SeatID)) {
			return sp
		}
	}
	// 3. Deterministic fallback: first specialist.
	return specialists[0]
}

func (s *Server) runSwarmSpec(
	ctx context.Context,
	parentReq *http.Request,
	spec *normalizedSwarmSpec,
	seqCounter *atomic.Int64,
	sharedBudgetConsumed *atomic.Int64,
	sharedBudgetIncomplete *atomic.Bool,
) swarmCompletionResponse {
	resp := swarmCompletionResponse{
		SwarmID:   spec.SwarmID,
		SwarmType: spec.SwarmType,
		Status:    "completed",
		Seats:     make([]swarmSeatExecution, 0, len(spec.Agents)),
	}

	budgetExceeded := func() bool {
		if spec.MaxTotalTokens <= 0 {
			return false
		}
		if sharedBudgetIncomplete != nil && sharedBudgetIncomplete.Load() {
			return true
		}
		if sharedBudgetConsumed != nil && sharedBudgetConsumed.Load() >= spec.MaxTotalTokens {
			return true
		}
		return false
	}
	recordBudget := func(exec swarmSeatExecution) {
		if sharedBudgetConsumed != nil && exec.TotalTokens > 0 {
			sharedBudgetConsumed.Add(exec.TotalTokens)
		}
		if sharedBudgetIncomplete != nil && (exec.Status != "succeeded" || !exec.UsageComplete) {
			sharedBudgetIncomplete.Store(true)
		}
	}

	runParallel := func(agents []swarmAgentSpec, prompt string, stage int, loop int) []swarmSeatExecution {
		out := make([]swarmSeatExecution, len(agents))
		var wg sync.WaitGroup
		for i, ag := range agents {
			wg.Add(1)
			go func(idx int, agent swarmAgentSpec) {
				defer wg.Done()
				seq := seqCounter.Add(1)
				exec := s.executeSwarmSeat(ctx, parentReq, spec.SwarmID, agent, prompt, stage, loop, seq)
				recordBudget(exec)
				out[idx] = exec
			}(i, ag)
		}
		wg.Wait()
		return out
	}

	switch spec.SwarmType {
	case "SequentialWorkflow":
		current := spec.Task
		for loop := 1; loop <= spec.MaxLoops; loop++ {
			for stageIdx, agent := range spec.Agents {
				if budgetExceeded() {
					resp.BudgetReached = true
					resp.Status = "budget_exceeded"
					break
				}
				seq := seqCounter.Add(1)
				exec := s.executeSwarmSeat(ctx, parentReq, spec.SwarmID, agent, current, stageIdx, loop, seq)
				recordBudget(exec)
				resp.Seats = append(resp.Seats, exec)
				if exec.Status != "succeeded" {
					resp.Status = "partial"
					break
				}
				resp.Output = exec.Content
				current = fmt.Sprintf("Original task:\n%s\n\nPrevious step:\n%s", spec.Task, formatAttributedBlock(exec))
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
		if budgetExceeded() {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
			break
		}
		workerExecs := runParallel(workers, spec.Task, 0, 1)
		resp.Seats = append(resp.Seats, workerExecs...)
		blocks := make([]string, 0, len(workerExecs))
		for _, e := range workerExecs {
			if e.Status != "succeeded" {
				resp.Status = "partial"
			} else {
				blocks = append(blocks, formatAttributedBlock(e))
			}
		}
		if synth != nil && len(blocks) > 0 {
			if budgetExceeded() {
				resp.BudgetReached = true
				resp.Status = "budget_exceeded"
			} else {
				synthPrompt := fmt.Sprintf("Task:\n%s\n\nSeat outputs:\n%s", spec.Task, strings.Join(blocks, "\n\n---\n\n"))
				seq := seqCounter.Add(1)
				synthExec := s.executeSwarmSeat(ctx, parentReq, spec.SwarmID, *synth, synthPrompt, 1, 1, seq)
				recordBudget(synthExec)
				resp.Seats = append(resp.Seats, synthExec)
				if synthExec.Status == "succeeded" {
					resp.Output = synthExec.Content
				} else {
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
		if budgetExceeded() {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
			break
		}
		workerExecs := runParallel(workers, spec.Task, 0, 1)
		resp.Seats = append(resp.Seats, workerExecs...)
		blocks := make([]string, 0, len(workerExecs))
		for _, e := range workerExecs {
			if e.Status != "succeeded" {
				resp.Status = "partial"
			} else {
				blocks = append(blocks, formatAttributedBlock(e))
			}
		}
		if aggregator != nil && len(blocks) > 0 {
			if budgetExceeded() {
				resp.BudgetReached = true
				resp.Status = "budget_exceeded"
			} else {
				aggPrompt := fmt.Sprintf("Synthesize the strongest, most accurate final answer for the task below using the candidate expert responses.\n\nTask:\n%s\n\nCandidate responses:\n%s", spec.Task, strings.Join(blocks, "\n\n---\n\n"))
				seq := seqCounter.Add(1)
				aggExec := s.executeSwarmSeat(ctx, parentReq, spec.SwarmID, *aggregator, aggPrompt, 1, 1, seq)
				recordBudget(aggExec)
				resp.Seats = append(resp.Seats, aggExec)
				if aggExec.Status == "succeeded" {
					resp.Output = aggExec.Content
				} else {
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
				if budgetExceeded() {
					resp.BudgetReached = true
					resp.Status = "budget_exceeded"
					break
				}
				stageAgents := make([]swarmAgentSpec, 0, len(stageNames))
				for _, name := range stageNames {
					stageAgents = append(stageAgents, spec.AgentByName[name])
				}
				prompt := spec.Task
				if len(history) > 0 {
					prompt = fmt.Sprintf("Original task:\n%s\n\nUpstream stage outputs:\n%s", spec.Task, strings.Join(history, "\n\n---\n\n"))
				}
				stageExecs := runParallel(stageAgents, prompt, stageIdx, loop)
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
		if budgetExceeded() {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
			break
		}
		var rosterLines []string
		for _, sp := range specialists {
			desc := sp.Description
			if desc == "" {
				desc = sp.Role
			}
			rosterLines = append(rosterLines, fmt.Sprintf("- %s (seat_id=%s): %s", sp.AgentName, sp.SeatID, desc))
		}
		routerPrompt := fmt.Sprintf("Select the single best specialist for this task and reply with JSON {\"agent_name\": \"<name>\"}.\n\nSpecialists:\n%s\n\nTask:\n%s", strings.Join(rosterLines, "\n"), spec.Task)
		seq := seqCounter.Add(1)
		routerExec := s.executeSwarmSeat(ctx, parentReq, spec.SwarmID, routerAgent, routerPrompt, 0, 1, seq)
		recordBudget(routerExec)
		resp.Seats = append(resp.Seats, routerExec)
		if routerExec.Status != "succeeded" {
			resp.Status = "partial"
			break
		}
		chosen := selectRoutedSpecialist(routerExec.Content, specialists)
		resp.RoutedSeatID = chosen.SeatID
		if budgetExceeded() {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
			break
		}
		seq2 := seqCounter.Add(1)
		chosenExec := s.executeSwarmSeat(ctx, parentReq, spec.SwarmID, chosen, spec.Task, 1, 1, seq2)
		recordBudget(chosenExec)
		resp.Seats = append(resp.Seats, chosenExec)
		if chosenExec.Status == "succeeded" {
			resp.Output = chosenExec.Content
		} else {
			resp.Status = "partial"
		}

	case "CouncilAsAJudge":
		if budgetExceeded() {
			resp.BudgetReached = true
			resp.Status = "budget_exceeded"
			break
		}
		laneExecs := runParallel(spec.Agents, spec.Task, 0, 1)
		resp.Seats = append(resp.Seats, laneExecs...)
		council := aggregateSwarmCouncil(laneExecs, spec.Thresholds)
		resp.Council = council
		resp.Output = fmt.Sprintf("VERDICT: %s (%d CRITICAL, %d HIGH, %d MEDIUM, %d LOW, %d INFO)",
			council.Verdict, council.Totals["critical"], council.Totals["high"], council.Totals["medium"], council.Totals["low"], council.Totals["info"])
		for _, e := range laneExecs {
			if e.Status != "succeeded" {
				resp.Status = "partial"
				break
			}
		}
	}

	resp.Usage = buildSwarmRollup(resp.Seats)
	return resp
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
		"limits": map[string]int{
			"max_agents":            maxSwarmAgents,
			"max_loops":             maxSwarmLoops,
			"max_batch_tasks":       maxSwarmBatchTasks,
			"max_batch_concurrency": maxSwarmBatchConcurrency,
		},
	})
}

func (s *Server) handleSwarmCompletions(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	setNoStoreHeaders(w.Header())
	w.Header().Add("Vary", "Authorization")

	if s.cfg.KillSwitch.AllPublicAPI {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "public_api_paused", "Public API is temporarily paused while capacity catches up")
		return
	}
	if _, ok := s.requireBearer(w, r); !ok {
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
		req.SwarmID, req.SwarmType, req.Agents, req.MaxLoops, req.RearrangeFlow, req.MaxTotalTokens, req.Thresholds,
	)
	if errCode != "" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", errCode, errMsg)
		return
	}
	spec.Task = req.Task

	var seq atomic.Int64
	var consumed atomic.Int64
	var incomplete atomic.Bool
	result := s.runSwarmSpec(r.Context(), r, spec, &seq, &consumed, &incomplete)
	writeJSON(w, http.StatusOK, result)
}

func (s *Server) handleSwarmBatchCompletions(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	setNoStoreHeaders(w.Header())
	w.Header().Add("Vary", "Authorization")

	if s.cfg.KillSwitch.AllPublicAPI {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "public_api_paused", "Public API is temporarily paused while capacity catches up")
		return
	}
	if _, ok := s.requireBearer(w, r); !ok {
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
		req.SwarmID, req.SwarmType, req.Agents, req.MaxLoops, req.RearrangeFlow, req.MaxTotalTokens, req.Thresholds,
	)
	if errCode != "" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", errCode, errMsg)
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

	results := make([]swarmCompletionResponse, len(req.Tasks))
	var (
		seq        atomic.Int64
		consumed   atomic.Int64
		incomplete atomic.Bool
		sem        = make(chan struct{}, conc)
		wg         sync.WaitGroup
	)
	for i, task := range req.Tasks {
		wg.Add(1)
		sem <- struct{}{}
		go func(idx int, taskStr string) {
			defer wg.Done()
			defer func() { <-sem }()
			specCopy := *baseSpec
			specCopy.Task = taskStr
			results[idx] = s.runSwarmSpec(r.Context(), r, &specCopy, &seq, &consumed, &incomplete)
		}(i, task)
	}
	wg.Wait()

	allExecs := make([]swarmSeatExecution, 0, len(req.Tasks)*len(baseSpec.Agents))
	budgetReached := false
	status := "completed"
	for _, res := range results {
		allExecs = append(allExecs, res.Seats...)
		if res.BudgetReached {
			budgetReached = true
			status = "budget_exceeded"
		} else if res.Status != "completed" && status == "completed" {
			status = "partial"
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"swarm_id":       baseSpec.SwarmID,
		"swarm_type":     baseSpec.SwarmType,
		"status":         status,
		"budget_reached": budgetReached,
		"task_count":     len(req.Tasks),
		"results":        results,
		"usage":          buildSwarmRollup(allExecs),
	})
}
