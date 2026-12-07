package billing

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"regexp"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
)

const affiliateSchema = `
CREATE TABLE IF NOT EXISTS affiliate_profiles (
    account_id TEXT PRIMARY KEY,
    code TEXT NOT NULL UNIQUE,
    is_vanity INTEGER NOT NULL DEFAULT 0 CHECK(is_vanity IN (0,1)),
    created_at_utc TEXT NOT NULL,
    updated_at_utc TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_ap_code ON affiliate_profiles(code);

CREATE TABLE IF NOT EXISTS account_github_links (
    account_id TEXT PRIMARY KEY,
    github_user_id INTEGER NOT NULL,
    updated_at_utc TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_agl_github ON account_github_links(github_user_id);

CREATE TABLE IF NOT EXISTS affiliate_click_counts (
    code TEXT NOT NULL,
    day TEXT NOT NULL,
    clicks INTEGER NOT NULL DEFAULT 0 CHECK(clicks >= 0),
    PRIMARY KEY(code, day)
);

CREATE TABLE IF NOT EXISTS affiliate_attributions (
    referred_account_id TEXT PRIMARY KEY,
    referrer_account_id TEXT NOT NULL,
    referral_code TEXT NOT NULL,
    source TEXT NOT NULL DEFAULT 'link',
    attributed_at_utc TEXT NOT NULL,
    expires_at_utc TEXT NOT NULL,
    blocked_reason TEXT NOT NULL DEFAULT '',
    first_deposit_bonus_granted INTEGER NOT NULL DEFAULT 0 CHECK(first_deposit_bonus_granted IN (0,1)),
    CHECK(referred_account_id <> referrer_account_id)
);
CREATE INDEX IF NOT EXISTS idx_aa_referrer ON affiliate_attributions(referrer_account_id, blocked_reason);

CREATE TABLE IF NOT EXISTS affiliate_ledger (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    referrer_account_id TEXT NOT NULL,
    referred_account_id TEXT NOT NULL,
    source_type TEXT NOT NULL CHECK(source_type IN ('fleet','routed')),
    source_ref_id TEXT NOT NULL UNIQUE,
    model TEXT NOT NULL DEFAULT '',
    paid_spend_credits INTEGER NOT NULL CHECK(paid_spend_credits > 0),
    net_margin_credits INTEGER NOT NULL CHECK(net_margin_credits >= 0),
    rate_bps INTEGER NOT NULL CHECK(rate_bps >= 0),
    commission_credits INTEGER NOT NULL CHECK(commission_credits >= 0),
    settled_credits INTEGER NOT NULL DEFAULT 0 CHECK(settled_credits >= 0 AND settled_credits <= commission_credits),
    tier_at_accrual TEXT NOT NULL CHECK(tier_at_accrual IN ('starter','partner')),
    status TEXT NOT NULL CHECK(status IN ('pending','available','reserved','converted','withdrawn','void')),
    accrued_at_utc TEXT NOT NULL,
    mature_at_utc TEXT NOT NULL,
    settled_at_utc TEXT NULL,
    settlement_ref TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_al_referrer_status ON affiliate_ledger(referrer_account_id, status, id);
CREATE INDEX IF NOT EXISTS idx_al_pending_mature ON affiliate_ledger(mature_at_utc) WHERE status = 'pending';
CREATE INDEX IF NOT EXISTS idx_al_referred ON affiliate_ledger(referred_account_id, status);

CREATE TABLE IF NOT EXISTS affiliate_credit_conversions (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    commission_credits INTEGER NOT NULL CHECK(commission_credits > 0),
    promo_credits_granted INTEGER NOT NULL CHECK(promo_credits_granted >= commission_credits),
    created_at_utc TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_acc_account ON affiliate_credit_conversions(account_id, created_at_utc);
CREATE TRIGGER IF NOT EXISTS affiliate_credit_conversions_no_update
BEFORE UPDATE ON affiliate_credit_conversions BEGIN SELECT RAISE(ABORT, 'affiliate_credit_conversions is append-only'); END;
CREATE TRIGGER IF NOT EXISTS affiliate_credit_conversions_no_delete
BEFORE DELETE ON affiliate_credit_conversions BEGIN SELECT RAISE(ABORT, 'affiliate_credit_conversions is append-only'); END;

CREATE TABLE IF NOT EXISTS account_payout_wallets (
    account_id TEXT PRIMARY KEY,
    wallet_address TEXT NOT NULL,
    chain TEXT NOT NULL DEFAULT 'base-mainnet',
    nonce TEXT NOT NULL,
    sig_hex TEXT NOT NULL,
    digest_hex TEXT NOT NULL,
    bound_at_utc TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_apw_wallet ON account_payout_wallets(lower(wallet_address));

CREATE TABLE IF NOT EXISTS account_payout_wallet_nonces (
    nonce TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    wallet_address TEXT NOT NULL,
    issued_at_utc TEXT NOT NULL,
    expires_at_utc TEXT NOT NULL,
    used_at_utc TEXT NULL
);

CREATE TABLE IF NOT EXISTS usdc_withdrawal_requests (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    destination_wallet TEXT NOT NULL,
    chain TEXT NOT NULL DEFAULT 'base-mainnet',
    total_credits INTEGER NOT NULL CHECK(total_credits > 0),
    node_credits INTEGER NOT NULL DEFAULT 0 CHECK(node_credits >= 0),
    affiliate_credits INTEGER NOT NULL DEFAULT 0 CHECK(affiliate_credits >= 0),
    status TEXT NOT NULL CHECK(status IN ('queued','processing','completed','cancelled','failed')),
    tx_hash TEXT NOT NULL DEFAULT '',
    failure_reason TEXT NOT NULL DEFAULT '',
    created_at_utc TEXT NOT NULL,
    updated_at_utc TEXT NOT NULL,
    CHECK(node_credits + affiliate_credits = total_credits)
);
CREATE INDEX IF NOT EXISTS idx_uwr_account ON usdc_withdrawal_requests(account_id, created_at_utc);

CREATE TABLE IF NOT EXISTS withdrawal_payout_claims (
    withdrawal_id TEXT NOT NULL,
    payout_ready_id INTEGER NOT NULL,
    amount_credits INTEGER NOT NULL CHECK(amount_credits > 0),
    created_at_utc TEXT NOT NULL,
    PRIMARY KEY(withdrawal_id, payout_ready_id)
);
CREATE INDEX IF NOT EXISTS idx_wpc_ready ON withdrawal_payout_claims(payout_ready_id);

CREATE TABLE IF NOT EXISTS withdrawal_affiliate_allocations (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    withdrawal_id TEXT NOT NULL,
    ledger_id INTEGER NOT NULL,
    amount_credits INTEGER NOT NULL CHECK(amount_credits > 0)
);
CREATE INDEX IF NOT EXISTS idx_waa_withdrawal ON withdrawal_affiliate_allocations(withdrawal_id);

CREATE TABLE IF NOT EXISTS provider_verified_hardware (
    provider_id TEXT PRIMARY KEY,
    hardware_class TEXT NOT NULL CHECK(hardware_class IN ('apple_silicon','nvidia','other')),
    updated_at_utc TEXT NOT NULL
);
`

const (
	// AffiliateAttributionWindow is the 90-day first-touch click attribution window.
	AffiliateAttributionWindow = 90 * 24 * time.Hour
	// NodeMinWithdrawalCredits is $1.00 USDC in micro-USD.
	NodeMinWithdrawalCredits int64 = 1_000_000
	// PayoutChallengeTTL bounds EIP-712 bind-wallet challenge nonces.
	PayoutChallengeTTL = 10 * time.Minute
)

var (
	ErrAffiliateDisabled          = errors.New("affiliate: program is disabled")
	ErrAffiliateInvalidCode       = errors.New("affiliate: referral code must be 3-32 lowercase letters, digits, hyphens, or underscores")
	ErrAffiliateCodeTaken         = errors.New("affiliate: referral code is already claimed")
	ErrAffiliatePartnerRequired   = errors.New("affiliate: partner tier required to claim a custom vanity slug")
	ErrAffiliateSelfReferral      = errors.New("affiliate: self-referrals are not permitted")
	ErrAffiliateAlreadyActive     = errors.New("affiliate: existing funded accounts cannot be retroactively attributed")
	ErrAffiliateNotFound          = errors.New("affiliate: referral code not found")
	ErrAffiliateInsufficientFunds = errors.New("affiliate: insufficient balance")
	ErrAffiliateBelowMinimum      = errors.New("affiliate: withdrawal amount is below minimum")
	ErrPayoutWalletNotBound       = errors.New("payout: bind a Base USDC wallet before withdrawing")
	ErrWithdrawalNotEligible      = errors.New("payout: withdrawals require Apple Silicon/NVIDIA node earnings or matured affiliate USDC")
	ErrWithdrawalChallengeInvalid = errors.New("payout: wallet challenge is invalid or expired")
	ErrWithdrawalInvalid          = errors.New("payout: invalid withdrawal request")
	ErrWithdrawalNotFound         = errors.New("payout: withdrawal request not found")
	ErrWithdrawalStateInvalid     = errors.New("payout: withdrawal request is not in a transitionable state")
)

var referralCodePattern = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{1,30}[a-z0-9]$`)

var reservedReferralSlugs = map[string]bool{
	"admin": true, "api": true, "app": true, "affiliate": true, "affiliates": true,
	"auth": true, "balance": true, "billing": true, "blog": true, "cdn": true,
	"console": true, "dashboard": true, "docs": true, "ehbp": true, "help": true,
	"host": true, "keys": true, "login": true, "logout": true, "mail": true,
	"malibu": true, "models": true, "network": true, "null": true, "oauth": true,
	"pricing": true, "privacy": true, "root": true, "settings": true, "signup": true,
	"status": true, "support": true, "team": true, "terms": true, "undefined": true,
	"v1": true, "wallet": true, "www": true,
}

// AffiliateConfig is re-exported for callers coordinating billing + affiliate settings.
type AffiliateConfig = config.AffiliateConfig

// AffiliateProfile describes an account's referral code and share link.
type AffiliateProfile struct {
	AccountID    string
	Code         string
	IsVanity     bool
	CreatedAtUTC string
	UpdatedAtUTC string
}

// AffiliateAttribution links a referred account to its lifetime first-touch referrer.
type AffiliateAttribution struct {
	ReferredAccountID        string
	ReferrerAccountID        string
	ReferralCode             string
	Source                   string
	AttributedAtUTC          string
	ExpiresAtUTC             string
	BlockedReason            string
	FirstDepositBonusGranted bool
}

// AffiliateLedgerEntry represents one accrual row in affiliate_ledger.
type AffiliateLedgerEntry struct {
	ID                int64  `json:"id"`
	ReferrerAccountID string `json:"-"`
	ReferredAccountID string `json:"referred_account_id"`
	SourceType        string `json:"source_type"`
	Model             string `json:"model"`
	PaidSpendCredits  int64  `json:"paid_spend_credits"`
	NetMarginCredits  int64  `json:"net_margin_credits"`
	RateBps           int64  `json:"rate_bps"`
	CommissionCredits int64  `json:"commission_credits"`
	SettledCredits    int64  `json:"settled_credits"`
	RemainingCredits  int64  `json:"remaining_credits"`
	TierAtAccrual     string `json:"tier_at_accrual"`
	Status            string `json:"status"`
	AccruedAtUTC      string `json:"accrued_at_utc"`
	MatureAtUTC       string `json:"mature_at_utc"`
	SettledAtUTC      string `json:"settled_at_utc,omitempty"`
}

// AffiliateConversion records a +10% credit conversion from matured commission.
type AffiliateConversion struct {
	ID                  string `json:"id"`
	CommissionCredits   int64  `json:"commission_credits"`
	PromoCreditsGranted int64  `json:"promo_credits_granted"`
	CreatedAtUTC        string `json:"created_at_utc"`
}

// AffiliateDashboard contains all metrics and controls for the Console Referrals tab.
type AffiliateDashboard struct {
	Enabled                  bool                   `json:"enabled"`
	Code                     string                 `json:"code"`
	IsVanity                 bool                   `json:"is_vanity"`
	ShareURL                 string                 `json:"share_url"`
	Tier                     string                 `json:"tier"`
	FleetBps                 int64                  `json:"fleet_bps"`
	RoutedBps                int64                  `json:"routed_bps"`
	MaxNetMarginShareBps     int64                  `json:"max_net_margin_share_bps"`
	FirstDepositBonusBps     int64                  `json:"first_deposit_bonus_bps"`
	FirstDepositBonusCap     int64                  `json:"first_deposit_bonus_cap_credits"`
	CreditConversionBonusBps int64                  `json:"credit_conversion_bonus_bps"`
	MinWithdrawalCredits     int64                  `json:"min_withdrawal_credits"`
	SettlementHoldDays       int                    `json:"settlement_hold_days"`
	PartnerThreshold         int                    `json:"partner_threshold"`
	CanClaimVanity           bool                   `json:"can_claim_vanity"`
	Clicks                   int64                  `json:"clicks"`
	Signups                  int64                  `json:"signups"`
	ActivePayingReferrals    int                    `json:"active_paying_referrals"`
	PendingCredits           int64                  `json:"pending_credits"`
	AvailableCredits         int64                  `json:"available_credits"`
	ConvertedCredits         int64                  `json:"converted_credits"`
	WithdrawnCredits         int64                  `json:"withdrawn_credits"`
	LifetimeEarnedCredits    int64                  `json:"lifetime_earned_credits"`
	ConvertPreviewCredits    int64                  `json:"convert_preview_credits"`
	AttributedByCode         string                 `json:"attributed_by_code,omitempty"`
	Ledger                   []AffiliateLedgerEntry `json:"ledger"`
	Conversions              []AffiliateConversion  `json:"conversions"`
}

// AccountPayoutWallet stores an account's verified EIP-712 Base USDC destination.
type AccountPayoutWallet struct {
	AccountID     string `json:"account_id"`
	WalletAddress string `json:"wallet_address"`
	Chain         string `json:"chain"`
	BoundAtUTC    string `json:"bound_at_utc"`
}

// AccountPayoutWalletChallenge holds a single-use nonce for EIP-712 binding.
type AccountPayoutWalletChallenge struct {
	Nonce        string `json:"nonce"`
	AccountID    string `json:"account_id"`
	Wallet       string `json:"wallet"`
	Chain        string `json:"chain"`
	ExpiresAtUTC string `json:"expires_at_utc"`
}

// USDCWithdrawalRequest records a Base USDC withdrawal requested from Console.
type USDCWithdrawalRequest struct {
	ID                string `json:"id"`
	AccountID         string `json:"-"`
	DestinationWallet string `json:"destination_wallet"`
	Chain             string `json:"chain"`
	TotalCredits      int64  `json:"total_credits"`
	NodeCredits       int64  `json:"node_credits"`
	AffiliateCredits  int64  `json:"affiliate_credits"`
	Status            string `json:"status"`
	TxHash            string `json:"tx_hash,omitempty"`
	FailureReason     string `json:"failure_reason,omitempty"`
	CreatedAtUTC      string `json:"created_at_utc"`
	UpdatedAtUTC      string `json:"updated_at_utc"`
}

// AccountPayoutSummary aggregates withdrawable USDC (Apple/NVIDIA nodes + Affiliate USDC).
type AccountPayoutSummary struct {
	Eligible                  bool                    `json:"eligible"`
	NodeProviderEligible      bool                    `json:"node_provider_eligible"`
	AffiliateEligible         bool                    `json:"affiliate_eligible"`
	HardwareClasses           []string                `json:"hardware_classes"`
	OwnedProviderIDs          []string                `json:"owned_provider_ids"`
	NodeWithdrawableCredits   int64                   `json:"node_withdrawable_credits"`
	NodePendingCredits        int64                   `json:"node_pending_credits"`
	AffiliateAvailableCredits int64                   `json:"affiliate_available_credits"`
	AffiliatePendingCredits   int64                   `json:"affiliate_pending_credits"`
	TotalWithdrawableCredits  int64                   `json:"total_withdrawable_credits"`
	MinWithdrawalCredits      int64                   `json:"min_withdrawal_credits"`
	BoundWallet               *AccountPayoutWallet    `json:"bound_wallet,omitempty"`
	RecentWithdrawals         []USDCWithdrawalRequest `json:"recent_withdrawals"`
	SpendOrder                []string                `json:"spend_order"`
}

// SetAffiliateConfig sets the runtime affiliate configuration on the store.
func (s *Store) SetAffiliateConfig(cfg config.AffiliateConfig) {
	s.affiliateCfgMu.Lock()
	s.affiliateCfg = cfg.WithDefaults()
	s.affiliateCfgSet = true
	s.affiliateCfgMu.Unlock()
}

// AffiliateConfig returns the active affiliate configuration.
func (s *Store) AffiliateConfig() config.AffiliateConfig {
	s.affiliateCfgMu.RLock()
	cfg := s.affiliateCfg
	set := s.affiliateCfgSet
	s.affiliateCfgMu.RUnlock()
	if !set {
		return config.DefaultAffiliateConfig()
	}
	return cfg.WithDefaults()
}

func (s *Store) ensureAffiliateTables(ctx context.Context) error {
	if _, err := s.db.ExecContext(ctx, affiliateSchema); err != nil {
		return fmt.Errorf("affiliate schema: %w", err)
	}
	return nil
}

// NormalizeReferralCode canonicalizes and validates a referral code or vanity slug.
func NormalizeReferralCode(raw string) (string, error) {
	code := strings.ToLower(strings.TrimSpace(raw))
	if !referralCodePattern.MatchString(code) {
		return "", ErrAffiliateInvalidCode
	}
	if strings.Contains(code, "--") || strings.Contains(code, "__") {
		return "", ErrAffiliateInvalidCode
	}
	if reservedReferralSlugs[code] {
		return "", ErrAffiliateInvalidCode
	}
	return code, nil
}

func generateDefaultReferralCode() (string, error) {
	var raw [4]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return "mb" + hex.EncodeToString(raw[:]), nil
}

func generateRandomID(prefix string) (string, error) {
	var raw [12]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return prefix + hex.EncodeToString(raw[:]), nil
}

func generateNonce32Hex() (string, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return "0x" + hex.EncodeToString(raw[:]), nil
}

func syncAccountGitHubTx(ctx context.Context, conn *sql.Conn, accountID string, githubUserID int64, now time.Time) error {
	if accountID == "" || githubUserID <= 0 {
		return nil
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	if _, err := conn.ExecContext(ctx, `
INSERT INTO account_github_links (account_id, github_user_id, updated_at_utc)
VALUES (?, ?, ?)
ON CONFLICT(account_id) DO UPDATE SET
    github_user_id = excluded.github_user_id,
    updated_at_utc = excluded.updated_at_utc`,
		accountID, githubUserID, stamp); err != nil {
		return fmt.Errorf("affiliate: sync github link: %w", err)
	}
	return nil
}

// SyncAccountGitHub links a gateway buyer account to its verified GitHub user ID
// so self-referral and node ownership checks stay consistent across requests.
func (s *Store) SyncAccountGitHub(ctx context.Context, accountID string, githubUserID int64, now time.Time) error {
	accountID = strings.TrimSpace(accountID)
	if accountID == "" || githubUserID <= 0 {
		return nil
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	return s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		return syncAccountGitHubTx(ctx, conn, accountID, githubUserID, now)
	})
}

func ensureAffiliateProfileTx(ctx context.Context, conn *sql.Conn, accountID string, now time.Time) (AffiliateProfile, error) {
	var prof AffiliateProfile
	var isVanity int
	err := conn.QueryRowContext(ctx, `
SELECT account_id, code, is_vanity, created_at_utc, updated_at_utc
  FROM affiliate_profiles
 WHERE account_id = ?`, accountID).Scan(&prof.AccountID, &prof.Code, &isVanity, &prof.CreatedAtUTC, &prof.UpdatedAtUTC)
	if err == nil {
		prof.IsVanity = isVanity == 1
		return prof, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return AffiliateProfile{}, fmt.Errorf("affiliate: profile lookup: %w", err)
	}

	stamp := now.UTC().Format(time.RFC3339Nano)
	for range 8 {
		code, err := generateDefaultReferralCode()
		if err != nil {
			return AffiliateProfile{}, fmt.Errorf("affiliate: generate code: %w", err)
		}
		res, err := conn.ExecContext(ctx, `
INSERT INTO affiliate_profiles (account_id, code, is_vanity, created_at_utc, updated_at_utc)
VALUES (?, ?, 0, ?, ?)
ON CONFLICT(code) DO NOTHING`,
			accountID, code, stamp, stamp)
		if err != nil {
			return AffiliateProfile{}, fmt.Errorf("affiliate: insert profile: %w", err)
		}
		if n, _ := res.RowsAffected(); n == 1 {
			return AffiliateProfile{
				AccountID:    accountID,
				Code:         code,
				IsVanity:     false,
				CreatedAtUTC: stamp,
				UpdatedAtUTC: stamp,
			}, nil
		}
	}
	return AffiliateProfile{}, fmt.Errorf("affiliate: could not allocate unique code")
}

// RecordAffiliateClick increments the daily click counter for an existing referral code.
// Unknown codes are ignored cleanly without exposing oracle errors.
func (s *Store) RecordAffiliateClick(ctx context.Context, rawCode string, now time.Time) (bool, error) {
	if !s.AffiliateConfig().Enabled {
		return false, ErrAffiliateDisabled
	}
	code, err := NormalizeReferralCode(rawCode)
	if err != nil {
		return false, nil
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	day := now.UTC().Format("2006-01-02")
	var exists int
	if err := s.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM affiliate_profiles WHERE code = ?)`, code).Scan(&exists); err != nil {
		return false, fmt.Errorf("affiliate: click code lookup: %w", err)
	}
	if exists == 0 {
		return false, nil
	}
	if _, err := s.db.ExecContext(ctx, `
INSERT INTO affiliate_click_counts (code, day, clicks)
VALUES (?, ?, 1)
ON CONFLICT(code, day) DO UPDATE SET clicks = clicks + 1`,
		code, day); err != nil {
		return false, fmt.Errorf("affiliate: click insert: %w", err)
	}
	return true, nil
}

func tableExistsTx(ctx context.Context, q allowanceDB, name string) (bool, error) {
	var n int
	if err := q.QueryRowContext(ctx, `SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?`, name).Scan(&n); err != nil {
		return false, err
	}
	return n > 0, nil
}

func accountWalletsTx(ctx context.Context, q allowanceDB, accountID string) (map[string]bool, error) {
	wallets := map[string]bool{}
	rows, err := q.QueryContext(ctx, `
SELECT DISTINCT lower(payer) FROM prepaid_payments WHERE account_id = ?
UNION
SELECT DISTINCT lower(wallet_address) FROM account_payout_wallets WHERE account_id = ?`, accountID, accountID)
	if err != nil {
		return nil, fmt.Errorf("affiliate: query account wallets: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var w string
		if err := rows.Scan(&w); err != nil {
			return nil, err
		}
		if w != "" {
			wallets[w] = true
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}

	var ghID sql.NullInt64
	err = q.QueryRowContext(ctx, `SELECT github_user_id FROM account_github_links WHERE account_id = ?`, accountID).Scan(&ghID)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}
	if ghID.Valid && ghID.Int64 > 0 {
		hasOwnership, err := tableExistsTx(ctx, q, "provider_ownership")
		if err != nil {
			return nil, err
		}
		hasPayoutAddrs, err := tableExistsTx(ctx, q, "provider_payout_addresses")
		if err != nil {
			return nil, err
		}
		if hasOwnership && hasPayoutAddrs {
			prows, err := q.QueryContext(ctx, `
SELECT DISTINCT lower(ppa.address)
  FROM provider_payout_addresses ppa
  JOIN provider_ownership po ON po.provider_id = ppa.provider_id
 WHERE po.github_user_id = ?`, ghID.Int64)
			if err != nil {
				return nil, fmt.Errorf("affiliate: query provider wallets: %w", err)
			}
			defer prows.Close()
			for prows.Next() {
				var w string
				if err := prows.Scan(&w); err != nil {
					return nil, err
				}
				if w != "" {
					wallets[w] = true
				}
			}
			if err := prows.Err(); err != nil {
				return nil, err
			}
		}
	}
	return wallets, nil
}

func checkSelfReferralTx(ctx context.Context, q allowanceDB, referrerAccountID, referredAccountID string) (string, error) {
	if referrerAccountID == referredAccountID {
		return "same_account", nil
	}
	var refGH, buyerGH sql.NullInt64
	if err := q.QueryRowContext(ctx, `SELECT github_user_id FROM account_github_links WHERE account_id = ?`, referrerAccountID).Scan(&refGH); err != nil && !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	if err := q.QueryRowContext(ctx, `SELECT github_user_id FROM account_github_links WHERE account_id = ?`, referredAccountID).Scan(&buyerGH); err != nil && !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	if refGH.Valid && buyerGH.Valid && refGH.Int64 > 0 && refGH.Int64 == buyerGH.Int64 {
		return "shared_github_identity", nil
	}

	refWallets, err := accountWalletsTx(ctx, q, referrerAccountID)
	if err != nil {
		return "", err
	}
	if len(refWallets) == 0 {
		return "", nil
	}
	buyerWallets, err := accountWalletsTx(ctx, q, referredAccountID)
	if err != nil {
		return "", err
	}
	for w := range buyerWallets {
		if refWallets[w] {
			return "shared_wallet", nil
		}
	}
	return "", nil
}

// AttributeReferral records a strict 90-day first-touch referral attribution.
// Existing first-touch attributions are preserved idempotently. Self-referrals
// return ErrAffiliateSelfReferral.
func (s *Store) AttributeReferral(ctx context.Context, referredAccountID string, githubUserID int64, rawCode string, firstClickAt time.Time, source string, now time.Time) (AffiliateAttribution, bool, error) {
	cfg := s.AffiliateConfig()
	if !cfg.Enabled {
		return AffiliateAttribution{}, false, ErrAffiliateDisabled
	}
	referredAccountID = strings.TrimSpace(referredAccountID)
	if referredAccountID == "" {
		return AffiliateAttribution{}, false, ErrPrepaidInvalid
	}
	code, err := NormalizeReferralCode(rawCode)
	if err != nil {
		return AffiliateAttribution{}, false, err
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if source == "" {
		source = "link"
	}
	// Reject expired 90-day first-touch clicks silently without attributing.
	if !firstClickAt.IsZero() && now.Sub(firstClickAt) > AffiliateAttributionWindow {
		return AffiliateAttribution{}, false, nil
	}

	var out AffiliateAttribution
	var newlyAttributed bool
	err = s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		if err := syncAccountGitHubTx(ctx, conn, referredAccountID, githubUserID, now); err != nil {
			return err
		}
		// Keep existing first-touch attribution immutable.
		var bonusInt int
		err := conn.QueryRowContext(ctx, `
SELECT referred_account_id, referrer_account_id, referral_code, source,
       attributed_at_utc, expires_at_utc, blocked_reason, first_deposit_bonus_granted
  FROM affiliate_attributions
 WHERE referred_account_id = ?`, referredAccountID).Scan(
			&out.ReferredAccountID, &out.ReferrerAccountID, &out.ReferralCode, &out.Source,
			&out.AttributedAtUTC, &out.ExpiresAtUTC, &out.BlockedReason, &bonusInt)
		if err == nil {
			out.FirstDepositBonusGranted = bonusInt == 1
			return nil
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("affiliate: attribution lookup: %w", err)
		}

		var referrerAccountID string
		err = conn.QueryRowContext(ctx, `SELECT account_id FROM affiliate_profiles WHERE code = ?`, code).Scan(&referrerAccountID)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrAffiliateNotFound
		}
		if err != nil {
			return fmt.Errorf("affiliate: lookup code owner: %w", err)
		}

		// Block retroactive attribution of already-funded buyer accounts (M4).
		var alreadyFunded int
		if err := conn.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM prepaid_balances WHERE account_id = ? AND paid_credits > 0)`, referredAccountID).Scan(&alreadyFunded); err != nil {
			return fmt.Errorf("affiliate: check prior funding: %w", err)
		}
		if alreadyFunded == 1 {
			return ErrAffiliateAlreadyActive
		}

		// Block multi-hop circular referral rings (A -> B -> ... -> A) up to 16 hops.
		cur := referrerAccountID
		for hop := 0; hop < 16 && cur != ""; hop++ {
			if cur == referredAccountID {
				return ErrAffiliateSelfReferral
			}
			var parent string
			pErr := conn.QueryRowContext(ctx, `SELECT referrer_account_id FROM affiliate_attributions WHERE referred_account_id = ? AND blocked_reason = ''`, cur).Scan(&parent)
			if errors.Is(pErr, sql.ErrNoRows) {
				break
			}
			if pErr != nil {
				return fmt.Errorf("affiliate: cycle check: %w", pErr)
			}
			cur = parent
		}

		// Block circular referral rings (A -> B -> A, M4).
		var circular int
		if err := conn.QueryRowContext(ctx, `
SELECT EXISTS(
    SELECT 1 FROM affiliate_attributions
     WHERE referred_account_id = ? AND referrer_account_id = ?
)`, referrerAccountID, referredAccountID).Scan(&circular); err != nil {
			return fmt.Errorf("affiliate: check circular referral: %w", err)
		}
		if circular == 1 {
			return ErrAffiliateSelfReferral
		}

		reason, err := checkSelfReferralTx(ctx, conn, referrerAccountID, referredAccountID)
		if err != nil {
			return err
		}
		if reason != "" {
			return ErrAffiliateSelfReferral
		}

		attrAt := now.UTC()
		if !firstClickAt.IsZero() && firstClickAt.Before(attrAt) {
			attrAt = firstClickAt.UTC()
		}
		attrStamp := now.UTC().Format(time.RFC3339Nano)
		expStamp := attrAt.Add(AffiliateAttributionWindow).Format(time.RFC3339Nano)
		if _, err := conn.ExecContext(ctx, `
INSERT INTO affiliate_attributions (
    referred_account_id, referrer_account_id, referral_code, source,
    attributed_at_utc, expires_at_utc, blocked_reason, first_deposit_bonus_granted
) VALUES (?, ?, ?, ?, ?, ?, '', 0)`,
			referredAccountID, referrerAccountID, code, source, attrStamp, expStamp); err != nil {
			return fmt.Errorf("affiliate: insert attribution: %w", err)
		}
		out = AffiliateAttribution{
			ReferredAccountID:        referredAccountID,
			ReferrerAccountID:        referrerAccountID,
			ReferralCode:             code,
			Source:                   source,
			AttributedAtUTC:          attrStamp,
			ExpiresAtUTC:             expStamp,
			FirstDepositBonusGranted: false,
		}
		newlyAttributed = true
		return nil
	})
	return out, newlyAttributed, err
}

func activePayingReferralsTx(ctx context.Context, q allowanceDB, cfg config.AffiliateConfig, referrerAccountID string) (int, error) {
	minSpend := cfg.PartnerMinReferralSpendCredits
	if minSpend <= 0 {
		minSpend = 10_000_000
	}
	var count int
	err := q.QueryRowContext(ctx, `
SELECT COUNT(*)
  FROM affiliate_attributions aa
 WHERE aa.referrer_account_id = ?1
   AND aa.blocked_reason = ''
   AND (
       COALESCE((SELECT spent_credits FROM prepaid_balances pb WHERE pb.account_id = aa.referred_account_id), 0) >= ?2
    OR COALESCE((SELECT SUM(usdc_credits) FROM promo_credit_charges pcc WHERE pcc.account_id = aa.referred_account_id), 0) >= ?2
    OR COALESCE((SELECT SUM(paid_spend_credits) FROM affiliate_ledger al WHERE al.referred_account_id = aa.referred_account_id AND al.status != 'voided'), 0) >= ?2
   )`, referrerAccountID, minSpend).Scan(&count)
	if err != nil {
		return 0, fmt.Errorf("affiliate: paying referrals count: %w", err)
	}
	return count, nil
}

func tierRatesForCount(cfg config.AffiliateConfig, payingCount int) (tier string, fleetBps int64, routedBps int64) {
	if payingCount >= cfg.PartnerMinPayingReferrals {
		return "partner", cfg.PartnerFleetBps, cfg.PartnerRoutedBps
	}
	return "starter", cfg.StarterFleetBps, cfg.StarterRoutedBps
}

// ClaimVanityCode assigns a custom vanity referral slug (e.g. "drj" -> ?ref=drj)
// to an affiliate account once it meets Partner qualification.
func (s *Store) ClaimVanityCode(ctx context.Context, accountID string, githubUserID int64, rawSlug string, now time.Time) (AffiliateProfile, error) {
	cfg := s.AffiliateConfig()
	if !cfg.Enabled {
		return AffiliateProfile{}, ErrAffiliateDisabled
	}
	accountID = strings.TrimSpace(accountID)
	if accountID == "" {
		return AffiliateProfile{}, ErrPrepaidInvalid
	}
	slug, err := NormalizeReferralCode(rawSlug)
	if err != nil {
		return AffiliateProfile{}, err
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}

	var prof AffiliateProfile
	err = s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		if err := syncAccountGitHubTx(ctx, conn, accountID, githubUserID, now); err != nil {
			return err
		}
		cur, err := ensureAffiliateProfileTx(ctx, conn, accountID, now)
		if err != nil {
			return err
		}
		paying, err := activePayingReferralsTx(ctx, conn, cfg, accountID)
		if err != nil {
			return err
		}
		if paying < cfg.PartnerMinPayingReferrals {
			return ErrAffiliatePartnerRequired
		}
		var owner string
		err = conn.QueryRowContext(ctx, `SELECT account_id FROM affiliate_profiles WHERE code = ?`, slug).Scan(&owner)
		if err == nil && owner != accountID {
			return ErrAffiliateCodeTaken
		}
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("affiliate: check code availability: %w", err)
		}
		stamp := now.UTC().Format(time.RFC3339Nano)
		if _, err := conn.ExecContext(ctx, `
UPDATE affiliate_profiles
   SET code = ?, is_vanity = 1, updated_at_utc = ?
 WHERE account_id = ?`, slug, stamp, accountID); err != nil {
			return fmt.Errorf("affiliate: claim vanity code: %w", err)
		}
		prof = AffiliateProfile{
			AccountID:    accountID,
			Code:         slug,
			IsVanity:     true,
			CreatedAtUTC: cur.CreatedAtUTC,
			UpdatedAtUTC: stamp,
		}
		return nil
	})
	return prof, err
}

func maybeGrantReferralFirstDepositBonusTx(ctx context.Context, conn *sql.Conn, cfg config.AffiliateConfig, accountID, payer string, depositCredits int64, now time.Time) (int64, error) {
	if !cfg.Enabled || cfg.FirstDepositBonusBps <= 0 || cfg.FirstDepositBonusCap <= 0 || depositCredits <= 0 {
		return 0, nil
	}
	var referrerID, code, blockedReason string
	var granted int
	err := conn.QueryRowContext(ctx, `
SELECT referrer_account_id, referral_code, blocked_reason, first_deposit_bonus_granted
  FROM affiliate_attributions
 WHERE referred_account_id = ?`, accountID).Scan(&referrerID, &code, &blockedReason, &granted)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	if err != nil {
		return 0, fmt.Errorf("affiliate: deposit bonus lookup: %w", err)
	}
	if blockedReason != "" || granted == 1 {
		return 0, nil
	}

	// Re-check self-referral now that the buyer has funded from a real Base wallet.
	reason, err := checkSelfReferralTx(ctx, conn, referrerID, accountID)
	if err != nil {
		return 0, err
	}
	if reason == "" && payer != "" {
		refWallets, err := accountWalletsTx(ctx, conn, referrerID)
		if err != nil {
			return 0, err
		}
		if refWallets[strings.ToLower(strings.TrimSpace(payer))] {
			reason = "shared_deposit_wallet"
		}
	}
	if reason != "" {
		if err := blockAttributionTx(ctx, conn, accountID, reason); err != nil {
			return 0, err
		}
		return 0, nil
	}

	bonus := (depositCredits * cfg.FirstDepositBonusBps) / 10_000
	if bonus > cfg.FirstDepositBonusCap {
		bonus = cfg.FirstDepositBonusCap
	}
	if bonus <= 0 {
		return 0, nil
	}
	metaBytes, _ := json.Marshal(map[string]any{
		"referral_code":   code,
		"deposit_credits": depositCredits,
	})
	added, err := grantPromoCreditsTx(ctx, conn, accountID, "referral_first_deposit", bonus, "ref_first_deposit:"+accountID, string(metaBytes), now)
	if err != nil {
		return 0, err
	}
	if added {
		if _, err := conn.ExecContext(ctx, `UPDATE affiliate_attributions SET first_deposit_bonus_granted = 1 WHERE referred_account_id = ?`, accountID); err != nil {
			return 0, fmt.Errorf("affiliate: mark deposit bonus granted: %w", err)
		}
		return bonus, nil
	}
	return 0, nil
}

func blockAttributionTx(ctx context.Context, conn *sql.Conn, referredAccountID, reason string) error {
	if _, err := conn.ExecContext(ctx, `
UPDATE affiliate_attributions
   SET blocked_reason = ?
 WHERE referred_account_id = ? AND blocked_reason = ''`, reason, referredAccountID); err != nil {
		return fmt.Errorf("affiliate: block attribution: %w", err)
	}
	if _, err := conn.ExecContext(ctx, `
UPDATE affiliate_ledger
   SET status = 'void',
       settlement_ref = ?
 WHERE referred_account_id = ? AND status = 'pending'`, reason, referredAccountID); err != nil {
		return fmt.Errorf("affiliate: void pending ledger: %w", err)
	}
	return nil
}

func reconcileAccountSelfReferralsTx(ctx context.Context, conn *sql.Conn, accountID string) error {
	rows, err := conn.QueryContext(ctx, `
SELECT referrer_account_id, referred_account_id
  FROM affiliate_attributions
 WHERE (referrer_account_id = ?1 OR referred_account_id = ?1)
   AND blocked_reason = ''`, accountID)
	if err != nil {
		return fmt.Errorf("affiliate: scan attributions for self-check: %w", err)
	}
	type pair struct{ ref, buyer string }
	var pairs []pair
	for rows.Next() {
		var p pair
		if err := rows.Scan(&p.ref, &p.buyer); err != nil {
			_ = rows.Close()
			return err
		}
		pairs = append(pairs, p)
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	_ = rows.Close()

	for _, p := range pairs {
		reason, err := checkSelfReferralTx(ctx, conn, p.ref, p.buyer)
		if err != nil {
			return err
		}
		if reason != "" {
			if err := blockAttributionTx(ctx, conn, p.buyer, reason); err != nil {
				return err
			}
		}
	}
	return nil
}

func (s *Store) accrueAffiliateCommissionTx(ctx context.Context, conn *sql.Conn, accountID, sourceType, sourceRefID, model, normalizedModel string, usdcSpendCredits, totalGrossCredits, providerCredits int64, now time.Time) error {
	cfg := s.AffiliateConfig()
	if !cfg.Enabled || usdcSpendCredits <= 0 {
		return nil
	}
	var referrerID, blockedReason string
	err := conn.QueryRowContext(ctx, `
SELECT referrer_account_id, blocked_reason
  FROM affiliate_attributions
 WHERE referred_account_id = ?`, accountID).Scan(&referrerID, &blockedReason)
	if errors.Is(err, sql.ErrNoRows) || blockedReason != "" {
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		return nil
	}
	if err != nil {
		return fmt.Errorf("affiliate: lookup buyer attribution: %w", err)
	}
	if reason, err := checkSelfReferralTx(ctx, conn, referrerID, accountID); err != nil {
		return err
	} else if reason != "" {
		return blockAttributionTx(ctx, conn, accountID, reason)
	}

	payingCount, err := activePayingReferralsTx(ctx, conn, cfg, referrerID)
	if err != nil {
		return err
	}
	tier, fleetBps, routedBps := tierRatesForCount(cfg, payingCount)

	var rateBps int64
	var netMarginCredits int64
	if sourceType == "fleet" {
		rateBps = fleetBps
		if totalGrossCredits > 0 {
			operatorCredits := max(totalGrossCredits-providerCredits, 0)
			netMarginCredits = mulDivInt64(usdcSpendCredits, operatorCredits, totalGrossCredits)
		}
	} else {
		rateBps = routedBps
		marginBps := cfg.DefaultRoutedMarginBps
		if mb, ok := cfg.RoutedMarginBpsByModel[normalizedModel]; ok && mb >= 0 {
			marginBps = mb
		} else if mb, ok := cfg.RoutedMarginBpsByModel[model]; ok && mb >= 0 {
			marginBps = mb
		}
		netMarginCredits = mulDivInt64(usdcSpendCredits, marginBps, 10_000)
	}

	rawCommission := mulDivInt64(usdcSpendCredits, rateBps, 10_000)
	capCommission := mulDivInt64(netMarginCredits, cfg.MaxNetMarginShareBps, 10_000)
	commission := min(rawCommission, capCommission)
	if commission <= 0 {
		return nil
	}

	accruedAt := now.UTC()
	matureAt := accruedAt.Add(time.Duration(cfg.SettlementHoldDays) * 24 * time.Hour)
	_, err = conn.ExecContext(ctx, `
INSERT INTO affiliate_ledger (
    referrer_account_id, referred_account_id, source_type, source_ref_id, model,
    paid_spend_credits, net_margin_credits, rate_bps, commission_credits, settled_credits,
    tier_at_accrual, status, accrued_at_utc, mature_at_utc
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, 'pending', ?, ?)
ON CONFLICT(source_ref_id) DO NOTHING`,
		referrerID, accountID, sourceType, sourceRefID, model,
		usdcSpendCredits, netMarginCredits, rateBps, commission, tier,
		accruedAt.Format(time.RFC3339Nano), matureAt.Format(time.RFC3339Nano))
	if err != nil {
		return fmt.Errorf("affiliate: insert ledger commission: %w", err)
	}
	return nil
}

// MatureAffiliateCommissions promotes commissions whose settlement hold window has
// elapsed from pending to available, voiding any rows tied to blocked self-referrals.
func (s *Store) MatureAffiliateCommissions(ctx context.Context, now time.Time) (int64, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	var matured int64
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		if _, err := conn.ExecContext(ctx, `
UPDATE affiliate_ledger
   SET status = 'void',
       settlement_ref = 'blocked_attribution'
 WHERE status = 'pending'
   AND EXISTS(
       SELECT 1 FROM affiliate_attributions aa
        WHERE aa.referred_account_id = affiliate_ledger.referred_account_id
          AND aa.blocked_reason <> ''
   )`); err != nil {
			return fmt.Errorf("affiliate: void blocked commissions: %w", err)
		}
		res, err := conn.ExecContext(ctx, `
UPDATE affiliate_ledger
   SET status = 'available'
 WHERE status = 'pending'
   AND mature_at_utc <= ?`, stamp)
		if err != nil {
			return fmt.Errorf("affiliate: mature commissions: %w", err)
		}
		n, _ := res.RowsAffected()
		matured = n
		return nil
	})
	return matured, err
}

type affiliateLedgerAlloc struct {
	ledgerID int64
	amount   int64
}

func mulDivInt64(a, b, denom int64) int64 {
	if a <= 0 || b <= 0 || denom <= 0 {
		return 0
	}
	res := new(big.Int).Mul(big.NewInt(a), big.NewInt(b))
	res.Quo(res, big.NewInt(denom))
	if !res.IsInt64() {
		return 0
	}
	return res.Int64()
}

// PayoutsEnabled reports whether the coordinator's Base USDC payout rail is enabled.
func (s *Store) PayoutsEnabled() bool {
	return s.payoutsEnabled.Load()
}

// RecordProviderHardwareClass persists a verified provider hardware class
// ("apple_silicon", "nvidia", or "other") so offline node eligibility checks
// never guess or default unknown hardware to Apple Silicon (M2).
func (s *Store) RecordProviderHardwareClass(ctx context.Context, providerID, hardwareClass string, now time.Time) error {
	providerID = strings.TrimSpace(providerID)
	if providerID == "" || (hardwareClass != "apple_silicon" && hardwareClass != "nvidia" && hardwareClass != "other") {
		return nil
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
INSERT INTO provider_verified_hardware (provider_id, hardware_class, updated_at_utc)
VALUES (?, ?, ?)
ON CONFLICT(provider_id) DO UPDATE SET
    hardware_class = excluded.hardware_class,
    updated_at_utc = excluded.updated_at_utc`,
		providerID, hardwareClass, now.UTC().Format(time.RFC3339Nano))
	return err
}

// LookupProviderHardwareClass returns a previously recorded verified hardware class.
func (s *Store) LookupProviderHardwareClass(ctx context.Context, providerID string) (string, bool, error) {
	var cls string
	err := s.db.QueryRowContext(ctx, `SELECT hardware_class FROM provider_verified_hardware WHERE provider_id = ?`, strings.TrimSpace(providerID)).Scan(&cls)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return cls, true, nil
}

func consumeAvailableCommissionsTx(ctx context.Context, conn *sql.Conn, accountID string, amountCredits int64, targetStatus, settlementRef string, now time.Time) (int64, []affiliateLedgerAlloc, error) {
	rows, err := conn.QueryContext(ctx, `
SELECT id, commission_credits, settled_credits
  FROM affiliate_ledger
 WHERE referrer_account_id = ?
   AND status = 'available'
   AND settled_credits < commission_credits
 ORDER BY id ASC`, accountID)
	if err != nil {
		return 0, nil, fmt.Errorf("affiliate: select available rows: %w", err)
	}
	type availRow struct {
		id         int64
		commission int64
		settled    int64
	}
	var avail []availRow
	var totalAvail int64
	for rows.Next() {
		var r availRow
		if err := rows.Scan(&r.id, &r.commission, &r.settled); err != nil {
			_ = rows.Close()
			return 0, nil, err
		}
		avail = append(avail, r)
		totalAvail += r.commission - r.settled
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return 0, nil, err
	}
	_ = rows.Close()

	if amountCredits <= 0 {
		amountCredits = totalAvail
	}
	if amountCredits <= 0 || totalAvail < amountCredits {
		return 0, nil, ErrAffiliateInsufficientFunds
	}

	remaining := amountCredits
	stamp := now.UTC().Format(time.RFC3339Nano)
	allocs := make([]affiliateLedgerAlloc, 0, len(avail))
	for _, r := range avail {
		if remaining <= 0 {
			break
		}
		rowRem := r.commission - r.settled
		take := min(remaining, rowRem)
		newSettled := r.settled + take
		newStatus := "available"
		var settledAt any
		if newSettled == r.commission {
			newStatus = targetStatus
			settledAt = stamp
		}
		if _, err := conn.ExecContext(ctx, `
UPDATE affiliate_ledger
   SET settled_credits = ?,
       status = ?,
       settled_at_utc = COALESCE(settled_at_utc, ?),
       settlement_ref = CASE WHEN ? <> '' THEN ? ELSE settlement_ref END
 WHERE id = ?`, newSettled, newStatus, settledAt, settlementRef, settlementRef, r.id); err != nil {
			return 0, nil, fmt.Errorf("affiliate: settle ledger row: %w", err)
		}
		allocs = append(allocs, affiliateLedgerAlloc{ledgerID: r.id, amount: take})
		remaining -= take
	}
	return amountCredits, allocs, nil
}

// ConvertAffiliateToCredit converts matured affiliate USDC commission into
// non-withdrawable Malibu inference credit with the configured +10% bonus.
func (s *Store) ConvertAffiliateToCredit(ctx context.Context, accountID string, amountCredits int64, now time.Time) (AffiliateConversion, error) {
	cfg := s.AffiliateConfig()
	if !cfg.Enabled {
		return AffiliateConversion{}, ErrAffiliateDisabled
	}
	accountID = strings.TrimSpace(accountID)
	if accountID == "" || amountCredits < 0 {
		return AffiliateConversion{}, ErrPrepaidInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}

	var out AffiliateConversion
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		convID, err := generateRandomID("conv_")
		if err != nil {
			return fmt.Errorf("affiliate: conversion id: %w", err)
		}
		used, _, err := consumeAvailableCommissionsTx(ctx, conn, accountID, amountCredits, "converted", convID, now)
		if err != nil {
			return err
		}
		bonus := (used * cfg.CreditConversionBonusBps) / 10_000
		granted := used + bonus
		stamp := now.UTC().Format(time.RFC3339Nano)
		if _, err := conn.ExecContext(ctx, `
INSERT INTO affiliate_credit_conversions (id, account_id, commission_credits, promo_credits_granted, created_at_utc)
VALUES (?, ?, ?, ?, ?)`,
			convID, accountID, used, granted, stamp); err != nil {
			return fmt.Errorf("affiliate: insert conversion: %w", err)
		}
		metaBytes, _ := json.Marshal(map[string]any{
			"conversion_id":      convID,
			"commission_credits": used,
			"bonus_bps":          cfg.CreditConversionBonusBps,
		})
		if _, err := grantPromoCreditsTx(ctx, conn, accountID, "affiliate_convert", granted, "aff_conv:"+convID, string(metaBytes), now); err != nil {
			return err
		}
		out = AffiliateConversion{
			ID:                  convID,
			CommissionCredits:   used,
			PromoCreditsGranted: granted,
			CreatedAtUTC:        stamp,
		}
		return nil
	})
	return out, err
}

// GetAffiliateDashboard ensures the account has a referral code and returns full
// analytics, tier progress, balances, and recent ledger/conversion rows.
func (s *Store) GetAffiliateDashboard(ctx context.Context, accountID string, githubUserID int64, limit int, now time.Time) (AffiliateDashboard, error) {
	cfg := s.AffiliateConfig()
	accountID = strings.TrimSpace(accountID)
	if accountID == "" {
		return AffiliateDashboard{}, ErrPrepaidInvalid
	}
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}

	var out AffiliateDashboard
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		if err := syncAccountGitHubTx(ctx, conn, accountID, githubUserID, now); err != nil {
			return err
		}
		prof, err := ensureAffiliateProfileTx(ctx, conn, accountID, now)
		if err != nil {
			return err
		}
		paying, err := activePayingReferralsTx(ctx, conn, cfg, accountID)
		if err != nil {
			return err
		}
		tier, fleetBps, routedBps := tierRatesForCount(cfg, paying)

		var clicks, signups int64
		if err := conn.QueryRowContext(ctx, `SELECT COALESCE(SUM(clicks), 0) FROM affiliate_click_counts WHERE code = ?`, prof.Code).Scan(&clicks); err != nil {
			return fmt.Errorf("affiliate: clicks sum: %w", err)
		}
		if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM affiliate_attributions WHERE referrer_account_id = ? AND blocked_reason = ''`, accountID).Scan(&signups); err != nil {
			return fmt.Errorf("affiliate: signups count: %w", err)
		}

		var pending, available, converted, withdrawn, lifetime int64
		if err := conn.QueryRowContext(ctx, `
SELECT COALESCE(SUM(CASE WHEN status = 'pending' THEN commission_credits ELSE 0 END), 0),
       COALESCE(SUM(CASE WHEN status = 'available' THEN commission_credits - settled_credits ELSE 0 END), 0),
       COALESCE((SELECT SUM(commission_credits) FROM affiliate_credit_conversions WHERE account_id = ?1), 0),
       COALESCE((SELECT SUM(affiliate_credits) FROM usdc_withdrawal_requests WHERE account_id = ?1 AND status IN ('queued','processing','completed')), 0),
       COALESCE(SUM(CASE WHEN status <> 'void' THEN commission_credits ELSE 0 END), 0)
  FROM affiliate_ledger
 WHERE referrer_account_id = ?1`, accountID).Scan(&pending, &available, &converted, &withdrawn, &lifetime); err != nil {
			return fmt.Errorf("affiliate: commission summary: %w", err)
		}

		var attrCode string
		_ = conn.QueryRowContext(ctx, `SELECT referral_code FROM affiliate_attributions WHERE referred_account_id = ? AND blocked_reason = ''`, accountID).Scan(&attrCode)

		lrows, err := conn.QueryContext(ctx, `
SELECT id, referred_account_id, source_type, model, paid_spend_credits, net_margin_credits,
       rate_bps, commission_credits, settled_credits, tier_at_accrual, status,
       accrued_at_utc, mature_at_utc, COALESCE(settled_at_utc, '')
  FROM affiliate_ledger
 WHERE referrer_account_id = ?
 ORDER BY id DESC
 LIMIT ?`, accountID, limit)
		if err != nil {
			return fmt.Errorf("affiliate: ledger rows: %w", err)
		}
		ledger := []AffiliateLedgerEntry{}
		for lrows.Next() {
			var e AffiliateLedgerEntry
			if err := lrows.Scan(
				&e.ID, &e.ReferredAccountID, &e.SourceType, &e.Model, &e.PaidSpendCredits,
				&e.NetMarginCredits, &e.RateBps, &e.CommissionCredits, &e.SettledCredits,
				&e.TierAtAccrual, &e.Status, &e.AccruedAtUTC, &e.MatureAtUTC, &e.SettledAtUTC,
			); err != nil {
				_ = lrows.Close()
				return err
			}
			e.ReferrerAccountID = accountID
			if e.Status == "available" {
				e.RemainingCredits = max(e.CommissionCredits-e.SettledCredits, 0)
			}
			ledger = append(ledger, e)
		}
		if err := lrows.Err(); err != nil {
			_ = lrows.Close()
			return err
		}
		_ = lrows.Close()

		crows, err := conn.QueryContext(ctx, `
SELECT id, commission_credits, promo_credits_granted, created_at_utc
  FROM affiliate_credit_conversions
 WHERE account_id = ?
 ORDER BY created_at_utc DESC
 LIMIT 20`, accountID)
		if err != nil {
			return fmt.Errorf("affiliate: conversion rows: %w", err)
		}
		conversions := []AffiliateConversion{}
		for crows.Next() {
			var c AffiliateConversion
			if err := crows.Scan(&c.ID, &c.CommissionCredits, &c.PromoCreditsGranted, &c.CreatedAtUTC); err != nil {
				_ = crows.Close()
				return err
			}
			conversions = append(conversions, c)
		}
		if err := crows.Err(); err != nil {
			_ = crows.Close()
			return err
		}
		_ = crows.Close()

		shareBase := strings.TrimRight(cfg.PublicBaseURL, "/")
		convertPreview := available + (available*cfg.CreditConversionBonusBps)/10_000
		out = AffiliateDashboard{
			Enabled:                  cfg.Enabled,
			Code:                     prof.Code,
			IsVanity:                 prof.IsVanity,
			ShareURL:                 shareBase + "/?ref=" + prof.Code,
			Tier:                     tier,
			FleetBps:                 fleetBps,
			RoutedBps:                routedBps,
			MaxNetMarginShareBps:     cfg.MaxNetMarginShareBps,
			FirstDepositBonusBps:     cfg.FirstDepositBonusBps,
			FirstDepositBonusCap:     cfg.FirstDepositBonusCap,
			CreditConversionBonusBps: cfg.CreditConversionBonusBps,
			MinWithdrawalCredits:     cfg.MinWithdrawalCredits,
			SettlementHoldDays:       cfg.SettlementHoldDays,
			PartnerThreshold:         cfg.PartnerMinPayingReferrals,
			CanClaimVanity:           paying >= cfg.PartnerMinPayingReferrals,
			Clicks:                   clicks,
			Signups:                  signups,
			ActivePayingReferrals:    paying,
			PendingCredits:           pending,
			AvailableCredits:         available,
			ConvertedCredits:         converted,
			WithdrawnCredits:         withdrawn,
			LifetimeEarnedCredits:    lifetime,
			ConvertPreviewCredits:    convertPreview,
			AttributedByCode:         attrCode,
			Ledger:                   ledger,
			Conversions:              conversions,
		}
		return nil
	})
	return out, err
}

// CreatePayoutWalletChallenge generates a single-use nonce for binding a Base
// USDC withdrawal wallet via EIP-712 typed-data signature.
func (s *Store) CreatePayoutWalletChallenge(ctx context.Context, accountID, canonicalWallet string, now time.Time) (AccountPayoutWalletChallenge, error) {
	accountID = strings.TrimSpace(accountID)
	canonicalWallet = strings.TrimSpace(canonicalWallet)
	if accountID == "" || canonicalWallet == "" {
		return AccountPayoutWalletChallenge{}, ErrPrepaidInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	nonce, err := generateNonce32Hex()
	if err != nil {
		return AccountPayoutWalletChallenge{}, fmt.Errorf("payout: generate nonce: %w", err)
	}
	issuedAt := now.UTC()
	expiresAt := issuedAt.Add(PayoutChallengeTTL)
	if _, err := s.db.ExecContext(ctx, `
INSERT INTO account_payout_wallet_nonces (nonce, account_id, wallet_address, issued_at_utc, expires_at_utc)
VALUES (?, ?, ?, ?, ?)`,
		nonce, accountID, canonicalWallet, issuedAt.Format(time.RFC3339Nano), expiresAt.Format(time.RFC3339Nano)); err != nil {
		return AccountPayoutWalletChallenge{}, fmt.Errorf("payout: save nonce: %w", err)
	}
	return AccountPayoutWalletChallenge{
		Nonce:        nonce,
		AccountID:    accountID,
		Wallet:       canonicalWallet,
		Chain:        "base-mainnet",
		ExpiresAtUTC: expiresAt.Format(time.RFC3339Nano),
	}, nil
}

// ConsumePayoutWalletChallenge validates and marks single-use an active bind challenge.
func (s *Store) ConsumePayoutWalletChallenge(ctx context.Context, accountID, canonicalWallet, nonce string, now time.Time) error {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	return s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		var dbAcct, dbWallet, expStr string
		var used sql.NullString
		err := conn.QueryRowContext(ctx, `
SELECT account_id, wallet_address, expires_at_utc, used_at_utc
  FROM account_payout_wallet_nonces
 WHERE nonce = ?`, nonce).Scan(&dbAcct, &dbWallet, &expStr, &used)
		if errors.Is(err, sql.ErrNoRows) || used.Valid {
			return ErrWithdrawalChallengeInvalid
		}
		if err != nil {
			return fmt.Errorf("payout: challenge lookup: %w", err)
		}
		if dbAcct != accountID || !strings.EqualFold(dbWallet, canonicalWallet) {
			return ErrWithdrawalChallengeInvalid
		}
		expAt, err := time.Parse(time.RFC3339Nano, expStr)
		if err != nil || now.UTC().After(expAt) {
			return ErrWithdrawalChallengeInvalid
		}
		res, err := conn.ExecContext(ctx, `
UPDATE account_payout_wallet_nonces
   SET used_at_utc = ?
 WHERE nonce = ? AND used_at_utc IS NULL`, now.UTC().Format(time.RFC3339Nano), nonce)
		if err != nil {
			return fmt.Errorf("payout: consume challenge: %w", err)
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return ErrWithdrawalChallengeInvalid
		}
		return nil
	})
}

// BindAccountPayoutWallet saves a verified EIP-712 Base USDC withdrawal wallet
// and re-evaluates self-referral guards across any attributions sharing that address.
func (s *Store) BindAccountPayoutWallet(ctx context.Context, accountID string, githubUserID int64, canonicalWallet, nonce, sigHex, digestHex string, now time.Time) (AccountPayoutWallet, error) {
	accountID = strings.TrimSpace(accountID)
	canonicalWallet = strings.TrimSpace(canonicalWallet)
	if accountID == "" || canonicalWallet == "" || nonce == "" || sigHex == "" || digestHex == "" {
		return AccountPayoutWallet{}, ErrPrepaidInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	var out AccountPayoutWallet
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		if err := syncAccountGitHubTx(ctx, conn, accountID, githubUserID, now); err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx, `
INSERT INTO account_payout_wallets (account_id, wallet_address, chain, nonce, sig_hex, digest_hex, bound_at_utc)
VALUES (?, ?, 'base-mainnet', ?, ?, ?, ?)
ON CONFLICT(account_id) DO UPDATE SET
    wallet_address = excluded.wallet_address,
    chain = excluded.chain,
    nonce = excluded.nonce,
    sig_hex = excluded.sig_hex,
    digest_hex = excluded.digest_hex,
    bound_at_utc = excluded.bound_at_utc`,
			accountID, canonicalWallet, nonce, sigHex, digestHex, stamp); err != nil {
			return fmt.Errorf("payout: bind account wallet: %w", err)
		}
		if err := reconcileAccountSelfReferralsTx(ctx, conn, accountID); err != nil {
			return err
		}
		out = AccountPayoutWallet{
			AccountID:     accountID,
			WalletAddress: canonicalWallet,
			Chain:         "base-mainnet",
			BoundAtUTC:    stamp,
		}
		return nil
	})
	return out, err
}

func accountPayoutWalletTx(ctx context.Context, q allowanceDB, accountID string) (*AccountPayoutWallet, error) {
	var w AccountPayoutWallet
	err := q.QueryRowContext(ctx, `
SELECT account_id, wallet_address, chain, bound_at_utc
  FROM account_payout_wallets
 WHERE account_id = ?`, accountID).Scan(&w.AccountID, &w.WalletAddress, &w.Chain, &w.BoundAtUTC)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("payout: wallet lookup: %w", err)
	}
	return &w, nil
}

type readyPayoutSlice struct {
	id        int64
	remaining int64
}

func unclaimedReadyPayoutSlicesTx(ctx context.Context, q allowanceDB, providerIDs []string) ([]readyPayoutSlice, int64, error) {
	if len(providerIDs) == 0 {
		return nil, 0, nil
	}
	hasReady, err := tableExistsTx(ctx, q, "ledger_payout_ready")
	if err != nil || !hasReady {
		return nil, 0, err
	}
	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(providerIDs)), ",")
	args := make([]any, 0, len(providerIDs))
	for _, id := range providerIDs {
		args = append(args, id)
	}
	hasAttempts, err := tableExistsTx(ctx, q, "payout_attempts")
	if err != nil {
		return nil, 0, err
	}
	attemptGuard := ""
	if hasAttempts {
		attemptGuard = `
   AND NOT EXISTS (
       SELECT 1 FROM payout_attempts pa
        WHERE pa.payout_id = lpr.id
          AND pa.abandoned_at_utc IS NULL
          AND pa.is_cancel_self_transfer = 0
   )`
	}
	rows, err := q.QueryContext(ctx, `
SELECT lpr.id,
       MAX(lpr.provider_credits - COALESCE((
           SELECT SUM(wpc.amount_credits)
             FROM withdrawal_payout_claims wpc
             JOIN usdc_withdrawal_requests uwr ON uwr.id = wpc.withdrawal_id
            WHERE wpc.payout_ready_id = lpr.id
              AND uwr.status IN ('queued','processing','completed')
       ), 0), 0) AS rem
  FROM ledger_payout_ready lpr
 WHERE lpr.status = 'ready'
   AND lpr.provider_id IN (`+placeholders+`)`+attemptGuard+`
 ORDER BY lpr.id ASC`, args...)
	if err != nil {
		return nil, 0, fmt.Errorf("payout: ready node slices: %w", err)
	}
	var candidates []readyPayoutSlice
	for rows.Next() {
		var s readyPayoutSlice
		if err := rows.Scan(&s.id, &s.remaining); err != nil {
			_ = rows.Close()
			return nil, 0, err
		}
		if s.remaining > 0 {
			candidates = append(candidates, s)
		}
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return nil, 0, err
	}
	_ = rows.Close()

	// SPEC-022 revalidation: exclude any row whose source credits were quarantined/invalidated.
	var slices []readyPayoutSlice
	var total int64
	for _, s := range candidates {
		ok, vErr := validatePayoutReadySpec022Tx(ctx, q, s.id)
		if vErr != nil {
			return nil, 0, vErr
		}
		if !ok {
			continue
		}
		slices = append(slices, s)
		total += s.remaining
	}
	return slices, total, nil
}

func nodeEarningsForProvidersTx(ctx context.Context, q allowanceDB, _ string, providerIDs []string) (readyCredits int64, pendingCredits int64, err error) {
	if len(providerIDs) == 0 {
		return 0, 0, nil
	}
	_, readyCredits, err = unclaimedReadyPayoutSlicesTx(ctx, q, providerIDs)
	if err != nil {
		return 0, 0, err
	}

	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(providerIDs)), ",")
	args := make([]any, 0, len(providerIDs))
	for _, id := range providerIDs {
		args = append(args, id)
	}
	hasReqCredits, err := tableExistsTx(ctx, q, "ledger_request_credits")
	if err != nil {
		return 0, 0, err
	}
	if hasReqCredits {
		if err := q.QueryRowContext(ctx, `
SELECT COALESCE(SUM(provider_credits), 0)
  FROM ledger_request_credits
 WHERE provider_id IN (`+placeholders+`)
   AND settlement_id IS NULL
   AND quarantined = 0`, args...).Scan(&pendingCredits); err != nil {
			return 0, 0, fmt.Errorf("payout: pending node credits: %w", err)
		}
	}
	return readyCredits, pendingCredits, nil
}

// GetAccountPayoutSummary returns withdrawable Base USDC balances across eligible
// Apple Silicon / NVIDIA node earnings and matured Affiliate USDC commissions.
func (s *Store) GetAccountPayoutSummary(ctx context.Context, accountID string, githubUserID int64, eligibleProviderIDs, hardwareClasses []string, now time.Time) (AccountPayoutSummary, error) {
	cfg := s.AffiliateConfig()
	accountID = strings.TrimSpace(accountID)
	if accountID == "" {
		return AccountPayoutSummary{}, ErrPrepaidInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}

	var out AccountPayoutSummary
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		if err := syncAccountGitHubTx(ctx, conn, accountID, githubUserID, now); err != nil {
			return err
		}
		nodeReady, nodePending, err := nodeEarningsForProvidersTx(ctx, conn, accountID, eligibleProviderIDs)
		if err != nil {
			return err
		}
		var affAvail, affPending int64
		if err := conn.QueryRowContext(ctx, `
SELECT COALESCE(SUM(CASE WHEN status = 'available' THEN commission_credits - settled_credits ELSE 0 END), 0),
       COALESCE(SUM(CASE WHEN status = 'pending' THEN commission_credits ELSE 0 END), 0)
  FROM affiliate_ledger
 WHERE referrer_account_id = ?`, accountID).Scan(&affAvail, &affPending); err != nil {
			return fmt.Errorf("payout: affiliate balance: %w", err)
		}
		wallet, err := accountPayoutWalletTx(ctx, conn, accountID)
		if err != nil {
			return err
		}
		rows, err := conn.QueryContext(ctx, `
SELECT id, destination_wallet, chain, total_credits, node_credits, affiliate_credits,
       status, tx_hash, failure_reason, created_at_utc, updated_at_utc
  FROM usdc_withdrawal_requests
 WHERE account_id = ?
 ORDER BY created_at_utc DESC
 LIMIT 20`, accountID)
		if err != nil {
			return fmt.Errorf("payout: recent withdrawals: %w", err)
		}
		recent := []USDCWithdrawalRequest{}
		for rows.Next() {
			var r USDCWithdrawalRequest
			if err := rows.Scan(
				&r.ID, &r.DestinationWallet, &r.Chain, &r.TotalCredits, &r.NodeCredits,
				&r.AffiliateCredits, &r.Status, &r.TxHash, &r.FailureReason,
				&r.CreatedAtUTC, &r.UpdatedAtUTC,
			); err != nil {
				_ = rows.Close()
				return err
			}
			r.AccountID = accountID
			recent = append(recent, r)
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return err
		}
		_ = rows.Close()

		nodeEligible := len(eligibleProviderIDs) > 0
		affEligible := affAvail > 0 || affPending > 0
		minW := cfg.MinWithdrawalCredits
		if nodeEligible && nodeReady > 0 {
			minW = NodeMinWithdrawalCredits
		}
		if hardwareClasses == nil {
			hardwareClasses = []string{}
		}
		if eligibleProviderIDs == nil {
			eligibleProviderIDs = []string{}
		}
		out = AccountPayoutSummary{
			Eligible:                  nodeEligible || affAvail > 0,
			NodeProviderEligible:      nodeEligible,
			AffiliateEligible:         affEligible,
			HardwareClasses:           hardwareClasses,
			OwnedProviderIDs:          eligibleProviderIDs,
			NodeWithdrawableCredits:   nodeReady,
			NodePendingCredits:        nodePending,
			AffiliateAvailableCredits: affAvail,
			AffiliatePendingCredits:   affPending,
			TotalWithdrawableCredits:  nodeReady + affAvail,
			MinWithdrawalCredits:      minW,
			BoundWallet:               wallet,
			RecentWithdrawals:         recent,
			SpendOrder:                []string{"credit", "allowance", "usdc"},
		}
		return nil
	})
	return out, err
}

// RequestUSDCWithdrawal reserves withdrawable node earnings and/or matured
// affiliate USDC commissions into an immutable Base USDC withdrawal request.
func (s *Store) RequestUSDCWithdrawal(ctx context.Context, accountID string, githubUserID int64, eligibleProviderIDs []string, amountCredits int64, now time.Time) (USDCWithdrawalRequest, error) {
	cfg := s.AffiliateConfig()
	accountID = strings.TrimSpace(accountID)
	if accountID == "" || amountCredits < 0 {
		return USDCWithdrawalRequest{}, ErrWithdrawalInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}

	var out USDCWithdrawalRequest
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		if err := syncAccountGitHubTx(ctx, conn, accountID, githubUserID, now); err != nil {
			return err
		}
		wallet, err := accountPayoutWalletTx(ctx, conn, accountID)
		if err != nil {
			return err
		}
		if wallet == nil || wallet.WalletAddress == "" {
			return ErrPayoutWalletNotBound
		}

		nodeSlices, nodeReady, err := unclaimedReadyPayoutSlicesTx(ctx, conn, eligibleProviderIDs)
		if err != nil {
			return err
		}
		var affAvail int64
		if err := conn.QueryRowContext(ctx, `
SELECT COALESCE(SUM(commission_credits - settled_credits), 0)
  FROM affiliate_ledger
 WHERE referrer_account_id = ? AND status = 'available'`, accountID).Scan(&affAvail); err != nil {
			return fmt.Errorf("payout: affiliate available: %w", err)
		}
		totalAvail := nodeReady + affAvail
		if len(eligibleProviderIDs) == 0 && affAvail <= 0 {
			return ErrWithdrawalNotEligible
		}
		if amountCredits == 0 {
			amountCredits = totalAvail
		}
		if amountCredits <= 0 || amountCredits > totalAvail {
			return ErrAffiliateInsufficientFunds
		}

		nodeTake := min(amountCredits, nodeReady)
		affTake := amountCredits - nodeTake
		minReq := cfg.MinWithdrawalCredits
		if affTake == 0 && len(eligibleProviderIDs) > 0 && nodeReady > 0 {
			minReq = NodeMinWithdrawalCredits
		}
		if amountCredits < minReq {
			return ErrAffiliateBelowMinimum
		}

		wdID, err := generateRandomID("wd_")
		if err != nil {
			return fmt.Errorf("payout: generate withdrawal id: %w", err)
		}
		stamp := now.UTC().Format(time.RFC3339Nano)
		if _, err := conn.ExecContext(ctx, `
INSERT INTO usdc_withdrawal_requests (
    id, account_id, destination_wallet, chain, total_credits,
    node_credits, affiliate_credits, status, created_at_utc, updated_at_utc
) VALUES (?, ?, ?, 'base-mainnet', ?, ?, ?, 'queued', ?, ?)`,
			wdID, accountID, wallet.WalletAddress, amountCredits, nodeTake, affTake, stamp, stamp); err != nil {
			return fmt.Errorf("payout: insert withdrawal request: %w", err)
		}

		if nodeTake > 0 {
			remNode := nodeTake
			for _, sl := range nodeSlices {
				if remNode <= 0 {
					break
				}
				take := min(remNode, sl.remaining)
				if _, err := conn.ExecContext(ctx, `
INSERT INTO withdrawal_payout_claims (withdrawal_id, payout_ready_id, amount_credits, created_at_utc)
VALUES (?, ?, ?, ?)`, wdID, sl.id, take, stamp); err != nil {
					return fmt.Errorf("payout: claim ready slice: %w", err)
				}
				remNode -= take
			}
		}

		if affTake > 0 {
			_, allocs, err := consumeAvailableCommissionsTx(ctx, conn, accountID, affTake, "reserved", wdID, now)
			if err != nil {
				return err
			}
			for _, a := range allocs {
				if _, err := conn.ExecContext(ctx, `
INSERT INTO withdrawal_affiliate_allocations (withdrawal_id, ledger_id, amount_credits)
VALUES (?, ?, ?)`, wdID, a.ledgerID, a.amount); err != nil {
					return fmt.Errorf("payout: record affiliate allocation: %w", err)
				}
			}
		}

		out = USDCWithdrawalRequest{
			ID:                wdID,
			AccountID:         accountID,
			DestinationWallet: wallet.WalletAddress,
			Chain:             "base-mainnet",
			TotalCredits:      amountCredits,
			NodeCredits:       nodeTake,
			AffiliateCredits:  affTake,
			Status:            "queued",
			CreatedAtUTC:      stamp,
			UpdatedAtUTC:      stamp,
		}
		return nil
	})
	return out, err
}

// CompleteUSDCWithdrawal transitions a queued/processing withdrawal to completed
// after on-chain confirmation, marks reserved affiliate rows withdrawn, and
// consumes any fully-claimed ledger_payout_ready rows (H3, H4).
func (s *Store) CompleteUSDCWithdrawal(ctx context.Context, withdrawalID, txHash string, now time.Time) error {
	withdrawalID = strings.TrimSpace(withdrawalID)
	txHash = strings.ToLower(strings.TrimSpace(txHash))
	if withdrawalID == "" || txHash == "" {
		return ErrWithdrawalInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	return s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		var status string
		err := conn.QueryRowContext(ctx, `SELECT status FROM usdc_withdrawal_requests WHERE id = ?`, withdrawalID).Scan(&status)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrWithdrawalNotFound
		}
		if err != nil {
			return err
		}
		if status != "queued" && status != "processing" {
			return ErrWithdrawalStateInvalid
		}
		hasReady, err := tableExistsTx(ctx, conn, "ledger_payout_ready")
		if err != nil {
			return err
		}
		if hasReady {
			hasAttempts, err := tableExistsTx(ctx, conn, "payout_attempts")
			if err != nil {
				return err
			}
			cRows, err := conn.QueryContext(ctx, `SELECT payout_ready_id FROM withdrawal_payout_claims WHERE withdrawal_id = ?`, withdrawalID)
			if err != nil {
				return err
			}
			var claimedIDs []int64
			for cRows.Next() {
				var pid int64
				if err := cRows.Scan(&pid); err != nil {
					_ = cRows.Close()
					return err
				}
				claimedIDs = append(claimedIDs, pid)
			}
			if err := cRows.Err(); err != nil {
				_ = cRows.Close()
				return err
			}
			_ = cRows.Close()
			for _, pid := range claimedIDs {
				var lprStatus string
				if err := conn.QueryRowContext(ctx, `SELECT status FROM ledger_payout_ready WHERE id = ?`, pid).Scan(&lprStatus); err != nil || lprStatus != "ready" {
					return ErrWithdrawalStateInvalid
				}
				if hasAttempts {
					var liveAttempt int
					if err := conn.QueryRowContext(ctx, `
SELECT EXISTS(
    SELECT 1 FROM payout_attempts
     WHERE payout_id = ?
       AND abandoned_at_utc IS NULL
       AND is_cancel_self_transfer = 0
)`, pid).Scan(&liveAttempt); err != nil {
						return err
					}
					if liveAttempt > 0 {
						return ErrWithdrawalStateInvalid
					}
				}
				specOK, vErr := validatePayoutReadySpec022Tx(ctx, conn, pid)
				if vErr != nil {
					return vErr
				}
				if !specOK {
					return ErrWithdrawalStateInvalid
				}
			}
		}
		if _, err := conn.ExecContext(ctx, `
UPDATE usdc_withdrawal_requests
   SET status = 'completed', tx_hash = ?, updated_at_utc = ?
 WHERE id = ?`, txHash, stamp, withdrawalID); err != nil {
			return fmt.Errorf("payout: complete withdrawal: %w", err)
		}
		// Promote any fully-settled reserved affiliate ledger rows to withdrawn.
		if _, err := conn.ExecContext(ctx, `
UPDATE affiliate_ledger
   SET status = 'withdrawn',
       settled_at_utc = COALESCE(settled_at_utc, ?)
 WHERE status = 'reserved'
   AND id IN (SELECT ledger_id FROM withdrawal_affiliate_allocations WHERE withdrawal_id = ?)`, stamp, withdrawalID); err != nil {
			return fmt.Errorf("payout: finalize affiliate ledger: %w", err)
		}
		// Mark fully-claimed ledger_payout_ready rows consumed so SPEC-016 runner never pays them again.
		if hasReady {
			if _, err := conn.ExecContext(ctx, `
UPDATE ledger_payout_ready
   SET status = 'consumed',
       payout_currency = 'USDC',
       payout_external_id = ?
 WHERE status = 'ready'
   AND id IN (SELECT payout_ready_id FROM withdrawal_payout_claims WHERE withdrawal_id = ?)
   AND provider_credits <= COALESCE((
       SELECT SUM(wpc.amount_credits)
         FROM withdrawal_payout_claims wpc
         JOIN usdc_withdrawal_requests uwr ON uwr.id = wpc.withdrawal_id
        WHERE wpc.payout_ready_id = ledger_payout_ready.id
          AND uwr.status = 'completed'
   ), 0)`, txHash, withdrawalID); err != nil {
				return fmt.Errorf("payout: consume ledger_payout_ready: %w", err)
			}
		}
		return nil
	})
}

// ClaimNextQueuedWithdrawal atomically transitions the oldest queued
// usdc_withdrawal_requests row to 'processing' for execution by the payout
// withdrawal executor (SPEC-053). Returns (nil, nil) when none is queued.
func (s *Store) ClaimNextQueuedWithdrawal(ctx context.Context, now time.Time) (*USDCWithdrawalRequest, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	var out *USDCWithdrawalRequest
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		var w USDCWithdrawalRequest
		err := conn.QueryRowContext(ctx, `
SELECT id, account_id, destination_wallet, chain, total_credits, node_credits, affiliate_credits,
       status, tx_hash, failure_reason, created_at_utc, updated_at_utc
  FROM usdc_withdrawal_requests
 WHERE status = 'queued'
 ORDER BY created_at_utc ASC
 LIMIT 1`).Scan(
			&w.ID, &w.AccountID, &w.DestinationWallet, &w.Chain, &w.TotalCredits,
			&w.NodeCredits, &w.AffiliateCredits, &w.Status, &w.TxHash, &w.FailureReason,
			&w.CreatedAtUTC, &w.UpdatedAtUTC,
		)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("payout: claim queued withdrawal: %w", err)
		}
		if _, err := conn.ExecContext(ctx, `
UPDATE usdc_withdrawal_requests
   SET status = 'processing', updated_at_utc = ?
 WHERE id = ? AND status = 'queued'`, stamp, w.ID); err != nil {
			return fmt.Errorf("payout: mark withdrawal processing: %w", err)
		}
		w.Status = "processing"
		w.UpdatedAtUTC = stamp
		out = &w
		return nil
	})
	return out, err
}

// FailOrCancelUSDCWithdrawal transitions a queued/processing withdrawal to
// failed or cancelled and atomically restores both node claims and affiliate
// commission balances (M7).
func (s *Store) FailOrCancelUSDCWithdrawal(ctx context.Context, withdrawalID, finalStatus, reason string, now time.Time) error {
	withdrawalID = strings.TrimSpace(withdrawalID)
	if withdrawalID == "" || (finalStatus != "failed" && finalStatus != "cancelled") {
		return ErrWithdrawalInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	return s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		var status string
		err := conn.QueryRowContext(ctx, `SELECT status FROM usdc_withdrawal_requests WHERE id = ?`, withdrawalID).Scan(&status)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrWithdrawalNotFound
		}
		if err != nil {
			return err
		}
		if status != "queued" && status != "processing" {
			return ErrWithdrawalStateInvalid
		}
		if _, err := conn.ExecContext(ctx, `
UPDATE usdc_withdrawal_requests
   SET status = ?, failure_reason = ?, updated_at_utc = ?
 WHERE id = ?`, finalStatus, strings.TrimSpace(reason), stamp, withdrawalID); err != nil {
			return fmt.Errorf("payout: fail/cancel withdrawal: %w", err)
		}
		if _, err := conn.ExecContext(ctx, `DELETE FROM withdrawal_payout_claims WHERE withdrawal_id = ?`, withdrawalID); err != nil {
			return fmt.Errorf("payout: release node claims: %w", err)
		}
		rows, err := conn.QueryContext(ctx, `SELECT ledger_id, amount_credits FROM withdrawal_affiliate_allocations WHERE withdrawal_id = ?`, withdrawalID)
		if err != nil {
			return fmt.Errorf("payout: list affiliate allocations: %w", err)
		}
		var allocs []affiliateLedgerAlloc
		for rows.Next() {
			var a affiliateLedgerAlloc
			if err := rows.Scan(&a.ledgerID, &a.amount); err != nil {
				_ = rows.Close()
				return err
			}
			allocs = append(allocs, a)
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return err
		}
		_ = rows.Close()
		for _, a := range allocs {
			if _, err := conn.ExecContext(ctx, `
UPDATE affiliate_ledger
   SET settled_credits = MAX(settled_credits - ?, 0),
       status = 'available',
       settled_at_utc = NULL
 WHERE id = ?`, a.amount, a.ledgerID); err != nil {
				return fmt.Errorf("payout: restore affiliate ledger row: %w", err)
			}
		}
		return nil
	})
}
