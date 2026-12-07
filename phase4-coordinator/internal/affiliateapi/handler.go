package affiliateapi

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/payout"
	"github.com/rs/zerolog"
)

const (
	// AffiliatePrefix mounts internal affiliate endpoints from gateway.
	AffiliatePrefix = "/internal/affiliate/"
	// PayoutAccountPrefix mounts internal Base USDC withdrawal endpoints.
	PayoutAccountPrefix = "/internal/payout-account/"

	AccountIDHeader    = "X-MacProvider-Affiliate-Account-ID"
	GitHubUserIDHeader = "X-MacProvider-GitHub-User-ID"
)

var (
	accountIDPattern  = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,128}$`)
	usdcAmountPattern = regexp.MustCompile(`^(\d+)(?:\.(\d{1,6}))?$`)
	appleChipPattern  = regexp.MustCompile(`^(?:apple\s+m[1-9](?:\s+(?:pro|max|ultra))?|apple\s+silicon|m[1-9](?:\s+(?:pro|max|ultra))?)$`)
	nvidiaChipPattern = regexp.MustCompile(`^(?:(?:nvidia|geforce|tesla|quadro)\b|rtx\s+\d{3,4}\b|(?:h100|h200|b100|b200|a100|a10g|l40s?|v100)\b)`)
	otherVendorRe     = regexp.MustCompile(`\b(?:amd|ryzen|epyc|intel|xeon|core|raspberry|celeron|pentium)\b`)
)

// ProviderHardwareInfo summarizes a node's hardware classification.
type ProviderHardwareInfo struct {
	ProviderID    string
	HardwareClass string // "apple_silicon", "nvidia", "other", "" (offline/unknown)
}

// Deps injects coordinator dependencies into the affiliate & payout-account handlers.
type Deps struct {
	GatewayServiceToken string
	VerifyingContract   string
	Store               *billing.Store
	OwnedProviderIDs    func(ctx context.Context, githubUserID int64) ([]string, error)
	ProviderHardware    func(providerID string) (hardwareClass string, known bool)
	Logger              zerolog.Logger
	Now                 func() time.Time
}

// Handler serves /internal/affiliate/* and /internal/payout-account/*.
type Handler struct {
	deps              Deps
	verifyingContract string
}

// NewHandler constructs an HTTP handler for affiliate and account withdrawal routes.
func NewHandler(deps Deps) *Handler {
	if deps.Now == nil {
		deps.Now = time.Now
	}
	vc := ""
	if raw := strings.TrimSpace(deps.VerifyingContract); raw != "" {
		if canon, err := payout.ParseAndCanonicalizeEIP55(raw); err == nil {
			vc = canon
		}
	}
	return &Handler{deps: deps, verifyingContract: vc}
}

// ClassifyChipHardware strictly classifies an attested chip/GPU identifier to
// "apple_silicon", "nvidia", or "other" using anchored patterns so arbitrary
// self-reported substrings cannot spoof node hardware eligibility (M2).
func ClassifyChipHardware(chip string) string {
	s := strings.Join(strings.Fields(strings.ToLower(strings.TrimSpace(chip))), " ")
	if s == "" {
		return ""
	}
	if otherVendorRe.MatchString(s) {
		return "other"
	}
	if nvidiaChipPattern.MatchString(s) {
		return "nvidia"
	}
	if appleChipPattern.MatchString(s) {
		return "apple_silicon"
	}
	return "other"
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if h.deps.GatewayServiceToken == "" || auth.GatewayInternalBearerMatches(r.Header, h.deps.GatewayServiceToken) == auth.BearerKindNone {
		writeError(w, http.StatusUnauthorized, "authentication_error", "unauthorized", "Unauthorized")
		return
	}
	if h.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "affiliate_unavailable", "Affiliate service unavailable")
		return
	}

	switch {
	case r.URL.Path == AffiliatePrefix+"click" && r.Method == http.MethodPost:
		h.handleClick(w, r)
	case strings.HasPrefix(r.URL.Path, AffiliatePrefix):
		accountID, ghID, ok := parseIdentityHeaders(w, r)
		if !ok {
			return
		}
		switch route := strings.TrimPrefix(r.URL.Path, AffiliatePrefix); {
		case route == "attribute" && r.Method == http.MethodPost:
			h.handleAttribute(w, r, accountID, ghID)
		case route == "me" && r.Method == http.MethodGet:
			h.handleDashboard(w, r, accountID, ghID)
		case route == "claim-code" && r.Method == http.MethodPost:
			h.handleClaimCode(w, r, accountID, ghID)
		case route == "convert-to-credit" && r.Method == http.MethodPost:
			h.handleConvertToCredit(w, r, accountID)
		default:
			writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not found")
		}
	case strings.HasPrefix(r.URL.Path, PayoutAccountPrefix):
		accountID, ghID, ok := parseIdentityHeaders(w, r)
		if !ok {
			return
		}
		switch route := strings.TrimPrefix(r.URL.Path, PayoutAccountPrefix); {
		case route == "summary" && r.Method == http.MethodGet:
			h.handlePayoutSummary(w, r, accountID, ghID)
		case route == "wallet-challenge" && r.Method == http.MethodPost:
			h.handleWalletChallenge(w, r, accountID)
		case route == "wallet" && r.Method == http.MethodPost:
			h.handleBindWallet(w, r, accountID, ghID)
		case route == "withdraw" && r.Method == http.MethodPost:
			h.handleWithdraw(w, r, accountID, ghID)
		default:
			writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not found")
		}
	default:
		writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not found")
	}
}

func parseIdentityHeaders(w http.ResponseWriter, r *http.Request) (accountID string, githubUserID int64, ok bool) {
	accts := r.Header.Values(AccountIDHeader)
	if len(accts) != 1 || !accountIDPattern.MatchString(accts[0]) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_account", "Invalid account")
		return "", 0, false
	}
	if ghRaw := strings.TrimSpace(r.Header.Get(GitHubUserIDHeader)); ghRaw != "" {
		id, err := strconv.ParseInt(ghRaw, 10, 64)
		if err != nil || id <= 0 {
			writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_github_user_id", "Invalid GitHub user id")
			return "", 0, false
		}
		githubUserID = id
	}
	return accts[0], githubUserID, true
}

func (h *Handler) handleClick(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Code string `json:"code"`
	}
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	recorded, err := h.deps.Store.RecordAffiliateClick(r.Context(), req.Code, h.deps.Now())
	if errors.Is(err, billing.ErrAffiliateDisabled) {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "affiliate_disabled", "Affiliate program is disabled")
		return
	}
	if err != nil {
		h.deps.Logger.Warn().Err(err).Msg("affiliate click failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "click_failed", "Could not record referral click")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"recorded": recorded})
}

func (h *Handler) handleAttribute(w http.ResponseWriter, r *http.Request, accountID string, ghID int64) {
	var req struct {
		Code         string `json:"code"`
		FirstClickAt string `json:"first_click_at"`
		Source       string `json:"source"`
	}
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	var firstClick time.Time
	if strings.TrimSpace(req.FirstClickAt) != "" {
		if ts, err := time.Parse(time.RFC3339, strings.TrimSpace(req.FirstClickAt)); err == nil {
			firstClick = ts
		} else if ts2, err2 := time.Parse(time.RFC3339Nano, strings.TrimSpace(req.FirstClickAt)); err2 == nil {
			firstClick = ts2
		} else {
			writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_timestamp", "first_click_at must be RFC3339")
			return
		}
	}
	attr, created, err := h.deps.Store.AttributeReferral(r.Context(), accountID, ghID, req.Code, firstClick, req.Source, h.deps.Now())
	switch {
	case errors.Is(err, billing.ErrAffiliateDisabled):
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "affiliate_disabled", "Affiliate program is disabled")
	case errors.Is(err, billing.ErrAffiliateInvalidCode):
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_referral_code", err.Error())
	case errors.Is(err, billing.ErrAffiliateNotFound):
		writeError(w, http.StatusNotFound, "invalid_request_error", "referral_code_not_found", "Referral code not found")
	case errors.Is(err, billing.ErrAffiliateSelfReferral):
		writeError(w, http.StatusForbidden, "invalid_request_error", "self_referral_blocked", "Self-referrals are not permitted")
	case errors.Is(err, billing.ErrAffiliateAlreadyActive):
		writeError(w, http.StatusConflict, "invalid_request_error", "already_funded_account", "Existing funded accounts cannot be retroactively attributed")
	case err != nil:
		h.deps.Logger.Warn().Err(err).Msg("affiliate attribution failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "attribution_failed", "Could not attribute referral")
	default:
		writeJSON(w, http.StatusOK, map[string]any{
			"attributed":        created,
			"referral_code":     attr.ReferralCode,
			"attributed_at_utc": attr.AttributedAtUTC,
			"expires_at_utc":    attr.ExpiresAtUTC,
			"blocked_reason":    attr.BlockedReason,
		})
	}
}

func (h *Handler) handleDashboard(w http.ResponseWriter, r *http.Request, accountID string, ghID int64) {
	dash, err := h.deps.Store.GetAffiliateDashboard(r.Context(), accountID, ghID, 50, h.deps.Now())
	if err != nil {
		h.deps.Logger.Warn().Err(err).Msg("affiliate dashboard failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "affiliate_unavailable", "Affiliate dashboard unavailable")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"enabled":                      dash.Enabled,
		"code":                         dash.Code,
		"is_vanity":                    dash.IsVanity,
		"share_url":                    dash.ShareURL,
		"tier":                         dash.Tier,
		"fleet_bps":                    dash.FleetBps,
		"routed_bps":                   dash.RoutedBps,
		"max_net_margin_share_bps":     dash.MaxNetMarginShareBps,
		"first_deposit_bonus_bps":      dash.FirstDepositBonusBps,
		"first_deposit_bonus_cap_usdc": formatUSDC(dash.FirstDepositBonusCap),
		"credit_conversion_bonus_bps":  dash.CreditConversionBonusBps,
		"min_withdrawal_usdc":          formatUSDC(dash.MinWithdrawalCredits),
		"settlement_hold_days":         dash.SettlementHoldDays,
		"partner_threshold":            dash.PartnerThreshold,
		"can_claim_vanity":             dash.CanClaimVanity,
		"clicks":                       dash.Clicks,
		"signups":                      dash.Signups,
		"active_paying_referrals":      dash.ActivePayingReferrals,
		"pending_credits":              dash.PendingCredits,
		"pending_usdc":                 formatUSDC(dash.PendingCredits),
		"available_credits":            dash.AvailableCredits,
		"available_usdc":               formatUSDC(dash.AvailableCredits),
		"converted_credits":            dash.ConvertedCredits,
		"converted_usdc":               formatUSDC(dash.ConvertedCredits),
		"withdrawn_credits":            dash.WithdrawnCredits,
		"withdrawn_usdc":               formatUSDC(dash.WithdrawnCredits),
		"lifetime_earned_credits":      dash.LifetimeEarnedCredits,
		"lifetime_earned_usdc":         formatUSDC(dash.LifetimeEarnedCredits),
		"convert_preview_usdc":         formatUSDC(dash.ConvertPreviewCredits),
		"attributed_by_code":           dash.AttributedByCode,
		"ledger":                       dash.Ledger,
		"conversions":                  dash.Conversions,
	})
}

func (h *Handler) handleClaimCode(w http.ResponseWriter, r *http.Request, accountID string, ghID int64) {
	var req struct {
		Code string `json:"code"`
	}
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	prof, err := h.deps.Store.ClaimVanityCode(r.Context(), accountID, ghID, req.Code, h.deps.Now())
	switch {
	case errors.Is(err, billing.ErrAffiliateDisabled):
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "affiliate_disabled", "Affiliate program is disabled")
	case errors.Is(err, billing.ErrAffiliateInvalidCode):
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_referral_code", err.Error())
	case errors.Is(err, billing.ErrAffiliatePartnerRequired):
		writeError(w, http.StatusForbidden, "invalid_request_error", "partner_required", "Reach Partner tier (5 active paying referrals) to unlock custom vanity links")
	case errors.Is(err, billing.ErrAffiliateCodeTaken):
		writeError(w, http.StatusConflict, "invalid_request_error", "referral_code_taken", "That vanity link is already claimed")
	case err != nil:
		h.deps.Logger.Warn().Err(err).Msg("affiliate claim code failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "claim_failed", "Could not claim vanity code")
	default:
		baseURL := strings.TrimRight(h.deps.Store.AffiliateConfig().PublicBaseURL, "/")
		writeJSON(w, http.StatusOK, map[string]any{
			"code":      prof.Code,
			"is_vanity": prof.IsVanity,
			"share_url": baseURL + "/?ref=" + prof.Code,
		})
	}
}

func (h *Handler) handleConvertToCredit(w http.ResponseWriter, r *http.Request, accountID string) {
	var req struct {
		AmountCredits int64  `json:"amount_credits"`
		AmountUSDC    string `json:"amount_usdc"`
		Amount        string `json:"amount"`
	}
	if err := decodeJSONOptional(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	credits, err := parseRequestedCredits(req.AmountCredits, req.AmountUSDC, req.Amount)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_amount", err.Error())
		return
	}
	conv, err := h.deps.Store.ConvertAffiliateToCredit(r.Context(), accountID, credits, h.deps.Now())
	switch {
	case errors.Is(err, billing.ErrAffiliateDisabled):
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "affiliate_disabled", "Affiliate program is disabled")
	case errors.Is(err, billing.ErrAffiliateInsufficientFunds):
		writeError(w, http.StatusBadRequest, "invalid_request_error", "insufficient_affiliate_balance", "No matured affiliate USDC balance available to convert")
	case err != nil:
		h.deps.Logger.Warn().Err(err).Msg("affiliate convert failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "convert_failed", "Could not convert affiliate balance")
	default:
		b, _ := h.deps.Store.PrepaidBalanceFor(r.Context(), accountID)
		writeJSON(w, http.StatusOK, map[string]any{
			"id":                    conv.ID,
			"commission_usdc":       formatUSDC(conv.CommissionCredits),
			"promo_credits_granted": formatUSDC(conv.PromoCreditsGranted),
			"credit_balance":        formatUSDC(b.PromoAvailable()),
			"available":             formatUSDC(b.Available()),
			"created_at_utc":        conv.CreatedAtUTC,
		})
	}
}

func (h *Handler) resolveEligibleProviders(ctx context.Context, githubUserID int64) (providerIDs []string, hardwareClasses []string, err error) {
	if githubUserID <= 0 || h.deps.OwnedProviderIDs == nil {
		return nil, nil, nil
	}
	owned, err := h.deps.OwnedProviderIDs(ctx, githubUserID)
	if err != nil {
		return nil, nil, err
	}
	seenHW := map[string]bool{}
	for _, pid := range owned {
		hw := ""
		if h.deps.ProviderHardware != nil {
			if cls, known := h.deps.ProviderHardware(pid); known {
				hw = cls
				_ = h.deps.Store.RecordProviderHardwareClass(ctx, pid, cls, h.deps.Now())
			}
		}
		if hw == "" {
			if persisted, found, lErr := h.deps.Store.LookupProviderHardwareClass(ctx, pid); lErr == nil && found {
				hw = persisted
			}
		}
		// Never default unknown/offline hardware to apple_silicon (M2).
		if hw != "apple_silicon" && hw != "nvidia" {
			continue
		}
		providerIDs = append(providerIDs, pid)
		if !seenHW[hw] {
			seenHW[hw] = true
			hardwareClasses = append(hardwareClasses, hw)
		}
	}
	return providerIDs, hardwareClasses, nil
}

func (h *Handler) handlePayoutSummary(w http.ResponseWriter, r *http.Request, accountID string, ghID int64) {
	pids, hws, err := h.resolveEligibleProviders(r.Context(), ghID)
	if err != nil {
		h.deps.Logger.Warn().Err(err).Msg("owned provider lookup failed")
		pids = nil
		hws = nil
	}
	sum, err := h.deps.Store.GetAccountPayoutSummary(r.Context(), accountID, ghID, pids, hws, h.deps.Now())
	if err != nil {
		h.deps.Logger.Warn().Err(err).Msg("payout summary failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "payout_summary_unavailable", "Payout summary unavailable")
		return
	}
	b, _ := h.deps.Store.PrepaidBalanceFor(r.Context(), accountID)
	writeJSON(w, http.StatusOK, map[string]any{
		"eligible":                    sum.Eligible,
		"payouts_enabled":             h.deps.Store.PayoutsEnabled(),
		"node_provider_eligible":      sum.NodeProviderEligible,
		"affiliate_eligible":          sum.AffiliateEligible,
		"hardware_classes":            sum.HardwareClasses,
		"owned_provider_ids":          sum.OwnedProviderIDs,
		"node_withdrawable_credits":   sum.NodeWithdrawableCredits,
		"node_withdrawable_usdc":      formatUSDC(sum.NodeWithdrawableCredits),
		"node_pending_credits":        sum.NodePendingCredits,
		"node_pending_usdc":           formatUSDC(sum.NodePendingCredits),
		"affiliate_available_credits": sum.AffiliateAvailableCredits,
		"affiliate_available_usdc":    formatUSDC(sum.AffiliateAvailableCredits),
		"affiliate_pending_credits":   sum.AffiliatePendingCredits,
		"affiliate_pending_usdc":      formatUSDC(sum.AffiliatePendingCredits),
		"total_withdrawable_credits":  sum.TotalWithdrawableCredits,
		"total_withdrawable_usdc":     formatUSDC(sum.TotalWithdrawableCredits),
		"min_withdrawal_credits":      sum.MinWithdrawalCredits,
		"min_withdrawal_usdc":         formatUSDC(sum.MinWithdrawalCredits),
		"usdc_available":              formatUSDC(b.USDCAvailable()),
		"credit_balance":              formatUSDC(b.PromoAvailable()),
		"bound_wallet":                sum.BoundWallet,
		"recent_withdrawals":          sum.RecentWithdrawals,
		"spend_order":                 sum.SpendOrder,
	})
}

func validateBindableBaseAddress(raw string) (string, error) {
	canon, err := payout.ParseAndCanonicalizeEIP55(raw)
	if err != nil {
		return "", err
	}
	if strings.EqualFold(canon, "0x0000000000000000000000000000000000000000") ||
		strings.EqualFold(canon, payout.USDCContractAddressBase) {
		return "", errors.New("address cannot be zero or the Base USDC contract")
	}
	return canon, nil
}

func (h *Handler) handleWalletChallenge(w http.ResponseWriter, r *http.Request, accountID string) {
	if h.verifyingContract == "" {
		writeError(w, http.StatusServiceUnavailable, "server_error", "verifying_contract_unset", "Payout wallet binding is not configured on this coordinator")
		return
	}
	var req struct {
		Wallet string `json:"wallet"`
	}
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	canon, err := validateBindableBaseAddress(req.Wallet)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_wallet", err.Error())
		return
	}
	ch, err := h.deps.Store.CreatePayoutWalletChallenge(r.Context(), accountID, canon, h.deps.Now())
	if err != nil {
		h.deps.Logger.Warn().Err(err).Msg("wallet challenge failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "challenge_failed", "Could not create wallet binding challenge")
		return
	}
	tsUtc := uint64(h.deps.Now().UTC().Unix())
	typedData := map[string]any{
		"types": map[string]any{
			"EIP712Domain": []map[string]string{
				{"name": "name", "type": "string"},
				{"name": "version", "type": "string"},
				{"name": "chainId", "type": "uint256"},
				{"name": "verifyingContract", "type": "address"},
			},
			"AccountPayoutWalletBinding": []map[string]string{
				{"name": "accountId", "type": "string"},
				{"name": "address", "type": "address"},
				{"name": "chain", "type": "string"},
				{"name": "nonce", "type": "bytes32"},
				{"name": "tsUtc", "type": "uint64"},
			},
		},
		"primaryType": "AccountPayoutWalletBinding",
		"domain": map[string]any{
			"name":              "malibu-payout",
			"version":           "1",
			"chainId":           payout.PayoutChainID,
			"verifyingContract": h.verifyingContract,
		},
		"message": map[string]any{
			"accountId": accountID,
			"address":   canon,
			"chain":     "base-mainnet",
			"nonce":     ch.Nonce,
			"tsUtc":     tsUtc,
		},
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"challenge":          ch,
		"ts_utc":             tsUtc,
		"verifying_contract": h.verifyingContract,
		"typed_data":         typedData,
	})
}

func (h *Handler) handleBindWallet(w http.ResponseWriter, r *http.Request, accountID string, ghID int64) {
	if h.verifyingContract == "" {
		writeError(w, http.StatusServiceUnavailable, "server_error", "verifying_contract_unset", "Payout wallet binding is not configured on this coordinator")
		return
	}
	var req struct {
		Wallet    string `json:"wallet"`
		Chain     string `json:"chain"`
		Nonce     string `json:"nonce"`
		TsUtc     uint64 `json:"ts_utc"`
		Signature string `json:"signature"`
	}
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	canon, err := validateBindableBaseAddress(req.Wallet)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_wallet", err.Error())
		return
	}
	if strings.TrimSpace(req.Chain) == "" {
		req.Chain = "base-mainnet"
	}
	if req.Chain != "base-mainnet" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_chain", "Only base-mainnet is supported")
		return
	}
	nonce32, err := payout.DecodeNonce32(req.Nonce)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_nonce", err.Error())
		return
	}
	nowUnix := h.deps.Now().UTC().Unix()
	if req.TsUtc == 0 || int64(req.TsUtc) > nowUnix+120 || nowUnix-int64(req.TsUtc) > 900 {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_timestamp", "Signature timestamp expired")
		return
	}
	digest, err := payout.VerifyAccountWalletEIP712(payout.AccountWalletEIP712Inputs{
		AccountID:         accountID,
		CanonicalAddr:     canon,
		Chain:             "base-mainnet",
		Nonce32:           nonce32,
		TsUtc:             req.TsUtc,
		VerifyingContract: h.verifyingContract,
	}, req.Signature)
	if err != nil {
		writeError(w, http.StatusForbidden, "invalid_request_error", "signature_mismatch", "EIP-712 wallet signature verification failed")
		return
	}
	if err := h.deps.Store.ConsumePayoutWalletChallenge(r.Context(), accountID, canon, req.Nonce, h.deps.Now()); err != nil {
		writeError(w, http.StatusConflict, "invalid_request_error", "invalid_challenge", "Wallet binding challenge is invalid or expired")
		return
	}
	bound, err := h.deps.Store.BindAccountPayoutWallet(
		r.Context(), accountID, ghID, canon, req.Nonce, req.Signature, "0x"+hex.EncodeToString(digest[:]), h.deps.Now(),
	)
	if err != nil {
		h.deps.Logger.Warn().Err(err).Msg("bind payout wallet failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "bind_wallet_failed", "Could not bind payout wallet")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"bound_wallet": bound})
}

func (h *Handler) handleWithdraw(w http.ResponseWriter, r *http.Request, accountID string, ghID int64) {
	if !h.deps.Store.PayoutsEnabled() {
		writeError(w, http.StatusServiceUnavailable, "server_error", "payouts_disabled", "Base USDC withdrawal payouts are temporarily paused while automated settlement is disabled")
		return
	}
	var req struct {
		AmountCredits int64  `json:"amount_credits"`
		AmountUSDC    string `json:"amount_usdc"`
		Amount        string `json:"amount"`
	}
	if err := decodeJSONOptional(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	credits, err := parseRequestedCredits(req.AmountCredits, req.AmountUSDC, req.Amount)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_amount", err.Error())
		return
	}
	pids, _, err := h.resolveEligibleProviders(r.Context(), ghID)
	if err != nil {
		h.deps.Logger.Warn().Err(err).Msg("owned provider lookup failed on withdraw")
		pids = nil
	}
	wd, err := h.deps.Store.RequestUSDCWithdrawal(r.Context(), accountID, ghID, pids, credits, h.deps.Now())
	switch {
	case errors.Is(err, billing.ErrPayoutWalletNotBound):
		writeError(w, http.StatusBadRequest, "invalid_request_error", "payout_wallet_required", "Bind a Base USDC wallet with EIP-712 before withdrawing")
	case errors.Is(err, billing.ErrWithdrawalNotEligible):
		writeError(w, http.StatusForbidden, "invalid_request_error", "withdrawal_not_eligible", "Withdrawals are enabled for Apple Silicon/NVIDIA node providers and Affiliate USDC earners")
	case errors.Is(err, billing.ErrAffiliateInsufficientFunds):
		writeError(w, http.StatusBadRequest, "invalid_request_error", "insufficient_withdrawable_balance", "Requested amount exceeds withdrawable Base USDC")
	case errors.Is(err, billing.ErrAffiliateBelowMinimum):
		writeError(w, http.StatusBadRequest, "invalid_request_error", "below_minimum_withdrawal", "Requested amount is below minimum Base USDC withdrawal")
	case err != nil:
		h.deps.Logger.Warn().Err(err).Msg("withdraw USDC failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "withdrawal_failed", "Could not submit withdrawal request")
	default:
		writeJSON(w, http.StatusCreated, map[string]any{
			"withdrawal":     wd,
			"total_usdc":     formatUSDC(wd.TotalCredits),
			"node_usdc":      formatUSDC(wd.NodeCredits),
			"affiliate_usdc": formatUSDC(wd.AffiliateCredits),
			"fee_usdc":       "0.000000",
			"arrival_notice": "Queued for Base USDC payout processing",
		})
	}
}

func parseRequestedCredits(direct int64, usdcAlt, rawUSDC string) (int64, error) {
	if direct > 0 {
		return direct, nil
	}
	val := strings.TrimSpace(usdcAlt)
	if val == "" {
		val = strings.TrimSpace(rawUSDC)
	}
	if val == "" {
		return 0, nil // 0 means consume/withdraw full available balance
	}
	m := usdcAmountPattern.FindStringSubmatch(val)
	if m == nil {
		return 0, errors.New("amount must be a non-negative USDC decimal")
	}
	units, err := strconv.ParseInt(m[1]+(m[2] + "000000")[:6], 10, 64)
	if err != nil || units <= 0 {
		return 0, errors.New("amount must be positive")
	}
	return units, nil
}

func decodeJSON(body io.Reader, dst any) error {
	dec := json.NewDecoder(io.LimitReader(body, 64<<10))
	dec.DisallowUnknownFields()
	return dec.Decode(dst)
}

func decodeJSONOptional(body io.Reader, dst any) error {
	raw, err := io.ReadAll(io.LimitReader(body, 64<<10))
	if err != nil {
		return err
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return nil
	}
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	return dec.Decode(dst)
}

func formatUSDC(units int64) string {
	return new(big.Rat).SetFrac64(units, 1_000_000).FloatString(6)
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func writeError(w http.ResponseWriter, status int, typ, code, message string) {
	writeJSON(w, status, map[string]any{"error": map[string]string{
		"type": typ, "code": code, "message": fmt.Sprintf("%s", message),
	}})
}
