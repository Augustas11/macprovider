package routedbilling

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/rs/zerolog"
)

const (
	// Prefix is the internal coordinator route prefix for Phase A routed billing.
	Prefix = "/internal/routed-billing/"

	maxRequestBodyBytes = 64 << 10
)

type Store interface {
	AdmitRoutedHold(ctx context.Context, in billing.RoutedHoldAdmission) (billing.RoutedHold, error)
	CloseRoutedHold(ctx context.Context, in billing.RoutedCloseInput) (billing.RoutedCharge, error)
}

type Config struct {
	GatewayServiceToken string
	RewardsConfig       func() config.RewardsConfig
	Logger              zerolog.Logger
}

type Service struct {
	cfg   Config
	store Store
	now   func() time.Time
}

func New(cfg Config, store Store) *Service {
	return &Service{
		cfg:   cfg,
		store: store,
		now:   func() time.Time { return time.Now().UTC() },
	}
}

type admitRequest struct {
	AccountID            string `json:"account_id"`
	RequestID            string `json:"request_id"`
	Model                string `json:"model"`
	Funding              string `json:"funding"`
	Day                  string `json:"day"`
	MaxPromptTokensBound int64  `json:"max_prompt_tokens_bound"`
	MaxOutputTokensBound int64  `json:"max_output_tokens_bound"`
}

type admitResponse struct {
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

type closeRequest struct {
	HoldID           string `json:"hold_id"`
	PromptTokens     int64  `json:"prompt_tokens"`
	CompletionTokens int64  `json:"completion_tokens"`
	UseBound         bool   `json:"use_bound"`
	SettleReason     string `json:"settle_reason"`
}

type closeResponse struct {
	ChargeID         int64  `json:"charge_id"`
	HoldID           string `json:"hold_id"`
	RequestID        string `json:"request_id"`
	Funding          string `json:"funding"`
	PromptTokens     int64  `json:"prompt_tokens"`
	CompletionTokens int64  `json:"completion_tokens"`
	GrossCredits     int64  `json:"gross_credits"`
	ProviderCredits  int64  `json:"provider_credits"`
	OperatorCredits  int64  `json:"operator_credits"`
	SettleReason     string `json:"settle_reason"`
}

func (s *Service) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if s.cfg.GatewayServiceToken == "" || auth.GatewayInternalBearerMatches(r.Header, s.cfg.GatewayServiceToken) == auth.BearerKindNone {
		writeError(w, http.StatusUnauthorized, "authentication_error", "unauthorized", "Unauthorized")
		return
	}
	if s.store == nil {
		writeError(w, http.StatusServiceUnavailable, "server_error", "routed_billing_unavailable", "Routed billing store unavailable")
		return
	}
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	switch strings.TrimPrefix(r.URL.Path, Prefix) {
	case "admit":
		s.handleAdmit(w, r)
	case "close":
		s.handleClose(w, r)
	default:
		writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not found")
	}
}

func (s *Service) handleAdmit(w http.ResponseWriter, r *http.Request) {
	var req admitRequest
	if err := decodeStrictJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request_body", "Invalid JSON request body")
		return
	}
	req.Model = strings.TrimSpace(req.Model)
	if req.AccountID == "" || req.RequestID == "" || req.Model == "" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request", "account_id, request_id, and model are required")
		return
	}
	if s.cfg.RewardsConfig == nil {
		writeError(w, http.StatusServiceUnavailable, "server_error", "routed_billing_unavailable", "Rate card unavailable")
		return
	}
	rewards := s.cfg.RewardsConfig()
	matchedKey, entry := billing.RateKeyFor(rewards.RateCard, req.Model)
	if matchedKey == "" || matchedKey == "default" || entry.PromptCreditsPerMtok <= 0 || entry.CompletionCreditsPerMtok <= 0 {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "routed_model_unpriced", "Routed model has no active positive rate-card row")
		return
	}
	multiplierPPM := billing.ParseMultiplierPPM(rewards.GlobalMultiplier)
	if multiplierPPM <= 0 {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "routed_model_unpriced", "Rate multiplier must be positive")
		return
	}
	hold, err := s.store.AdmitRoutedHold(r.Context(), billing.RoutedHoldAdmission{
		AccountID:           req.AccountID,
		RequestID:           req.RequestID,
		Model:               req.Model,
		NormalizedModel:     matchedKey,
		Funding:             req.Funding,
		Day:                 req.Day,
		MaxPromptTokens:     req.MaxPromptTokensBound,
		MaxOutputTokens:     req.MaxOutputTokensBound,
		PromptRatePerMtok:   entry.PromptCreditsPerMtok,
		CompletionRateMtok:  entry.CompletionCreditsPerMtok,
		GlobalMultiplierPPM: multiplierPPM,
		Now:                 s.now(),
	})
	if err != nil {
		switch {
		case errors.Is(err, billing.ErrRoutedInsufficientPrepaid):
			writeError(w, http.StatusPaymentRequired, "insufficient_balance", "insufficient_balance", "Insufficient prepaid balance")
		case errors.Is(err, billing.ErrRoutedAllowanceExhausted):
			writeError(w, http.StatusTooManyRequests, "insufficient_quota", "allowance_exhausted", "Daily stake allowance exhausted")
		case errors.Is(err, billing.ErrRoutedBillingUnsupported):
			writeError(w, http.StatusForbidden, "permission_error", "routed_model_billing_unsupported", "Account billing mode is unsupported on routed models")
		case errors.Is(err, billing.ErrRoutedHoldConflict):
			writeError(w, http.StatusConflict, "invalid_request_error", "routed_hold_conflict", err.Error())
		case errors.Is(err, billing.ErrRoutedInvalid):
			writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request", err.Error())
		default:
			s.cfg.Logger.Warn().Err(err).Str("account_id", req.AccountID).Str("request_id", req.RequestID).Msg("routed billing admit failed")
			writeError(w, http.StatusServiceUnavailable, "server_error", "routed_billing_unavailable", "Routed billing unavailable")
		}
		return
	}
	writeJSON(w, http.StatusOK, admitResponse{
		HoldID:              hold.HoldID,
		AccountID:           hold.AccountID,
		RequestID:           hold.RequestID,
		Model:               hold.Model,
		NormalizedModel:     hold.NormalizedModel,
		Funding:             hold.Funding,
		Day:                 hold.Day,
		BoundCredits:        hold.BoundCredits,
		PromptRatePerMtok:   hold.PromptRatePerMtok,
		CompletionRateMtok:  hold.CompletionRateMtok,
		GlobalMultiplierPPM: hold.GlobalMultiplierPPM,
	})
}

func (s *Service) handleClose(w http.ResponseWriter, r *http.Request) {
	var req closeRequest
	if err := decodeStrictJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request_body", "Invalid JSON request body")
		return
	}
	charge, err := s.store.CloseRoutedHold(r.Context(), billing.RoutedCloseInput{
		HoldID:           req.HoldID,
		PromptTokens:     req.PromptTokens,
		CompletionTokens: req.CompletionTokens,
		UseBound:         req.UseBound,
		SettleReason:     req.SettleReason,
		Now:              s.now(),
	})
	if err != nil {
		switch {
		case errors.Is(err, billing.ErrRoutedHoldNotFound):
			writeError(w, http.StatusNotFound, "invalid_request_error", "routed_hold_not_found", "Routed hold not found")
		case errors.Is(err, billing.ErrRoutedHoldConflict):
			writeError(w, http.StatusConflict, "invalid_request_error", "routed_hold_conflict", err.Error())
		case errors.Is(err, billing.ErrRoutedInvalid):
			writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request", err.Error())
		default:
			s.cfg.Logger.Warn().Err(err).Str("hold_id", req.HoldID).Msg("routed billing close failed")
			writeError(w, http.StatusServiceUnavailable, "server_error", "routed_billing_unavailable", "Routed billing unavailable")
		}
		return
	}
	writeJSON(w, http.StatusOK, closeResponse{
		ChargeID:         charge.ChargeID,
		HoldID:           charge.HoldID,
		RequestID:        charge.RequestID,
		Funding:          charge.Funding,
		PromptTokens:     charge.PromptTokens,
		CompletionTokens: charge.CompletionTokens,
		GrossCredits:     charge.GrossCredits,
		ProviderCredits:  charge.ProviderCredits,
		OperatorCredits:  charge.OperatorCredits,
		SettleReason:     charge.SettleReason,
	})
}

func decodeStrictJSON(r *http.Request, dst any) error {
	dec := json.NewDecoder(io.LimitReader(r.Body, maxRequestBodyBytes))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	if err := dec.Decode(&struct{}{}); err != io.EOF {
		return errors.New("trailing JSON content")
	}
	return nil
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func writeError(w http.ResponseWriter, status int, typ, code, message string) {
	writeJSON(w, status, map[string]any{"error": map[string]string{"type": typ, "code": code, "message": message}})
}
