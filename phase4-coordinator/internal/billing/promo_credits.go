package billing

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// Non-withdrawable promo/referral inference credits (spent strictly before
// deposited Base USDC in prepaid_balances, #2709 / #2710).

const promoCreditsSchema = `
CREATE TABLE IF NOT EXISTS promo_credit_balances (
    account_id TEXT PRIMARY KEY,
    granted_credits INTEGER NOT NULL DEFAULT 0 CHECK(granted_credits >= 0),
    spent_credits INTEGER NOT NULL DEFAULT 0 CHECK(spent_credits >= 0)
);
CREATE TABLE IF NOT EXISTS promo_credit_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL,
    source TEXT NOT NULL CHECK(source IN ('referral_first_deposit','affiliate_convert','admin_grant')),
    amount_credits INTEGER NOT NULL CHECK(amount_credits > 0),
    idempotency_key TEXT NOT NULL UNIQUE,
    metadata_json TEXT NOT NULL DEFAULT '{}',
    created_at_utc TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pce_account ON promo_credit_events(account_id, id);
CREATE TRIGGER IF NOT EXISTS promo_credit_events_no_update
BEFORE UPDATE ON promo_credit_events BEGIN SELECT RAISE(ABORT, 'promo_credit_events is append-only'); END;
CREATE TRIGGER IF NOT EXISTS promo_credit_events_no_delete
BEFORE DELETE ON promo_credit_events BEGIN SELECT RAISE(ABORT, 'promo_credit_events is append-only'); END;
CREATE TABLE IF NOT EXISTS promo_credit_holds (
    account_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    source_type TEXT NOT NULL CHECK(source_type IN ('fleet','routed')),
    bound_credits INTEGER NOT NULL CHECK(bound_credits >= 0),
    status TEXT NOT NULL CHECK(status IN ('active','closed','charged')),
    charged_credits INTEGER NOT NULL DEFAULT 0 CHECK(charged_credits >= 0),
    created_at_utc TEXT NOT NULL,
    closed_at_utc TEXT NULL,
    PRIMARY KEY(account_id, request_id, source_type)
);
CREATE INDEX IF NOT EXISTS idx_pch_active ON promo_credit_holds(account_id, source_type, status) WHERE status <> 'charged';
CREATE TABLE IF NOT EXISTS promo_credit_charges (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    source_type TEXT NOT NULL CHECK(source_type IN ('fleet','routed')),
    gross_credits INTEGER NOT NULL CHECK(gross_credits >= 0),
    promo_credits INTEGER NOT NULL CHECK(promo_credits >= 0),
    usdc_credits INTEGER NOT NULL CHECK(usdc_credits >= 0),
    created_at_utc TEXT NOT NULL,
    UNIQUE(account_id, request_id, source_type),
    CHECK(promo_credits + usdc_credits = gross_credits)
);
CREATE INDEX IF NOT EXISTS idx_pcc_account ON promo_credit_charges(account_id, source_type);
`

// PromoBalance tracks non-withdrawable bonus inference credits.
type PromoBalance struct {
	GrantedCredits int64
	SpentCredits   int64
	HeldCredits    int64
}

// Available returns spendable promo credits not yet spent or held.
func (b PromoBalance) Available() int64 {
	return max(b.GrantedCredits-b.SpentCredits-b.HeldCredits, 0)
}

func (s *Store) ensurePromoCreditTables(ctx context.Context) error {
	if _, err := s.db.ExecContext(ctx, promoCreditsSchema); err != nil {
		return fmt.Errorf("promo credit schema: %w", err)
	}
	return nil
}

func promoBalance(ctx context.Context, q allowanceDB, accountID string) (PromoBalance, error) {
	var b PromoBalance
	err := q.QueryRowContext(ctx, `
SELECT COALESCE((SELECT granted_credits FROM promo_credit_balances WHERE account_id = ?1), 0),
       COALESCE((SELECT spent_credits FROM promo_credit_balances WHERE account_id = ?1), 0),
       COALESCE((SELECT SUM(bound_credits) FROM promo_credit_holds WHERE account_id = ?1 AND status <> 'charged'), 0)`,
		accountID).Scan(&b.GrantedCredits, &b.SpentCredits, &b.HeldCredits)
	if err != nil {
		return PromoBalance{}, fmt.Errorf("promo balance: %w", err)
	}
	return b, nil
}

// PromoBalanceFor returns an account's non-withdrawable promo/bonus credit balance.
func (s *Store) PromoBalanceFor(ctx context.Context, accountID string) (PromoBalance, error) {
	return promoBalance(ctx, s.db, accountID)
}

func grantPromoCreditsTx(ctx context.Context, conn *sql.Conn, accountID, source string, amountCredits int64, idempotencyKey, metadataJSON string, now time.Time) (bool, error) {
	if accountID == "" || amountCredits <= 0 || idempotencyKey == "" {
		return false, ErrPrepaidInvalid
	}
	if metadataJSON == "" {
		metadataJSON = "{}"
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	res, err := conn.ExecContext(ctx, `
INSERT INTO promo_credit_events (account_id, source, amount_credits, idempotency_key, metadata_json, created_at_utc)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(idempotency_key) DO NOTHING`,
		accountID, source, amountCredits, idempotencyKey, metadataJSON, stamp)
	if err != nil {
		return false, fmt.Errorf("promo credit event: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, err
	}
	if n == 0 {
		return false, nil
	}
	if _, err := conn.ExecContext(ctx, `
INSERT INTO promo_credit_balances (account_id, granted_credits, spent_credits)
VALUES (?, ?, 0)
ON CONFLICT(account_id) DO UPDATE SET granted_credits = granted_credits + excluded.granted_credits`,
		accountID, amountCredits); err != nil {
		return false, fmt.Errorf("promo credit balance: %w", err)
	}
	return true, nil
}

func upsertPromoHoldTx(ctx context.Context, conn *sql.Conn, accountID, requestID, sourceType string, boundCredits int64, resetExisting bool, now time.Time) error {
	if boundCredits <= 0 {
		return nil
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	_, err := conn.ExecContext(ctx, `
INSERT INTO promo_credit_holds (account_id, request_id, source_type, bound_credits, status, charged_credits, created_at_utc)
VALUES (?, ?, ?, ?, 'active', 0, ?)
ON CONFLICT(account_id, request_id, source_type) DO UPDATE SET
    bound_credits = CASE WHEN promo_credit_holds.status = 'charged' OR ? THEN excluded.bound_credits ELSE promo_credit_holds.bound_credits + excluded.bound_credits END,
    status = 'active',
    closed_at_utc = NULL`,
		accountID, requestID, sourceType, boundCredits, stamp, resetExisting)
	if err != nil {
		return fmt.Errorf("promo hold upsert: %w", err)
	}
	return nil
}

func closePromoHoldTx(ctx context.Context, q allowanceDB, accountID, requestID, sourceType string, now time.Time) error {
	_, err := q.ExecContext(ctx, `
UPDATE promo_credit_holds
   SET status = 'closed',
       closed_at_utc = ?
 WHERE account_id = ?
   AND request_id = ?
   AND source_type = ?
   AND status = 'active'`,
		now.UTC().Format(time.RFC3339Nano), accountID, requestID, sourceType)
	if err != nil {
		return fmt.Errorf("promo hold close: %w", err)
	}
	return nil
}

func settlePromoHoldTx(ctx context.Context, conn *sql.Conn, accountID, requestID, sourceType string, totalGross int64, now time.Time) (promoCharge int64, usdcCharge int64, err error) {
	if totalGross < 0 {
		totalGross = 0
	}
	var promoBound int64
	var status string
	err = conn.QueryRowContext(ctx, `
SELECT bound_credits, status
  FROM promo_credit_holds
 WHERE account_id = ?
   AND request_id = ?
   AND source_type = ?`,
		accountID, requestID, sourceType).Scan(&promoBound, &status)
	if errors.Is(err, sql.ErrNoRows) {
		promoBound = 0
	} else if err != nil {
		return 0, 0, fmt.Errorf("promo hold lookup: %w", err)
	} else if status == "charged" {
		promoBound = 0
	}
	promoCharge = min(totalGross, promoBound)
	usdcCharge = totalGross - promoCharge
	stamp := now.UTC().Format(time.RFC3339Nano)
	if promoBound > 0 && status != "charged" {
		if _, err := conn.ExecContext(ctx, `
UPDATE promo_credit_holds
   SET status = 'charged',
       charged_credits = charged_credits + ?,
       closed_at_utc = COALESCE(closed_at_utc, ?)
 WHERE account_id = ?
   AND request_id = ?
   AND source_type = ?`,
			promoCharge, stamp, accountID, requestID, sourceType); err != nil {
			return 0, 0, fmt.Errorf("promo hold settle: %w", err)
		}
		if promoCharge > 0 {
			if _, err := conn.ExecContext(ctx, `
UPDATE promo_credit_balances
   SET spent_credits = spent_credits + ?
 WHERE account_id = ?`,
				promoCharge, accountID); err != nil {
				return 0, 0, fmt.Errorf("promo balance debit: %w", err)
			}
		}
	}
	if _, err := conn.ExecContext(ctx, `
INSERT INTO promo_credit_charges (account_id, request_id, source_type, gross_credits, promo_credits, usdc_credits, created_at_utc)
VALUES (?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(account_id, request_id, source_type) DO UPDATE SET
    gross_credits = promo_credit_charges.gross_credits + excluded.gross_credits,
    promo_credits = promo_credit_charges.promo_credits + excluded.promo_credits,
    usdc_credits = promo_credit_charges.usdc_credits + excluded.usdc_credits`,
		accountID, requestID, sourceType, totalGross, promoCharge, usdcCharge, stamp); err != nil {
		return 0, 0, fmt.Errorf("promo credit charge log: %w", err)
	}
	return promoCharge, usdcCharge, nil
}
