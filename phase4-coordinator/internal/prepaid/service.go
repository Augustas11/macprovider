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

// DirectDepositStore is optionally implemented by billing.Store to handle
// direct Base USDC transfer intents (SPEC-053).
type DirectDepositStore interface {
	CreateDepositIntent(ctx context.Context, accountID, payTo, mode, senderLower string, expectedCredits int64, fromBlock uint64, now time.Time) (billing.DepositIntent, error)
	GetDepositIntent(ctx context.Context, accountID, intentID string) (billing.DepositIntent, error)
	FindOpenWalletIntent(ctx context.Context, accountID, senderLower string, blockNumber uint64, now time.Time) (billing.DepositIntent, error)
	OpenDepositIntents(ctx context.Context, now time.Time, limit int) ([]billing.DepositIntent, error)
	TouchDepositIntentCheck(ctx context.Context, intentID string, scannedToBlock uint64, now time.Time) error
	IsDirectDepositCreditedToAccount(ctx context.Context, accountID, txHashLower string) (bool, error)
	CreditDirectDeposit(ctx context.Context, accountID, intentID, payerLower, payToLower, txHashLower string, amountCredits int64, blockNumber uint64, now time.Time) (int64, error)
}

// AffiliateMaturationStore is optionally implemented by billing.Store to mature
// pending affiliate commissions after the settlement hold window (#2710).
type AffiliateMaturationStore interface {
	MatureAffiliateCommissions(ctx context.Context, now time.Time) (int64, error)
}

// Config wires the service. An empty PayTo takes no payments; balances already
// paid in stay readable and spendable.
type Config struct {
	GatewayServiceToken string
	PayTo               string
	VerifyingContract   string
	FacilitatorURL      string
	RPCURLs             []string
	LeaseTTL            time.Duration
	Logger              zerolog.Logger
}

type Service struct {
	cfg               Config
	verifyingContract string
	store             Store
	rpcs              []chain
	client            *http.Client
	now               func() time.Time
	wait              time.Duration
	poll              time.Duration
}

func New(cfg Config, store Store) *Service {
	s := &Service{cfg: cfg, store: store, client: &http.Client{Timeout: facilitatorTimeout}, now: time.Now, wait: settleWait, poll: settlePoll}
	s.cfg.PayTo = strings.ToLower(cfg.PayTo)
	if canon, err := payout.ParseAndCanonicalizeEIP55(strings.TrimSpace(cfg.VerifyingContract)); err == nil {
		s.verifyingContract = canon
	}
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
	if ms, ok := s.store.(AffiliateMaturationStore); ok {
		if _, err := ms.MatureAffiliateCommissions(ctx, s.now().UTC()); err != nil && ctx.Err() == nil {
			s.cfg.Logger.Warn().Err(err).Msg("affiliate commission maturation failed; retrying")
		}
	}
	if ds, ok := s.store.(DirectDepositStore); ok && s.directOpen() {
		intents, err := ds.OpenDepositIntents(ctx, s.now().UTC(), 100)
		if err != nil {
			if ctx.Err() == nil {
				s.cfg.Logger.Warn().Err(err).Msg("direct deposit intents lookup failed")
			}
		} else if len(intents) > 0 {
			s.reconcileDirectIntentBatch(ctx, ds, intents)
		}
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

func (s *Service) reconcileDirectIntentBatch(ctx context.Context, ds DirectDepositStore, intents []billing.DepositIntent) {
	matches, scannedTo, err := findDirectIntentTransfersBatch(ctx, s.rpcs, s.cfg.PayTo, intents)
	now := s.now()
	if err != nil && ctx.Err() == nil {
		s.cfg.Logger.Warn().Err(err).Msg("direct deposit batch scan failed; retrying")
	}
	matchedIDs := make(map[string]bool, len(matches))
	for _, m := range matches {
		bonus, cErr := ds.CreditDirectDeposit(ctx, m.Intent.AccountID, m.Intent.ID, m.FromLower, m.Intent.PayTo, m.TxHash, m.AmountCredits, m.BlockNumber, now)
		if cErr != nil {
			if !errors.Is(cErr, billing.ErrDepositTxAlreadyUsed) && !errors.Is(cErr, billing.ErrDepositIntentExpired) && ctx.Err() == nil {
				s.cfg.Logger.Warn().Err(cErr).Str("intent_id", m.Intent.ID).Msg("direct deposit credit failed; retrying")
			}
			continue
		}
		matchedIDs[m.Intent.ID] = true
		s.cfg.Logger.Info().Str("account_id", m.Intent.AccountID).Int64("credits", m.AmountCredits).Int64("bonus", bonus).Str("tx", m.TxHash).Msg("direct Base USDC deposit credited")
	}
	for _, d := range intents {
		if matchedIDs[d.ID] {
			continue
		}
		target := d.LastCheckedBlock
		if scannedTo > target {
			target = scannedTo
		}
		_ = ds.TouchDepositIntentCheck(ctx, d.ID, target, now)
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
	case route == "deposit-intent" && r.Method == http.MethodPost:
		s.createDepositIntent(w, r, account[0])
	case route == "deposit-tx" && r.Method == http.MethodPost:
		s.submitDepositTx(w, r, account[0])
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
	depositAddr := ""
	if s.cfg.PayTo != "" {
		if canon, cErr := payout.ParseAndCanonicalizeEIP55(s.cfg.PayTo); cErr == nil {
			depositAddr = canon
		} else {
			depositAddr = s.cfg.PayTo
		}
	}
	body := map[string]any{
		"account_id":           accountID,
		"currency":             "USDC",
		"paid":                 formatUSDC(b.PaidCredits),
		"spent":                formatUSDC(b.SpentCredits),
		"held":                 formatUSDC(b.HeldCredits),
		"available":            formatUSDC(b.Available()),
		"usdc_available":       formatUSDC(b.USDCAvailable()),
		"credit_balance":       formatUSDC(b.PromoAvailable()),
		"credit_granted":       formatUSDC(b.PromoGranted),
		"credit_spent":         formatUSDC(b.PromoSpent),
		"credit_held":          formatUSDC(b.PromoHeld),
		"spend_order":          []string{"credit", "allowance", "usdc"},
		"payments_open":        s.open(),
		"direct_deposits_open": s.directOpen(),
		"chain":                "base",
		"chain_id":             payout.PayoutChainID,
		"usdc_contract":        payout.USDCContractAddressBase,
	}
	if depositAddr != "" {
		body["deposit_address"] = depositAddr
	}
	if s.verifyingContract != "" {
		body["verifying_contract"] = s.verifyingContract
	}
	if payment != "" {
		body["payment"] = payment
	}
	writeJSON(w, status, body)
}

func (s *Service) open() bool {
	return s.cfg.PayTo != "" && s.cfg.FacilitatorURL != "" && len(s.rpcs) > 0
}

func (s *Service) directOpen() bool {
	return s.cfg.PayTo != "" && len(s.rpcs) > 0
}

func (s *Service) createDepositIntent(w http.ResponseWriter, r *http.Request, accountID string) {
	ds, ok := s.store.(DirectDepositStore)
	if !ok {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "direct_deposits_unavailable", "Direct deposits are not enabled")
		return
	}
	if s.cfg.PayTo == "" {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "deposits_closed", "Base USDC deposit address is not configured")
		return
	}
	var req struct {
		Mode            string `json:"mode"`
		SenderAddress   string `json:"sender_address"`
		SenderSignature string `json:"sender_signature"`
		TsUtc           uint64 `json:"ts_utc"`
		Amount          string `json:"amount"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 16<<10)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	amtCredits, err := parseUSDC(strings.TrimSpace(req.Amount))
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_amount", err.Error())
		return
	}
	mode := strings.TrimSpace(req.Mode)
	if mode == "" {
		if strings.TrimSpace(req.SenderAddress) != "" {
			mode = "wallet"
		} else {
			mode = "address"
		}
	}
	senderCanon := ""
	if mode == "wallet" || strings.TrimSpace(req.SenderAddress) != "" {
		mode = "wallet"
		c, cErr := payout.ParseAndCanonicalizeEIP55(req.SenderAddress)
		if cErr != nil {
			writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_sender_address", "Sender address must be a valid EVM address")
			return
		}
		if s.verifyingContract == "" {
			writeError(w, http.StatusServiceUnavailable, "service_unavailable", "verifying_contract_unset", "Wallet deposit verification is not configured")
			return
		}
		nowUnix := s.now().UTC().Unix()
		if req.TsUtc == 0 || int64(req.TsUtc) > nowUnix+120 || nowUnix-int64(req.TsUtc) > 300 {
			writeError(w, http.StatusForbidden, "invalid_request_error", "sender_proof_required", "Wallet deposit intents require a fresh EIP-712 ownership signature")
			return
		}
		payToCanon, pErr := payout.ParseAndCanonicalizeEIP55(s.cfg.PayTo)
		if pErr != nil {
			writeError(w, http.StatusServiceUnavailable, "service_unavailable", "deposits_closed", "Base USDC deposit address is not valid")
			return
		}
		if _, vErr := payout.VerifyWalletDepositIntentEIP712(payout.WalletDepositIntentEIP712Inputs{
			AccountID:         accountID,
			SenderAddr:        c,
			PayToAddr:         payToCanon,
			AmountUnits:       uint64(amtCredits),
			TsUtc:             req.TsUtc,
			VerifyingContract: s.verifyingContract,
		}, strings.TrimSpace(req.SenderSignature)); vErr != nil {
			writeError(w, http.StatusForbidden, "invalid_request_error", "sender_proof_required", "Wallet deposit intents require a valid EIP-712 ownership signature from sender_address")
			return
		}
		senderCanon = strings.ToLower(c)
	}
	var fromBlock uint64
	if len(s.rpcs) > 0 {
		blk, bErr := paymentStartBlock(r.Context(), s.rpcs)
		if bErr != nil {
			s.cfg.Logger.Warn().Err(bErr).Msg("deposit intent RPC unavailable")
			writeError(w, http.StatusServiceUnavailable, "service_unavailable", "prepaid_unavailable", "Base RPC unavailable; retry shortly")
			return
		}
		fromBlock = blk
	}
	intent, err := ds.CreateDepositIntent(r.Context(), accountID, s.cfg.PayTo, mode, senderCanon, amtCredits, fromBlock, s.now())
	if errors.Is(err, billing.ErrPrepaidTooManyPending) {
		writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "too_many_pending_intents", "Too many open deposit intents")
		return
	}
	if errors.Is(err, billing.ErrPrepaidInvalid) || errors.Is(err, billing.ErrDepositAmountNotWholeCents) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_intent", err.Error())
		return
	}
	if err != nil {
		s.cfg.Logger.Warn().Err(err).Msg("create deposit intent failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "deposit_intent_failed", "Could not create deposit intent")
		return
	}
	payToDisplay, cErr := payout.ParseAndCanonicalizeEIP55(intent.PayTo)
	if cErr != nil {
		payToDisplay = intent.PayTo
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"id":             intent.ID,
		"mode":           intent.Mode,
		"pay_to":         payToDisplay,
		"chain":          "base",
		"chain_id":       payout.PayoutChainID,
		"usdc_contract":  payout.USDCContractAddressBase,
		"expected_usdc":  formatUSDC(intent.ExpectedCredits),
		"unique_usdc":    formatUSDC(intent.UniqueCredits),
		"unique_units":   fmt.Sprintf("%d", intent.UniqueCredits),
		"expected_units": fmt.Sprintf("%d", intent.ExpectedCredits),
		"from_block":     intent.FromBlock,
		"expires_at_utc": intent.ExpiresAtUTC,
		"status":         intent.Status,
	})
}

func (s *Service) submitDepositTx(w http.ResponseWriter, r *http.Request, accountID string) {
	ds, ok := s.store.(DirectDepositStore)
	if !ok || !s.directOpen() {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "direct_deposits_unavailable", "Direct deposits are not open")
		return
	}
	var req struct {
		IntentID  string `json:"intent_id"`
		TxHash    string `json:"tx_hash"`
		Signature string `json:"signature"`
		TsUtc     uint64 `json:"ts_utc"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 16<<10)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_json", "Invalid JSON body")
		return
	}
	txHash := strings.ToLower(strings.TrimSpace(req.TxHash))
	txHash32, err := payout.DecodeNonce32(txHash)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_tx_hash", "tx_hash must be a 0x-prefixed 32-byte transaction hash")
		return
	}
	fromLower, amtCredits, blockNum, final, err := verifyDirectTransferTx(r.Context(), s.rpcs, txHash, s.cfg.PayTo)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_deposit_tx", err.Error())
		return
	}
	if !final {
		writeJSON(w, http.StatusAccepted, map[string]any{
			"status":  "pending",
			"tx_hash": txHash,
			"message": "Transaction is confirming on Base; retry shortly.",
		})
		return
	}

	if alreadyOwn, aErr := ds.IsDirectDepositCreditedToAccount(r.Context(), accountID, txHash); aErr == nil && alreadyOwn {
		writeError(w, http.StatusConflict, "invalid_request_error", "tx_already_credited", "This deposit transaction has already been credited")
		return
	}
	nowUTC := s.now().UTC()
	verifyClaimSig := func(sigHex string, tsUtc uint64) bool {
		if sigHex == "" || s.verifyingContract == "" {
			return false
		}
		nowUnix := nowUTC.Unix()
		if tsUtc == 0 || int64(tsUtc) > nowUnix+120 || nowUnix-int64(tsUtc) > 300 {
			return false
		}
		_, vErr := payout.VerifyDirectDepositClaimEIP712(fromLower, payout.DirectDepositClaimEIP712Inputs{
			AccountID:         accountID,
			TxHash32:          txHash32,
			TsUtc:             tsUtc,
			VerifyingContract: s.verifyingContract,
		}, sigHex)
		return vErr == nil
	}

	intentID := strings.TrimSpace(req.IntentID)
	sigHex := strings.TrimSpace(req.Signature)
	if intentID != "" {
		intent, gErr := ds.GetDepositIntent(r.Context(), accountID, intentID)
		if gErr != nil {
			writeError(w, http.StatusNotFound, "invalid_request_error", "intent_not_found", "Deposit intent not found")
			return
		}
		expAt, pErr := time.Parse(time.RFC3339Nano, intent.ExpiresAtUTC)
		if intent.Status != "open" || pErr != nil || !nowUTC.Before(expAt) {
			writeError(w, http.StatusGone, "invalid_request_error", "intent_expired", "Deposit intent has expired; open a new deposit intent")
			return
		}
		if blockNum <= intent.FromBlock {
			writeError(w, http.StatusBadRequest, "invalid_request_error", "tx_predates_intent", "Transaction was mined before this deposit intent was created")
			return
		}
		if intent.Mode == "address" && (amtCredits != intent.UniqueCredits || amtCredits%10_000 == 0 || intent.UniqueCredits%10_000 == 0) {
			if !verifyClaimSig(sigHex, req.TsUtc) {
				writeError(w, http.StatusForbidden, "invalid_request_error", "amount_mismatch", "Exchange/address deposit amount does not match unique quote and lacks a valid EIP-712 sender claim signature")
				return
			}
		}
	} else {
		// Without an explicit intent ID, match an open, unexpired, EIP-712-verified wallet intent
		// directly in SQLite (not limited to global top-20) or require an EIP-712 DirectDepositClaim
		// signature from Transfer.From.
		if matched, fErr := ds.FindOpenWalletIntent(r.Context(), accountID, fromLower, blockNum, nowUTC); fErr == nil && matched.ID != "" {
			intentID = matched.ID
		} else if !verifyClaimSig(sigHex, req.TsUtc) {
			writeError(w, http.StatusForbidden, "invalid_request_error", "sender_proof_required", "Provide an open deposit intent or valid EIP-712 proof from the sending Base wallet")
			return
		}
	}

	bonus, err := ds.CreditDirectDeposit(r.Context(), accountID, intentID, fromLower, s.cfg.PayTo, txHash, amtCredits, blockNum, nowUTC)
	if errors.Is(err, billing.ErrDepositTxAlreadyUsed) {
		writeError(w, http.StatusConflict, "invalid_request_error", "tx_already_credited", "This deposit transaction has already been credited")
		return
	}
	if errors.Is(err, billing.ErrDepositIntentExpired) {
		writeError(w, http.StatusGone, "invalid_request_error", "intent_expired", "Deposit intent has expired")
		return
	}
	if errors.Is(err, billing.ErrDepositSenderMismatch) {
		writeError(w, http.StatusForbidden, "invalid_request_error", "sender_mismatch", "Transaction sender does not match wallet intent")
		return
	}
	if err != nil {
		s.cfg.Logger.Warn().Err(err).Msg("credit direct deposit failed")
		writeError(w, http.StatusServiceUnavailable, "server_error", "deposit_credit_failed", "Could not credit deposit")
		return
	}
	b, _ := s.store.PrepaidBalanceFor(r.Context(), accountID)
	writeJSON(w, http.StatusOK, map[string]any{
		"status":              "credited",
		"tx_hash":             txHash,
		"credited_usdc":       formatUSDC(amtCredits),
		"referral_bonus_usdc": formatUSDC(bonus),
		"available":           formatUSDC(b.Available()),
		"usdc_available":      formatUSDC(b.USDCAvailable()),
		"credit_balance":      formatUSDC(b.PromoAvailable()),
	})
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
