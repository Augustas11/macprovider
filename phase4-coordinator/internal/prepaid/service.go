package prepaid

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/payout"
	"github.com/rs/zerolog"
)

const (
	// Prefix is the coordinator mount for the gateway's balance calls.
	Prefix = "/internal/prepaid/"

	AccountIDHeader   = "X-MacProvider-Prepaid-Account-ID"
	ResourceURLHeader = "X-MacProvider-Prepaid-Resource-URL"

	requiredHeader  = "PAYMENT-REQUIRED"
	signatureHeader = "PAYMENT-SIGNATURE"
	responseHeader  = "PAYMENT-RESPONSE"

	facilitatorTimeout = 20 * time.Second
	settleWait         = 20 * time.Second
	settlePoll         = 2 * time.Second
	chargeInterval     = 20 * time.Second
	// pendingPerTick bounds the RPC calls of one background check.
	pendingPerTick = 20
)

var accountIDPattern = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,128}$`)

// Store is the billing surface.
type Store interface {
	PrepaidBalanceFor(ctx context.Context, accountID string) (billing.PrepaidBalance, error)
	BeginPrepaidPayment(ctx context.Context, p billing.PrepaidPayment, now time.Time) (billing.PrepaidPayment, error)
	PendingPrepaidPayments(ctx context.Context, limit int, now time.Time) ([]billing.PrepaidPayment, error)
	CreditPrepaidPayment(ctx context.Context, payer, nonce, txHash string, now time.Time) error
	ExpirePrepaidPayment(ctx context.Context, payer, nonce string, now time.Time) error
	ChargePrepaidHolds(ctx context.Context, now time.Time, leaseTTL time.Duration) (int, error)
}

// Config wires the service. An empty PayTo takes no payments; balances already
// paid in stay readable and spendable.
type Config struct {
	GatewayServiceToken string
	PayTo               string
	FacilitatorURL      string
	RPCURLs             []string
	LeaseTTL            time.Duration
	Logger              zerolog.Logger
}

type Service struct {
	cfg    Config
	store  Store
	rpcs   []chain
	client *http.Client
	now    func() time.Time
	wait   time.Duration
	poll   time.Duration
}

func New(cfg Config, store Store) *Service {
	s := &Service{cfg: cfg, store: store, client: &http.Client{Timeout: facilitatorTimeout}, now: time.Now, wait: settleWait, poll: settlePoll}
	s.cfg.PayTo = strings.ToLower(cfg.PayTo)
	for i, url := range cfg.RPCURLs {
		s.rpcs = append(s.rpcs, payout.NewHTTPRPCClient(url, fmt.Sprintf("prepaid-%d", i), func() string { return "" }, 10*time.Second))
	}
	return s
}

// Run credits payments left pending and charges finished requests until ctx
// ends.
func (s *Service) Run(ctx context.Context) {
	t := time.NewTicker(chargeInterval)
	defer t.Stop()
	for {
		s.tick(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

func (s *Service) tick(ctx context.Context) {
	if _, err := s.store.ChargePrepaidHolds(ctx, s.now().UTC(), s.cfg.LeaseTTL); err != nil && ctx.Err() == nil {
		s.cfg.Logger.Warn().Err(err).Msg("prepaid charge failed; retrying")
	}
	pending, err := s.store.PendingPrepaidPayments(ctx, pendingPerTick, s.now())
	if err != nil {
		if ctx.Err() == nil {
			s.cfg.Logger.Warn().Err(err).Msg("prepaid pending payments unavailable")
		}
		return
	}
	for _, p := range pending {
		if _, err := s.reconcile(ctx, p); err != nil && ctx.Err() == nil {
			s.cfg.Logger.Warn().Err(err).Str("account_id", p.AccountID).Msg("prepaid payment check failed; retrying")
		}
	}
}

// reconcile closes a payment from chain state alone.
func (s *Service) reconcile(ctx context.Context, p billing.PrepaidPayment) (billing.PrepaidPayment, error) {
	if p.Status != "pending" {
		return p, nil
	}
	hash, final, err := findPayment(ctx, s.rpcs, p)
	switch {
	case err != nil || (hash == "" && !final):
		return p, err
	case hash == "":
		p.Status = "expired"
		return p, s.store.ExpirePrepaidPayment(ctx, p.Payer, p.Nonce, s.now())
	}
	if err := s.store.CreditPrepaidPayment(ctx, p.Payer, p.Nonce, hash, s.now()); err != nil {
		return p, err
	}
	s.cfg.Logger.Info().Str("account_id", p.AccountID).Int64("credits", p.AmountCredits).Str("tx", hash).Msg("prepaid payment credited")
	p.Status, p.TxHash = "credited", hash
	return p, nil
}

func (s *Service) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if s.cfg.GatewayServiceToken == "" || auth.GatewayInternalBearerMatches(r.Header, s.cfg.GatewayServiceToken) == auth.BearerKindNone {
		writeError(w, http.StatusUnauthorized, "authentication_error", "unauthorized", "Unauthorized")
		return
	}
	account := r.Header.Values(AccountIDHeader)
	if len(account) != 1 || !accountIDPattern.MatchString(account[0]) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_account", "Invalid account")
		return
	}
	switch route := strings.TrimPrefix(r.URL.Path, Prefix); {
	case route == "balance" && r.Method == http.MethodGet:
		s.writeBalance(w, r, account[0], http.StatusOK, "")
	case route == "topup" && r.Method == http.MethodPost:
		s.topUp(w, r, account[0])
	default:
		writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not found")
	}
}

func (s *Service) writeBalance(w http.ResponseWriter, r *http.Request, accountID string, status int, payment string) {
	b, err := s.store.PrepaidBalanceFor(r.Context(), accountID)
	if err != nil {
		s.cfg.Logger.Warn().Err(err).Msg("prepaid balance unavailable")
		writeError(w, http.StatusServiceUnavailable, "server_error", "balance_unavailable", "Balance is unavailable; retry shortly")
		return
	}
	body := map[string]any{
		"currency": "USDC", "paid": formatUSDC(b.PaidCredits), "spent": formatUSDC(b.SpentCredits),
		"held": formatUSDC(b.HeldCredits), "available": formatUSDC(b.Available()),
		"payments_open": s.open(),
	}
	if payment != "" {
		body["payment"] = payment
	}
	writeJSON(w, status, body)
}

func (s *Service) open() bool {
	return s.cfg.PayTo != "" && s.cfg.FacilitatorURL != "" && len(s.rpcs) > 0
}

func (s *Service) topUp(w http.ResponseWriter, r *http.Request, accountID string) {
	if !s.open() {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "payments_closed", "Wallet payments are not open")
		return
	}
	amount, err := parseUSDC(r.URL.Query().Get("amount"))
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_amount", err.Error())
		return
	}
	want := requirementsFor(s.cfg.PayTo, amount)
	refuse := func(reason string) {
		body := paymentRequired{
			X402Version: x402Version, Error: reason, Accepts: []requirements{want},
			Resource: resource{URL: r.Header.Get(ResourceURLHeader), Description: "Malibu prepaid balance: " + formatUSDC(amount) + " USDC", MimeType: "application/json"},
		}
		w.Header().Set(requiredHeader, encodeHeader(body))
		writeJSON(w, http.StatusPaymentRequired, body)
	}
	header := r.Header.Get(signatureHeader)
	if header == "" {
		refuse("Payment required")
		return
	}
	now := s.now().UTC()
	paid, err := parsePayment(header, want, now)
	if err != nil {
		refuse(err.Error())
		return
	}
	unavailable := func(err error, msg string) {
		s.cfg.Logger.Warn().Err(err).Str("account_id", accountID).Msg(msg)
		writeError(w, http.StatusServiceUnavailable, "server_error", "payment_unavailable", "Payments are unavailable; retry with the same payment")
	}
	// The payment is recorded before the facilitator sees it, so neither the
	// facilitator nor anyone it tells can claim it for another account, and only
	// a transfer after this block counts.
	block, err := paymentStartBlock(r.Context(), s.rpcs)
	if err != nil {
		unavailable(err, "prepaid RPC unavailable")
		return
	}
	stored, err := s.store.BeginPrepaidPayment(r.Context(), billing.PrepaidPayment{Payer: paid.payer, Nonce: paid.nonce, AccountID: accountID,
		PayTo: s.cfg.PayTo, AmountCredits: amount, FromBlock: block, ValidBefore: paid.validBefore}, now)
	if errors.Is(err, billing.ErrPrepaidTooManyPending) {
		writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "too_many_pending_payments", "Too many payments are pending; wait for them to finish")
		return
	}
	if errors.Is(err, billing.ErrPrepaidPaymentConflict) {
		writeError(w, http.StatusConflict, "invalid_request_error", "payment_already_used", "This payment was already used")
		return
	}
	if err != nil {
		unavailable(err, "prepaid payment record failed")
		return
	}
	// Once recorded, the payment finishes even if the buyer disconnects.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), facilitatorTimeout+s.wait)
	defer cancel()
	refused := ""
	if stored.Status == "pending" {
		var settled struct {
			Success     bool   `json:"success"`
			ErrorReason string `json:"errorReason"`
		}
		request := map[string]any{"x402Version": x402Version, "paymentPayload": paid.raw, "paymentRequirements": want}
		if err := s.facilitator(ctx, "settle", request, &settled); err != nil {
			s.cfg.Logger.Warn().Err(err).Str("account_id", accountID).Msg("prepaid settle call failed; the chain decides")
		} else if !settled.Success {
			refused = cmp.Or(settled.ErrorReason, "not accepted")
		}
	}
	deadline := time.Now().Add(s.wait)
	for stored.Status == "pending" {
		next, err := s.reconcile(ctx, stored)
		if err != nil {
			s.cfg.Logger.Warn().Err(err).Str("account_id", accountID).Msg("prepaid payment check failed; retrying")
		} else {
			stored = next
		}
		if stored.Status != "pending" || refused != "" || !time.Now().Add(s.poll).Before(deadline) {
			break
		}
		time.Sleep(s.poll)
	}
	switch {
	case stored.Status == "credited":
		w.Header().Set(responseHeader, encodeHeader(map[string]any{"success": true, "transaction": stored.TxHash, "network": network, "payer": stored.Payer}))
		s.writeBalance(w, r.WithContext(ctx), accountID, http.StatusOK, "credited")
	case stored.Status == "expired":
		refuse("Payment did not reach the chain; sign a new one")
	case refused != "":
		refuse("Payment refused: " + refused)
	default:
		// The background check credits it.
		s.writeBalance(w, r.WithContext(ctx), accountID, http.StatusAccepted, "pending")
	}
}

func (s *Service) facilitator(ctx context.Context, action string, body, out any) error {
	raw, err := json.Marshal(body)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(s.cfg.FacilitatorURL, "/")+"/"+action, bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := s.client.Do(req)
	if err != nil {
		return payout.WithoutURL(err)
	}
	defer resp.Body.Close()
	answer, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return err
	}
	// Facilitators answer a refused payment with a 4xx and the same JSON.
	if resp.StatusCode >= 500 || json.Unmarshal(answer, out) != nil {
		return fmt.Errorf("facilitator %s: HTTP %d", action, resp.StatusCode)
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
