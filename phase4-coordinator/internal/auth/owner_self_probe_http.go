package auth

import (
	"encoding/json"
	"math"
	"net/http"
	"strconv"
	"strings"
	"time"
)

type ownerSelfProbeRequest struct {
	ProviderID string `json:"provider_id"`
}

// NewOwnerSelfProbeHandler serves POST /v1/providers/owner-self-probe
// (Related: #2560 Track 4a).
//
// Callers authenticate with their portal GitHub session (mp_session cookie or
// Authorization: Bearer <mp_session>). The handler verifies provider ownership
// via provider_ownership, enforces the per-provider sliding-window rate limit,
// and returns an explicit zero-charge / zero-credit / zero-emission verdict.
func NewOwnerSelfProbeHandler(store *Store, gate *OwnerSelfProbeGate) http.Handler {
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
		sessionID := ownerSelfProbeSessionID(r)
		if sessionID == "" {
			writePortalSessionJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
			return
		}
		now := time.Now().UTC()
		sess, ok, err := store.LoadMPSession(r.Context(), sessionID, now)
		if err != nil {
			writePortalSessionJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
			return
		}
		if !ok || sess.GitHubUserID <= 0 {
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
		if providerID == "" {
			writePortalSessionJSON(w, http.StatusBadRequest, map[string]any{"error": "provider_id_required"})
			return
		}

		decision, err := gate.Authorize(r.Context(), store, providerID, sess.GitHubUserID, now)
		if err != nil {
			writePortalSessionJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
			return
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

		writePortalSessionJSON(w, http.StatusOK, map[string]any{
			"allowed":         true,
			"provider_id":     providerID,
			"owner_self_test": true,
			"zero_charge":     decision.ZeroCharge,
			"zero_credit":     decision.ZeroCredit,
			"zero_emission":   decision.ZeroEmission,
		})
	})
}

func ownerSelfProbeSessionID(r *http.Request) string {
	if bearer := bearerFromAuthorization(r.Header.Get("Authorization")); bearer != "" {
		return bearer
	}
	if cookie, err := r.Cookie("mp_session"); err == nil {
		return strings.TrimSpace(cookie.Value)
	}
	return ""
}
