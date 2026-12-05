package router

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

const (
	swarmIDHeader       = "X-Malibu-Swarm-Id"
	seatIDHeader        = "X-Malibu-Seat-Id"
	internalSwarmHeader = "X-MacProvider-Internal-Swarm"

	maxSwarmTagLen       = 64
	swarmUsageWriteBound = 2 * time.Second
	swarmUsageReadBound  = 2 * time.Second
)

type swarmSeatUsageObserverKey struct{}

type swarmSeatUsageObservation struct {
	UsageComplete      bool
	PromptTokens       int64
	CachedPromptTokens int64
	CompletionTokens   int64
	ReceiptID          string
}

func withSwarmSeatUsageObserver(ctx context.Context, fn func(swarmSeatUsageObservation)) context.Context {
	return context.WithValue(ctx, swarmSeatUsageObserverKey{}, fn)
}

// isHostedSwarmSeat reports whether the request is a seat the gateway runs itself.
func isHostedSwarmSeat(ctx context.Context) bool {
	return ctx.Value(swarmSeatUsageObserverKey{}) != nil
}

func validSwarmTag(raw string) bool {
	if len(raw) == 0 || len(raw) > maxSwarmTagLen {
		return false
	}
	for i := 0; i < len(raw); i++ {
		c := raw[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-' {
			continue
		}
		return false
	}
	return true
}

func parseSwarmHeaders(r *http.Request) (swarmID, seatID, errCode, errMsg string) {
	if r == nil {
		return "", "", "", ""
	}
	swarmValues := r.Header.Values(swarmIDHeader)
	if len(swarmValues) > 1 {
		return "", "", "invalid_swarm_id", "X-Malibu-Swarm-Id must be provided at most once"
	}
	seatValues := r.Header.Values(seatIDHeader)
	if len(seatValues) > 1 {
		return "", "", "invalid_seat_id", "X-Malibu-Seat-Id must be provided at most once"
	}
	var rawSwarm, rawSeat string
	if len(swarmValues) == 1 {
		rawSwarm = swarmValues[0]
	}
	if len(seatValues) == 1 {
		rawSeat = seatValues[0]
	}
	swarmID = strings.TrimSpace(rawSwarm)
	seatID = strings.TrimSpace(rawSeat)

	if rawSwarm != "" && !validSwarmTag(swarmID) {
		return "", "", "invalid_swarm_id", "X-Malibu-Swarm-Id must be 1-64 ASCII characters in [A-Za-z0-9._-]"
	}
	if rawSeat != "" {
		if swarmID == "" {
			return "", "", "invalid_seat_id", "X-Malibu-Seat-Id requires X-Malibu-Swarm-Id"
		}
		if !validSwarmTag(seatID) {
			return "", "", "invalid_seat_id", "X-Malibu-Seat-Id must be 1-64 ASCII characters in [A-Za-z0-9._-]"
		}
	}
	if swarmID != "" && seatID == "" {
		seatID = "default"
	}
	return swarmID, seatID, "", ""
}

func (s *Server) deriveSwarmAffinityKey(accountID, swarmID string) string {
	const scope = "malibu-swarm-affinity-v1"
	mac := hmac.New(sha256.New, []byte(s.cfg.Auth.KeyHashSecret))
	_, _ = mac.Write([]byte(scope))
	_, _ = mac.Write([]byte("\n"))
	_, _ = mac.Write([]byte(accountID))
	_, _ = mac.Write([]byte("\n"))
	_, _ = mac.Write([]byte(swarmID))
	return "swarm:" + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func (s *Server) recordSwarmUsage(r *http.Request, accountID, swarmID, seatID, fallbackModel string, demand *demandTelemetryState, status int, rawReceiptHeader string) {
	if s.store == nil || accountID == "" || swarmID == "" {
		return
	}
	reqID := requestID(r)
	if reqID == "" {
		return
	}
	var (
		model                 = strings.TrimSpace(fallbackModel)
		providerID            string
		promptTokens          int64
		cachedPromptTokens    int64
		completionTokens      int64
		terminalResult        string
		failureReason         string
		verifiedUsageComplete bool
		latencyMS             *int64
	)
	if demand != nil {
		demand.mu.Lock()
		suppressed := demand.suppressed
		if demand.routedModel != "" {
			model = demand.routedModel
		} else if demand.requestedModel != "" {
			model = demand.requestedModel
		}
		providerID = demand.providerID
		promptTokens = maxInt64(demand.promptTokens, 0)
		cachedPromptTokens = maxInt64(demand.cachedPromptTokens, 0)
		completionTokens = maxInt64(demand.completionTokens, 0)
		terminalResult = demand.terminalResult
		failureReason = demand.failureReason
		verifiedUsageComplete = demand.verifiedUsageComplete
		latency := demand.totalLatencyMs
		latencyMS = &latency
		demand.mu.Unlock()
		if suppressed {
			return
		}
	}
	if cachedPromptTokens > promptTokens {
		cachedPromptTokens = promptTokens
	}
	// Fail closed: mark usage_complete only when HTTP 200 completed with
	// provider-reported usage and a strict "ok" settlement outcome (never
	// gateway_estimated, unverified_streaming, or truncated streams).
	usageComplete := status == http.StatusOK && terminalResult == "success" && verifiedUsageComplete
	outcome := terminalResult
	if outcome == "" {
		if status == http.StatusOK {
			outcome = "incomplete"
		} else {
			outcome = "failure"
		}
	}
	if failureReason != "" && !usageComplete {
		outcome = failureReason
	}
	receiptID := buyerVisibleReceiptHeader(rawReceiptHeader)
	if obs, ok := r.Context().Value(swarmSeatUsageObserverKey{}).(func(swarmSeatUsageObservation)); ok && obs != nil {
		obs(swarmSeatUsageObservation{
			UsageComplete:      usageComplete,
			PromptTokens:       promptTokens,
			CachedPromptTokens: cachedPromptTokens,
			CompletionTokens:   completionTokens,
			ReceiptID:          receiptID,
		})
	}
	ctx, cancel := context.WithTimeout(context.Background(), swarmUsageWriteBound)
	defer cancel()
	if err := s.store.InsertSwarmUsageEvent(ctx, storage.SwarmUsageEvent{
		AccountID:          accountID,
		SwarmID:            swarmID,
		SeatID:             seatID,
		RequestID:          reqID,
		Model:              model,
		ProviderID:         providerID,
		ReceiptID:          receiptID,
		Outcome:            outcome,
		UsageComplete:      usageComplete,
		PromptTokens:       promptTokens,
		CachedPromptTokens: cachedPromptTokens,
		CompletionTokens:   completionTokens,
		TotalTokens:        promptTokens + completionTokens,
		LatencyMS:          latencyMS,
		CreatedAt:          s.now().UTC(),
	}); err != nil {
		slog.Warn("swarm usage event insert failed", "account_id", accountID, "swarm_id", swarmID, "request_id", reqID, "error", err)
	}
}

func (s *Server) handleSwarmUsage(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	setNoStoreHeaders(w.Header())
	w.Header().Add("Vary", "Authorization")

	rest := strings.TrimPrefix(r.URL.Path, "/v1/swarms/")
	if !strings.HasSuffix(rest, "/usage") {
		writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Unknown swarm endpoint")
		return
	}
	swarmID := strings.TrimSuffix(rest, "/usage")
	if strings.Contains(swarmID, "/") || !validSwarmTag(swarmID) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_swarm_id", "swarm_id must be 1-64 ASCII characters in [A-Za-z0-9._-]")
		return
	}

	validation, ok := s.requireBearer(w, r)
	if !ok {
		return
	}
	if decision := s.usageReadLimits.allowPerMinute(validation.AccountID, usageReadsPerMinute, s.now()); !decision.Admitted {
		setConcurrencyRateLimitHeaders(w, decision.Limit, decision.Remaining, decision.RetryAfterSeconds, s.now())
		writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "usage_rate_limited", "Usage read rate limit exceeded")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), swarmUsageReadBound)
	defer cancel()
	summary, err := s.readStore().GetSwarmUsageSummary(ctx, validation.AccountID, swarmID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "server_error", "swarm_usage_load_failed", "Could not load swarm usage")
		return
	}
	if summary.Requests == 0 {
		writeError(w, http.StatusNotFound, "invalid_request_error", "swarm_not_found", "No usage recorded for swarm")
		return
	}

	cacheHitRatio := 0.0
	if summary.PromptTokens > 0 {
		cacheHitRatio = float64(summary.CachedPromptTokens) / float64(summary.PromptTokens)
	}
	seatsJSON := make([]map[string]any, 0, len(summary.Seats))
	for _, seat := range summary.Seats {
		seatRatio := 0.0
		if seat.PromptTokens > 0 {
			seatRatio = float64(seat.CachedPromptTokens) / float64(seat.PromptTokens)
		}
		seatsJSON = append(seatsJSON, map[string]any{
			"seat_id":                seat.SeatID,
			"requests":               seat.Requests,
			"completed_requests":     seat.CompletedRequests,
			"failed_requests":        seat.FailedRequests,
			"prompt_tokens":          seat.PromptTokens,
			"uncached_prompt_tokens": seat.UncachedPromptTokens,
			"cached_prompt_tokens":   seat.CachedPromptTokens,
			"completion_tokens":      seat.CompletionTokens,
			"total_tokens":           seat.TotalTokens,
			"complete_total_tokens":  seat.CompleteTotalTokens,
			"cache_hit_ratio":        seatRatio,
			"usage_complete":         seat.UsageComplete,
			"latency_ms":             seat.LatencyMS,
			"models":                 seat.Models,
			"receipt_ids":            seat.ReceiptIDs,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"swarm_id":               summary.SwarmID,
		"account_id":             summary.AccountID,
		"requests":               summary.Requests,
		"completed_requests":     summary.CompletedRequests,
		"failed_requests":        summary.FailedRequests,
		"seat_count":             summary.SeatCount,
		"prompt_tokens":          summary.PromptTokens,
		"uncached_prompt_tokens": summary.UncachedPromptTokens,
		"cached_prompt_tokens":   summary.CachedPromptTokens,
		"completion_tokens":      summary.CompletionTokens,
		"total_tokens":           summary.TotalTokens,
		"complete_total_tokens":  summary.CompleteTotalTokens,
		"cache_hit_ratio":        cacheHitRatio,
		"usage_complete":         summary.UsageComplete,
		"first_seen_at":          summary.FirstSeenAt.UTC().Format(time.RFC3339),
		"last_seen_at":           summary.LastSeenAt.UTC().Format(time.RFC3339),
		"seats":                  seatsJSON,
	})
}
