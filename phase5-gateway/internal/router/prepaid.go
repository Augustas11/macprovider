package router

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

// SPEC-052 prepaid balance, gateway side. The coordinator holds the balance and
// takes the payment; the gateway verifies the API key and proxies. An account
// that paid in is forwarded once its free quota is spent, through the same
// chat-hop admission as a SPEC-050 allowance.

const (
	prepaidUpstreamPrefix = "/internal/prepaid/"
	prepaidAccountHeader  = "X-MacProvider-Prepaid-Account-ID"
	prepaidResourceHeader = "X-MacProvider-Prepaid-Resource-URL"

	// prepaidAccountPrefix starts the id of an account created without a
	// sign-in. It has no free quota: only its balance pays.
	prepaidAccountPrefix = "prepaid"
	// prepaidMarker is stored as an allowance "day" that never ends. It sorts
	// after every date, so the weekly prune keeps it.
	prepaidMarker = "prepaid"

	prepaidTopUpTimeout = 75 * time.Second
)

func isPrepaidAccount(accountID string) bool {
	return strings.HasPrefix(accountID, prepaidAccountPrefix+"_")
}

// handleBalance serves GET /v1/balance, POST /v1/balance/topup (x402),
// POST /v1/balance/deposit-intent, POST /v1/balance/deposit-tx, and POST /v1/balance/account.
func (s *Server) handleBalance(w http.ResponseWriter, r *http.Request) {
	route, method := "balance", http.MethodGet
	forwardBody := false
	switch strings.TrimPrefix(r.URL.Path, "/v1/balance") {
	case "":
	case "/topup":
		route, method = "topup", http.MethodPost
	case "/deposit-intent":
		route, method, forwardBody = "deposit-intent", http.MethodPost, true
	case "/deposit-tx":
		route, method, forwardBody = "deposit-tx", http.MethodPost, true
	case "/account":
		s.handlePrepaidAccount(w, r)
		return
	default:
		writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not Found")
		return
	}
	if r.Method != method {
		w.Header().Set("Allow", method)
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	var validation storage.KeyValidation
	var ok bool
	if forwardBody {
		validation, ok = s.rejectEphemeralTokensForBilling(w, r)
	} else {
		validation, ok = s.requireBearer(w, r)
	}
	if !ok {
		return
	}
	unreachable := func() {
		writeError(w, http.StatusBadGateway, "api_error", "balance_upstream_error", "Could not reach the balance service")
	}
	var reqBody []byte
	if forwardBody {
		raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, affiliateProxyMaxBody))
		if err != nil {
			drainIfMaxBytesExceeded(w, r, err, affiliateProxyMaxBody+1)
			writeError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request_too_large", "Request body too large")
			return
		}
		reqBody = raw
	}
	timeout := s.cfg.CoordinatorTimeout()
	target := strings.TrimRight(s.coordinatorBuyerURL(), "/") + prepaidUpstreamPrefix + route
	resourceURL := strings.TrimRight(s.cfg.Public.BaseURL, "/") + "/v1/balance/topup"
	if route == "topup" {
		if !s.admitChatStart(w, r, validation.AccountID) {
			return
		}
		timeout = prepaidTopUpTimeout
		if amount := r.URL.Query().Get("amount"); amount != "" {
			query := "?amount=" + url.QueryEscape(amount)
			target += query
			resourceURL += query
		}
	}
	ctx, cancel := context.WithTimeout(r.Context(), timeout)
	defer cancel()
	upReq, err := newInternalUpstreamRequest(ctx, method, target, prepaidUpstreamPrefix, reqBody)
	if err != nil {
		unreachable()
		return
	}
	upReq.Header.Set("Authorization", "Bearer "+s.cfg.Coordinator.UpstreamCoordinatorBearer())
	upReq.Header.Set(prepaidAccountHeader, validation.AccountID)
	upReq.Header.Set(prepaidResourceHeader, resourceURL)
	if forwardBody {
		upReq.Header.Set("Content-Type", "application/json")
	}
	upReq.Header.Set("X-Request-ID", requestID(r))
	if payment := r.Header.Get("PAYMENT-SIGNATURE"); payment != "" && route == "topup" {
		upReq.Header.Set("PAYMENT-SIGNATURE", payment)
		// Before the answer, which the buyer or this gateway may lose.
		s.notePrepaid(r.Context(), validation.AccountID)
	}
	resp, err := s.client.Do(upReq)
	if err != nil {
		unreachable()
		return
	}
	defer resp.Body.Close()
	payload, err := io.ReadAll(io.LimitReader(resp.Body, stakeProxyMaxResult+1))
	if err != nil || len(payload) > stakeProxyMaxResult || resp.StatusCode == http.StatusUnauthorized {
		unreachable()
		return
	}
	var balance struct {
		Paid          string `json:"paid"`
		Available     string `json:"available"`
		CreditBalance string `json:"credit_balance"`
		Status        string `json:"status"`
	}
	if json.Unmarshal(payload, &balance) == nil &&
		(strings.Trim(balance.Paid, "0.") != "" ||
			strings.Trim(balance.Available, "0.") != "" ||
			strings.Trim(balance.CreditBalance, "0.") != "" ||
			balance.Status == "credited") {
		s.notePrepaid(r.Context(), validation.AccountID)
	}
	for _, name := range []string{"PAYMENT-REQUIRED", "PAYMENT-RESPONSE"} {
		if v := resp.Header.Get(name); v != "" {
			w.Header().Set(name, v)
		}
	}
	w.Header().Set("Content-Type", "application/json")
	setNoStoreHeaders(w.Header())
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(payload)
}

// notePrepaid lets the account's requests reach the coordinator once its free
// quota is spent; the coordinator still decides whether the balance covers
// them.
func (s *Server) notePrepaid(ctx context.Context, accountID string) {
	if !s.allowanceActive(ctx, accountID, prepaidMarker) {
		s.noteAllowanceDay(accountID, prepaidMarker, true)
	}
}

// handlePrepaidAccount creates an account without a sign-in and returns its API
// key, so a buyer holds the key before paying anything.
func (s *Server) handlePrepaidAccount(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	var optRef struct {
		Ref          string `json:"ref"`
		FirstClickAt string `json:"first_click_at"`
	}
	if r.Body != nil {
		raw, _ := io.ReadAll(http.MaxBytesReader(w, r.Body, 4<<10))
		if len(strings.TrimSpace(string(raw))) > 0 {
			_ = json.Unmarshal(raw, &optRef)
		}
	}
	now := s.now()
	if s.admitSignup(w, r.Context(), s.clientIP(r), now) != nil {
		return
	}
	account := storage.Account{AccountID: mustID(prepaidAccountPrefix), Status: "active", QuotaClass: "prepaid", ConcurrencyClass: "default", CreatedAt: now}
	if err := s.store.CreateAccount(r.Context(), account); err != nil {
		writeError(w, http.StatusInternalServerError, "server_error", "account_create_failed", "Could not create account")
		return
	}
	fullKey, key, err := s.keyMgr.Generate(account.AccountID)
	if err == nil {
		err = s.store.CreateAPIKey(r.Context(), key)
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "server_error", "api_key_issuance_failed", "Could not issue API key")
		return
	}
	if strings.TrimSpace(optRef.Ref) != "" {
		s.attributeReferralBestEffort(r.Context(), account.AccountID, optRef.Ref, optRef.FirstClickAt, "prepaid_account")
	}
	setNoStoreHeaders(w.Header())
	writeJSON(w, http.StatusCreated, map[string]any{"api_key": fullKey, "account_id": account.AccountID})
}
