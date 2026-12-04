package buyer

import (
	"context"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/poolmanifest"
)

// SPEC-050 allowance admission on the coordinator chat hop. The gateway sends
// these internal headers (stripped from buyers at its ingress) only for
// API-key plaintext and relay-blind requests. The coordinator admits the
// request against the account's allowance before any provider is dispatched
// and tells the gateway the funding in its response headers.
const (
	allowanceModelHeader        = "X-MacProvider-Internal-Allowance-Model"
	allowanceInputTokensHeader  = "X-MacProvider-Internal-Allowance-Input-Tokens"
	allowanceOutputTokensHeader = "X-MacProvider-Internal-Allowance-Output-Tokens"
	allowanceRequiredHeader     = "X-MacProvider-Internal-Allowance-Required"
	allowanceDayHeader          = "X-MacProvider-Internal-Allowance-Day"
	allowanceFundingHeader      = "X-MacProvider-Internal-Allowance-Funding"
	allowanceActiveHeader       = "X-MacProvider-Internal-Allowance-Active"

	// allowanceHookTimeout bounds the admission and close writes so a slow
	// billing database never holds a chat request.
	allowanceHookTimeout = 2 * time.Second
	maxAllowanceTokens   = 1_000_000_000
)

func parseAllowanceTokens(raw string) (int64, bool) {
	v, err := strconv.ParseInt(strings.TrimSpace(raw), 10, 64)
	if err != nil || v < 0 || v > maxAllowanceTokens || strconv.FormatInt(v, 10) != strings.TrimSpace(raw) {
		return 0, false
	}
	return v, true
}

// admitAllowance runs SPEC-050-R007 admission for a gateway-authenticated
// request that carries the allowance headers. It returns false after writing
// a refusal; the caller must then stop. A request the gateway marked
// allowance-only (its paid quota is spent) fails closed: if admission cannot
// run for any reason it is refused before dispatch (SPEC-050-R014).
func (s *Server) admitAllowance(w http.ResponseWriter, r *http.Request, rec *billingRecorder, accountID, externalRequestID string, hasAuthenticatedAccount bool) bool {
	required := strings.TrimSpace(r.Header.Get(allowanceRequiredHeader)) == "1"
	model := strings.TrimSpace(r.Header.Get(allowanceModelHeader))
	unavailable := func(reason string) bool {
		if !required {
			return true
		}
		s.log.Warn().Str("request_id", externalRequestID).Str("reason", reason).Msg("allowance-only request refused: admission unavailable")
		rec.logBuyerFailure(http.StatusServiceUnavailable, "allowance admission unavailable")
		writeError(w, http.StatusServiceUnavailable, "allowance_unavailable", "Allowance is unavailable; retry shortly")
		return false
	}
	if model == "" && !required {
		return true
	}
	if !hasAuthenticatedAccount || accountID == "" || externalRequestID == "" {
		return unavailable("no gateway account context")
	}
	if model == "" || len(model) > 256 {
		return unavailable("invalid model header")
	}
	billingStore, _, _ := s.billingState()
	if billingStore == nil {
		return unavailable("no billing store")
	}
	input, okIn := parseAllowanceTokens(r.Header.Get(allowanceInputTokensHeader))
	output, okOut := parseAllowanceTokens(r.Header.Get(allowanceOutputTokensHeader))
	if !okIn || !okOut {
		return unavailable("invalid token headers")
	}
	ctx, cancel := context.WithTimeout(r.Context(), allowanceHookTimeout)
	defer cancel()
	// SPEC-052: a retry of a request the prepaid balance already pays for stays
	// on it; a new one uses the balance only after the free sources refused.
	prepaid := func(canStart bool) (decided, ok bool) {
		d, err := billingStore.AdmitPrepaid(ctx, accountID, externalRequestID, model, s.prepaidCreditBound(model, input, output), canStart, s.now())
		switch {
		case err != nil:
			s.log.Warn().Err(err).Str("request_id", externalRequestID).Msg("prepaid admission failed")
			return true, unavailable("prepaid store error")
		case d.Held:
			// The gateway treats it as an allowance: paid for outside the
			// daily quota.
			w.Header().Set(allowanceFundingHeader, billing.AllowanceFundingAllowance)
			rec.prepaid = true
			return true, true
		case d.Short:
			msg := "Prepaid balance is too low for this request; add funds at /v1/balance/topup or lower max_tokens"
			rec.logBuyerFailure(http.StatusPaymentRequired, msg)
			writeErrorTyped(w, http.StatusPaymentRequired, "insufficient_quota", "insufficient_balance", msg)
			return true, false
		}
		return false, false
	}
	if decided, ok := prepaid(false); decided {
		return ok
	}
	decision, err := billingStore.AdmitAllowance(ctx, billing.AllowanceAdmission{
		AccountID: accountID, RequestID: externalRequestID, Model: model,
		BoundCredits: s.AllowanceCreditBound(model, input, output), Required: required, Now: s.now(),
		Day: strings.TrimSpace(r.Header.Get(allowanceDayHeader)),
	})
	if err != nil {
		s.log.Warn().Err(err).Str("request_id", externalRequestID).Msg("allowance admission failed")
		return unavailable("admission store error")
	}
	active := "0"
	if decision.HasAllowance {
		active = "1"
	}
	w.Header().Set(allowanceActiveHeader, active)
	if decision.Funding == billing.AllowanceFundingRefused {
		if required && decision.OverageEnabled {
			if decided, ok := prepaid(true); decided {
				return ok
			}
		}
		code, msg := "allowance_exhausted", "Daily allowance exhausted and overage is off"
		if required && decision.OverageEnabled {
			code, msg = "quota_exhausted", "Quota exhausted"
		}
		w.Header().Set("X-RateLimit-Reset", strconv.FormatInt(decision.ResetAt.Unix(), 10))
		rec.logBuyerFailure(http.StatusTooManyRequests, msg)
		// insufficient_quota, not the default 429 type: both codes refill only
		// at X-RateLimit-Reset, and Codex reports a 429 of this type as its
		// quota error rather than as a generic retry-limit failure.
		writeErrorTyped(w, http.StatusTooManyRequests, "insufficient_quota", code, msg)
		return false
	}
	w.Header().Set(allowanceFundingHeader, decision.Funding)
	if decision.HasAllowance {
		rec.allowanceFunding = decision.Funding
	}
	return true
}

// prepaidCreditBound prices a pool model at its signed entry, not at the global
// rate card.
func (s *Server) prepaidCreditBound(model string, input, output int64) int64 {
	poolID, _, ok := poolmanifest.ParsePoolModelID(model)
	if !ok || s.trustPools == nil {
		return s.AllowanceCreditBound(model, input, output)
	}
	builds := poolModelBuilds(model, poolID, s.trustPools.Snapshot(poolID))
	if len(builds) == 0 {
		return s.AllowanceCreditBound(model, input, output)
	}
	price := builds[0].Pricing
	return billing.AllowanceCreditBound(billing.RateCardEntry{
		PromptCreditsPerMtok:     int64(price.PromptRatePerMtok),
		CompletionCreditsPerMtok: int64(price.CompletionRatePerMtok),
	}, s.economicsSnapshotForModel(model).multiplierPPM, input, output)
}

// closeAllowance records the request's per-attempt split and allowance spend
// once the handler is done with every attempt (SPEC-050-R008). A failure is
// left to the reaper, which closes stale holds.
func (s *Server) closeAllowance(rec *billingRecorder, accountID, externalRequestID string) {
	if rec.allowanceFunding == "" && !rec.prepaid {
		return
	}
	billingStore, _, _ := s.billingState()
	if billingStore == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), allowanceHookTimeout)
	defer cancel()
	if rec.prepaid {
		if err := billingStore.ClosePrepaidHold(ctx, accountID, externalRequestID, s.now()); err != nil {
			s.log.Warn().Err(err).Str("request_id", externalRequestID).Msg("prepaid close failed; it is closed when this process ends")
		}
		return
	}
	if err := billingStore.CloseAllowanceReservation(ctx, accountID, externalRequestID, s.now()); err != nil {
		s.log.Warn().Err(err).Str("request_id", externalRequestID).Msg("allowance close failed; the reaper will close it")
	}
}

// AllowanceCreditBound prices a request's SPEC-050 credit bound at the rate
// card in force (billing.AllowanceCreditBound).
func (s *Server) AllowanceCreditBound(model string, promptTokens, completionTokens int64) int64 {
	economics := s.economicsSnapshotForModel(model)
	return billing.AllowanceCreditBound(economics.rateEntry, economics.multiplierPPM, promptTokens, completionTokens)
}
