package billing

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// SPEC-052 prepaid balance. A buyer pays USDC on Base from a wallet; the
// payment is credited once the chain shows it (1 USDC base unit = 1 credit).
// A request that the free daily quota cannot take is held against the balance
// before dispatch and charged, once its settlement is final, exactly what the
// providers are credited for it.

const prepaidSchema = `
CREATE TABLE IF NOT EXISTS prepaid_payments (
    payer TEXT NOT NULL,
    nonce TEXT NOT NULL,
    account_id TEXT NOT NULL,
    pay_to TEXT NOT NULL,
    amount_credits INTEGER NOT NULL CHECK(amount_credits > 0),
    from_block INTEGER NOT NULL,
    valid_before INTEGER NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('pending','credited','expired')),
    tx_hash TEXT NOT NULL DEFAULT '',
    created_at_utc TEXT NOT NULL,
    checked_at_utc TEXT NOT NULL DEFAULT '',
    closed_at_utc TEXT NULL,
    PRIMARY KEY(payer, nonce)
);
CREATE INDEX IF NOT EXISTS idx_prepaid_payments_pending ON prepaid_payments(checked_at_utc) WHERE status = 'pending';
CREATE INDEX IF NOT EXISTS idx_prepaid_payments_account ON prepaid_payments(account_id, created_at_utc);
CREATE TRIGGER IF NOT EXISTS prepaid_payments_final_update
BEFORE UPDATE ON prepaid_payments WHEN OLD.status <> 'pending' BEGIN SELECT RAISE(ABORT, 'a closed prepaid payment is immutable'); END;
CREATE TRIGGER IF NOT EXISTS prepaid_payments_no_delete
BEFORE DELETE ON prepaid_payments BEGIN SELECT RAISE(ABORT, 'prepaid_payments is append-only'); END;
CREATE TABLE IF NOT EXISTS prepaid_balances (
    account_id TEXT PRIMARY KEY,
    paid_credits INTEGER NOT NULL DEFAULT 0 CHECK(paid_credits >= 0),
    spent_credits INTEGER NOT NULL DEFAULT 0 CHECK(spent_credits >= 0)
);
CREATE TABLE IF NOT EXISTS prepaid_holds (
    account_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    model TEXT NOT NULL,
    bound_credits INTEGER NOT NULL CHECK(bound_credits >= 0),
    after_credit_id INTEGER NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('active','closed','charged')),
    open_attempts INTEGER NOT NULL DEFAULT 1,
    charged_credits INTEGER NOT NULL DEFAULT 0 CHECK(charged_credits >= 0),
    created_at_utc TEXT NOT NULL,
    closed_at_utc TEXT NULL,
    process_epoch TEXT NOT NULL,
    PRIMARY KEY(account_id, request_id)
);
CREATE INDEX IF NOT EXISTS idx_prepaid_holds_open ON prepaid_holds(account_id) WHERE status <> 'charged';
`

const (
	// prepaidChargeDelay lets the last attempt's ledger row and receipt land
	// before the charge is computed.
	prepaidChargeDelay = time.Minute
	// prepaidChargeMaxWait charges what is payable by then, so a settlement
	// that never closes cannot lock a buyer's money.
	prepaidChargeMaxWait = 24 * time.Hour
	// prepaidHoldMaxAge closes a hold whose close write failed; no request
	// runs this long.
	prepaidHoldMaxAge = 3 * time.Hour
	// prepaidPendingPerAccount bounds the payments one account can have the
	// chain searched for.
	prepaidPendingPerAccount = 10
)

var (
	ErrPrepaidInvalid         = errors.New("prepaid: invalid input")
	ErrPrepaidPaymentConflict = errors.New("prepaid: payment authorization already used")
	ErrPrepaidTooManyPending  = errors.New("prepaid: too many payments pending")
)

// PrepaidPayment is one wallet payment authorization (payer and nonce).
type PrepaidPayment struct {
	Payer, Nonce, AccountID string
	// PayTo is the receiving address the buyer signed for; the configured one
	// may change while the payment is pending.
	PayTo          string
	AmountCredits  int64
	FromBlock      uint64
	ValidBefore    int64
	Status, TxHash string
}

// PrepaidBalance is an account's prepaid balance.
type PrepaidBalance struct {
	PaidCredits, SpentCredits, HeldCredits int64
}

// Available is what new requests may still hold.
func (b PrepaidBalance) Available() int64 {
	return max(b.PaidCredits-b.SpentCredits-b.HeldCredits, 0)
}

func (s *Store) ensurePrepaidTables(ctx context.Context) error {
	if _, err := s.db.ExecContext(ctx, prepaidSchema); err != nil {
		return fmt.Errorf("prepaid schema: %w", err)
	}
	return nil
}

func prepaidBalance(ctx context.Context, q allowanceDB, accountID string) (PrepaidBalance, error) {
	var b PrepaidBalance
	err := q.QueryRowContext(ctx, `
SELECT COALESCE((SELECT paid_credits FROM prepaid_balances WHERE account_id = ?1), 0),
       COALESCE((SELECT spent_credits FROM prepaid_balances WHERE account_id = ?1), 0)
     + COALESCE((SELECT SUM(gross_credits) FROM routed_billing_charges WHERE account_id = ?1 AND funding = 'prepaid'), 0),
       COALESCE((SELECT SUM(bound_credits) FROM prepaid_holds WHERE account_id = ?1 AND status <> 'charged'), 0)
     + COALESCE((SELECT SUM(bound_credits) FROM routed_holds WHERE account_id = ?1 AND funding = 'prepaid' AND status = 'active'), 0)`,
		accountID).Scan(&b.PaidCredits, &b.SpentCredits, &b.HeldCredits)
	if err != nil {
		return PrepaidBalance{}, fmt.Errorf("prepaid: balance: %w", err)
	}
	return b, nil
}

// PrepaidBalanceFor is the account's balance.
func (s *Store) PrepaidBalanceFor(ctx context.Context, accountID string) (PrepaidBalance, error) {
	return prepaidBalance(ctx, s.db, accountID)
}

// BeginPrepaidPayment records a payment authorization before it is settled, so
// a crash in between never loses it. The same authorization sent again for the
// same account returns the stored payment.
func (s *Store) BeginPrepaidPayment(ctx context.Context, p PrepaidPayment, now time.Time) (PrepaidPayment, error) {
	if p.Payer == "" || p.Nonce == "" || p.AccountID == "" || p.PayTo == "" || p.AmountCredits <= 0 {
		return PrepaidPayment{}, ErrPrepaidInvalid
	}
	var out PrepaidPayment
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		var err error
		if out, err = prepaidPayment(ctx, conn, p.Payer, p.Nonce); err == nil {
			if out.AccountID != p.AccountID || out.AmountCredits != p.AmountCredits {
				return ErrPrepaidPaymentConflict
			}
			return nil
		} else if !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		var pending int
		if err := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM prepaid_payments WHERE account_id = ? AND status = 'pending'`, p.AccountID).Scan(&pending); err != nil {
			return fmt.Errorf("prepaid: pending payments: %w", err)
		}
		if pending >= prepaidPendingPerAccount {
			return ErrPrepaidTooManyPending
		}
		_, err = conn.ExecContext(ctx, `
INSERT INTO prepaid_payments (payer, nonce, account_id, pay_to, amount_credits, from_block, valid_before, status, created_at_utc)
VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', ?)`,
			p.Payer, p.Nonce, p.AccountID, p.PayTo, p.AmountCredits, int64(p.FromBlock), p.ValidBefore, now.UTC().Format(time.RFC3339Nano))
		if err != nil {
			return fmt.Errorf("prepaid: insert payment: %w", err)
		}
		out, err = prepaidPayment(ctx, conn, p.Payer, p.Nonce)
		return err
	})
	return out, err
}

const prepaidPaymentColumns = `payer, nonce, account_id, pay_to, amount_credits, from_block, valid_before, status, tx_hash`

func scanPrepaidPayment(scan func(...any) error) (PrepaidPayment, error) {
	var p PrepaidPayment
	var fromBlock int64
	err := scan(&p.Payer, &p.Nonce, &p.AccountID, &p.PayTo, &p.AmountCredits, &fromBlock, &p.ValidBefore, &p.Status, &p.TxHash)
	p.FromBlock = uint64(fromBlock)
	return p, err
}

func prepaidPayment(ctx context.Context, q allowanceDB, payer, nonce string) (PrepaidPayment, error) {
	return scanPrepaidPayment(q.QueryRowContext(ctx, `SELECT `+prepaidPaymentColumns+` FROM prepaid_payments WHERE payer = ? AND nonce = ?`, payer, nonce).Scan)
}

// PendingPrepaidPayments returns the pending payments checked longest ago and
// marks them checked at now, so every one gets its turn.
func (s *Store) PendingPrepaidPayments(ctx context.Context, limit int, now time.Time) ([]PrepaidPayment, error) {
	rows, err := s.db.QueryContext(ctx, `
UPDATE prepaid_payments SET checked_at_utc = ?
 WHERE status = 'pending' AND (payer, nonce) IN (SELECT payer, nonce FROM prepaid_payments WHERE status = 'pending' ORDER BY checked_at_utc LIMIT ?)
RETURNING `+prepaidPaymentColumns, now.UTC().Format(time.RFC3339Nano), limit)
	if err != nil {
		return nil, fmt.Errorf("prepaid: pending payments: %w", err)
	}
	defer rows.Close()
	var out []PrepaidPayment
	for rows.Next() {
		p, err := scanPrepaidPayment(rows.Scan)
		if err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

// CreditPrepaidPayment credits a pending payment the chain confirmed, once.
func (s *Store) CreditPrepaidPayment(ctx context.Context, payer, nonce, txHash string, now time.Time) error {
	return s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `
UPDATE prepaid_payments SET status = 'credited', tx_hash = ?, closed_at_utc = ?
 WHERE payer = ? AND nonce = ? AND status = 'pending'`, txHash, now.UTC().Format(time.RFC3339Nano), payer, nonce)
		if err != nil {
			return fmt.Errorf("prepaid: credit: %w", err)
		}
		if n, err := res.RowsAffected(); err != nil || n == 0 {
			return err
		}
		_, err = conn.ExecContext(ctx, `
INSERT INTO prepaid_balances (account_id, paid_credits)
SELECT account_id, amount_credits FROM prepaid_payments WHERE payer = ? AND nonce = ?
ON CONFLICT(account_id) DO UPDATE SET paid_credits = paid_credits + excluded.paid_credits`, payer, nonce)
		if err != nil {
			return fmt.Errorf("prepaid: balance credit: %w", err)
		}
		return nil
	})
}

// ExpirePrepaidPayment closes a pending payment that can no longer reach the
// chain.
func (s *Store) ExpirePrepaidPayment(ctx context.Context, payer, nonce string, now time.Time) error {
	_, err := s.db.ExecContext(ctx, `
UPDATE prepaid_payments SET status = 'expired', closed_at_utc = ? WHERE payer = ? AND nonce = ? AND status = 'pending'`,
		now.UTC().Format(time.RFC3339Nano), payer, nonce)
	return err
}

// PrepaidDecision answers one request's admission against the balance.
type PrepaidDecision struct {
	// Held reports that the balance pays for the request.
	Held bool
	// Short reports a new or retried request the balance cannot cover.
	Short bool
}

// AdmitPrepaid holds boundCredits for a request. Without canStart only a
// retry of a request the balance already pays for is admitted, so every
// attempt of one request has one payer. A retry must fit the balance too.
func (s *Store) AdmitPrepaid(ctx context.Context, accountID, requestID, model string, boundCredits int64, canStart bool, now time.Time) (PrepaidDecision, error) {
	if accountID == "" || requestID == "" || len(requestID) > 256 || boundCredits < 0 {
		return PrepaidDecision{}, ErrPrepaidInvalid
	}
	// Read-only fast path: an account that never paid in takes no write lock.
	var known int
	if err := s.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM prepaid_balances WHERE account_id = ?)`, accountID).Scan(&known); err != nil {
		return PrepaidDecision{}, fmt.Errorf("prepaid: lookup: %w", err)
	}
	if known == 0 {
		return PrepaidDecision{}, nil
	}
	var d PrepaidDecision
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		balance, err := prepaidBalance(ctx, conn, accountID)
		if err != nil {
			return err
		}
		var status string
		var bound, started int64
		err = conn.QueryRowContext(ctx, `
SELECT status, bound_credits, EXISTS(SELECT 1 FROM ledger_request_credits lrc WHERE`+prepaidRequestRowsSQL+`)
  FROM prepaid_holds WHERE account_id = ?1 AND request_id = ?2`, accountID, requestID).Scan(&status, &bound, &started)
		known := err == nil
		switch {
		case known && status == "charged":
			bound = 0
		case known && status == "closed" && started == 0:
			// No attempt was billed, so this one takes over the hold.
			balance.HeldCredits -= bound
			bound = 0
		}
		fits := boundCredits <= balance.Available() && balance.Available() > 0
		switch {
		case known && !fits:
			d.Short = true
			return nil
		case known:
			// A charge is never undone: a charged hold opens again for new
			// ledger rows only and adds their charge to the earlier one.
			d.Held = true
			_, err := conn.ExecContext(ctx, `
UPDATE prepaid_holds SET bound_credits = ?1, created_at_utc = ?2, closed_at_utc = NULL,
       after_credit_id = CASE WHEN status = 'charged' THEN COALESCE((SELECT MAX(id) FROM ledger_request_credits), 0) ELSE after_credit_id END,
       open_attempts = CASE WHEN status = 'active' AND process_epoch = ?3 THEN open_attempts + 1 ELSE 1 END,
       status = 'active', process_epoch = ?3
 WHERE account_id = ?4 AND request_id = ?5`,
				bound+boundCredits, now.UTC().Format(time.RFC3339Nano), s.allowanceProcess.epoch(), accountID, requestID)
			if err != nil {
				return fmt.Errorf("prepaid: reopen hold: %w", err)
			}
			return nil
		case !errors.Is(err, sql.ErrNoRows):
			return fmt.Errorf("prepaid: hold lookup: %w", err)
		}
		if !canStart || !fits {
			d.Short = canStart
			return nil
		}
		if _, err := conn.ExecContext(ctx, `
INSERT INTO prepaid_holds (account_id, request_id, model, bound_credits, after_credit_id, status, created_at_utc, process_epoch)
VALUES (?, ?, ?, ?, COALESCE((SELECT MAX(id) FROM ledger_request_credits), 0), 'active', ?, ?)`,
			accountID, requestID, model, boundCredits, now.UTC().Format(time.RFC3339Nano), s.allowanceProcess.epoch()); err != nil {
			return fmt.Errorf("prepaid: insert hold: %w", err)
		}
		d.Held = true
		return nil
	})
	if err != nil {
		return PrepaidDecision{}, err
	}
	return d, nil
}

// ClosePrepaidHold marks one attempt done. After the last one the hold keeps its
// credits until ChargePrepaidHolds settles it.
func (s *Store) ClosePrepaidHold(ctx context.Context, accountID, requestID string, now time.Time) error {
	_, err := s.db.ExecContext(ctx, `
UPDATE prepaid_holds SET open_attempts = open_attempts - 1,
       closed_at_utc = CASE WHEN open_attempts <= 1 THEN ? END,
       status = CASE WHEN open_attempts <= 1 THEN 'closed' ELSE status END
 WHERE account_id = ? AND request_id = ? AND status = 'active' AND process_epoch = ?`,
		now.UTC().Format(time.RFC3339Nano), accountID, requestID, s.allowanceProcess.epoch())
	return err
}

// ChargePrepaidHolds closes holds whose process is gone and charges the closed
// ones whose settlement is final. The charge is the gross credits of the
// request's payable ledger rows: a buyer pays only for work a provider is paid
// for, and a hold never changes what a provider earns.
func (s *Store) ChargePrepaidHolds(ctx context.Context, now time.Time, leaseTTL time.Duration) (int, error) {
	stamp := func(t time.Time) string { return t.UTC().Format(time.RFC3339Nano) }
	if _, err := s.db.ExecContext(ctx, `
UPDATE prepaid_holds SET status = 'closed', closed_at_utc = ?
 WHERE status = 'active' AND status <> 'charged' AND (created_at_utc < ? OR (process_epoch <> ?
   AND NOT EXISTS (SELECT 1 FROM allowance_process_leases l WHERE l.process_epoch = prepaid_holds.process_epoch AND l.heartbeat_at_utc >= ?)))`,
		stamp(now), stamp(now.Add(-prepaidHoldMaxAge)), s.allowanceProcess.epoch(), stamp(now.Add(-leaseTTL))); err != nil {
		return 0, fmt.Errorf("prepaid: close orphaned holds: %w", err)
	}
	type hold struct{ account, request, closedAt string }
	rows, err := s.db.QueryContext(ctx, `
SELECT account_id, request_id, closed_at_utc FROM prepaid_holds WHERE status = 'closed' AND status <> 'charged'`)
	if err != nil {
		return 0, fmt.Errorf("prepaid: closed holds: %w", err)
	}
	var holds []hold
	for rows.Next() {
		var h hold
		if err := rows.Scan(&h.account, &h.request, &h.closedAt); err != nil {
			rows.Close()
			return 0, err
		}
		holds = append(holds, h)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return 0, err
	}
	rows.Close()
	charged := 0
	var failed []error
	for _, h := range holds {
		ok, err := s.settlePrepaidHold(ctx, h.account, h.request, h.closedAt, now)
		if err != nil {
			failed = append(failed, fmt.Errorf("prepaid: request %s: %w", h.request, err))
		}
		if ok {
			charged++
		}
	}
	return charged, errors.Join(failed...)
}

func (s *Store) settlePrepaidHold(ctx context.Context, accountID, requestID, closedAt string, now time.Time) (bool, error) {
	closed, err := time.Parse(time.RFC3339Nano, closedAt)
	if err != nil {
		return false, err
	}
	age := now.Sub(closed)
	if age < prepaidChargeDelay {
		return false, nil
	}
	if age < prepaidChargeMaxWait {
		if final, err := s.prepaidRequestFinal(ctx, accountID, requestID, now); err != nil || !final {
			return false, err
		}
	}
	return true, s.chargePrepaidHold(ctx, accountID, requestID, closedAt, now)
}

// prepaidRequestRowsSQL selects, from the alias lrc, the request's ledger rows
// the hold has not been charged for.
const prepaidRequestRowsSQL = ` lrc.id > (SELECT after_credit_id FROM prepaid_holds WHERE account_id = ?1 AND request_id = ?2)
   AND lrc.request_id IN (SELECT request_id FROM request_log WHERE account_id = ?1 AND external_request_id = ?2)`

// prepaidRequestFinal reports whether no ledger row of the request can still
// change between payable and not payable: none waits for its receipt or its
// route snapshot, and none is under a compute-integrity hold.
func (s *Store) prepaidRequestFinal(ctx context.Context, accountID, requestID string, now time.Time) (bool, error) {
	var open int
	err := s.db.QueryRowContext(ctx, `
SELECT EXISTS(
  SELECT 1 FROM ledger_request_credits lrc
   WHERE`+prepaidRequestRowsSQL+`
     AND lrc.quarantined = 0
     AND (NOT `+computeIntegrityHoldExclusionSQL("lrc")+` OR (lrc.settlement_policy_mode = 'enforce' AND EXISTS(
       SELECT 1 FROM settlement_route_snapshots srs
         LEFT JOIN settlement_attempt_outputs sao
           ON sao.account_scope = srs.account_scope AND sao.request_id = srs.request_id
          AND sao.attempt_n = srs.attempt_n AND sao.provider_id = srs.provider_id
         LEFT JOIN settlement_receipt_verdicts srv
           ON srv.account_scope_hash = lrc.settlement_account_scope_hash AND srv.request_id = srs.request_id
          AND srv.attempt_n = srs.attempt_n AND srv.provider_id = srs.provider_id
        WHERE srs.request_id = lrc.request_id AND srs.attempt_n = lrc.attempt_n AND srs.provider_id = lrc.provider_id
          AND COALESCE(srv.closed, 0) = 0
          AND COALESCE(srv.pending_deadline_unix_ms, COALESCE(sao.terminal_state_ts_unix_ms, strftime('%s', lrc.created_at_utc) * 1000) + srs.pending_deadline_seconds * 1000) >= ?3))
       OR (lrc.settlement_policy_mode = 'enforce' AND strftime('%s', lrc.created_at_utc) * 1000 + ?4 >= ?3 AND NOT EXISTS(
         SELECT 1 FROM settlement_route_snapshots srs
          WHERE srs.request_id = lrc.request_id AND srs.attempt_n = lrc.attempt_n AND srs.provider_id = lrc.provider_id))))`,
		accountID, requestID, now.UnixMilli(), enforceEvidenceMissingGrace.Milliseconds()).Scan(&open)
	if err != nil {
		return false, fmt.Errorf("finality: %w", err)
	}
	return open == 0, nil
}

func (s *Store) chargePrepaidHold(ctx context.Context, accountID, requestID, closedAt string, now time.Time) error {
	return s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		var credits int64
		if err := conn.QueryRowContext(ctx, `SELECT COALESCE(SUM(gross_credits), 0) FROM spec022_payable_request_credits lrc WHERE`+prepaidRequestRowsSQL,
			accountID, requestID).Scan(&credits); err != nil {
			return fmt.Errorf("prepaid: charge amount: %w", err)
		}
		// A retry that reopened the hold meanwhile keeps it.
		res, err := conn.ExecContext(ctx, `
UPDATE prepaid_holds SET status = 'charged', charged_credits = charged_credits + ?
 WHERE account_id = ? AND request_id = ? AND status = 'closed' AND closed_at_utc = ?`, credits, accountID, requestID, closedAt)
		if err != nil {
			return fmt.Errorf("prepaid: charge hold: %w", err)
		}
		if n, err := res.RowsAffected(); err != nil || n == 0 {
			return err
		}
		if _, err := conn.ExecContext(ctx, `UPDATE prepaid_balances SET spent_credits = spent_credits + ? WHERE account_id = ?`, credits, accountID); err != nil {
			return fmt.Errorf("prepaid: charge balance: %w", err)
		}
		return nil
	})
}
