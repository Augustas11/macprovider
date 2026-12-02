package buyer

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/google/uuid"
)

type ownerSelfTestContextKey struct{}

func withOwnerSelfTest(ctx context.Context) context.Context {
	return context.WithValue(ctx, ownerSelfTestContextKey{}, true)
}

func isOwnerSelfTest(ctx context.Context) bool {
	if ctx == nil {
		return false
	}
	v, _ := ctx.Value(ownerSelfTestContextKey{}).(bool)
	return v
}

// DispatchOwnerSelfProbe sends a real end-to-end inference probe pinned to the
// owner's live provider through the coordinator chat-completions pipeline at
// $0 buyer charge, $0 provider credit, and 0 MALIBU emission, tagged with
// owner_self_test=1 in request_log (Related: #2560 Track 4a).
func (s *Server) DispatchOwnerSelfProbe(ctx context.Context, providerID, requestedModel string) (auth.OwnerSelfProbeDispatchResult, error) {
	providerID = strings.TrimSpace(providerID)
	if providerID == "" {
		return auth.OwnerSelfProbeDispatchResult{}, errors.New("provider_id is required")
	}
	p, ok := s.pool.Resolve(providerID, "")
	if !ok {
		for _, cand := range s.pool.Snapshot() {
			if cand.ProviderID == providerID {
				p = cand
				ok = true
				break
			}
		}
	}
	if !ok {
		return auth.OwnerSelfProbeDispatchResult{
			Dispatched: false,
			OK:         false,
			HTTPStatus: http.StatusNotFound,
			ProviderID: providerID,
			Error:      "provider_offline",
		}, nil
	}

	modelID := strings.TrimSpace(requestedModel)
	if modelID == "" {
		modelID = strings.TrimSpace(p.ModelID)
	}
	if modelID == "" {
		return auth.OwnerSelfProbeDispatchResult{
			Dispatched: false,
			OK:         false,
			HTTPStatus: http.StatusServiceUnavailable,
			ProviderID: providerID,
			Error:      "model_not_loaded",
		}, nil
	}

	payload := map[string]any{
		"model": modelID,
		"messages": []map[string]string{
			{"role": "user", "content": "Reply with OK."},
		},
		"max_tokens":  8,
		"temperature": 0,
		"stream":      false,
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return auth.OwnerSelfProbeDispatchResult{}, err
	}

	reqID := uuid.NewString()
	probeCtx, cancel := context.WithTimeout(withOwnerSelfTest(ctx), 45*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(probeCtx, http.MethodPost, "/v1/chat/completions", bytes.NewReader(body))
	if err != nil {
		return auth.OwnerSelfProbeDispatchResult{}, err
	}
	req.RemoteAddr = "127.0.0.1:0"
	req.Header.Set("Content-Type", "application/json")
	if strings.TrimSpace(s.gatewayServiceToken) != "" {
		req.Header.Set("Authorization", "Bearer "+s.gatewayServiceToken)
	}
	req.Header.Set("X-MacProvider-Account", "owner-self-probe:"+providerID)
	req.Header.Set("X-MacProvider-Provider", providerID)
	req.Header.Set("X-Request-ID", reqID)

	started := time.Now()
	w := &probeResponseWriter{header: http.Header{}}
	s.Handler().ServeHTTP(w, req)
	latencyMS := time.Since(started).Milliseconds()

	res := auth.OwnerSelfProbeDispatchResult{
		Dispatched: true,
		OK:         w.status == http.StatusOK,
		HTTPStatus: w.status,
		ProviderID: providerID,
		Model:      modelID,
		RequestID:  reqID,
		LatencyMS:  latencyMS,
	}
	if w.status != http.StatusOK {
		res.Error = fmt.Sprintf("probe_http_%d", w.status)
		return res, nil
	}

	var parsed struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
	}
	if err := json.Unmarshal(w.body.Bytes(), &parsed); err == nil && len(parsed.Choices) > 0 {
		preview := strings.TrimSpace(parsed.Choices[0].Message.Content)
		if runes := []rune(preview); len(runes) > 120 {
			preview = string(runes[:120])
		}
		res.ResponsePreview = preview
	}
	return res, nil
}
