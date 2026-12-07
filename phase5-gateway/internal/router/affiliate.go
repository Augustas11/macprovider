package router

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

const (
	affiliateProxyPrefix    = "/v1/affiliate/"
	affiliateUpstreamPrefix = "/internal/affiliate/"

	payoutProxyPrefix    = "/v1/payout/"
	payoutUpstreamPrefix = "/internal/payout-account/"

	affiliateAccountHeader = "X-MacProvider-Affiliate-Account-ID"
	affiliateGitHubHeader  = "X-MacProvider-GitHub-User-ID"

	affiliateProxyMaxBody = 16 << 10
)

func (s *Server) rejectEphemeralTokensForBilling(w http.ResponseWriter, r *http.Request) (storage.KeyValidation, bool) {
	if strings.TrimSpace(r.Header.Get("X-Demo-Token")) != "" {
		writeError(w, http.StatusForbidden, "permission_error", "demo_forbidden", "Demo tokens cannot access billing or affiliate payouts")
		return storage.KeyValidation{}, false
	}
	if bearer, ok := extractBearerToken(r.Header.Get("Authorization")); ok && strings.HasPrefix(bearer, walletSessionBearerPrefix) {
		writeError(w, http.StatusForbidden, "permission_error", "wallet_session_forbidden", "Sign in with an API key to manage affiliates or payouts")
		return storage.KeyValidation{}, false
	}
	return s.requireBearer(w, r)
}

func (s *Server) lookupGitHubUserIDHeader(ctx context.Context, accountID string) (string, error) {
	lookup, ok := s.store.(accountIdentityLookup)
	if !ok {
		return "", nil
	}
	identity, err := lookup.LookupAccountIdentityByProvider(ctx, accountID, "github")
	switch {
	case err == nil:
		return strings.TrimSpace(identity.ProviderUserID), nil
	case errors.Is(err, storage.ErrNotFound):
		return "", nil
	default:
		return "", err
	}
}

func (s *Server) handleAffiliateProxy(w http.ResponseWriter, r *http.Request) {
	route := strings.TrimPrefix(r.URL.Path, affiliateProxyPrefix)
	if route == "click" {
		s.handlePublicAffiliateClick(w, r)
		return
	}
	method := ""
	switch route {
	case "me":
		method = http.MethodGet
	case "attribute", "claim-code", "convert-to-credit":
		method = http.MethodPost
	default:
		writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not Found")
		return
	}
	if r.Method != method {
		w.Header().Set("Allow", method)
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	validation, ok := s.rejectEphemeralTokensForBilling(w, r)
	if !ok {
		return
	}
	s.proxyInternalAccountRoute(w, r, validation.AccountID, method, affiliateUpstreamPrefix, route, func(payload []byte) {
		if route == "convert-to-credit" {
			s.notePrepaid(r.Context(), validation.AccountID)
		}
	})
}

func (s *Server) handlePublicAffiliateClick(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	if s.publicStatsLimits != nil {
		ip := s.clientIP(r)
		if ip == "" {
			ip = "unknown"
		}
		decision := s.publicStatsLimits.allow(ip+"|/v1/affiliate/click", s.now())
		if !decision.Admitted {
			w.Header().Set("Retry-After", strconv.Itoa(decision.RetryAfterSeconds))
			setNoStoreHeaders(w.Header())
			writeError(w, http.StatusTooManyRequests, "rate_limit_error", "rate_limited", "Too many referral click requests")
			return
		}
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 4<<10))
	if err != nil {
		drainIfMaxBytesExceeded(w, r, err, 4<<10+1)
		writeError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request_too_large", "Request body too large")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), s.cfg.CoordinatorTimeout())
	defer cancel()
	target := strings.TrimRight(s.coordinatorBuyerURL(), "/") + affiliateUpstreamPrefix + "click"
	upReq, err := newInternalUpstreamRequest(ctx, http.MethodPost, target, affiliateUpstreamPrefix, raw)
	if err != nil {
		writeError(w, http.StatusBadGateway, "api_error", "affiliate_upstream_error", "Could not reach the affiliate service")
		return
	}
	upReq.Header.Set("Authorization", "Bearer "+s.cfg.Coordinator.UpstreamCoordinatorBearer())
	upReq.Header.Set("Content-Type", "application/json")
	upReq.Header.Set("X-Request-ID", requestID(r))
	resp, err := s.client.Do(upReq)
	if err != nil {
		writeError(w, http.StatusBadGateway, "api_error", "affiliate_upstream_error", "Could not reach the affiliate service")
		return
	}
	defer resp.Body.Close()
	payload, err := io.ReadAll(io.LimitReader(resp.Body, stakeProxyMaxResult+1))
	if err != nil || len(payload) > stakeProxyMaxResult || resp.StatusCode == http.StatusUnauthorized {
		writeError(w, http.StatusBadGateway, "api_error", "affiliate_upstream_error", "Could not reach the affiliate service")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	setNoStoreHeaders(w.Header())
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(payload)
}

func (s *Server) handlePayoutAccountProxy(w http.ResponseWriter, r *http.Request) {
	route := strings.TrimPrefix(r.URL.Path, payoutProxyPrefix)
	method := ""
	switch route {
	case "account", "summary":
		route = "summary"
		method = http.MethodGet
	case "challenge", "wallet-challenge":
		route = "wallet-challenge"
		method = http.MethodPost
	case "wallet", "withdraw":
		method = http.MethodPost
	default:
		writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not Found")
		return
	}
	if r.Method != method {
		w.Header().Set("Allow", method)
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	validation, ok := s.rejectEphemeralTokensForBilling(w, r)
	if !ok {
		return
	}
	s.proxyInternalAccountRoute(w, r, validation.AccountID, method, payoutUpstreamPrefix, route, nil)
}

func (s *Server) proxyInternalAccountRoute(w http.ResponseWriter, r *http.Request, accountID, method, upstreamPrefix, route string, onSuccess func([]byte)) {
	ghID, err := s.lookupGitHubUserIDHeader(r.Context(), accountID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "server_error", "identity_lookup_failed", "Could not load account identity")
		return
	}
	var body []byte
	if method == http.MethodPost {
		raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, affiliateProxyMaxBody))
		if err != nil {
			drainIfMaxBytesExceeded(w, r, err, affiliateProxyMaxBody+1)
			writeError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request_too_large", "Request body too large")
			return
		}
		body = raw
	}
	ctx, cancel := context.WithTimeout(r.Context(), s.cfg.CoordinatorTimeout())
	defer cancel()
	target := strings.TrimRight(s.coordinatorBuyerURL(), "/") + upstreamPrefix + route
	upReq, err := newInternalUpstreamRequest(ctx, method, target, upstreamPrefix, body)
	if err != nil {
		writeError(w, http.StatusBadGateway, "api_error", "upstream_error", "Could not reach coordinator account service")
		return
	}
	upReq.Header.Set("Authorization", "Bearer "+s.cfg.Coordinator.UpstreamCoordinatorBearer())
	upReq.Header.Set(affiliateAccountHeader, accountID)
	if ghID != "" {
		upReq.Header.Set(affiliateGitHubHeader, ghID)
	}
	if method == http.MethodPost {
		upReq.Header.Set("Content-Type", "application/json")
	}
	upReq.Header.Set("X-Request-ID", requestID(r))
	resp, err := s.client.Do(upReq)
	if err != nil {
		writeError(w, http.StatusBadGateway, "api_error", "upstream_error", "Could not reach coordinator account service")
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusUnauthorized {
		writeError(w, http.StatusBadGateway, "api_error", "upstream_error", "Could not reach coordinator account service")
		return
	}
	payload, err := io.ReadAll(io.LimitReader(resp.Body, stakeProxyMaxResult+1))
	if err != nil || len(payload) > stakeProxyMaxResult {
		writeError(w, http.StatusBadGateway, "api_error", "upstream_error", "Could not reach coordinator account service")
		return
	}
	if resp.StatusCode/100 == 2 && onSuccess != nil {
		onSuccess(payload)
	}
	w.Header().Set("Content-Type", "application/json")
	setNoStoreHeaders(w.Header())
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(payload)
}

func (s *Server) attributeReferralBestEffort(ctx context.Context, accountID, refCode, firstClickAt, source string) {
	refCode = strings.TrimSpace(refCode)
	if accountID == "" || refCode == "" || strings.TrimSpace(s.coordinatorBuyerURL()) == "" || strings.TrimSpace(s.cfg.Coordinator.UpstreamCoordinatorBearer()) == "" {
		return
	}
	payload, err := json.Marshal(map[string]string{
		"code":           refCode,
		"first_click_at": strings.TrimSpace(firstClickAt),
		"source":         source,
	})
	if err != nil {
		return
	}
	ghID, _ := s.lookupGitHubUserIDHeader(ctx, accountID)
	cctx, cancel := context.WithTimeout(ctx, s.cfg.CoordinatorTimeout())
	defer cancel()
	target := strings.TrimRight(s.coordinatorBuyerURL(), "/") + affiliateUpstreamPrefix + "attribute"
	upReq, err := newInternalUpstreamRequest(cctx, http.MethodPost, target, affiliateUpstreamPrefix, payload)
	if err != nil {
		return
	}
	upReq.Header.Set("Authorization", "Bearer "+s.cfg.Coordinator.UpstreamCoordinatorBearer())
	upReq.Header.Set(affiliateAccountHeader, accountID)
	if ghID != "" {
		upReq.Header.Set(affiliateGitHubHeader, ghID)
	}
	upReq.Header.Set("Content-Type", "application/json")
	resp, err := s.client.Do(upReq)
	if err != nil {
		return
	}
	_ = resp.Body.Close()
}
