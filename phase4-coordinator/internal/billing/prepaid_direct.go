package billing

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"
)

const (
	// DepositIntentTTL bounds how long an unfunded direct-transfer intent remains open.
	DepositIntentTTL = 2 * time.Hour
	// AddressTagQuarantineTTL prevents reusing an expired or credited address-mode
	// micro-USDC tag so late exchange transfers cannot be hijacked by a new holder.
	AddressTagQuarantineTTL = 7 * 24 * time.Hour
	// MaxOpenDepositIntentsPerAccount caps concurrent open intents per buyer.
	MaxOpenDepositIntentsPerAccount = 2
)

var (
	ErrDepositIntentNotFound      = errors.New("prepaid: deposit intent not found")
	ErrDepositIntentExpired       = errors.New("prepaid: deposit intent has expired")
	ErrDepositTxAlreadyUsed       = errors.New("prepaid: deposit transaction already credited")
	ErrDepositSenderMismatch      = errors.New("prepaid: deposit sender does not match wallet intent")
	ErrDepositAmountNotWholeCents = errors.New("prepaid: address deposit amount must be whole cents (at most 2 decimal places)")
)

// DepositIntent tracks an expected direct Base USDC ERC-20 transfer (SPEC-053).
type DepositIntent struct {
	ID               string `json:"id"`
	AccountID        string `json:"account_id"`
	PayTo            string `json:"pay_to"`
	Mode             string `json:"mode"` // "wallet" or "address"
	SenderAddress    string `json:"sender_address,omitempty"`
	ExpectedCredits  int64  `json:"expected_credits"`
	UniqueCredits    int64  `json:"unique_credits"`
	FromBlock        uint64 `json:"from_block"`
	LastCheckedBlock uint64 `json:"last_checked_block,omitempty"`
	CheckedAtUTC     string `json:"checked_at_utc,omitempty"`
	ExpiresAtUTC     string `json:"expires_at_utc"`
	Status           string `json:"status"`
	TxHash           string `json:"tx_hash,omitempty"`
	CreatedAtUTC     string `json:"created_at_utc"`
}

// CreateDepositIntent opens a direct Base USDC deposit intent anchored at fromBlock.
func (s *Store) CreateDepositIntent(ctx context.Context, accountID, payTo, mode, senderLower string, expectedCredits int64, fromBlock uint64, now time.Time) (DepositIntent, error) {
	accountID = strings.TrimSpace(accountID)
	payTo = strings.ToLower(strings.TrimSpace(payTo))
	senderLower = strings.ToLower(strings.TrimSpace(senderLower))
	mode = strings.TrimSpace(mode)
	if mode == "" {
		if senderLower != "" {
			mode = "wallet"
		} else {
			mode = "address"
		}
	}
	if accountID == "" || payTo == "" || (mode != "wallet" && mode != "address") || expectedCredits <= 0 {
		return DepositIntent{}, ErrPrepaidInvalid
	}
	if mode == "wallet" && senderLower == "" {
		return DepositIntent{}, ErrPrepaidInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}

	var out DepositIntent
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		nowStamp := now.UTC().Format(time.RFC3339Nano)
		if _, err := conn.ExecContext(ctx, `
UPDATE prepaid_deposit_intents
   SET status = 'expired'
 WHERE status = 'open' AND expires_at_utc <= ?`, nowStamp); err != nil {
			return fmt.Errorf("prepaid: expire intents: %w", err)
		}

		var openCount int
		if err := conn.QueryRowContext(ctx, `
SELECT COUNT(*) FROM prepaid_deposit_intents
 WHERE account_id = ? AND status = 'open'`, accountID).Scan(&openCount); err != nil {
			return fmt.Errorf("prepaid: count open intents: %w", err)
		}
		if openCount >= MaxOpenDepositIntentsPerAccount {
			return ErrPrepaidTooManyPending
		}

		uniqueCredits := expectedCredits
		if mode == "address" {
			// Address-mode deposits MUST be requested in whole cents (multiple of 10,000 micro-USDC)
			// so adding a +1..+999 micro-USDC tag NEVER collides with any whole-cent or round amount.
			if expectedCredits%10_000 != 0 {
				return ErrDepositAmountNotWholeCents
			}
			// Quarantine expired/credited address tags for 7 days so late sends cannot be hijacked.
			quarantineCutoff := now.UTC().Add(-AddressTagQuarantineTTL).Format(time.RFC3339Nano)
			foundTag := false
			for offset := int64(1); offset <= 999; offset++ {
				cand := expectedCredits + offset
				var collision int
				if err := conn.QueryRowContext(ctx, `
SELECT EXISTS(
    SELECT 1 FROM prepaid_deposit_intents
     WHERE mode = 'address'
       AND unique_credits = ?
       AND (status = 'open' OR expires_at_utc > ?)
)`, cand, quarantineCutoff).Scan(&collision); err != nil {
					return err
				}
				if collision == 0 {
					uniqueCredits = cand
					foundTag = true
					break
				}
			}
			if !foundTag {
				return ErrPrepaidTooManyPending
			}
		}

		id, err := generateRandomID("dep_")
		if err != nil {
			return fmt.Errorf("prepaid: intent id: %w", err)
		}
		expAt := now.UTC().Add(DepositIntentTTL).Format(time.RFC3339Nano)
		if _, err := conn.ExecContext(ctx, `
INSERT INTO prepaid_deposit_intents (
    id, account_id, pay_to, mode, sender_address,
    expected_credits, unique_credits, from_block, last_checked_block,
    checked_at_utc, expires_at_utc, status, tx_hash, created_at_utc
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, '', ?, 'open', '', ?)`,
			id, accountID, payTo, mode, senderLower,
			expectedCredits, uniqueCredits, int64(fromBlock), int64(fromBlock), expAt, nowStamp); err != nil {
			return fmt.Errorf("prepaid: insert deposit intent: %w", err)
		}

		out = DepositIntent{
			ID:               id,
			AccountID:        accountID,
			PayTo:            payTo,
			Mode:             mode,
			SenderAddress:    senderLower,
			ExpectedCredits:  expectedCredits,
			UniqueCredits:    uniqueCredits,
			FromBlock:        fromBlock,
			LastCheckedBlock: fromBlock,
			ExpiresAtUTC:     expAt,
			Status:           "open",
			CreatedAtUTC:     nowStamp,
		}
		return nil
	})
	return out, err
}

// GetDepositIntent loads an intent owned by accountID.
func (s *Store) GetDepositIntent(ctx context.Context, accountID, intentID string) (DepositIntent, error) {
	var d DepositIntent
	var fb, lcb int64
	err := s.db.QueryRowContext(ctx, `
SELECT id, account_id, pay_to, mode, sender_address, expected_credits, unique_credits,
       from_block, last_checked_block, checked_at_utc, expires_at_utc, status, tx_hash, created_at_utc
  FROM prepaid_deposit_intents
 WHERE id = ? AND account_id = ?`, intentID, accountID).Scan(
		&d.ID, &d.AccountID, &d.PayTo, &d.Mode, &d.SenderAddress,
		&d.ExpectedCredits, &d.UniqueCredits, &fb, &lcb, &d.CheckedAtUTC,
		&d.ExpiresAtUTC, &d.Status, &d.TxHash, &d.CreatedAtUTC,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return DepositIntent{}, ErrDepositIntentNotFound
	}
	if err != nil {
		return DepositIntent{}, fmt.Errorf("prepaid: get deposit intent: %w", err)
	}
	d.FromBlock = uint64(max(fb, 0))
	d.LastCheckedBlock = uint64(max(lcb, 0))
	return d, nil
}

// FindOpenWalletIntent looks up an open, unexpired wallet-mode deposit intent
// for accountID and senderLower anchored strictly before blockNumber.
func (s *Store) FindOpenWalletIntent(ctx context.Context, accountID, senderLower string, blockNumber uint64, now time.Time) (DepositIntent, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	var d DepositIntent
	var fb, lcb int64
	err := s.db.QueryRowContext(ctx, `
SELECT id, account_id, pay_to, mode, sender_address, expected_credits, unique_credits,
       from_block, last_checked_block, checked_at_utc, expires_at_utc, status, tx_hash, created_at_utc
  FROM prepaid_deposit_intents
 WHERE account_id = ?
   AND mode = 'wallet'
   AND status = 'open'
   AND expires_at_utc > ?
   AND LOWER(sender_address) = LOWER(?)
   AND from_block < ?
 ORDER BY created_at_utc ASC
 LIMIT 1`, accountID, now.UTC().Format(time.RFC3339Nano), strings.TrimSpace(senderLower), int64(blockNumber)).Scan(
		&d.ID, &d.AccountID, &d.PayTo, &d.Mode, &d.SenderAddress,
		&d.ExpectedCredits, &d.UniqueCredits, &fb, &lcb, &d.CheckedAtUTC,
		&d.ExpiresAtUTC, &d.Status, &d.TxHash, &d.CreatedAtUTC,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return DepositIntent{}, ErrDepositIntentNotFound
	}
	if err != nil {
		return DepositIntent{}, fmt.Errorf("prepaid: find open wallet intent: %w", err)
	}
	d.FromBlock = uint64(max(fb, 0))
	d.LastCheckedBlock = uint64(max(lcb, 0))
	return d, nil
}

// OpenDepositIntents returns up to limit open, unexpired deposit intents in
// least-recently-checked order so a few accounts cannot starve others.
func (s *Store) OpenDepositIntents(ctx context.Context, now time.Time, limit int) ([]DepositIntent, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	stamp := now.UTC().Format(time.RFC3339Nano)
	_, _ = s.db.ExecContext(ctx, `
UPDATE prepaid_deposit_intents SET status = 'expired' WHERE status = 'open' AND expires_at_utc <= ?`, stamp)

	rows, err := s.db.QueryContext(ctx, `
SELECT id, account_id, pay_to, mode, sender_address, expected_credits, unique_credits,
       from_block, last_checked_block, checked_at_utc, expires_at_utc, status, tx_hash, created_at_utc
  FROM prepaid_deposit_intents
 WHERE status = 'open' AND expires_at_utc > ?
 ORDER BY checked_at_utc ASC, created_at_utc ASC
 LIMIT ?`, stamp, limit)
	if err != nil {
		return nil, fmt.Errorf("prepaid: list open deposit intents: %w", err)
	}
	defer rows.Close()
	var out []DepositIntent
	for rows.Next() {
		var d DepositIntent
		var fb, lcb int64
		if err := rows.Scan(
			&d.ID, &d.AccountID, &d.PayTo, &d.Mode, &d.SenderAddress,
			&d.ExpectedCredits, &d.UniqueCredits, &fb, &lcb, &d.CheckedAtUTC,
			&d.ExpiresAtUTC, &d.Status, &d.TxHash, &d.CreatedAtUTC,
		); err != nil {
			return nil, err
		}
		d.FromBlock = uint64(max(fb, 0))
		d.LastCheckedBlock = uint64(max(lcb, 0))
		out = append(out, d)
	}
	return out, rows.Err()
}

// TouchDepositIntentCheck advances an open intent's fair-scheduling timestamp
// and scanned block watermark.
func (s *Store) TouchDepositIntentCheck(ctx context.Context, intentID string, scannedToBlock uint64, now time.Time) error {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx, `
UPDATE prepaid_deposit_intents
   SET checked_at_utc = ?,
       last_checked_block = MAX(last_checked_block, ?)
 WHERE id = ? AND status = 'open'`,
		now.UTC().Format(time.RFC3339Nano), int64(scannedToBlock), intentID)
	return err
}

// IsDirectDepositCreditedToAccount reports whether txHash has already been
// credited specifically to accountID (without revealing other accounts' txs).
func (s *Store) IsDirectDepositCreditedToAccount(ctx context.Context, accountID, txHashLower string) (bool, error) {
	var exists int
	err := s.db.QueryRowContext(ctx, `
SELECT EXISTS(SELECT 1 FROM prepaid_payments WHERE account_id = ? AND tx_hash = ?)`,
		accountID, strings.ToLower(strings.TrimSpace(txHashLower))).Scan(&exists)
	if err != nil {
		return false, err
	}
	return exists == 1, nil
}

// CreditDirectDeposit atomically verifies intent status/expiry and uniqueness,
// records a credited prepaid_payments row ("tx:<txHash>"), credits prepaid_balances,
// and applies referral first-deposit bonus + self-referral reconciliation.
func (s *Store) CreditDirectDeposit(ctx context.Context, accountID, intentID, payerLower, payToLower, txHashLower string, amountCredits int64, blockNumber uint64, now time.Time) (int64, error) {
	accountID = strings.TrimSpace(accountID)
	payerLower = strings.ToLower(strings.TrimSpace(payerLower))
	payToLower = strings.ToLower(strings.TrimSpace(payToLower))
	txHashLower = strings.ToLower(strings.TrimSpace(txHashLower))
	if accountID == "" || payerLower == "" || payToLower == "" || txHashLower == "" || amountCredits <= 0 {
		return 0, ErrPrepaidInvalid
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}

	var bonusGranted int64
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		var existingAcct string
		err := conn.QueryRowContext(ctx, `SELECT account_id FROM prepaid_payments WHERE tx_hash = ? LIMIT 1`, txHashLower).Scan(&existingAcct)
		if err == nil {
			return ErrDepositTxAlreadyUsed
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("prepaid: check tx_hash: %w", err)
		}

		nowStamp := now.UTC().Format(time.RFC3339Nano)
		if intentID != "" {
			var intentAcct, mode, expectedSender, intentPayTo, status, expStr string
			err := conn.QueryRowContext(ctx, `
SELECT account_id, mode, sender_address, pay_to, status, expires_at_utc
  FROM prepaid_deposit_intents
 WHERE id = ?`, intentID).Scan(&intentAcct, &mode, &expectedSender, &intentPayTo, &status, &expStr)
			if errors.Is(err, sql.ErrNoRows) {
				return ErrDepositIntentNotFound
			}
			if err != nil {
				return fmt.Errorf("prepaid: intent lookup: %w", err)
			}
			if intentAcct != accountID || !strings.EqualFold(intentPayTo, payToLower) {
				return ErrDepositIntentNotFound
			}
			if status == "claimed" {
				return ErrDepositTxAlreadyUsed
			}
			if status != "open" {
				return ErrDepositIntentExpired
			}
			expAt, pErr := time.Parse(time.RFC3339Nano, expStr)
			if pErr != nil || !now.UTC().Before(expAt) {
				_, _ = conn.ExecContext(ctx, `UPDATE prepaid_deposit_intents SET status = 'expired' WHERE id = ? AND status = 'open'`, intentID)
				return ErrDepositIntentExpired
			}
			if mode == "wallet" && expectedSender != "" && !strings.EqualFold(expectedSender, payerLower) {
				return ErrDepositSenderMismatch
			}
			res, err := conn.ExecContext(ctx, `
UPDATE prepaid_deposit_intents
   SET status = 'claimed', tx_hash = ?
 WHERE id = ? AND status = 'open' AND expires_at_utc > ?`, txHashLower, intentID, nowStamp)
			if err != nil {
				return fmt.Errorf("prepaid: claim intent: %w", err)
			}
			if n, _ := res.RowsAffected(); n != 1 {
				return ErrDepositIntentExpired
			}
		}

		nonce := "tx:" + txHashLower
		if _, err := conn.ExecContext(ctx, `
INSERT INTO prepaid_payments (
    payer, nonce, account_id, pay_to, amount_credits, from_block, valid_before,
    status, tx_hash, created_at_utc, checked_at_utc, closed_at_utc
) VALUES (?, ?, ?, ?, ?, ?, ?, 'credited', ?, ?, ?, ?)`,
			payerLower, nonce, accountID, payToLower, amountCredits, int64(blockNumber), now.UTC().Unix(),
			txHashLower, nowStamp, nowStamp, nowStamp); err != nil {
			if strings.Contains(err.Error(), "UNIQUE constraint") {
				return ErrDepositTxAlreadyUsed
			}
			return fmt.Errorf("prepaid: insert direct payment: %w", err)
		}
		if _, err := conn.ExecContext(ctx, `
INSERT INTO prepaid_balances (account_id, paid_credits) VALUES (?, ?)
ON CONFLICT(account_id) DO UPDATE SET paid_credits = paid_credits + excluded.paid_credits`,
			accountID, amountCredits); err != nil {
			return fmt.Errorf("prepaid: direct balance credit: %w", err)
		}
		bonus, err := maybeGrantReferralFirstDepositBonusTx(ctx, conn, s.AffiliateConfig(), accountID, payerLower, amountCredits, now)
		if err != nil {
			return err
		}
		bonusGranted = bonus
		return reconcileAccountSelfReferralsTx(ctx, conn, accountID)
	})
	return bonusGranted, err
}
