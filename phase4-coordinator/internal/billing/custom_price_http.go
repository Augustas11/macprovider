package billing

import (
	"encoding/json"
	"errors"
	"mime"
	"net/http"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/session"
)

type customPricePutRequest struct {
	ModelID                    string `json:"model_id"`
	PromptPerMillionMicros     int64  `json:"prompt_per_million_micros"`
	CachedPerMillionMicros     int64  `json:"cached_per_million_micros"`
	CompletionPerMillionMicros int64  `json:"completion_per_million_micros"`
}

// NewCustomPricesListHandler serves GET /v1/custom-prices (read-only listing
// of host-priced custom model schedules and pending 24h price-change notices
// for console.malibu.tech and portal.malibu.tech, Related: #2560 Track 4b).
func NewCustomPricesListHandler(priceStore *CustomPriceStore) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", http.MethodGet)
			writeCustomPriceJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "method_not_allowed"})
			return
		}
		if priceStore == nil {
			writeCustomPriceJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "unavailable"})
			return
		}
		providerID := strings.TrimSpace(r.URL.Query().Get("provider_id"))
		records, err := priceStore.ListCustomPrices(r.Context(), providerID, time.Now().UTC())
		if err != nil {
			writeCustomPriceJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
			return
		}
		writeCustomPriceJSON(w, http.StatusOK, map[string]any{
			"custom_prices": records,
			"notice_hours":  int(CustomPriceNoticeDelay / time.Hour),
		})
	})
}

// NewProviderCustomPriceHandler serves GET and PUT /v1/providers/{provider_id}/custom-price
// (Related: #2560 Tracks 4b & 5a).
//
// PUT requires a verified portal GitHub session owning provider_id (with
// Content-Type: application/json + Sec-Fetch-Site: same-origin CSRF guards on
// cookie auth). Provider host tokens are explicitly rejected with 403
// token_scope_insufficient.
func NewProviderCustomPriceHandler(priceStore *CustomPriceStore, authStore *auth.Store) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if priceStore == nil || authStore == nil {
			writeCustomPriceJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "unavailable"})
			return
		}
		providerID := strings.TrimSpace(r.PathValue("provider_id"))
		if providerID == "" {
			writeCustomPriceJSON(w, http.StatusBadRequest, map[string]any{"error": "provider_id_required"})
			return
		}
		switch r.Method {
		case http.MethodGet:
			records, err := priceStore.ListCustomPrices(r.Context(), providerID, time.Now().UTC())
			if err != nil {
				writeCustomPriceJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
				return
			}
			writeCustomPriceJSON(w, http.StatusOK, map[string]any{
				"provider_id":   providerID,
				"custom_prices": records,
				"notice_hours":  int(CustomPriceNoticeDelay / time.Hour),
			})
		case http.MethodPut:
			sessionID, usedCookie := customPriceSessionID(r)
			if sessionID == "" {
				writeCustomPriceJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
				return
			}
			if usedCookie {
				if !isCustomPriceJSONContentType(r.Header.Get("Content-Type")) {
					writeCustomPriceJSON(w, http.StatusUnsupportedMediaType, map[string]any{"error": "json_content_type_required"})
					return
				}
				if sfs := strings.ToLower(strings.TrimSpace(r.Header.Get("Sec-Fetch-Site"))); sfs != "" && sfs != "same-origin" {
					writeCustomPriceJSON(w, http.StatusForbidden, map[string]any{"error": "csrf_rejected"})
					return
				}
			}
			now := time.Now().UTC()
			sess, ok, err := authStore.LoadMPSession(r.Context(), sessionID, now)
			if err != nil {
				writeCustomPriceJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
				return
			}
			if !ok || sess.GitHubUserID <= 0 {
				if !usedCookie {
					if _, scope, valid, tokErr := authStore.ValidateTokenWithScope(r.Context(), sessionID); tokErr == nil && valid && !auth.ScopeAllowsAccountMutation(scope) {
						writeCustomPriceJSON(w, http.StatusForbidden, map[string]any{"error": "token_scope_insufficient"})
						return
					}
				}
				writeCustomPriceJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
				return
			}
			owned, err := authStore.IsProviderOwnedByGitHubUser(r.Context(), providerID, sess.GitHubUserID)
			if err != nil {
				writeCustomPriceJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
				return
			}
			if !owned {
				writeCustomPriceJSON(w, http.StatusForbidden, map[string]any{"error": "not_provider_owner"})
				return
			}

			var body customPricePutRequest
			dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<12))
			if err := dec.Decode(&body); err != nil {
				writeCustomPriceJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_request"})
				return
			}
			modelID := strings.TrimSpace(body.ModelID)
			if modelID == "" {
				writeCustomPriceJSON(w, http.StatusBadRequest, map[string]any{"error": "model_id_required"})
				return
			}
			quote := CustomPriceQuote{
				PromptPerMillionMicros:     body.PromptPerMillionMicros,
				CachedPerMillionMicros:     body.CachedPerMillionMicros,
				CompletionPerMillionMicros: body.CompletionPerMillionMicros,
			}
			rec, err := priceStore.UpsertCustomPrice(r.Context(), providerID, modelID, quote, now)
			if err != nil {
				if errors.Is(err, ErrNegativeCustomPrice) || errors.Is(err, ErrCustomPriceExceedsMax) || errors.Is(err, ErrCustomPriceRowLimitExceeded) {
					writeCustomPriceJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
					return
				}
				writeCustomPriceJSON(w, http.StatusInternalServerError, map[string]any{"error": "internal_error"})
				return
			}
			writeCustomPriceJSON(w, http.StatusOK, rec)
		default:
			w.Header().Set("Allow", "GET, PUT")
			writeCustomPriceJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "method_not_allowed"})
		}
	})
}

func customPriceSessionID(r *http.Request) (string, bool) {
	if raw := strings.TrimSpace(r.Header.Get("Authorization")); len(raw) > 7 && strings.EqualFold(raw[:7], "Bearer ") {
		if tok := strings.TrimSpace(raw[7:]); tok != "" {
			return tok, false
		}
	}
	if cookie, err := r.Cookie(session.Name); err == nil {
		if val := strings.TrimSpace(cookie.Value); val != "" {
			return val, true
		}
	}
	return "", false
}

func isCustomPriceJSONContentType(raw string) bool {
	if strings.TrimSpace(raw) == "" {
		return false
	}
	mediaType, _, err := mime.ParseMediaType(raw)
	if err != nil {
		return false
	}
	return strings.EqualFold(mediaType, "application/json")
}

func writeCustomPriceJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
