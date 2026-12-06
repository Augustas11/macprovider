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
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
	"github.com/augstar/macprovider-gateway/internal/settlement/journal"
)

const (
	routedBillingAdmitPath = "/internal/routed-billing/admit"
	routedBillingClosePath = "/internal/routed-billing/close"
	routedBillingTimeout   = 5 * time.Second
	routedCacheEpoch       = 12 * time.Hour
	routedMaxResponseBytes = 8 << 20
)

type routerBackendManager struct {
	cfg           config.RouterBackendConfig
	ordered       []config.RouterBackendModelConfig
	byKey         map[string]config.RouterBackendModelConfig
	client        *http.Client
	billingClient *http.Client
	globalSem     chan struct{}
	modelSem      map[string]chan struct{}
	cacheSecret   []byte

	breakerMu        sync.Mutex
	breakerFailures  int
	breakerOpenUntil time.Time
}

func newRouterBackendManager(cfg config.RouterBackendConfig, keyHashSecret string) *routerBackendManager {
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
	return &routerBackendManager{
		cfg:           cfg,
		ordered:       append([]config.RouterBackendModelConfig(nil), cfg.Models...),
		byKey:         byKey,
		client:        &http.Client{Timeout: timeout, CheckRedirect: noRedirect},
		billingClient: &http.Client{Timeout: routedBillingTimeout, CheckRedirect: noRedirect},
		globalSem:     make(chan struct{}, globalCap),
		modelSem:      modelSem,
		cacheSecret:   []byte(secret),
	}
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

func (m *routerBackendManager) breakerOpen(now time.Time) bool {
	m.breakerMu.Lock()
	defer m.breakerMu.Unlock()
	return !m.breakerOpenUntil.IsZero() && now.Before(m.breakerOpenUntil)
}

func (m *routerBackendManager) recordSuccess() {
	m.breakerMu.Lock()
	m.breakerFailures = 0
	m.breakerOpenUntil = time.Time{}
	m.breakerMu.Unlock()
}

func (m *routerBackendManager) recordFailure(now time.Time) {
	threshold := max(m.cfg.BreakerFailureThreshold, 1)
	cooldown := time.Duration(max(m.cfg.BreakerCooldownSeconds, 1)) * time.Second
	m.breakerMu.Lock()
	m.breakerFailures++
	if m.breakerFailures >= threshold {
		m.breakerOpenUntil = now.Add(cooldown)
	}
	m.breakerMu.Unlock()
}

func (m *routerBackendManager) acquireSlots(modelID string) (func(), bool) {
	select {
	case m.globalSem <- struct{}{}:
	default:
		return nil, false
	}
	sem := m.modelSem[modelID]
	if sem == nil {
		return func() { <-m.globalSem }, true
	}
	select {
	case sem <- struct{}{}:
		return func() {
			<-sem
			<-m.globalSem
		}, true
	default:
		<-m.globalSem
		return nil, false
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
			"id":                m.ID,
			"object":            "model",
			"owned_by":          ownedBy,
			"routed":            true,
			"max_output_tokens": maxOut,
			"context_length":    m.ContextWindow,
			"capabilities": map[string]any{
				"max_output_tokens": maxOut,
				"context_length":    m.ContextWindow,
				"reasoning":         m.Reasoning,
				"tools":             m.Tools,
				"response_format":   m.ResponseFormat,
			},
		})
	}
	body["data"] = data
}

func (s *Server) effectiveRouterMaxOutputTokens(m config.RouterBackendModelConfig, isDemo bool) int64 {
	limit := s.cfg.Limits.MaxOutputTokensForModel(m.ID)
	if m.MaxOutputTokens > 0 && m.MaxOutputTokens < limit {
		limit = m.MaxOutputTokens
	}
	if isDemo && s.cfg.Limits.DemoMaxTokensPerRequest > 0 && s.cfg.Limits.DemoMaxTokensPerRequest < limit {
		limit = s.cfg.Limits.DemoMaxTokensPerRequest
	}
	return limit
}

func (s *Server) coordinatorServesModel(model string) bool {
	if strings.TrimSpace(model) == "" {
		return false
	}
	norm := config.NormalizeModelKey(model)
	lower := strings.ToLower(strings.TrimSpace(model))
	s.mu.RLock()
	cached := s.poolz
	s.mu.RUnlock()
	if cached.checkedAt.IsZero() {
		return false
	}
	for _, m := range cached.body.Models {
		if strings.ToLower(strings.TrimSpace(m.ID)) == lower || config.NormalizeModelKey(m.ID) == norm {
			return m.Available || m.ProviderCount > 0
		}
	}
	for id := range cached.body.ServingMaxContextTokens {
		if strings.ToLower(strings.TrimSpace(id)) == lower || config.NormalizeModelKey(id) == norm {
			return true
		}
	}
	return false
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
		// Recovery may run even when cfg.RouterBackend.Enabled was toggled off
		// across a restart; reuse a bounded 5s no-redirect client cleanly.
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
	// Fail closed on coordinator 404 or 5xx so an un-upgraded or unavailable
	// coordinator never causes free routed inference.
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
	} else if v, ok := rawMap["stream"]; ok {
		out["stream"] = false
		_ = v
	}
	for _, key := range []string{
		"temperature", "top_p", "stop", "presence_penalty",
		"frequency_penalty", "seed", "response_format", "tools", "tool_choice",
	} {
		if val, ok := rawMap[key]; ok && !bytes.Equal(bytes.TrimSpace(val), []byte("null")) {
			var decoded any
			if err := json.Unmarshal(val, &decoded); err == nil {
				out[key] = decoded
			}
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
			var decoded any
			if err := json.Unmarshal(val, &decoded); err != nil {
				return nil, fmt.Errorf("invalid message.%s", k)
			}
			clean[k] = decoded
		}
		if _, hasRole := clean["role"]; !hasRole {
			return nil, errors.New("message.role is required")
		}
		out = append(out, clean)
	}
	return out, nil
}

func (s *Server) handleRoutedChat(
	w http.ResponseWriter,
	r *http.Request,
	authn authResult,
	subject usageSubject,
	requestedPrivacy string,
	rawBody []byte,
	chat chatRequest,
	maxTokens int64,
	demand *demandTelemetryState,
) {
	reqID := requestID(r)
	modelCfg, _ := s.routerBackend.matchModel(chat.Model)
	demand.setRoutedPath("routed")

	// Phase A fail-closed account and surface gates.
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
	if responsesAdapterFromContext(r.Context()) != nil || anthropicMessagesAdapterFromContext(r.Context()) != nil {
		demand.markGatewayFailure(http.StatusBadRequest, "routed_model_endpoint_unsupported")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "routed_model_endpoint_unsupported", "Routed models require POST /v1/chat/completions")
		return
	}
	if strings.TrimSpace(r.Header.Get(poolSelectHeader)) != "" || strings.TrimSpace(r.Header.Get("X-MacProvider-Engine")) != "" {
		demand.markGatewayFailure(http.StatusForbidden, "routed_model_billing_unsupported")
		writeError(w, http.StatusForbidden, "permission_error", "routed_model_billing_unsupported", "Trusted pool and engine selectors are unsupported on routed models")
		return
	}
	if s.isWholesaleAccount(subject.AccountID) {
		demand.markGatewayFailure(http.StatusForbidden, "routed_model_billing_unsupported")
		writeError(w, http.StatusForbidden, "permission_error", "routed_model_billing_unsupported", "Wholesale accounts are unsupported on routed models in Phase A")
		return
	}

	if chat.MaxTokens != nil && *chat.MaxTokens < 0 {
		demand.markGatewayFailure(http.StatusBadRequest, "max_tokens_exceeded")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "max_tokens_exceeded", "max_tokens must be non-negative")
		return
	}
	effectiveMaxTokens := s.effectiveRouterMaxOutputTokens(modelCfg, false)
	if chat.MaxTokens != nil && *chat.MaxTokens < effectiveMaxTokens {
		effectiveMaxTokens = *chat.MaxTokens
	} else if maxTokens > 0 && maxTokens < effectiveMaxTokens {
		effectiveMaxTokens = maxTokens
	}
	if mctRaw := bytes.TrimSpace(chat.MaxCompletionTokens); len(mctRaw) > 0 && !bytes.Equal(mctRaw, []byte("null")) {
		var mct int64
		if err := json.Unmarshal(mctRaw, &mct); err != nil {
			demand.markGatewayFailure(http.StatusBadRequest, "invalid_request")
			writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request", "max_completion_tokens must be an integer")
			return
		}
		if mct < 0 {
			demand.markGatewayFailure(http.StatusBadRequest, "max_tokens_exceeded")
			writeError(w, http.StatusBadRequest, "invalid_request_error", "max_tokens_exceeded", "max_completion_tokens must be non-negative")
			return
		}
		if (chat.MaxTokens == nil || mct < effectiveMaxTokens) && mct < effectiveMaxTokens {
			effectiveMaxTokens = mct
		}
	}
	demand.setRequest(chat, "", "", effectiveMaxTokens)

	promptBound := max(promptCapTokens(rawBody), estimatePromptTokens(rawBody))
	demand.setAttemptedTokens(promptBound, effectiveMaxTokens)

	now := s.now().UTC()
	cacheKey := s.routerBackend.cacheKeyFor(subject.CacheScope, modelCfg.UpstreamID, now)
	upstreamBody, err := buildRoutedRequestPayload(rawBody, chat, modelCfg, effectiveMaxTokens, cacheKey)
	if err != nil {
		demand.markGatewayFailure(http.StatusBadRequest, "invalid_request")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request", err.Error())
		return
	}

	if s.routerBackend.breakerOpen(now) {
		demand.markGatewayFailure(http.StatusServiceUnavailable, "routed_backend_unavailable")
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "routed_backend_unavailable", "Routed backend temporarily unavailable")
		return
	}

	release, acquired := s.routerBackend.acquireSlots(modelCfg.ID)
	if !acquired {
		demand.markGatewayFailure(http.StatusTooManyRequests, "routed_backend_busy")
		writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "routed_backend_busy", "Routed backend concurrency limit reached")
		return
	}
	defer release()

	admitResp, admitErr := s.admitRoutedBilling(r.Context(), routedBillingAdmitRequest{
		AccountID:            subject.AccountID,
		RequestID:            reqID,
		Model:                modelCfg.ID,
		Funding:              "auto",
		Day:                  now.Format("2006-01-02"),
		MaxPromptTokensBound: promptBound,
		MaxOutputTokensBound: effectiveMaxTokens,
	})
	if admitErr != nil {
		demand.markGatewayFailure(admitErr.Status, admitErr.Code)
		writeError(w, admitErr.Status, admitErr.Type, admitErr.Code, admitErr.Message)
		return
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
		_ = s.closeRoutedBilling(context.Background(), routedBillingCloseRequest{
			HoldID:       admitResp.HoldID,
			SettleReason: "journal_write_failed",
		})
		demand.markGatewayFailure(http.StatusServiceUnavailable, "routed_billing_unavailable")
		writeError(w, http.StatusServiceUnavailable, "server_error", "routed_billing_unavailable", "Settlement journal unavailable")
		return
	}

	closeHold := func(promptTok, compTok int64, useBound bool, reason string) {
		cErr := s.closeRoutedBilling(context.Background(), routedBillingCloseRequest{
			HoldID:           admitResp.HoldID,
			PromptTokens:     promptTok,
			CompletionTokens: compTok,
			UseBound:         useBound,
			SettleReason:     reason,
		})
		if cErr == nil || cErr.Status == http.StatusNotFound {
			s.sealSettlementEffect(journalRec.Key(), journal.EffectRoutedClose)
		} else {
			slog.Warn("routed hold close failed; journal recovery will close at bound",
				"account_id", subject.AccountID, "request_id", reqID, "hold_id", admitResp.HoldID, "error", cErr)
		}
	}

	upURL := strings.TrimRight(s.routerBackend.cfg.BaseURL, "/") + "/v1/chat/completions"
	upReq, err := http.NewRequestWithContext(r.Context(), http.MethodPost, upURL, bytes.NewReader(upstreamBody))
	if err != nil {
		closeHold(0, 0, false, "request_build_failed")
		demand.markGatewayFailure(http.StatusServiceUnavailable, "routed_backend_unavailable")
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "routed_backend_unavailable", "Routed backend unavailable")
		return
	}
	// Only send Authorization, Content-Type, Accept upstream.
	upReq.Header.Set("Authorization", "Bearer "+s.routerBackend.cfg.APIKey)
	upReq.Header.Set("Content-Type", "application/json")
	if chat.Stream {
		upReq.Header.Set("Accept", "text/event-stream")
	} else {
		upReq.Header.Set("Accept", "application/json")
	}

	resp, err := s.routerBackend.client.Do(upReq)
	if err != nil {
		s.routerBackend.recordFailure(s.now().UTC())
		closeHold(0, 0, true, "upstream_transport_error")
		demand.markGatewayFailure(http.StatusBadGateway, "routed_backend_unavailable")
		writeError(w, http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend request failed")
		return
	}
	defer resp.Body.Close()

	if resp.StatusCode >= 500 || resp.StatusCode == http.StatusTooManyRequests || (resp.StatusCode >= 300 && resp.StatusCode < 400) {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
		s.routerBackend.recordFailure(s.now().UTC())
		closeHold(0, 0, false, "upstream_error")
		demand.markGatewayFailure(http.StatusBadGateway, "routed_backend_unavailable")
		writeError(w, http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend temporarily unavailable")
		return
	}
	if resp.StatusCode != http.StatusOK {
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
		closeHold(0, 0, false, "upstream_rejected")
		status, errType, msg := scrubRoutedUpstreamError(resp.StatusCode, errBody)
		demand.markGatewayFailure(status, "routed_backend_error")
		writeError(w, status, errType, "routed_backend_error", msg)
		return
	}

	if !chat.Stream {
		respBytes, err := io.ReadAll(io.LimitReader(resp.Body, routedMaxResponseBytes+1))
		if err != nil || int64(len(respBytes)) > routedMaxResponseBytes {
			s.routerBackend.recordFailure(s.now().UTC())
			closeHold(0, 0, true, "upstream_read_failed")
			demand.markGatewayFailure(http.StatusBadGateway, "routed_backend_unavailable")
			writeError(w, http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend response invalid")
			return
		}
		cleanBytes, pTok, cTok, err := normalizeRoutedCompletionJSON(respBytes, chat.Model)
		if err != nil {
			s.routerBackend.recordFailure(s.now().UTC())
			closeHold(0, 0, true, "upstream_parse_failed")
			demand.markGatewayFailure(http.StatusBadGateway, "routed_backend_unavailable")
			writeError(w, http.StatusBadGateway, "api_error", "routed_backend_unavailable", "Routed backend response invalid")
			return
		}
		s.routerBackend.recordSuccess()
		closeHold(pTok, cTok, false, "completed")
		demand.markTerminalOutcome(pTok, cTok, "completed", true)
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(cleanBytes)
		return
	}

	// Streaming SSE response: copy zero upstream headers, rebuild every chunk.
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Connection", "keep-alive")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	if flusher != nil {
		flusher.Flush()
	}

	pTok, cTok, sawUsage, cleanEOF, sseErr := relayRoutedSSE(r.Context(), w, flusher, resp.Body, chat.Model)
	if sseErr != nil {
		s.routerBackend.recordFailure(s.now().UTC())
		if sawUsage {
			closeHold(pTok, cTok, false, "stream_error_with_usage")
		} else {
			closeHold(0, 0, true, "stream_incomplete")
		}
		demand.markRoutedStreamError(pTok, cTok)
		writeSSEError(w, "Routed stream failed", "api_error", "routed_backend_unavailable")
		if flusher != nil {
			flusher.Flush()
		}
		return
	}
	if !cleanEOF {
		s.routerBackend.recordFailure(s.now().UTC())
		if sawUsage {
			closeHold(pTok, cTok, false, "stream_truncated_with_usage")
		} else {
			closeHold(0, 0, true, "stream_truncated")
		}
		demand.markRoutedStreamError(pTok, cTok)
		writeSSEError(w, "Routed stream ended before terminal marker", "api_error", "routed_backend_unavailable")
		if flusher != nil {
			flusher.Flush()
		}
		return
	}
	s.routerBackend.recordSuccess()
	if sawUsage {
		closeHold(pTok, cTok, false, "completed")
	} else {
		closeHold(promptBound, effectiveMaxTokens, true, "completed_without_usage")
	}
	demand.markTerminalOutcome(pTok, cTok, "completed", true)
	_, _ = io.WriteString(w, "data: [DONE]\n\n")
	if flusher != nil {
		flusher.Flush()
	}
}

func scrubRoutedUpstreamError(statusCode int, body []byte) (int, string, string) {
	status := http.StatusBadGateway
	errType := "api_error"
	if statusCode >= 400 && statusCode < 500 && statusCode != http.StatusUnauthorized && statusCode != http.StatusForbidden && statusCode != http.StatusNotFound {
		status = statusCode
		errType = "invalid_request_error"
	}
	var env struct {
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	_ = json.Unmarshal(body, &env)
	msg := strings.TrimSpace(env.Error.Message)
	if msg == "" || strings.Contains(msg, "http://") || strings.Contains(msg, "https://") {
		msg = fmt.Sprintf("Routed backend rejected request (HTTP %d)", statusCode)
	}
	if len(msg) > 256 {
		msg = msg[:256]
	}
	return status, errType, msg
}

func normalizeRoutedCompletionJSON(raw []byte, canonicalModel string) ([]byte, int64, int64, error) {
	var src map[string]json.RawMessage
	if err := json.Unmarshal(raw, &src); err != nil {
		return nil, 0, 0, err
	}
	if _, hasErr := src["error"]; hasErr {
		return nil, 0, 0, errors.New("upstream error payload")
	}
	choices, err := rebuildAllowlistedChoices(src["choices"], false)
	if err != nil {
		return nil, 0, 0, err
	}
	out := map[string]any{
		"object":  "chat.completion",
		"model":   canonicalModel,
		"choices": choices,
	}
	copyScalarJSON(src, out, "id", "created", "system_fingerprint")
	var pTok, cTok int64
	if usageRaw, ok := src["usage"]; ok && !bytes.Equal(bytes.TrimSpace(usageRaw), []byte("null")) {
		cleanUsage, p, c, _ := scrubRoutedUsage(usageRaw)
		if cleanUsage != nil {
			out["usage"] = cleanUsage
			pTok, cTok = p, c
		}
	}
	encoded, err := json.Marshal(out)
	return encoded, pTok, cTok, err
}

func relayRoutedSSE(ctx context.Context, w http.ResponseWriter, flusher http.Flusher, body io.Reader, canonicalModel string) (promptTok, compTok int64, sawUsage, cleanEOF bool, err error) {
	scanner := bufio.NewScanner(body)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for scanner.Scan() {
		if ctx.Err() != nil {
			return promptTok, compTok, sawUsage, false, ctx.Err()
		}
		line := strings.TrimRight(scanner.Text(), "\r")
		if line == "" || strings.HasPrefix(line, ":") {
			continue
		}
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "[DONE]" {
			cleanEOF = true
			break
		}
		cleanChunk, p, c, hasUsage, hasErr, parseErr := normalizeRoutedSSEChunk([]byte(payload), canonicalModel)
		if parseErr != nil {
			return promptTok, compTok, sawUsage, false, parseErr
		}
		if hasErr {
			return promptTok, compTok, sawUsage, false, errors.New("upstream SSE error chunk")
		}
		if hasUsage {
			promptTok = p
			compTok = c
			sawUsage = true
		}
		if _, wErr := fmt.Fprintf(w, "data: %s\n\n", cleanChunk); wErr != nil {
			return promptTok, compTok, sawUsage, false, wErr
		}
		if flusher != nil {
			flusher.Flush()
		}
	}
	if scanErr := scanner.Err(); scanErr != nil {
		return promptTok, compTok, sawUsage, false, scanErr
	}
	return promptTok, compTok, sawUsage, cleanEOF, nil
}

func normalizeRoutedSSEChunk(raw []byte, canonicalModel string) ([]byte, int64, int64, bool, bool, error) {
	var src map[string]json.RawMessage
	if err := json.Unmarshal(raw, &src); err != nil {
		return nil, 0, 0, false, false, err
	}
	if _, hasErr := src["error"]; hasErr {
		return nil, 0, 0, false, true, nil
	}
	choices, err := rebuildAllowlistedChoices(src["choices"], true)
	if err != nil {
		return nil, 0, 0, false, false, err
	}
	out := map[string]any{
		"object":  "chat.completion.chunk",
		"model":   canonicalModel,
		"choices": choices,
	}
	copyScalarJSON(src, out, "id", "created", "system_fingerprint")
	var pTok, cTok int64
	var hasUsage bool
	if usageRaw, ok := src["usage"]; ok && !bytes.Equal(bytes.TrimSpace(usageRaw), []byte("null")) {
		cleanUsage, p, c, ok := scrubRoutedUsage(usageRaw)
		if ok {
			out["usage"] = cleanUsage
			pTok, cTok, hasUsage = p, c, true
		}
	}
	encoded, err := json.Marshal(out)
	return encoded, pTok, cTok, hasUsage, false, err
}

func rebuildAllowlistedChoices(raw json.RawMessage, streaming bool) ([]map[string]any, error) {
	if len(bytes.TrimSpace(raw)) == 0 {
		return []map[string]any{}, nil
	}
	var items []map[string]json.RawMessage
	if err := json.Unmarshal(raw, &items); err != nil {
		return nil, err
	}
	msgKey := "message"
	if streaming {
		msgKey = "delta"
	}
	out := make([]map[string]any, 0, len(items))
	for _, item := range items {
		choice := make(map[string]any, 4)
		copyScalarJSON(item, choice, "index", "finish_reason")
		if msgRaw, ok := item[msgKey]; ok && !bytes.Equal(bytes.TrimSpace(msgRaw), []byte("null")) {
			var m map[string]json.RawMessage
			if err := json.Unmarshal(msgRaw, &m); err != nil {
				return nil, err
			}
			cleanMsg := make(map[string]any, 4)
			copyScalarJSON(m, cleanMsg, "role", "content", "reasoning_content", "tool_calls", "refusal")
			choice[msgKey] = cleanMsg
		}
		out = append(out, choice)
	}
	return out, nil
}

func scrubRoutedUsage(raw json.RawMessage) (map[string]any, int64, int64, bool) {
	var u struct {
		PromptTokens            int64 `json:"prompt_tokens"`
		CompletionTokens        int64 `json:"completion_tokens"`
		TotalTokens             int64 `json:"total_tokens"`
		ReasoningTokens         int64 `json:"reasoning_tokens"`
		CompletionTokensDetails *struct {
			ReasoningTokens int64 `json:"reasoning_tokens"`
		} `json:"completion_tokens_details"`
	}
	if err := json.Unmarshal(raw, &u); err != nil {
		return nil, 0, 0, false
	}
	p := max(u.PromptTokens, 0)
	c := max(u.CompletionTokens, 0)
	total := p + c
	if u.TotalTokens >= total {
		total = u.TotalTokens
	}
	out := map[string]any{
		"prompt_tokens":     p,
		"completion_tokens": c,
		"total_tokens":      total,
		"prompt_tokens_details": map[string]any{
			"cached_tokens": int64(0),
		},
	}
	reasoning := u.ReasoningTokens
	if u.CompletionTokensDetails != nil && u.CompletionTokensDetails.ReasoningTokens > reasoning {
		reasoning = u.CompletionTokensDetails.ReasoningTokens
	}
	if reasoning > 0 {
		out["completion_tokens_details"] = map[string]any{
			"reasoning_tokens": reasoning,
		}
	}
	return out, p, c, true
}

func copyScalarJSON(src map[string]json.RawMessage, dst map[string]any, keys ...string) {
	for _, k := range keys {
		if v, ok := src[k]; ok {
			var decoded any
			if err := json.Unmarshal(v, &decoded); err == nil {
				dst[k] = decoded
			}
		}
	}
}
