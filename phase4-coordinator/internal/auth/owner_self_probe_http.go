package auth

import (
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
}

// NewOwnerSelfProbeHandler serves POST /v1/providers/owner-self-probe
// (Related: #2560 Track 4a).
//
// Callers authenticate with their portal GitHub session (__Host-mp_session
// cookie or Authorization: Bearer <session_id>). Per SPEC-014 v0.11, the
// deprecated legacy mp_session cookie is never accepted. Cookie-authenticated
// POSTs enforce Content-Type: application/json and Sec-Fetch-Site: same-origin
// to prevent cross-origin form CSRF.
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
