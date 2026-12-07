package billing

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"
)

const routedBillingSchema = `
CREATE TABLE IF NOT EXISTS routed_holds (
    hold_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    request_id TEXT NOT NULL UNIQUE,
    model TEXT NOT NULL,
    normalized_model TEXT NOT NULL,
    funding TEXT NOT NULL CHECK(funding IN ('prepaid','allowance')),
    day TEXT NOT NULL,
    max_prompt_tokens INTEGER NOT NULL CHECK(max_prompt_tokens >= 0),
    max_output_tokens INTEGER NOT NULL CHECK(max_output_tokens >= 0),
    bound_credits INTEGER NOT NULL CHECK(bound_credits >= 0),
    prompt_rate_per_mtok INTEGER NOT NULL CHECK(prompt_rate_per_mtok > 0),
    completion_rate_per_mtok INTEGER NOT NULL CHECK(completion_rate_per_mtok > 0),
    global_multiplier_ppm INTEGER NOT NULL CHECK(global_multiplier_ppm > 0),
    status TEXT NOT NULL CHECK(status IN ('active','closed')),
    created_at TEXT NOT NULL,
    closed_at TEXT NULL
);
CREATE INDEX IF NOT EXISTS idx_routed_holds_account_status ON routed_holds(account_id, status, funding, day);
CREATE TABLE IF NOT EXISTS routed_billing_charges (
    charge_id INTEGER PRIMARY KEY AUTOINCREMENT,
    hold_id TEXT NOT NULL UNIQUE,
    request_id TEXT NOT NULL UNIQUE,
    account_id TEXT NOT NULL,
    model TEXT NOT NULL,
    normalized_model TEXT NOT NULL,
    funding TEXT NOT NULL CHECK(funding IN ('prepaid','allowance')),
    day TEXT NOT NULL,
    prompt_tokens INTEGER NOT NULL CHECK(prompt_tokens >= 0),
    completion_tokens INTEGER NOT NULL CHECK(completion_tokens >= 0),
    cached_prompt_tokens INTEGER NOT NULL DEFAULT 0 CHECK(cached_prompt_tokens = 0),
    prompt_rate_per_mtok INTEGER NOT NULL CHECK(prompt_rate_per_mtok > 0),
    completion_rate_per_mtok INTEGER NOT NULL CHECK(completion_rate_per_mtok > 0),
    global_multiplier_ppm INTEGER NOT NULL CHECK(global_multiplier_ppm > 0),
    provider_share_bps INTEGER NOT NULL DEFAULT 0 CHECK(provider_share_bps = 0),
    gross_credits INTEGER NOT NULL CHECK(gross_credits >= 0),
    provider_credits INTEGER NOT NULL DEFAULT 0 CHECK(provider_credits = 0),
    operator_credits INTEGER NOT NULL CHECK(operator_credits = gross_credits),
    settle_reason TEXT NOT NULL,
    charged_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_routed_charges_account ON routed_billing_charges(account_id, funding, day);
CREATE INDEX IF NOT EXISTS idx_routed_charges_charged_at ON routed_billing_charges(charged_at);
CREATE TRIGGER IF NOT EXISTS routed_billing_charges_no_update
BEFORE UPDATE ON routed_billing_charges BEGIN SELECT RAISE(ABORT, 'routed_billing_charges is append-only'); END;
CREATE TRIGGER IF NOT EXISTS routed_billing_charges_no_delete
BEFORE DELETE ON routed_billing_charges BEGIN SELECT RAISE(ABORT, 'routed_billing_charges is append-only'); END;
`

var (
	ErrRoutedInvalid             = errors.New("routed billing: invalid input")
	ErrRoutedHoldNotFound        = errors.New("routed billing: hold not found")
	ErrRoutedHoldConflict        = errors.New("routed billing: hold conflict")
	ErrRoutedInsufficientPrepaid = errors.New("routed billing: insufficient prepaid balance")
	ErrRoutedAllowanceExhausted  = errors.New("routed billing: allowance exhausted")
	ErrRoutedBillingUnsupported  = errors.New("routed billing: account billing mode unsupported")
)

const (
	RoutedFundingAuto      = "auto"
	RoutedFundingPrepaid   = "prepaid"
	RoutedFundingAllowance = "allowance"
)

type RoutedHoldAdmission struct {
	HoldID              string
	AccountID           string
	RequestID           string
	Model               string
	NormalizedModel     string
	Funding             string
	Day                 string
	MaxPromptTokens     int64
	MaxOutputTokens     int64
	PromptRatePerMtok   int64
	CompletionRateMtok  int64
	GlobalMultiplierPPM int64
	Now                 time.Time
}

type RoutedHold struct {
	HoldID              string `json:"hold_id"`
	AccountID           string `json:"account_id"`
	RequestID           string `json:"request_id"`
	Model               string `json:"model"`
	NormalizedModel     string `json:"normalized_model"`
	Funding             string `json:"funding"`
	Day                 string `json:"day"`
	MaxPromptTokens     int64  `json:"max_prompt_tokens"`
	MaxOutputTokens     int64  `json:"max_output_tokens"`
	BoundCredits        int64  `json:"bound_credits"`
	PromptRatePerMtok   int64  `json:"prompt_rate_per_mtok"`
	CompletionRateMtok  int64  `json:"completion_rate_per_mtok"`
	GlobalMultiplierPPM int64  `json:"global_multiplier_ppm"`
	Status              string `json:"status"`
	CreatedAt           string `json:"created_at"`
	ClosedAt            string `json:"closed_at,omitempty"`
}

type RoutedCloseInput struct {
	HoldID           string
	PromptTokens     int64
	CompletionTokens int64
	UseBound         bool
	SettleReason     string
	Now              time.Time
}

type RoutedCharge struct {
	ChargeID            int64  `json:"charge_id"`
	HoldID              string `json:"hold_id"`
	RequestID           string `json:"request_id"`
	AccountID           string `json:"account_id"`
	Model               string `json:"model"`
	NormalizedModel     string `json:"normalized_model"`
	Funding             string `json:"funding"`
	Day                 string `json:"day"`
	PromptTokens        int64  `json:"prompt_tokens"`
	CompletionTokens    int64  `json:"completion_tokens"`
	CachedPromptTokens  int64  `json:"cached_prompt_tokens"`
	PromptRatePerMtok   int64  `json:"prompt_rate_per_mtok"`
	CompletionRateMtok  int64  `json:"completion_rate_per_mtok"`
	GlobalMultiplierPPM int64  `json:"global_multiplier_ppm"`
	ProviderShareBps    int64  `json:"provider_share_bps"`
	GrossCredits        int64  `json:"gross_credits"`
	ProviderCredits     int64  `json:"provider_credits"`
	OperatorCredits     int64  `json:"operator_credits"`
	SettleReason        string `json:"settle_reason"`
	ChargedAt           string `json:"charged_at"`
}

func (s *Store) ensureRoutedBillingTables(ctx context.Context) error {
	if _, err := s.db.ExecContext(ctx, routedBillingSchema); err != nil {
		return fmt.Errorf("routed billing schema: %w", err)
	}
	return nil
}

// ComputeRoutedBoundCredits prices the upper-bound token budgets at list-price
// rates with zero prompt-cache discount and zero provider share, using ceiling
// rounding (matching AllowanceCreditBound) so positive token bounds never round
// down to zero credits.
func ComputeRoutedBoundCredits(promptTokens, completionTokens int64, rate RateCardEntry, multiplierPPM int64) (int64, error) {
	if promptTokens < 0 || promptTokens > maxBillableTokens || completionTokens < 0 || completionTokens > maxBillableTokens {
		return 0, fmt.Errorf("%w: token bound out of range", ErrRoutedInvalid)
	}
	if rate.PromptCreditsPerMtok <= 0 || rate.CompletionCreditsPerMtok <= 0 || multiplierPPM <= 0 {
		return 0, fmt.Errorf("%w: non-positive rate or multiplier", ErrRoutedInvalid)
	}
	listRate := RateCardEntry{
		PromptCreditsPerMtok:         rate.PromptCreditsPerMtok,
		PromptCacheHitCreditsPerMtok: rate.PromptCreditsPerMtok,
		CompletionCreditsPerMtok:     rate.CompletionCreditsPerMtok,
	}
	bound := AllowanceCreditBound(listRate, multiplierPPM, promptTokens, completionTokens)
	if (promptTokens > 0 || completionTokens > 0) && bound <= 0 {
		return 0, fmt.Errorf("%w: computed credit bound must be positive", ErrRoutedInvalid)
	}
	return bound, nil
}

func newRoutedHoldID() (string, error) {
	var buf [16]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", err
	}
	return "rh_" + hex.EncodeToString(buf[:]), nil
}

// AdmitRoutedHold atomically checks joint prepaid/allowance balances and creates
// an active routed hold inside one BEGIN IMMEDIATE transaction. Any reuse of a
// previously admitted request_id fails closed with ErrRoutedHoldConflict.
func (s *Store) AdmitRoutedHold(ctx context.Context, in RoutedHoldAdmission) (RoutedHold, error) {
	in.AccountID = strings.TrimSpace(in.AccountID)
	in.RequestID = strings.TrimSpace(in.RequestID)
	in.Model = strings.TrimSpace(in.Model)
	in.NormalizedModel = strings.TrimSpace(in.NormalizedModel)
	in.Funding = strings.TrimSpace(in.Funding)
	if in.Funding == "" {
		in.Funding = RoutedFundingAuto
	}
	if in.AccountID == "" || in.RequestID == "" || len(in.RequestID) > 256 || in.Model == "" || in.NormalizedModel == "" {
		return RoutedHold{}, ErrRoutedInvalid
	}
	if in.MaxPromptTokens <= 0 && in.MaxOutputTokens <= 0 {
		return RoutedHold{}, fmt.Errorf("%w: token bounds must be positive", ErrRoutedInvalid)
	}
	if in.Funding != RoutedFundingAuto && in.Funding != RoutedFundingPrepaid && in.Funding != RoutedFundingAllowance {
		return RoutedHold{}, fmt.Errorf("%w: invalid funding %q", ErrRoutedInvalid, in.Funding)
	}
	if in.Now.IsZero() {
		in.Now = time.Now().UTC()
	}
	day := admissionDay(AllowanceAdmission{Day: strings.TrimSpace(in.Day), Now: in.Now})
	rate := RateCardEntry{
		PromptCreditsPerMtok:     in.PromptRatePerMtok,
		CompletionCreditsPerMtok: in.CompletionRateMtok,
	}
	boundCredits, err := ComputeRoutedBoundCredits(in.MaxPromptTokens, in.MaxOutputTokens, rate, in.GlobalMultiplierPPM)
	if err != nil {
		return RoutedHold{}, err
	}
	holdID := strings.TrimSpace(in.HoldID)
	if holdID == "" {
		holdID, err = newRoutedHoldID()
		if err != nil {
			return RoutedHold{}, fmt.Errorf("routed billing: generate hold id: %w", err)
		}
	}

	var out RoutedHold
	err = s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		_, found, err := scanRoutedHoldByRequestID(ctx, conn, in.RequestID)
		if err != nil {
			return err
		}
		if found {
			return fmt.Errorf("%w: request_id already admitted", ErrRoutedHoldConflict)
		}

		chosenFunding := in.Funding
		if chosenFunding == RoutedFundingAuto {
			granted, spent, held, err := allowanceBalance(ctx, conn, in.AccountID, day)
			if err != nil {
				return err
			}
			overage, err := allowanceOverage(ctx, conn, in.AccountID)
			if err != nil {
				return err
			}
			var prepaidKnown int
			if err := conn.QueryRowContext(ctx, `
SELECT EXISTS(SELECT 1 FROM prepaid_balances WHERE account_id = ?1)
    OR EXISTS(SELECT 1 FROM promo_credit_balances WHERE account_id = ?1)`, in.AccountID).Scan(&prepaidKnown); err != nil {
				return fmt.Errorf("routed billing: prepaid lookup: %w", err)
			}
			switch {
			case granted > 0 && remainingAllowance(granted, spent, held) > 0 && remainingAllowance(granted, spent, held) >= boundCredits:
				chosenFunding = RoutedFundingAllowance
			case granted > 0:
				if !overage || prepaidKnown == 0 {
					return ErrRoutedAllowanceExhausted
				}
				chosenFunding = RoutedFundingPrepaid
			default:
				if prepaidKnown == 0 {
					return ErrRoutedBillingUnsupported
				}
				chosenFunding = RoutedFundingPrepaid
			}
		}

		switch chosenFunding {
		case RoutedFundingPrepaid:
			var prepaidKnown int
			if err := conn.QueryRowContext(ctx, `
SELECT EXISTS(SELECT 1 FROM prepaid_balances WHERE account_id = ?1)
    OR EXISTS(SELECT 1 FROM promo_credit_balances WHERE account_id = ?1)`, in.AccountID).Scan(&prepaidKnown); err != nil {
				return fmt.Errorf("routed billing: prepaid lookup: %w", err)
			}
			if prepaidKnown == 0 {
				return ErrRoutedBillingUnsupported
			}
			bal, err := prepaidBalance(ctx, conn, in.AccountID)
			if err != nil {
				return err
			}
			if bal.Available() <= 0 || boundCredits > bal.Available() {
				return ErrRoutedInsufficientPrepaid
			}
			promoBound := min(boundCredits, bal.PromoAvailable())
			if err := upsertPromoHoldTx(ctx, conn, in.AccountID, in.RequestID, "routed", promoBound, false, in.Now); err != nil {
				return err
			}
		case RoutedFundingAllowance:
			granted, spent, held, err := allowanceBalance(ctx, conn, in.AccountID, day)
			if err != nil {
				return err
			}
			if granted <= 0 || boundCredits > remainingAllowance(granted, spent, held) {
				return ErrRoutedAllowanceExhausted
			}
		}

		if err := recordBillingCompatFloorExec(ctx, conn, billingCompatContractRoutedBilling); err != nil {
			return fmt.Errorf("routed billing: compat floor: %w", err)
		}
		createdAt := in.Now.UTC().Format(time.RFC3339Nano)
		if _, err := conn.ExecContext(ctx, `
INSERT INTO routed_holds (
    hold_id, account_id, request_id, model, normalized_model, funding, day,
    max_prompt_tokens, max_output_tokens, bound_credits,
    prompt_rate_per_mtok, completion_rate_per_mtok, global_multiplier_ppm,
    status, created_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active', ?)`,
			holdID, in.AccountID, in.RequestID, in.Model, in.NormalizedModel, chosenFunding, day,
			in.MaxPromptTokens, in.MaxOutputTokens, boundCredits,
			in.PromptRatePerMtok, in.CompletionRateMtok, in.GlobalMultiplierPPM, createdAt); err != nil {
			return fmt.Errorf("routed billing: insert hold: %w", err)
		}
		out = RoutedHold{
			HoldID:              holdID,
			AccountID:           in.AccountID,
			RequestID:           in.RequestID,
			Model:               in.Model,
			NormalizedModel:     in.NormalizedModel,
			Funding:             chosenFunding,
			Day:                 day,
			MaxPromptTokens:     in.MaxPromptTokens,
			MaxOutputTokens:     in.MaxOutputTokens,
			BoundCredits:        boundCredits,
			PromptRatePerMtok:   in.PromptRatePerMtok,
			CompletionRateMtok:  in.CompletionRateMtok,
			GlobalMultiplierPPM: in.GlobalMultiplierPPM,
			Status:              "active",
			CreatedAt:           createdAt,
		}
		return nil
	})
	return out, err
}

// CloseRoutedHold closes an active routed hold and records an append-only
// routed_billing_charges row in one BEGIN IMMEDIATE transaction. Repeated close
// calls for the same hold_id return the persisted charge idempotently.
func (s *Store) CloseRoutedHold(ctx context.Context, in RoutedCloseInput) (RoutedCharge, error) {
	in.HoldID = strings.TrimSpace(in.HoldID)
	in.SettleReason = strings.TrimSpace(in.SettleReason)
	if in.HoldID == "" {
		return RoutedCharge{}, ErrRoutedInvalid
	}
	if in.SettleReason == "" {
		in.SettleReason = "completed"
	}
	if in.Now.IsZero() {
		in.Now = time.Now().UTC()
	}

	var out RoutedCharge
	err := s.withImmediateTx(ctx, func(conn *sql.Conn) error {
		hold, found, err := scanRoutedHoldByID(ctx, conn, in.HoldID)
		if err != nil {
			return err
		}
		if !found {
			return ErrRoutedHoldNotFound
		}
		if existing, hasCharge, err := scanRoutedChargeByHoldID(ctx, conn, in.HoldID); err != nil {
			return err
		} else if hasCharge {
			out = existing
			return nil
		}
		if hold.Status != "active" {
			return fmt.Errorf("%w: hold %q is %q without charge", ErrRoutedHoldConflict, in.HoldID, hold.Status)
		}

		promptTok := in.PromptTokens
		compTok := in.CompletionTokens
		var grossCredits int64
		if in.UseBound {
			promptTok = hold.MaxPromptTokens
			compTok = hold.MaxOutputTokens
			grossCredits = hold.BoundCredits
		} else {
			if promptTok < 0 {
				promptTok = 0
			} else if promptTok > hold.MaxPromptTokens {
				promptTok = hold.MaxPromptTokens
			}
			if compTok < 0 {
				compTok = 0
			} else if compTok > hold.MaxOutputTokens {
				compTok = hold.MaxOutputTokens
			}
			computed, err := ComputeRoutedBoundCredits(promptTok, compTok, RateCardEntry{
				PromptCreditsPerMtok:     hold.PromptRatePerMtok,
				CompletionCreditsPerMtok: hold.CompletionRateMtok,
			}, hold.GlobalMultiplierPPM)
			if err != nil {
				return err
			}
			grossCredits = computed
			if grossCredits > hold.BoundCredits {
				grossCredits = hold.BoundCredits
			}
		}

		chargedAt := in.Now.UTC().Format(time.RFC3339Nano)
		res, err := conn.ExecContext(ctx, `
INSERT INTO routed_billing_charges (
    hold_id, request_id, account_id, model, normalized_model, funding, day,
    prompt_tokens, completion_tokens, cached_prompt_tokens,
    prompt_rate_per_mtok, completion_rate_per_mtok, global_multiplier_ppm,
    provider_share_bps, gross_credits, provider_credits, operator_credits,
    settle_reason, charged_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, 0, ?, 0, ?, ?, ?)`,
			hold.HoldID, hold.RequestID, hold.AccountID, hold.Model, hold.NormalizedModel, hold.Funding, hold.Day,
			promptTok, compTok,
			hold.PromptRatePerMtok, hold.CompletionRateMtok, hold.GlobalMultiplierPPM,
			grossCredits, grossCredits, in.SettleReason, chargedAt)
		if err != nil {
			return fmt.Errorf("routed billing: insert charge: %w", err)
		}
		chargeID, err := res.LastInsertId()
		if err != nil {
			return fmt.Errorf("routed billing: charge id: %w", err)
		}
		if _, err := conn.ExecContext(ctx, `UPDATE routed_holds SET status = 'closed', closed_at = ? WHERE hold_id = ?`, chargedAt, hold.HoldID); err != nil {
			return fmt.Errorf("routed billing: close hold: %w", err)
		}
		if hold.Funding == RoutedFundingPrepaid {
			_, usdcCharge, err := settlePromoHoldTx(ctx, conn, hold.AccountID, hold.RequestID, "routed", grossCredits, in.Now)
			if err != nil {
				return err
			}
			if usdcCharge > 0 {
				refID := fmt.Sprintf("routed:%d:%s", chargeID, hold.RequestID)
				if err := s.accrueAffiliateCommissionTx(ctx, conn, hold.AccountID, "routed", refID, hold.Model, hold.NormalizedModel, usdcCharge, grossCredits, 0, in.Now); err != nil {
					return err
				}
			}
		}
		out = RoutedCharge{
			ChargeID:            chargeID,
			HoldID:              hold.HoldID,
			RequestID:           hold.RequestID,
			AccountID:           hold.AccountID,
			Model:               hold.Model,
			NormalizedModel:     hold.NormalizedModel,
			Funding:             hold.Funding,
			Day:                 hold.Day,
			PromptTokens:        promptTok,
			CompletionTokens:    compTok,
			CachedPromptTokens:  0,
			PromptRatePerMtok:   hold.PromptRatePerMtok,
			CompletionRateMtok:  hold.CompletionRateMtok,
			GlobalMultiplierPPM: hold.GlobalMultiplierPPM,
			ProviderShareBps:    0,
			GrossCredits:        grossCredits,
			ProviderCredits:     0,
			OperatorCredits:     grossCredits,
			SettleReason:        in.SettleReason,
			ChargedAt:           chargedAt,
		}
		return nil
	})
	return out, err
}

// CountStaleRoutedHolds returns the number of active routed holds older than olderThan.
func (s *Store) CountStaleRoutedHolds(ctx context.Context, olderThan time.Duration, now time.Time) (int, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	cutoff := now.UTC().Add(-olderThan).Format(time.RFC3339Nano)
	var count int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM routed_holds WHERE status = 'active' AND created_at < ?`, cutoff).Scan(&count); err != nil {
		return 0, fmt.Errorf("routed billing: count stale holds: %w", err)
	}
	return count, nil
}

// ReapStaleRoutedHolds closes up to limit active routed holds older than
// olderThan at their bound credits so abandoned requests never strand funds.
func (s *Store) ReapStaleRoutedHolds(ctx context.Context, olderThan time.Duration, limit int, now time.Time) (int, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if limit <= 0 {
		limit = 100
	}
	cutoff := now.UTC().Add(-olderThan).Format(time.RFC3339Nano)
	rows, err := s.db.QueryContext(ctx, `SELECT hold_id FROM routed_holds WHERE status = 'active' AND created_at < ? ORDER BY created_at ASC LIMIT ?`, cutoff, limit)
	if err != nil {
		return 0, fmt.Errorf("routed billing: list stale holds: %w", err)
	}
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			_ = rows.Close()
			return 0, fmt.Errorf("routed billing: scan stale hold: %w", err)
		}
		ids = append(ids, id)
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return 0, fmt.Errorf("routed billing: stale hold rows: %w", err)
	}
	_ = rows.Close()

	closed := 0
	for _, id := range ids {
		if ctx.Err() != nil {
			return closed, ctx.Err()
		}
		_, closeErr := s.CloseRoutedHold(ctx, RoutedCloseInput{
			HoldID:       id,
			UseBound:     true,
			SettleReason: "stale_hold_reaped",
			Now:          now,
		})
		if closeErr != nil {
			if errors.Is(closeErr, ErrRoutedHoldNotFound) || errors.Is(closeErr, ErrRoutedHoldConflict) {
				continue
			}
			return closed, closeErr
		}
		closed++
	}
	return closed, nil
}

// LookupRoutedBillingCharge fetches a closed routed charge by buyer request_id.
func (s *Store) LookupRoutedBillingCharge(ctx context.Context, requestID string) (RoutedCharge, bool, error) {
	requestID = strings.TrimSpace(requestID)
	if requestID == "" {
		return RoutedCharge{}, false, nil
	}
	return scanRoutedChargeByRequestID(ctx, s.db, requestID)
}

func (s *Store) lookupRoutedBuyerReceipt(ctx context.Context, accountID, requestID string, operator bool) (BuyerReceiptView, int, error) {
	charge, found, err := s.LookupRoutedBillingCharge(ctx, requestID)
	if err != nil {
		return BuyerReceiptView{}, 0, err
	}
	if !found {
		return BuyerReceiptView{}, http.StatusNotFound, nil
	}
	if !operator && charge.AccountID != accountID {
		return BuyerReceiptView{}, http.StatusForbidden, nil
	}
	return BuyerReceiptView{
		SchemaVersion:             buyerReceiptViewSchema,
		RequestID:                 requestID,
		Surface:                   "metadata",
		Receipt:                   "none",
		PendingQuarantinedVisible: true,
		Attempts: []BuyerReceiptAttemptView{
			{
				AttemptN:          0,
				SettlementOutcome: "gateway_metered",
				ReceiptResult:     "none",
				SettlementSource:  "gateway_metered",
				Closed:            true,
				TerminalState:     charge.SettleReason,
				ModelID:           charge.Model,
			},
		},
	}, http.StatusOK, nil
}

func scanRoutedHoldByID(ctx context.Context, q allowanceDB, holdID string) (RoutedHold, bool, error) {
	return scanRoutedHoldWhere(ctx, q, `hold_id = ?`, holdID)
}

func scanRoutedHoldByRequestID(ctx context.Context, q allowanceDB, requestID string) (RoutedHold, bool, error) {
	return scanRoutedHoldWhere(ctx, q, `request_id = ?`, requestID)
}

func scanRoutedHoldWhere(ctx context.Context, q allowanceDB, clause, arg string) (RoutedHold, bool, error) {
	var h RoutedHold
	var closed sql.NullString
	err := q.QueryRowContext(ctx, `
SELECT hold_id, account_id, request_id, model, normalized_model, funding, day,
       max_prompt_tokens, max_output_tokens, bound_credits,
       prompt_rate_per_mtok, completion_rate_per_mtok, global_multiplier_ppm,
       status, created_at, closed_at
  FROM routed_holds
 WHERE `+clause, arg).Scan(
		&h.HoldID, &h.AccountID, &h.RequestID, &h.Model, &h.NormalizedModel, &h.Funding, &h.Day,
		&h.MaxPromptTokens, &h.MaxOutputTokens, &h.BoundCredits,
		&h.PromptRatePerMtok, &h.CompletionRateMtok, &h.GlobalMultiplierPPM,
		&h.Status, &h.CreatedAt, &closed,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return RoutedHold{}, false, nil
	}
	if err != nil {
		return RoutedHold{}, false, fmt.Errorf("routed billing: scan hold: %w", err)
	}
	h.ClosedAt = closed.String
	return h, true, nil
}

func scanRoutedChargeByHoldID(ctx context.Context, q allowanceDB, holdID string) (RoutedCharge, bool, error) {
	return scanRoutedChargeWhere(ctx, q, `hold_id = ?`, holdID)
}

func scanRoutedChargeByRequestID(ctx context.Context, q allowanceDB, requestID string) (RoutedCharge, bool, error) {
	return scanRoutedChargeWhere(ctx, q, `request_id = ?`, requestID)
}

func scanRoutedChargeWhere(ctx context.Context, q allowanceDB, clause, arg string) (RoutedCharge, bool, error) {
	var c RoutedCharge
	err := q.QueryRowContext(ctx, `
SELECT charge_id, hold_id, request_id, account_id, model, normalized_model, funding, day,
       prompt_tokens, completion_tokens, cached_prompt_tokens,
       prompt_rate_per_mtok, completion_rate_per_mtok, global_multiplier_ppm,
       provider_share_bps, gross_credits, provider_credits, operator_credits,
       settle_reason, charged_at
  FROM routed_billing_charges
 WHERE `+clause, arg).Scan(
		&c.ChargeID, &c.HoldID, &c.RequestID, &c.AccountID, &c.Model, &c.NormalizedModel, &c.Funding, &c.Day,
		&c.PromptTokens, &c.CompletionTokens, &c.CachedPromptTokens,
		&c.PromptRatePerMtok, &c.CompletionRateMtok, &c.GlobalMultiplierPPM,
		&c.ProviderShareBps, &c.GrossCredits, &c.ProviderCredits, &c.OperatorCredits,
		&c.SettleReason, &c.ChargedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return RoutedCharge{}, false, nil
	}
	if err != nil {
		return RoutedCharge{}, false, fmt.Errorf("routed billing: scan charge: %w", err)
	}
	return c, true, nil
}
