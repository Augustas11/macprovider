package router

import (
	"bufio"
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"net"
	"net/http"
	"net/http/httptrace"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
	"github.com/augstar/macprovider-gateway/internal/settlement/journal"
	"github.com/augstar/macprovider-gateway/internal/storage"
)

const (
	routedBillingAdmitPath      = "/internal/routed-billing/admit"
	routedBillingClosePath      = "/internal/routed-billing/close"
	routedBillingTimeout        = 5 * time.Second
	routedCacheEpoch            = 12 * time.Hour
	routedMaxResponseBytes      = 8 << 20
	routedMaxStreamBytes        = 16 << 20
	routedMaxStreamBytesCeiling = 256 << 20
	routedMaxSSELineBytes       = 1 << 20
)

var (
	errRoutedUnsupportedMedia     = errors.New("routed messages do not support non-text content parts in Phase A")
	errRoutedDownstreamWrite      = errors.New("routed downstream write failed")
	errRoutedUpstreamErrorPayload = errors.New("routed upstream returned explicit error payload")
	errRoutedStreamByteCap        = errors.New("routed SSE response exceeded byte limit")
)

type routerBackendManager struct {
	cfg             config.RouterBackendConfig
	ordered         []config.RouterBackendModelConfig
	byKey           map[string]config.RouterBackendModelConfig
	client          *http.Client
	nonStreamClient *http.Client
	billingClient   *http.Client
	globalSem       chan struct{}
	modelSem        map[string]chan struct{}
	acctMu          sync.Mutex
	acctInFlight    map[string]int
	cacheSecret     []byte

	breakerMu sync.Mutex
	breakers  map[string]*routerBreakerState
}

type routerBreakerState struct {
	failures  int
	openUntil time.Time
}

func cloneTransportWithHeaderTimeout(d time.Duration) *http.Transport {
	var tr *http.Transport
	if baseTr, ok := http.DefaultTransport.(*http.Transport); ok && baseTr != nil {
		tr = baseTr.Clone()
	} else {
		tr = &http.Transport{}
	}
	tr.ResponseHeaderTimeout = d
	return tr
}

func newRouterBackendManager(cfg config.RouterBackendConfig, keyHashSecret string, nonStreamTimeout time.Duration) *routerBackendManager {
	if !cfg.Enabled {
		return nil
	}
	byKey := make(map[string]config.RouterBackendModelConfig, len(cfg.Models)*2)
	modelSem := make(map[string]chan struct{}, len(cfg.Models))
	perModelCap := max(cfg.PerModelConcurrency, 1)
	globalCap := max(cfg.MaxConcurrency, 1)
	for _, m := range cfg.Models {
		byKey[strings.ToLower(strings.TrimSpace(m.ID))] = m
		byKey[config.NormalizeModelKey(m.ID)] = m
		modelSem[m.ID] = make(chan struct{}, perModelCap)
	}
	secret := strings.TrimSpace(cfg.CacheKeySecret)
	if secret == "" {
		secret = keyHashSecret
	}
	noRedirect := func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}
	timeout := time.Duration(max(cfg.TimeoutSeconds, 1)) * time.Second
	nonStreamHeaderTimeout := timeout
	if nonStreamTimeout > nonStreamHeaderTimeout {
		nonStreamHeaderTimeout = nonStreamTimeout
	}
	// Ensure upCtx deadline deterministically fires before Transport.ResponseHeaderTimeout
	// on non-streaming requests so there is no timer race.
	nonStreamHeaderTimeout += 30 * time.Second
	return &routerBackendManager{
		cfg:             cfg,
		ordered:         append([]config.RouterBackendModelConfig(nil), cfg.Models...),
		byKey:           byKey,
		client:          &http.Client{Transport: cloneTransportWithHeaderTimeout(timeout), CheckRedirect: noRedirect},
		nonStreamClient: &http.Client{Transport: cloneTransportWithHeaderTimeout(nonStreamHeaderTimeout), CheckRedirect: noRedirect},
		billingClient:   &http.Client{Timeout: routedBillingTimeout, CheckRedirect: noRedirect},
		globalSem:       make(chan struct{}, globalCap),
		modelSem:        modelSem,
		acctInFlight:    make(map[string]int),
		cacheSecret:     []byte(secret),
		breakers:        make(map[string]*routerBreakerState),
	}
}

func (s *Server) trackRoutedHold(holdID string) func() {
	if strings.TrimSpace(holdID) == "" {
		return func() {}
	}
	s.routedMu.Lock()
	if s.routedInFlight == nil {
		s.routedInFlight = make(map[string]struct{})
	}
	s.routedInFlight[holdID] = struct{}{}
	s.routedMu.Unlock()
	var once sync.Once
	return func() {
		once.Do(func() {
			s.routedMu.Lock()
			delete(s.routedInFlight, holdID)
			s.routedMu.Unlock()
		})
	}
}

func (s *Server) isRoutedHoldInFlight(holdID string) bool {
	if strings.TrimSpace(holdID) == "" {
		return false
	}
	s.routedMu.Lock()
	defer s.routedMu.Unlock()
	_, ok := s.routedInFlight[holdID]
	return ok
}

func (m *routerBackendManager) matchModel(model string) (config.RouterBackendModelConfig, bool) {
	if m == nil {
		return config.RouterBackendModelConfig{}, false
	}
	if entry, ok := m.byKey[strings.ToLower(strings.TrimSpace(model))]; ok {
		return entry, true
	}
	if entry, ok := m.byKey[config.NormalizeModelKey(model)]; ok {
		return entry, true
	}
	return config.RouterBackendModelConfig{}, false
}

func (m *routerBackendManager) endpointFor(modelCfg config.RouterBackendModelConfig) (baseURL, apiKey string) {
	baseURL = strings.TrimSpace(modelCfg.BaseURL)
	if baseURL == "" {
		baseURL = strings.TrimSpace(m.cfg.BaseURL)
	}
	apiKey = strings.TrimSpace(modelCfg.APIKey)
	if apiKey == "" {
		apiKey = strings.TrimSpace(m.cfg.APIKey)
	}
	return strings.TrimRight(baseURL, "/"), apiKey
}

func (m *routerBackendManager) breakerState(endpoint string) *routerBreakerState {
	if m.breakers == nil {
		m.breakers = make(map[string]*routerBreakerState)
	}
	st, ok := m.breakers[endpoint]
	if !ok {
		st = &routerBreakerState{}
		m.breakers[endpoint] = st
	}
	return st
}

func (m *routerBackendManager) breakerOpen(endpoint string, now time.Time) bool {
	m.breakerMu.Lock()
	defer m.breakerMu.Unlock()
	st := m.breakers[endpoint]
	return st != nil && !st.openUntil.IsZero() && now.Before(st.openUntil)
}

func (m *routerBackendManager) recordSuccess(endpoint string) {
	m.breakerMu.Lock()
	if st := m.breakers[endpoint]; st != nil {
		st.failures = 0
		st.openUntil = time.Time{}
	}
	m.breakerMu.Unlock()
}

func (m *routerBackendManager) recordFailure(endpoint string, now time.Time) {
	threshold := max(m.cfg.BreakerFailureThreshold, 1)
	cooldown := time.Duration(max(m.cfg.BreakerCooldownSeconds, 1)) * time.Second
	m.breakerMu.Lock()
	st := m.breakerState(endpoint)
	st.failures++
	if st.failures >= threshold {
		st.openUntil = now.Add(cooldown)
	}
	m.breakerMu.Unlock()
}

func (m *routerBackendManager) acquireSlots(modelID, accountID string, accountLimit int) (func(), string, bool) {
	if accountID != "" && accountLimit > 0 {
		m.acctMu.Lock()
		if m.acctInFlight[accountID] >= accountLimit {
			m.acctMu.Unlock()
			return nil, "account_concurrency_exceeded", false
		}
		m.acctInFlight[accountID]++
		m.acctMu.Unlock()
	}
	releaseAcct := func() {
		if accountID == "" || accountLimit <= 0 {
			return
		}
		m.acctMu.Lock()
		if cur := m.acctInFlight[accountID]; cur <= 1 {
			delete(m.acctInFlight, accountID)
		} else {
			m.acctInFlight[accountID] = cur - 1
		}
		m.acctMu.Unlock()
	}

	select {
	case m.globalSem <- struct{}{}:
	default:
		releaseAcct()
		return nil, "routed_backend_busy", false
	}
	sem := m.modelSem[modelID]
	if sem == nil {
		var once sync.Once
		return func() {
			once.Do(func() {
				<-m.globalSem
				releaseAcct()
			})
		}, "", true
	}
	select {
	case sem <- struct{}{}:
		var once sync.Once
		return func() {
			once.Do(func() {
				<-sem
				<-m.globalSem
				releaseAcct()
			})
		}, "", true
	default:
		<-m.globalSem
		releaseAcct()
		return nil, "routed_backend_busy", false
	}
}

func (m *routerBackendManager) cacheKeyFor(cacheScope, upstreamModel string, now time.Time) string {
	bucket := now.UTC().Unix() / int64(routedCacheEpoch.Seconds())
	mac := hmac.New(sha256.New, m.cacheSecret)
	writeLenPrefixed(mac, "spec006-routed-cache-v1")
	var bbuf [8]byte
	binary.BigEndian.PutUint64(bbuf[:], uint64(bucket))
	mac.Write(bbuf[:])
	writeLenPrefixed(mac, cacheScope)
	writeLenPrefixed(mac, upstreamModel)
	sum := mac.Sum(nil)
	return "rk_" + hex.EncodeToString(sum[:16])
}

func writeLenPrefixed(mac interface{ Write([]byte) (int, error) }, s string) {
	var l [4]byte
	binary.BigEndian.PutUint32(l[:], uint32(len(s)))
	_, _ = mac.Write(l[:])
	_, _ = mac.Write([]byte(s))
}

func parseOptionalTokenInt(raw json.RawMessage) (int64, bool, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return 0, false, nil
	}
	var i int64
	if err := json.Unmarshal(trimmed, &i); err == nil {
		return i, true, nil
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.UseNumber()
	tok, err := dec.Token()
	if err != nil {
		return 0, false, errors.New("token limit must be an integer")
	}
	num, ok := tok.(json.Number)
	if !ok {
		return 0, false, errors.New("token limit must be an integer")
	}
	if _, trailing := dec.Token(); !errors.Is(trailing, io.EOF) {
		return 0, false, errors.New("token limit must be an integer")
	}
	f, err := strconv.ParseFloat(num.String(), 64)
	if err != nil || math.IsNaN(f) || math.IsInf(f, 0) || math.Trunc(f) != f ||
		f < float64(math.MinInt64) || f >= math.Ldexp(1, 63) {
		return 0, false, errors.New("token limit must be an integer")
	}
	return int64(f), true, nil
}

func hasNonEmptyHeaderValue(h http.Header, key string) bool {
	for _, v := range h.Values(key) {
		if strings.TrimSpace(v) != "" {
			return true
		}
	}
	return false
}

// mergeRouterBackendModels appends configured router-only models absent from
// coordinator discovery. Coordinator-served entries always take precedence.
func (s *Server) mergeRouterBackendModels(body map[string]any, poolID string, isDemo bool) {
	if s.routerBackend == nil || !s.cfg.RouterBackend.Enabled || poolID != "" || body == nil {
		return
	}
	data, ok := body["data"].([]any)
	if !ok {
		data = []any{}
	}
	seenNorm := make(map[string]struct{}, len(data))
	for _, item := range data {
		entry, ok := item.(map[string]any)
		if !ok {
			continue
		}
		if id, ok := entry["id"].(string); ok && id != "" {
			seenNorm[config.NormalizeModelKey(id)] = struct{}{}
		}
	}
	for _, m := range s.routerBackend.ordered {
		if _, exists := seenNorm[config.NormalizeModelKey(m.ID)]; exists {
			continue
		}
		ownedBy := strings.TrimSpace(m.OwnedBy)
		if ownedBy == "" {
			ownedBy = "macprovider"
		}
		maxOut := s.effectiveRouterMaxOutputTokens(m, isDemo)
		data = append(data, map[string]any{
			"id":                 m.ID,
			"object":             "model",
			"owned_by":           ownedBy,
			"routed":             true,
			"max_output_tokens":  maxOut,
			"context_length":     m.ContextWindow,
			"max_context_tokens": m.ContextWindow,
			"capabilities": map[string]any{
				"max_output_tokens":  maxOut,
				"context_length":     m.ContextWindow,
				"max_context_tokens": m.ContextWindow,
				"vision":             false,
				"reasoning":          m.Reasoning,
				"tools":              m.Tools,
				"response_format":    m.ResponseFormat,
			},
		})
	}
	body["data"] = data
}

func (s *Server) effectiveRouterMaxOutputTokens(m config.RouterBackendModelConfig, isDemo bool) int64 {
	var limit int64
	if explicit, ok := s.cfg.Limits.ExplicitModelMaxOutputTokens(m.ID); ok && explicit > 0 {
		limit = explicit
		if m.MaxOutputTokens > 0 && m.MaxOutputTokens < limit {
			limit = m.MaxOutputTokens
		}
	} else if m.MaxOutputTokens > 0 {
		limit = m.MaxOutputTokens
	} else {
		limit = s.cfg.Limits.MaxOutputTokensForModel(m.ID)
	}
	if isDemo && s.cfg.Limits.DemoMaxTokensPerRequest > 0 && s.cfg.Limits.DemoMaxTokensPerRequest < limit {
		limit = s.cfg.Limits.DemoMaxTokensPerRequest
	}
	return limit
}

func (s *Server) coordinatorServesModel(ctx context.Context, model string) (bool, error) {
	if strings.TrimSpace(model) == "" {
		return false, nil
	}
	cached, err := s.statusFromPoolz(ctx)
	if err != nil {
		return false, err
	}
	norm := config.NormalizeModelKey(model)
	lower := strings.ToLower(strings.TrimSpace(model))
	for _, m := range cached.Models {
		if strings.ToLower(strings.TrimSpace(m.ID)) == lower || config.NormalizeModelKey(m.ID) == norm {
			return m.Available || m.ProviderCount > 0, nil
		}
	}
	for id := range cached.ServingMaxContextTokens {
		if strings.ToLower(strings.TrimSpace(id)) == lower || config.NormalizeModelKey(id) == norm {
			return true, nil
		}
	}
	return false, nil
}

type routedBillingAdmitRequest struct {
	AccountID            string `json:"account_id"`
	RequestID            string `json:"request_id"`
	Model                string `json:"model"`
	Funding              string `json:"funding"`
	Day                  string `json:"day"`
	MaxPromptTokensBound int64  `json:"max_prompt_tokens_bound"`
	MaxOutputTokensBound int64  `json:"max_output_tokens_bound"`
}

type routedBillingAdmitResponse struct {
	HoldID              string `json:"hold_id"`
	AccountID           string `json:"account_id"`
	RequestID           string `json:"request_id"`
	Model               string `json:"model"`
	NormalizedModel     string `json:"normalized_model"`
	Funding             string `json:"funding"`
	Day                 string `json:"day"`
	BoundCredits        int64  `json:"bound_credits"`
	PromptRatePerMtok   int64  `json:"prompt_rate_per_mtok"`
	CompletionRateMtok  int64  `json:"completion_rate_per_mtok"`
	GlobalMultiplierPPM int64  `json:"global_multiplier_ppm"`
}

type routedBillingCloseRequest struct {
	HoldID           string `json:"hold_id"`
	PromptTokens     int64  `json:"prompt_tokens"`
	CompletionTokens int64  `json:"completion_tokens"`
	UseBound         bool   `json:"use_bound"`
	SettleReason     string `json:"settle_reason"`
}

type routedBillingHTTPError struct {
	Status  int
	Type    string
	Code    string
	Message string
}

func (e *routedBillingHTTPError) Error() string {
	return fmt.Sprintf("routed billing HTTP %d (%s): %s", e.Status, e.Code, e.Message)
}

func (s *Server) admitRoutedBilling(ctx context.Context, req routedBillingAdmitRequest) (routedBillingAdmitResponse, *routedBillingHTTPError) {
	var out routedBillingAdmitResponse
	err := s.callRoutedBillingJSON(ctx, routedBillingAdmitPath, req, &out)
	if err != nil {
		return routedBillingAdmitResponse{}, err
	}
	if strings.TrimSpace(out.HoldID) == "" {
		return routedBillingAdmitResponse{}, &routedBillingHTTPError{
			Status: http.StatusServiceUnavailable, Type: "server_error", Code: "routed_billing_unavailable",
			Message: "Coordinator routed billing returned incomplete admission response",
		}
	}
	return out, nil
}

func (s *Server) closeRoutedBilling(ctx context.Context, req routedBillingCloseRequest) *routedBillingHTTPError {
	return s.callRoutedBillingJSON(ctx, routedBillingClosePath, req, nil)
}

func (s *Server) callRoutedBillingJSON(ctx context.Context, path string, payload any, out any) *routedBillingHTTPError {
	base := strings.TrimRight(s.coordinatorBuyerURL(), "/")
	if base == "" {
		return &routedBillingHTTPError{
			Status: http.StatusServiceUnavailable, Type: "server_error", Code: "routed_billing_unavailable",
			Message: "Coordinator routed billing unavailable",
		}
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return &routedBillingHTTPError{
			Status: http.StatusInternalServerError, Type: "server_error", Code: "internal_error",
			Message: "Could not encode routed billing request",
		}
	}
	reqCtx, cancel := context.WithTimeout(ctx, routedBillingTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, strings.TrimRight(s.coordinatorBuyerURL(), "/")+path, bytes.NewReader(raw))
	if err != nil {
		return &routedBillingHTTPError{
			Status: http.StatusServiceUnavailable, Type: "server_error", Code: "routed_billing_unavailable",
			Message: "Coordinator routed billing unavailable",
		}
	}
	req.Header.Set("Authorization", "Bearer "+s.cfg.Coordinator.UpstreamCoordinatorBearer())
	req.Header.Set("Content-Type", "application/json")
	client := http.DefaultClient
	if s.routerBackend != nil && s.routerBackend.billingClient != nil {
		client = s.routerBackend.billingClient
	} else {
		client = &http.Client{
			Timeout: routedBillingTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
	}
	resp, err := client.Do(req)
	if err != nil {
		return &routedBillingHTTPError{
			Status: http.StatusServiceUnavailable, Type: "server_error", Code: "routed_billing_unavailable",
			Message: "Coordinator routed billing unavailable",
		}
	}
	defer resp.Body.Close()
	respBody, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		if out != nil {
			if err := json.Unmarshal(respBody, out); err != nil {
				return &routedBillingHTTPError{
					Status: http.StatusServiceUnavailable, Type: "server_error", Code: "routed_billing_unavailable",
					Message: "Coordinator routed billing response invalid",
				}
			}
		}
		return nil
	}
	if resp.StatusCode == http.StatusNotFound && path == routedBillingAdmitPath {
		return &routedBillingHTTPError{
			Status: http.StatusServiceUnavailable, Type: "server_error", Code: "routed_billing_unavailable",
			Message: "Coordinator routed billing endpoint unavailable",
		}
	}
	if resp.StatusCode >= 500 {
		return &routedBillingHTTPError{
			Status: http.StatusServiceUnavailable, Type: "server_error", Code: "routed_billing_unavailable",
			Message: "Coordinator routed billing unavailable",
		}
	}
	var env struct {
		Error struct {
			Type    string `json:"type"`
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	_ = json.Unmarshal(respBody, &env)
	switch env.Error.Code {
	case "routed_model_unpriced":
		return &routedBillingHTTPError{Status: http.StatusBadRequest, Type: "invalid_request_error", Code: "routed_model_unpriced", Message: "Routed model has no active pricing"}
	case "insufficient_balance":
		return &routedBillingHTTPError{Status: http.StatusPaymentRequired, Type: "insufficient_balance", Code: "insufficient_balance", Message: "Insufficient prepaid balance for routed request"}
	case "allowance_exhausted":
		return &routedBillingHTTPError{Status: http.StatusTooManyRequests, Type: "insufficient_quota", Code: "allowance_exhausted", Message: "Daily stake allowance exhausted for routed request"}
	case "routed_model_billing_unsupported":
		return &routedBillingHTTPError{Status: http.StatusForbidden, Type: "permission_error", Code: "routed_model_billing_unsupported", Message: "Account billing mode is unsupported on routed models"}
	case "routed_hold_conflict":
		return &routedBillingHTTPError{Status: http.StatusConflict, Type: "invalid_request_error", Code: "duplicate_request_id", Message: "Request ID has already been used"}
	case "routed_hold_not_found":
		return &routedBillingHTTPError{Status: http.StatusNotFound, Type: "invalid_request_error", Code: "routed_hold_not_found", Message: "Routed hold not found"}
	default:
		if path == routedBillingAdmitPath {
			return &routedBillingHTTPError{
				Status: http.StatusServiceUnavailable, Type: "server_error", Code: "routed_billing_unavailable",
				Message: "Coordinator routed billing rejected admission",
			}
		}
		return &routedBillingHTTPError{
			Status: resp.StatusCode, Type: env.Error.Type, Code: env.Error.Code, Message: env.Error.Message,
		}
	}
}

// buildRoutedRequestPayload rebuilds the outbound upstream request body from a
// strict field and message allowlist, setting store=false, stripping user, and
// deriving an opaque rotating prompt_cache_key.
func buildRoutedRequestPayload(
	rawBody []byte,
	chat chatRequest,
	modelCfg config.RouterBackendModelConfig,
	maxCompletionTokens int64,
	cacheKey string,
) ([]byte, error) {
	var rawMap map[string]json.RawMessage
	if err := json.Unmarshal(rawBody, &rawMap); err != nil {
		return nil, err
	}
	msgs, err := rebuildAllowlistedMessages(rawMap["messages"])
	if err != nil {
		return nil, err
	}
	out := map[string]any{
		"model":                 modelCfg.UpstreamID,
		"messages":              msgs,
		"max_completion_tokens": maxCompletionTokens,
		"store":                 false,
		"prompt_cache_key":      cacheKey,
	}
	if chat.Stream {
		out["stream"] = true
		out["stream_options"] = map[string]any{"include_usage": true}
	} else if _, ok := rawMap["stream"]; ok {
		out["stream"] = false
	}
	for _, key := range []string{
		"temperature", "top_p", "stop", "presence_penalty",
		"frequency_penalty", "seed", "response_format", "tools", "tool_choice",
	} {
		if val, ok := rawMap[key]; ok && !bytes.Equal(bytes.TrimSpace(val), []byte("null")) {
			var decoded any
			if err := json.Unmarshal(val, &decoded); err != nil {
				return nil, fmt.Errorf("invalid %s", key)
			}
			out[key] = decoded
		}
	}
	return json.Marshal(out)
}

func rebuildAllowlistedMessages(raw json.RawMessage) ([]map[string]any, error) {
	var msgs []map[string]json.RawMessage
	if err := json.Unmarshal(raw, &msgs); err != nil || len(msgs) == 0 {
		return nil, errors.New("messages must be a non-empty array")
	}
	out := make([]map[string]any, 0, len(msgs))
	for _, msg := range msgs {
		clean := make(map[string]any, 4)
		for _, k := range []string{"role", "content", "name", "tool_calls", "tool_call_id", "reasoning_content"} {
			val, ok := msg[k]
			if !ok {
				continue
			}
			switch k {
			case "content":
				contentVal, err := rebuildAllowlistedMessageContent(val)
				if err != nil {
					return nil, err
				}
				clean[k] = contentVal
			case "tool_calls":
				if bytes.Equal(bytes.TrimSpace(val), []byte("null")) {
					continue
				}
				tc, err := rebuildAllowlistedToolCalls(val)
				if err != nil {
					return nil, err
				}
				clean[k] = tc
			default:
				var decoded any
				if err := json.Unmarshal(val, &decoded); err != nil {
					return nil, fmt.Errorf("invalid message.%s", k)
				}
				clean[k] = decoded
			}
		}
		if _, hasRole := clean["role"]; !hasRole {
			return nil, errors.New("message.role is required")
		}
		out = append(out, clean)
	}
	return out, nil
}

func rebuildAllowlistedMessageContent(raw json.RawMessage) (any, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil, nil
	}
	if trimmed[0] == '"' {
		var s string
		if err := json.Unmarshal(trimmed, &s); err != nil {
			return nil, errors.New("invalid message.content")
		}
		return s, nil
	}
	if trimmed[0] != '[' {
		return nil, errors.New("invalid message.content")
	}
	var parts []map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &parts); err != nil {
		return nil, errors.New("invalid message.content")
	}
	cleanParts := make([]map[string]any, 0, len(parts))
	for _, part := range parts {
		var partType string
		if typeRaw, ok := part["type"]; !ok || json.Unmarshal(typeRaw, &partType) != nil {
			return nil, errRoutedUnsupportedMedia
		}
		if partType != "text" {
			return nil, errRoutedUnsupportedMedia
		}
		var textVal string
		if textRaw, ok := part["text"]; !ok || json.Unmarshal(textRaw, &textVal) != nil {
			return nil, errors.New("invalid text content part")
		}
		cleanParts = append(cleanParts, map[string]any{
			"type": "text",
			"text": textVal,
		})
	}
	return cleanParts, nil
}

func rebuildAllowlistedToolCalls(raw json.RawMessage) ([]map[string]any, error) {
	var calls []map[string]json.RawMessage
	if err := json.Unmarshal(raw, &calls); err != nil {
		return nil, errors.New("invalid tool_calls")
	}
	out := make([]map[string]any, 0, len(calls))
	for _, tc := range calls {
		clean := make(map[string]any, 4)
		copyNumberJSON(tc, clean, "index")
		copyStringOrNullJSON(tc, clean, "id", "type")
		if fnRaw, ok := tc["function"]; ok && !bytes.Equal(bytes.TrimSpace(fnRaw), []byte("null")) {
			var fn map[string]json.RawMessage
			if err := json.Unmarshal(fnRaw, &fn); err != nil {
				return nil, errors.New("invalid tool_call.function")
			}
			cleanFn := make(map[string]any, 2)
			copyStringOrNullJSON(fn, cleanFn, "name", "arguments")
			clean["function"] = cleanFn
		}
		out = append(out, clean)
	}
	return out, nil
}

type uncommittedSpilloverClaimDeleter interface {
	DeleteUncommittedSpilloverClaim(ctx context.Context, accountID, requestID string, createdAt time.Time) error
}

func deterministicRoutedIdempotencyRequestID(accountID, idempotencyKey string) string {
	sum := sha256.Sum256([]byte("routed-idem-v1:" + accountID + "\x00" + idempotencyKey))
	sum[6] = (sum[6] & 0x0f) | 0x50
	sum[8] = (sum[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", sum[0:4], sum[4:6], sum[6:8], sum[8:10], sum[10:16])
}

func (s *Server) isRoutedSpilloverEligible(
	r *http.Request,
	authn authResult,
	subject usageSubject,
	requestedPrivacy, poolID, engineClass string,
	chat chatRequest,
) (config.RouterBackendModelConfig, bool) {
	if s.routerBackend == nil || r.Context().Err() != nil {
		return config.RouterBackendModelConfig{}, false
	}
	modelCfg, ok := s.routerBackend.matchModel(chat.Model)
	if !ok || !modelCfg.AllowSpillover {
		return config.RouterBackendModelConfig{}, false
	}
	if authn.Demo || authn.WalletSession != nil || s.isWholesaleAccount(subject.AccountID) {
		return config.RouterBackendModelConfig{}, false
	}
	if requestedPrivacy != privacyModePool || poolID != "" || engineClass != "" {
		return config.RouterBackendModelConfig{}, false
	}
	if strings.TrimSpace(r.Header.Get("Idempotency-Key")) != "" {
		return config.RouterBackendModelConfig{}, false
	}
	if responsesAdapterFromContext(r.Context()) != nil ||
		anthropicMessagesAdapterFromContext(r.Context()) != nil ||
		strings.TrimSpace(r.Header.Get(swarmIDHeader)) != "" ||
		isHostedSwarmSeat(r.Context()) {
		return config.RouterBackendModelConfig{}, false
	}
	if hasNonEmptyHeaderValue(r.Header, poolSelectHeader) ||
		hasNonEmptyHeaderValue(r.Header, engineSelectHeader) ||
		hasNonEmptyHeaderValue(r.Header, "X-MacProvider-Engine") {
		return config.RouterBackendModelConfig{}, false
	}
	return modelCfg, true
}

func clearSpilloverHeaders(h http.Header) {
	h.Del("X-RateLimit-Limit")
	h.Del("X-RateLimit-Remaining")
	h.Del("X-RateLimit-Reset")
	h.Del(privacyModeHeader)
	h.Del(privacyModeDisclosureHeader)
}

func (s *Server) tryRoutedSpilloverChat(
	w http.ResponseWriter,
	r *http.Request,
	modelCfg config.RouterBackendModelConfig,
	subject usageSubject,
	rawBody []byte,
	chat chatRequest,
	demand *demandTelemetryState,
	claimLocalReservation bool,
	onCommit func(),
) bool {
	if !modelCfg.AllowSpillover {
		return false
	}
	return s.dispatchRoutedChat(w, r, modelCfg, subject, rawBody, chat, demand, true, claimLocalReservation, onCommit)
}

func (s *Server) handleRoutedChat(
	w http.ResponseWriter,
	r *http.Request,
	authn authResult,
	subject usageSubject,
	requestedPrivacy string,
	rawBody []byte,
	chat chatRequest,
	demand *demandTelemetryState,
) {
	modelCfg, _ := s.routerBackend.matchModel(chat.Model)
	demand.setRoutedPath("routed")

	// Fail-closed account and surface gates for router-only requests.
	if authn.Demo {
		demand.markGatewayFailure(http.StatusForbidden, "routed_model_demo_forbidden")
		writeError(w, http.StatusForbidden, "permission_error", "routed_model_demo_forbidden", "Demo callers cannot access routed models")
		return
	}
	if authn.WalletSession != nil {
		demand.markGatewayFailure(http.StatusForbidden, "routed_model_wallet_session_forbidden")
		writeError(w, http.StatusForbidden, "permission_error", "routed_model_wallet_session_forbidden", "Wallet sessions cannot access routed models")
		return
	}
	if requestedPrivacy != privacyModePool {
		demand.markGatewayFailure(http.StatusBadRequest, privacyModeUnsatisfied)
		writeError(w, http.StatusBadRequest, "invalid_request_error", privacyModeUnsatisfied, "Routed models do not support privacy-class mode")
		return
	}
	if responsesAdapterFromContext(r.Context()) != nil ||
		anthropicMessagesAdapterFromContext(r.Context()) != nil ||
		strings.TrimSpace(r.Header.Get(swarmIDHeader)) != "" ||
		isHostedSwarmSeat(r.Context()) {
		demand.markGatewayFailure(http.StatusBadRequest, "routed_model_endpoint_unsupported")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "routed_model_endpoint_unsupported", "Routed models require POST /v1/chat/completions")
		return
	}
	if hasNonEmptyHeaderValue(r.Header, poolSelectHeader) ||
		hasNonEmptyHeaderValue(r.Header, engineSelectHeader) ||
		hasNonEmptyHeaderValue(r.Header, "X-MacProvider-Engine") {
		demand.markGatewayFailure(http.StatusForbidden, "routed_model_billing_unsupported")
		writeError(w, http.StatusForbidden, "permission_error", "routed_model_billing_unsupported", "Trusted pool and engine selectors are unsupported on routed models")
		return
	}
	if s.isWholesaleAccount(subject.AccountID) {
		demand.markGatewayFailure(http.StatusForbidden, "routed_model_billing_unsupported")
		writeError(w, http.StatusForbidden, "permission_error", "routed_model_billing_unsupported", "Wholesale accounts are unsupported on routed models in Phase A")
		return
	}
	if idemKey := strings.TrimSpace(r.Header.Get("Idempotency-Key")); idemKey != "" &&
		requestIDClass(r) == retry503RequestIDClassGatewayGenerated {
		routedReqID := deterministicRoutedIdempotencyRequestID(subject.AccountID, idemKey)
		r = r.WithContext(context.WithValue(r.Context(), requestIDKey{}, routedReqID))
		w.Header().Set("X-Request-ID", routedReqID)
	}

	s.dispatchRoutedChat(w, r, modelCfg, subject, rawBody, chat, demand, false, true, nil)
}

func (s *Server) dispatchRoutedChat(
	w http.ResponseWriter,
	r *http.Request,
	modelCfg config.RouterBackendModelConfig,
	subject usageSubject,
	rawBody []byte,
	chat chatRequest,
	demand *demandTelemetryState,
	spillover bool,
	claimLocalReservation bool,
	onCommit func(),
) bool {
	reqID := requestID(r)
	gatewayRespID := "chatcmpl-" + reqID

	if chat.MaxTokens != nil && *chat.MaxTokens <= 0 {
		if spillover {
			return false
		}
		demand.markGatewayFailure(http.StatusBadRequest, "max_tokens_exceeded")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "max_tokens_exceeded", "max_tokens must be at least 1")
		return true
	}
	effectiveMaxTokens := s.effectiveRouterMaxOutputTokens(modelCfg, false)
	if chat.MaxTokens != nil && *chat.MaxTokens < effectiveMaxTokens {
		effectiveMaxTokens = *chat.MaxTokens
	}
	if mct, present, err := parseOptionalTokenInt(chat.MaxCompletionTokens); err != nil {
		if spillover {
			return false
		}
		demand.markGatewayFailure(http.StatusBadRequest, "invalid_request")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request", "max_completion_tokens must be an integer")
		return true
	} else if present {
		if mct <= 0 {
			if spillover {
				return false
			}
			demand.markGatewayFailure(http.StatusBadRequest, "max_tokens_exceeded")
			writeError(w, http.StatusBadRequest, "invalid_request_error", "max_tokens_exceeded", "max_completion_tokens must be at least 1")
			return true
		}
		if mct < effectiveMaxTokens {
			effectiveMaxTokens = mct
		}
	}
	promptBound := max(promptCapTokens(rawBody), estimatePromptTokens(rawBody))
	if !spillover {
		demand.setRequest(chat, "", "", effectiveMaxTokens)
		demand.setAttemptedTokens(promptBound, effectiveMaxTokens)
	}

	now := s.now().UTC()
	cacheKey := s.routerBackend.cacheKeyFor(subject.CacheScope, modelCfg.UpstreamID, now)
	upstreamBody, err := buildRoutedRequestPayload(rawBody, chat, modelCfg, effectiveMaxTokens, cacheKey)
	if err != nil {
		if spillover {
			return false
		}
		if errors.Is(err, errRoutedUnsupportedMedia) {
			demand.markGatewayFailure(http.StatusBadRequest, "unsupported_media")
			writeError(w, http.StatusBadRequest, "invalid_request_error", "unsupported_media", err.Error())
			return true
		}
		demand.markGatewayFailure(http.StatusBadRequest, "invalid_request")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request", err.Error())
		return true
	}

	endpoint, apiKey := s.routerBackend.endpointFor(modelCfg)
	if s.routerBackend.breakerOpen(endpoint, now) {
		if spillover {
			return false
		}
		demand.markGatewayFailure(http.StatusServiceUnavailable, "routed_backend_unavailable")
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "routed_backend_unavailable", "Routed backend temporarily unavailable")
		return true
	}

	release, slotCode, acquired := s.routerBackend.acquireSlots(modelCfg.ID, subject.AccountID, s.concurrencyLimitForAccount(subject.AccountID))
	if !acquired {
		if spillover {
			return false
		}
		msg := "Routed backend concurrency limit reached"
		if slotCode == "account_concurrency_exceeded" {
			msg = "Account concurrency limit exceeded"
		}
		demand.markGatewayFailure(http.StatusTooManyRequests, slotCode)
		writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", slotCode, msg)
		return true
	}
	defer release()

	if r.Context().Err() != nil {
		if spillover {
			return false
		}
		demand.markTerminalOutcome(0, 0, "client_disconnect", true)
		return true
	}

	var claimAt time.Time
	releaseUncommittedClaim := func() {
		if !claimLocalReservation {
			return
		}
		if deleter, ok := s.store.(uncommittedSpilloverClaimDeleter); ok {
			if err := deleter.DeleteUncommittedSpilloverClaim(context.Background(), subject.AccountID, reqID, claimAt); err != nil {
				slog.Warn("failed to delete uncommitted spillover claim",
					"account_id", subject.AccountID, "request_id", reqID, "error", err)
			}
			return
		}
		_ = s.store.RefundReservation(context.Background(), subject.AccountID, reqID, s.now().Unix())
	}
	if claimLocalReservation {
		claimAt = now
		maxAge := time.Duration(max(s.cfg.Quotas.ReservationMaxAgeHours, 1)) * time.Hour
		_, claimErr := s.store.ReserveQuota(r.Context(), storage.ReservationRequest{
			AccountID:       subject.AccountID,
			RequestID:       reqID,
			WindowDate:      now.Format("2006-01-02"),
			RequestedTokens: 0,
			AllowanceOnly:   true,
			CreatedAt:       claimAt,
			ExpiresAt:       claimAt.Add(maxAge),
		})
		if errors.Is(claimErr, storage.ErrReservationExists) {
			demand.markGatewayFailure(http.StatusConflict, "duplicate_request_id")
			writeError(w, http.StatusConflict, "invalid_request_error", "duplicate_request_id", "Request ID already has an active quota reservation")
			return true
		}
		if claimErr != nil {
			if spillover {
				return false
			}
			demand.markGatewayFailure(http.StatusServiceUnavailable, "quota_reservation_failed")
			writeError(w, http.StatusServiceUnavailable, "service_unavailable", "quota_reservation_failed", "Could not reserve request identity")
			return true
		}
	}

	admitCtx, admitCancel := context.WithTimeout(context.Background(), routedBillingTimeout)
	admitResp, admitErr := s.admitRoutedBilling(admitCtx, routedBillingAdmitRequest{
		AccountID:            subject.AccountID,
		RequestID:            reqID,
		Model:                modelCfg.ID,
		Funding:              "auto",
		Day:                  now.Format("2006-01-02"),
		MaxPromptTokensBound: promptBound,
		MaxOutputTokensBound: effectiveMaxTokens,
	})
	admitCancel()
	if admitErr != nil {
		if admitErr.Status == http.StatusConflict {
			if claimLocalReservation {
				if err := s.store.RefundReservation(context.Background(), subject.AccountID, reqID, s.now().Unix()); err != nil {
					slog.Warn("failed to finalize local conflict claim after routed_hold_conflict",
						"account_id", subject.AccountID, "request_id", reqID, "error", err)
				}
			}
			if onCommit != nil {
				onCommit()
			}
			demand.markGatewayFailure(admitErr.Status, admitErr.Code)
			writeError(w, admitErr.Status, admitErr.Type, admitErr.Code, admitErr.Message)
			return true
		}
		releaseUncommittedClaim()
		if spillover {
			return false
		}
		demand.markGatewayFailure(admitErr.Status, admitErr.Code)
		writeError(w, admitErr.Status, admitErr.Type, admitErr.Code, admitErr.Message)
		return true
	}
	if claimLocalReservation {
		if err := s.store.RefundReservation(context.Background(), subject.AccountID, reqID, s.now().Unix()); err != nil {
			slog.Warn("failed to close local request-id dedupe claim on routed commit",
				"account_id", subject.AccountID, "request_id", reqID, "error", err)
		}
	}
	if onCommit != nil {
		onCommit()
	}
	if spillover {
		demand.resetForRoutedSpillover()
		demand.setRequest(chat, "", "", effectiveMaxTokens)
		demand.setAttemptedTokens(promptBound, effectiveMaxTokens)
	}
	untrack := s.trackRoutedHold(admitResp.HoldID)
	defer untrack()

	closeHold := func(promptTok, compTok int64, useBound bool, reason string) {
		reqBody := routedBillingCloseRequest{
			HoldID:           admitResp.HoldID,
			PromptTokens:     promptTok,
			CompletionTokens: compTok,
			UseBound:         useBound,
			SettleReason:     reason,
		}
		var cErr *routedBillingHTTPError
		for attempt, delay := range []time.Duration{0, 150 * time.Millisecond, 400 * time.Millisecond} {
			if attempt > 0 {
				time.Sleep(delay)
			}
			cErr = s.closeRoutedBilling(context.Background(), reqBody)
			if cErr == nil || cErr.Status == http.StatusNotFound || cErr.Status == http.StatusConflict {
				s.sealSettlementEffect(journal.Key{
					AccountID: subject.AccountID,
					RequestID: reqID,
					Effect:    journal.EffectRoutedDispatch,
				}, journal.SealSettled)
				return
			}
			if cErr.Status >= 400 && cErr.Status < 500 {
				break
			}
		}
		closeRec := journal.Record{
			Version:            journal.RecordVersion,
			Kind:               journal.KindEffect,
			AccountID:          subject.AccountID,
			RequestID:          reqID,
			Effect:             journal.EffectRoutedClose,
			WrittenAtUnixMS:    s.now().UTC().UnixMilli(),
			RoutedHoldID:       admitResp.HoldID,
			PromptTokens:       promptTok,
			CompletionTokens:   compTok,
			RoutedUseBound:     useBound,
			RoutedSettleReason: reason,
			RoutedModel:        modelCfg.ID,
			RoutedFunding:      admitResp.Funding,
			RoutedDay:          admitResp.Day,
		}
		if wErr := s.journal.WriteEffect(closeRec); wErr == nil {
			s.sealSettlementEffect(journal.Key{
				AccountID: subject.AccountID,
				RequestID: reqID,
				Effect:    journal.EffectRoutedDispatch,
			}, journal.SealSettled)
			slog.Warn("routed hold inline close failed; persisted measured EffectRoutedClose for recovery",
				"account_id", subject.AccountID, "request_id", reqID, "hold_id", admitResp.HoldID, "error", cErr)
		} else {
			slog.Warn("routed hold close and EffectRoutedClose journal write failed; journal recovery will close at bound",
				"account_id", subject.AccountID, "request_id", reqID, "hold_id", admitResp.HoldID, "error", cErr, "journal_error", wErr)
		}
	}

	if r.Context().Err() != nil {
		closeHold(0, 0, false, "client_disconnect_pre_dispatch")
		demand.markTerminalOutcome(0, 0, "client_disconnect", true)
		return true
	}

	journalRec := journal.Record{
		Version:            journal.RecordVersion,
		Kind:               journal.KindEffect,
		AccountID:          subject.AccountID,
		RequestID:          reqID,
		Effect:             journal.EffectRoutedDispatch,
		WrittenAtUnixMS:    now.UnixMilli(),
		RoutedHoldID:       admitResp.HoldID,
		RoutedBoundCredits: admitResp.BoundCredits,
		RoutedModel:        modelCfg.ID,
		RoutedFunding:      admitResp.Funding,
		RoutedDay:          admitResp.Day,
	}
	if err := s.journal.WriteEffect(journalRec); err != nil {
		slog.Error("routed dispatch journal write failed; closing hold before dispatch",
			"account_id", subject.AccountID, "request_id", reqID, "hold_id", admitResp.HoldID, "error", err)
		for attempt := 0; attempt < 2; attempt++ {
			if cErr := s.closeRoutedBilling(context.Background(), routedBillingCloseRequest{
				HoldID:       admitResp.HoldID,
				SettleReason: "journal_write_failed",
			}); cErr == nil || cErr.Status == http.StatusNotFound || cErr.Status == http.StatusConflict {
				break
			}
		}
		demand.markGatewayFailure(http.StatusServiceUnavailable, "routed_billing_unavailable")
		writeError(w, http.StatusServiceUnavailable, "server_error", "routed_billing_unavailable", "Settlement journal unavailable")
		return true
	}

	timeout := time.Duration(max(s.routerBackend.cfg.TimeoutSeconds, 1)) * time.Second
	upBudget := timeout
	httpClient := s.routerBackend.nonStreamClient
	if chat.Stream {
		httpClient = s.routerBackend.client
		if ceiling := s.effectiveStreamCeiling(effectiveMaxTokens, promptBound, chat.hasStructuredOutput()); ceiling > upBudget {
			upBudget = ceiling
		}
	} else if nonStream := s.cfg.NonStreamRequestTimeout(); nonStream > upBudget {
		upBudget = nonStream
	}
	if httpClient == nil {
		httpClient = s.routerBackend.client
	}
	upCtx, upCancel := context.WithTimeout(r.Context(), upBudget)
	defer upCancel()

	var wroteRequest atomic.Bool
	trace := &httptrace.ClientTrace{
		WroteRequest: func(info httptrace.WroteRequestInfo) {
			if info.Err == nil {
				wroteRequest.Store(true)
			}
		},
	}
	upURL := endpoint + "/v1/chat/completions"
	upReq, err := http.NewRequestWithContext(httptrace.WithClientTrace(upCtx, trace), http.MethodPost, upURL, bytes.NewReader(upstreamBody))
	if err != nil {
		closeHold(0, 0, false, "request_build_failed")
		demand.markGatewayFailure(http.StatusServiceUnavailable, "routed_backend_unavailable")
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "routed_backend_unavailable", "Routed backend unavailable")
		return true
	}
	// Only send Authorization, Content-Type, Accept upstream.
	upReq.Header.Set("Authorization", "Bearer "+apiKey)
	upReq.Header.Set("Content-Type", "application/json")
	if chat.Stream {
		upReq.Header.Set("Accept", "text/event-stream")
	} else {
		upReq.Header.Set("Accept", "application/json")
	}

	resp, err := httpClient.Do(upReq)
	if err != nil {
		reqSent := wroteRequest.Load()
		if r.Context().Err() != nil {
			if reqSent {
				closeHold(0, 0, true, "client_disconnect_after_dispatch")
			} else {
				closeHold(0, 0, false, "client_disconnect_pre_response")
			}
			demand.markTerminalOutcome(0, 0, "client_disconnect", true)
			return true
		}
		if errors.Is(upCtx.Err(), context.DeadlineExceeded) || isTimeoutError(err) {
			// Do not strike the upstream circuit breaker on post-dispatch non-streaming
			// generation deadlines (a slow/large max_tokens generation is buyer-shaped
			// and must not let one account trip the breaker for all buyers at 0 cost).
			// Stream header timeouts, dial/TLS timeouts (!reqSent), and 5xx still strike.
			if chat.Stream || !reqSent || !errors.Is(upCtx.Err(), context.DeadlineExceeded) {
				s.routerBackend.recordFailure(endpoint, s.now().UTC())
			}
			closeHold(0, 0, false, "upstream_header_timeout")
			demand.markGatewayFailure(http.StatusGatewayTimeout, "routed_backend_unavailable")
			writeError(w, http.StatusGatewayTimeout, "api_error", "routed_backend_unavailable", "Routed backend request timed out")
			return true
		}
		s.routerBackend.recordFailure(endpoint, s.now().UTC())
		closeHold(0, 0, false, "upstream_transport_error")
		demand.markGatewayFailure(http.StatusBadGateway, "routed_backend_unavailable")
		writeError(w, http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend request failed")
		return true
	}
	defer resp.Body.Close()

	if resp.StatusCode >= 500 ||
		resp.StatusCode == http.StatusTooManyRequests ||
		resp.StatusCode == http.StatusUnauthorized ||
		resp.StatusCode == http.StatusPaymentRequired ||
		resp.StatusCode == http.StatusForbidden ||
		(resp.StatusCode >= 300 && resp.StatusCode < 400) {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
		s.routerBackend.recordFailure(endpoint, s.now().UTC())
		closeHold(0, 0, false, "upstream_error")
		demand.markGatewayFailure(http.StatusBadGateway, "routed_backend_unavailable")
		writeError(w, http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend temporarily unavailable")
		return true
	}
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
		closeHold(0, 0, false, "upstream_rejected")
		status, errType, errCode, msg := scrubRoutedUpstreamError(resp.StatusCode)
		demand.markGatewayFailure(status, errCode)
		writeError(w, status, errType, errCode, msg)
		return true
	}

	if !chat.Stream {
		respBytes, err := io.ReadAll(io.LimitReader(resp.Body, routedMaxResponseBytes+1))
		if err != nil || int64(len(respBytes)) > routedMaxResponseBytes {
			if r.Context().Err() != nil {
				closeHold(0, 0, true, "client_disconnect_without_usage")
				demand.markTerminalOutcome(0, 0, "client_disconnect", true)
				return true
			}
			s.routerBackend.recordFailure(endpoint, s.now().UTC())
			closeHold(0, 0, true, "upstream_read_failed")
			demand.markGatewayFailure(http.StatusBadGateway, "routed_backend_unavailable")
			writeError(w, http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend response invalid")
			return true
		}
		cleanBytes, pTok, cTok, hasUsage, hasContent, err := normalizeRoutedCompletionJSON(respBytes, chat.Model, gatewayRespID)
		if err != nil {
			s.routerBackend.recordFailure(endpoint, s.now().UTC())
			if errors.Is(err, errRoutedUpstreamErrorPayload) {
				closeHold(0, 0, false, "upstream_error_payload")
			} else {
				closeHold(0, 0, true, "upstream_parse_failed")
			}
			demand.markGatewayFailure(http.StatusBadGateway, "routed_backend_unavailable")
			writeError(w, http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend response invalid")
			return true
		}
		s.routerBackend.recordSuccess(endpoint)
		if hasUsage && !(pTok == 0 && cTok == 0 && hasContent) {
			if cTok > effectiveMaxTokens {
				cTok = effectiveMaxTokens
			}
			closeHold(pTok, cTok, false, "completed")
			demand.markTerminalOutcome(pTok, cTok, "ok", true)
		} else {
			closeHold(promptBound, effectiveMaxTokens, true, "completed_without_usage")
			demand.markTerminalOutcome(promptBound, effectiveMaxTokens, "ok", true)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(cleanBytes)
		return true
	}

	// Streaming SSE response: copy zero upstream headers, rebuild every chunk.
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	if flusher != nil {
		flusher.Flush()
	}

	maxStreamBytes := int64(routedMaxStreamBytes)
	if scaled := effectiveMaxTokens * 2048; scaled > maxStreamBytes {
		maxStreamBytes = min(scaled, int64(routedMaxStreamBytesCeiling))
	}
	pTok, cTok, sawUsage, relayedContent, cleanEOF, sseErr := relayRoutedSSE(r.Context(), w, flusher, resp.Body, chat.Model, gatewayRespID, effectiveMaxTokens, maxStreamBytes)
	if sseErr != nil {
		if r.Context().Err() != nil || errors.Is(sseErr, errRoutedDownstreamWrite) {
			if sawUsage {
				closeHold(pTok, cTok, false, "client_disconnect_with_usage")
				demand.markTerminalOutcome(pTok, cTok, "client_disconnect", true)
			} else {
				closeHold(0, 0, true, "client_disconnect_without_usage")
				demand.markTerminalOutcome(0, 0, "client_disconnect", true)
			}
			return true
		}
		if !errors.Is(sseErr, errRoutedStreamByteCap) {
			s.routerBackend.recordFailure(endpoint, s.now().UTC())
		}
		if sawUsage {
			closeHold(pTok, cTok, false, "stream_error_with_usage")
		} else if errors.Is(sseErr, errRoutedUpstreamErrorPayload) && !relayedContent {
			closeHold(0, 0, false, "upstream_sse_error")
		} else {
			closeHold(0, 0, true, "stream_incomplete")
		}
		demand.markRoutedStreamError(pTok, cTok, "routed_backend_unavailable")
		writeSSEError(w, "Routed stream failed", "api_error", "routed_backend_unavailable")
		if flusher != nil {
			flusher.Flush()
		}
		return true
	}
	if !cleanEOF {
		s.routerBackend.recordFailure(endpoint, s.now().UTC())
		if sawUsage {
			closeHold(pTok, cTok, false, "stream_truncated_with_usage")
		} else {
			closeHold(0, 0, true, "stream_truncated")
		}
		demand.markRoutedStreamError(pTok, cTok, "routed_backend_unavailable")
		writeSSEError(w, "Routed stream ended before terminal marker", "api_error", "routed_backend_unavailable")
		if flusher != nil {
			flusher.Flush()
		}
		return true
	}
	s.routerBackend.recordSuccess(endpoint)
	if sawUsage {
		closeHold(pTok, cTok, false, "completed")
		demand.markTerminalOutcome(pTok, cTok, "ok", true)
	} else {
		closeHold(promptBound, effectiveMaxTokens, true, "completed_without_usage")
		demand.markTerminalOutcome(promptBound, effectiveMaxTokens, "ok", true)
	}
	_, _ = io.WriteString(w, "data: [DONE]\n\n")
	if flusher != nil {
		flusher.Flush()
	}
	return true
}

func scrubRoutedUpstreamError(statusCode int) (int, string, string, string) {
	if statusCode == http.StatusNotFound {
		return http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend endpoint unavailable"
	}
	if statusCode >= 400 && statusCode < 500 {
		switch statusCode {
		case http.StatusBadRequest:
			return statusCode, "invalid_request_error", "routed_backend_error", "Request rejected by routed backend"
		case http.StatusRequestEntityTooLarge:
			return statusCode, "invalid_request_error", "routed_backend_error", "Request too large for routed backend"
		case http.StatusUnsupportedMediaType:
			return statusCode, "invalid_request_error", "routed_backend_error", "Unsupported media type rejected by routed backend"
		case http.StatusUnprocessableEntity:
			return statusCode, "invalid_request_error", "routed_backend_error", "Unprocessable request parameters rejected by routed backend"
		default:
			return statusCode, "invalid_request_error", "routed_backend_error", fmt.Sprintf("Request rejected by routed backend (HTTP %d)", statusCode)
		}
	}
	return http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend temporarily unavailable"
}

func hasNonNullJSON(src map[string]json.RawMessage, key string) bool {
	val, ok := src[key]
	if !ok {
		return false
	}
	trimmed := bytes.TrimSpace(val)
	return len(trimmed) > 0 && !bytes.Equal(trimmed, []byte("null"))
}

func normalizeRoutedCompletionJSON(raw []byte, canonicalModel, gatewayRespID string) ([]byte, int64, int64, bool, bool, error) {
	var src map[string]json.RawMessage
	if err := json.Unmarshal(raw, &src); err != nil {
		return nil, 0, 0, false, false, err
	}
	if hasNonNullJSON(src, "error") {
		return nil, 0, 0, false, false, errRoutedUpstreamErrorPayload
	}
	choices, hasContent, err := rebuildAllowlistedChoices(src["choices"], false)
	if err != nil {
		return nil, 0, 0, false, false, err
	}
	out := map[string]any{
		"id":      gatewayRespID,
		"object":  "chat.completion",
		"model":   canonicalModel,
		"choices": choices,
	}
	copyNumberJSON(src, out, "created")
	var pTok, cTok int64
	var hasUsage bool
	if hasNonNullJSON(src, "usage") {
		cleanUsage, p, c, ok := scrubRoutedUsage(src["usage"])
		if ok {
			out["usage"] = cleanUsage
			pTok, cTok, hasUsage = p, c, true
		}
	}
	encoded, err := json.Marshal(out)
	return encoded, pTok, cTok, hasUsage, hasContent, err
}

func relayRoutedSSE(
	ctx context.Context,
	w http.ResponseWriter,
	flusher http.Flusher,
	body io.Reader,
	canonicalModel, gatewayRespID string,
	maxOutputTokens, maxStreamBytes int64,
) (promptTok, compTok int64, sawUsage, relayedContent, cleanEOF bool, err error) {
	if maxStreamBytes <= 0 {
		maxStreamBytes = routedMaxStreamBytes
	}
	lr := &io.LimitedReader{R: body, N: maxStreamBytes + 1}
	scanner := bufio.NewScanner(lr)
	scanner.Buffer(make([]byte, 0, 64*1024), routedMaxSSELineBytes)

	var dataLines []string
	flushEvent := func() (done bool, flushErr error) {
		if len(dataLines) == 0 {
			return false, nil
		}
		payload := strings.TrimSpace(strings.Join(dataLines, "\n"))
		dataLines = dataLines[:0]
		if payload == "" {
			return false, nil
		}
		if payload == "[DONE]" {
			cleanEOF = true
			return true, nil
		}
		cleanChunk, p, c, hasUsage, hasErr, chunkHasContent, parseErr := normalizeRoutedSSEChunk([]byte(payload), canonicalModel, gatewayRespID)
		if parseErr != nil {
			return false, parseErr
		}
		if hasErr {
			return false, errRoutedUpstreamErrorPayload
		}
		if chunkHasContent {
			relayedContent = true
		}
		if hasUsage {
			if p > 0 || c > 0 {
				if p > promptTok {
					promptTok = p
				}
				if c > compTok {
					compTok = c
				}
				if maxOutputTokens > 0 && compTok > maxOutputTokens {
					compTok = maxOutputTokens
				}
				sawUsage = true
			}
		}
		if _, wErr := fmt.Fprintf(w, "data: %s\n\n", cleanChunk); wErr != nil {
			return false, fmt.Errorf("%w: %v", errRoutedDownstreamWrite, wErr)
		}
		if flusher != nil {
			flusher.Flush()
		}
		if hasUsage && maxOutputTokens > 0 && c > maxOutputTokens {
			cleanEOF = true
			return true, nil
		}
		return false, nil
	}

	for scanner.Scan() {
		if ctx.Err() != nil {
			return promptTok, compTok, sawUsage, relayedContent, false, ctx.Err()
		}
		if lr.N <= 0 {
			return promptTok, compTok, sawUsage, relayedContent, false, errRoutedStreamByteCap
		}
		line := strings.TrimRight(scanner.Text(), "\r")
		if line == "" {
			done, fErr := flushEvent()
			if fErr != nil {
				return promptTok, compTok, sawUsage, relayedContent, false, fErr
			}
			if done {
				return promptTok, compTok, sawUsage, relayedContent, true, nil
			}
			continue
		}
		if strings.HasPrefix(line, ":") {
			continue
		}
		if strings.HasPrefix(line, "data:") {
			val := strings.TrimPrefix(line, "data:")
			val = strings.TrimPrefix(val, " ")
			dataLines = append(dataLines, val)
		}
	}
	if scanErr := scanner.Err(); scanErr != nil {
		return promptTok, compTok, sawUsage, relayedContent, false, scanErr
	}
	if lr.N <= 0 {
		return promptTok, compTok, sawUsage, relayedContent, false, errRoutedStreamByteCap
	}
	if _, fErr := flushEvent(); fErr != nil {
		return promptTok, compTok, sawUsage, relayedContent, false, fErr
	}
	return promptTok, compTok, sawUsage, relayedContent, cleanEOF, nil
}

func normalizeRoutedSSEChunk(raw []byte, canonicalModel, gatewayRespID string) ([]byte, int64, int64, bool, bool, bool, error) {
	var src map[string]json.RawMessage
	if err := json.Unmarshal(raw, &src); err != nil {
		return nil, 0, 0, false, false, false, err
	}
	if hasNonNullJSON(src, "error") {
		return nil, 0, 0, false, true, false, nil
	}
	choices, hasContent, err := rebuildAllowlistedChoices(src["choices"], true)
	if err != nil {
		return nil, 0, 0, false, false, false, err
	}
	out := map[string]any{
		"id":      gatewayRespID,
		"object":  "chat.completion.chunk",
		"model":   canonicalModel,
		"choices": choices,
	}
	copyNumberJSON(src, out, "created")
	var pTok, cTok int64
	var hasUsage bool
	if hasNonNullJSON(src, "usage") {
		cleanUsage, p, c, ok := scrubRoutedUsage(src["usage"])
		if ok {
			out["usage"] = cleanUsage
			pTok, cTok, hasUsage = p, c, true
		}
	}
	encoded, err := json.Marshal(out)
	return encoded, pTok, cTok, hasUsage, false, hasContent, err
}

func rebuildAllowlistedChoices(raw json.RawMessage, streaming bool) ([]map[string]any, bool, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		if !streaming {
			return nil, false, errors.New("choices must be non-empty")
		}
		return []map[string]any{}, false, nil
	}
	var items []map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &items); err != nil {
		return nil, false, err
	}
	if !streaming && len(items) == 0 {
		return nil, false, errors.New("choices must be non-empty")
	}
	msgKey := "message"
	if streaming {
		msgKey = "delta"
	}
	hasContent := false
	out := make([]map[string]any, 0, len(items))
	for _, item := range items {
		choice := make(map[string]any, 4)
		copyNumberJSON(item, choice, "index")
		copyStringOrNullJSON(item, choice, "finish_reason")
		if msgRaw, ok := item[msgKey]; ok && !bytes.Equal(bytes.TrimSpace(msgRaw), []byte("null")) {
			var m map[string]json.RawMessage
			if err := json.Unmarshal(msgRaw, &m); err != nil {
				return nil, false, err
			}
			cleanMsg := make(map[string]any, 5)
			copyStringOrNullJSON(m, cleanMsg, "role", "content", "reasoning_content", "refusal")
			for _, f := range []string{"content", "reasoning_content", "refusal"} {
				if s, ok := cleanMsg[f].(string); ok && s != "" {
					hasContent = true
				}
			}
			if tcRaw, hasTC := m["tool_calls"]; hasTC && !bytes.Equal(bytes.TrimSpace(tcRaw), []byte("null")) {
				tc, err := rebuildAllowlistedToolCalls(tcRaw)
				if err != nil {
					return nil, false, err
				}
				if len(tc) > 0 {
					hasContent = true
				}
				cleanMsg["tool_calls"] = tc
			}
			choice[msgKey] = cleanMsg
		}
		out = append(out, choice)
	}
	return out, hasContent, nil
}

func scrubRoutedUsage(raw json.RawMessage) (map[string]any, int64, int64, bool) {
	var u struct {
		PromptTokens            *int64 `json:"prompt_tokens"`
		CompletionTokens        *int64 `json:"completion_tokens"`
		TotalTokens             *int64 `json:"total_tokens"`
		ReasoningTokens         *int64 `json:"reasoning_tokens"`
		CompletionTokensDetails *struct {
			ReasoningTokens *int64 `json:"reasoning_tokens"`
		} `json:"completion_tokens_details"`
	}
	if err := json.Unmarshal(raw, &u); err != nil {
		return nil, 0, 0, false
	}
	if u.PromptTokens == nil || u.CompletionTokens == nil {
		return nil, 0, 0, false
	}
	p := *u.PromptTokens
	c := *u.CompletionTokens
	if p < 0 || c < 0 {
		return nil, 0, 0, false
	}
	if u.TotalTokens != nil && *u.TotalTokens < 0 {
		return nil, 0, 0, false
	}
	if p > math.MaxInt64-c {
		return nil, 0, 0, false
	}
	total := p + c
	out := map[string]any{
		"prompt_tokens":     p,
		"completion_tokens": c,
		"total_tokens":      total,
		"prompt_tokens_details": map[string]any{
			"cached_tokens": int64(0),
		},
	}
	var reasoning int64
	if u.ReasoningTokens != nil && *u.ReasoningTokens > 0 {
		reasoning = *u.ReasoningTokens
	}
	if u.CompletionTokensDetails != nil && u.CompletionTokensDetails.ReasoningTokens != nil && *u.CompletionTokensDetails.ReasoningTokens > reasoning {
		reasoning = *u.CompletionTokensDetails.ReasoningTokens
	}
	if reasoning > c {
		reasoning = c
	}
	if reasoning > 0 {
		out["completion_tokens_details"] = map[string]any{
			"reasoning_tokens": reasoning,
		}
	}
	return out, p, c, true
}

func copyStringOrNullJSON(src map[string]json.RawMessage, dst map[string]any, keys ...string) {
	for _, k := range keys {
		v, ok := src[k]
		if !ok {
			continue
		}
		trimmed := bytes.TrimSpace(v)
		if bytes.Equal(trimmed, []byte("null")) {
			dst[k] = nil
			continue
		}
		var s string
		if err := json.Unmarshal(trimmed, &s); err == nil {
			dst[k] = s
		}
	}
}

func copyNumberJSON(src map[string]json.RawMessage, dst map[string]any, keys ...string) {
	for _, k := range keys {
		v, ok := src[k]
		if !ok {
			continue
		}
		var n int64
		if err := json.Unmarshal(bytes.TrimSpace(v), &n); err == nil {
			dst[k] = n
		}
	}
}

func isTimeoutError(err error) bool {
	var ne net.Error
	return errors.As(err, &ne) && ne.Timeout()
}
