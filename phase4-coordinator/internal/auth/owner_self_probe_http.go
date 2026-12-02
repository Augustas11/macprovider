package auth

import (
	"context"
	"encoding/json"
	"math"
	"mime"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/session"
)

type ownerSelfProbeRequest struct {
	ProviderID string `json:"provider_id"`
	Model      string `json:"model,omitempty"`
}

// OwnerSelfProbeDispatchResult is returned by an injected live probe dispatcher
// after sending a pinned $0 inference request through the coordinator pipeline.
type OwnerSelfProbeDispatchResult struct {
	Dispatched      bool   `json:"dispatched"`
	OK              bool   `json:"ok"`
	HTTPStatus      int    `json:"http_status,omitempty"`
	ProviderID      string `json:"provider_id,omitempty"`
	Model           string `json:"model,omitempty"`
	RequestID       string `json:"request_id,omitempty"`
	LatencyMS       int64  `json:"latency_ms,omitempty"`
	ResponsePreview string `json:"response_preview,omitempty"`
	Error           string `json:"error,omitempty"`
}

// OwnerSelfProbeDispatcher dispatches a live $0 owner self-probe pinned to providerID.
type OwnerSelfProbeDispatcher func(ctx context.Context, providerID, modelID string) (OwnerSelfProbeDispatchResult, error)

// NewOwnerSelfProbeHandler serves POST /v1/providers/owner-self-probe
// without an attached live dispatcher (authorization + rate-limit gate only).
func NewOwnerSelfProbeHandler(store *Store, gate *OwnerSelfProbeGate) http.Handler {
	return NewOwnerSelfProbeHandlerWithDispatcher(store, gate, nil)
}

// NewOwnerSelfProbeHandlerWithDispatcher serves POST /v1/providers/owner-self-probe
// (Related: #2560 Tracks 4a & 5a).
//
// Callers authenticate with EITHER:
//   - Their portal GitHub session (__Host-mp_session cookie with CSRF guards,
//     or Authorization: Bearer <session_id>), ownership-verified via provider_ownership; OR
//   - The provider's own bearer token (provider_host or provider_full scope),
//     bound to body.ProviderID.
func NewOwnerSelfProbeHandlerWithDispatcher(store *Store, gate *OwnerSelfProbeGate, dispatcher OwnerSelfProbeDispatcher) http.Handler {
	if gate == nil {
		gate = NewOwnerSelfProbeGate(0, 0)
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", http.MethodPost)
			writePortalSessionJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "method_not_allowed"})
			return
		}
		if store == nil {
			writePortalSessionJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "unavailable"})
			return
		}
		sessionID, usedCookie := ownerSelfProbeSessionID(r)
		if sessionID == "" {
			writePortalSessionJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
			return
		}
		if usedCookie {
			if !hasJSONContentType(r.Header.Get("Content-Type")) {
				writePortalSessionJSON(w, http.StatusUnsupportedMediaType, map[string]any{"error": "json_content_type_required"})
				return
			}
			if sfs := strings.ToLower(strings.TrimSpace(r.Header.Get("Sec-Fetch-Site"))); sfs != "" && sfs != "same-origin" {
				writePortalSessionJSON(w, http.StatusForbidden, map[string]any{"error": "csrf_rejected"})
				return
			}
		}

		now := time.Now().UTC()
		sess, ok, err := store.LoadMPSession(r.Context(), sessionID, now)
		if err != nil {
			writePortalSessionJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
			return
		}

		var (
			authedBySession  bool
			authedProviderID string
		)
		if ok && sess.GitHubUserID > 0 {
			authedBySession = true
		} else if !usedCookie {
			// Fallback for Authorization: Bearer <provider_token> (allowed for
			// both provider_host and provider_full scopes, Track 5a).
			tokProviderID, _, tokValid, tokErr := store.ValidateTokenWithScope(r.Context(), sessionID)
			if tokErr != nil {
				writePortalSessionJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
				return
			}
			if !tokValid || strings.TrimSpace(tokProviderID) == "" {
				writePortalSessionJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
				return
			}
			authedProviderID = strings.TrimSpace(tokProviderID)
		} else {
			writePortalSessionJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
			return
		}

		var body ownerSelfProbeRequest
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<12))
		if err := dec.Decode(&body); err != nil {
			writePortalSessionJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_request"})
			return
		}
		providerID := strings.TrimSpace(body.ProviderID)

		var decision OwnerSelfProbeDecision
		if authedBySession {
			if providerID == "" {
				writePortalSessionJSON(w, http.StatusBadRequest, map[string]any{"error": "provider_id_required"})
				return
			}
			decision, err = gate.Authorize(r.Context(), store, providerID, sess.GitHubUserID, now)
			if err != nil {
				writePortalSessionJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
				return
			}
		} else {
			if providerID == "" {
				providerID = authedProviderID
			} else if providerID != authedProviderID {
				writePortalSessionJSON(w, http.StatusForbidden, map[string]any{"error": "not_provider_owner"})
				return
			}
			decision = gate.AuthorizeProviderToken(providerID, now)
		}

		if !decision.Allowed {
			switch decision.Reason {
			case "not_provider_owner":
				writePortalSessionJSON(w, http.StatusForbidden, map[string]any{"error": "not_provider_owner"})
			case "rate_limited":
				retrySec := int(math.Ceil(decision.RetryAfter.Seconds()))
				if retrySec < 1 {
					retrySec = 1
				}
				w.Header().Set("Retry-After", strconv.Itoa(retrySec))
				writePortalSessionJSON(w, http.StatusTooManyRequests, map[string]any{
					"error":               "rate_limited",
					"retry_after_seconds": retrySec,
				})
			default:
				writePortalSessionJSON(w, http.StatusForbidden, map[string]any{"error": decision.Reason})
			}
			return
		}

		resp := map[string]any{
			"allowed":         true,
			"provider_id":     providerID,
			"owner_self_test": true,
			"zero_charge":     decision.ZeroCharge,
			"zero_credit":     decision.ZeroCredit,
			"zero_emission":   decision.ZeroEmission,
		}
		if dispatcher != nil {
			probeRes, dispatchErr := dispatcher(r.Context(), providerID, strings.TrimSpace(body.Model))
			if dispatchErr != nil {
				writePortalSessionJSON(w, http.StatusBadGateway, map[string]any{
					"error":           "probe_dispatch_failed",
					"provider_id":     providerID,
					"owner_self_test": true,
					"zero_charge":     true,
					"zero_credit":     true,
					"zero_emission":   true,
				})
				return
			}
			resp["dispatched"] = probeRes.Dispatched
			resp["ok"] = probeRes.OK
			resp["http_status"] = probeRes.HTTPStatus
			if probeRes.Model != "" {
				resp["model"] = probeRes.Model
			}
			if probeRes.RequestID != "" {
				resp["request_id"] = probeRes.RequestID
			}
			if probeRes.LatencyMS > 0 {
				resp["latency_ms"] = probeRes.LatencyMS
			}
			if probeRes.ResponsePreview != "" {
				resp["response_preview"] = probeRes.ResponsePreview
			}
			if probeRes.Error != "" {
				resp["probe_error"] = probeRes.Error
			}
		}
		writePortalSessionJSON(w, http.StatusOK, resp)
	})
}

func ownerSelfProbeSessionID(r *http.Request) (string, bool) {
	if bearer := bearerFromAuthorization(r.Header.Get("Authorization")); bearer != "" {
		return bearer, false
	}
	// SPEC-014 v0.11: only the host-locked __Host-mp_session cookie may
	// authenticate; the deprecated legacy mp_session cookie is never accepted.
	if cookie, err := r.Cookie(session.Name); err == nil {
		if val := strings.TrimSpace(cookie.Value); val != "" {
			return val, true
		}
	}
	return "", false
}

func hasJSONContentType(raw string) bool {
	if strings.TrimSpace(raw) == "" {
		return false
	}
	mediaType, _, err := mime.ParseMediaType(raw)
	if err != nil {
		return false
	}
	return strings.EqualFold(mediaType, "application/json")
}
