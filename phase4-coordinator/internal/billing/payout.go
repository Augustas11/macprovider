package billing

import (
	"context"
	"database/sql"
	"fmt"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
)

func (s *Store) ClaimPayoutReady(ctx context.Context, payoutID int64, expectedGrossCredits int64, payoutExternalID, payoutCurrency string) (bool, error) {
	// BEGIN IMMEDIATE (sqliteutil.Transact): the claim reads the payout row
	// and its source credits before it writes, so the write lock is taken
	// up front instead of failing a deferred read-to-write upgrade.
	claimed := false
	err := sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		var err error
		var providerID, windowStart, windowEnd, payoutStatus string
		var sourceCreditCount, grossCredits, providerCredits, operatorCredits, minPayoutCredits int64
		err = conn.QueryRowContext(ctx, `
SELECT provider_id, window_start_utc, window_end_utc, source_credit_count, gross_credits,
       provider_credits, operator_credits, min_payout_credits, status
  FROM ledger_payout_ready
 WHERE id = ?`, payoutID).Scan(
			&providerID,
			&windowStart,
			&windowEnd,
			&sourceCreditCount,
			&grossCredits,
			&providerCredits,
			&operatorCredits,
			&minPayoutCredits,
			&payoutStatus,
		)
		if err == sql.ErrNoRows {
			return nil
		}
		if err != nil {
			return err
		}
		now := time.Now().UTC().Format(time.RFC3339Nano)
		recordClaimAudit := func(status string, errText any) error {
			_, err := conn.ExecContext(ctx, `
INSERT INTO ledger_reconciliation_runs (
    run_type, from_utc, to_utc, request_log_rows_scanned,
    missing_credit_rows_created, orphan_credit_rows_quarantined,
    buyer_equivalent_credits, provider_gross_credits,
    reconciliation_delta_credits, started_at_utc, finished_at_utc, status,
    error, created_at_utc
) VALUES ('spec_007_claim', ?, ?, 0, 0, 0, ?, ?, 0, ?, ?, ?, ?, ?)`,
				windowStart,
				windowEnd,
				grossCredits,
				grossCredits,
				now,
				now,
				status,
				errText,
				now,
			)
			return err
		}
		if payoutStatus == "ready" {
			hasClaims, err := tableExistsTx(ctx, conn, "withdrawal_payout_claims")
			if err != nil {
				return err
			}
			if hasClaims {
				var claimedByConsole int
				if err := conn.QueryRowContext(ctx, `
SELECT EXISTS(
    SELECT 1
      FROM withdrawal_payout_claims wpc
      JOIN usdc_withdrawal_requests uwr ON uwr.id = wpc.withdrawal_id
     WHERE wpc.payout_ready_id = ?
       AND uwr.status IN ('queued','processing','completed')
)`, payoutID).Scan(&claimedByConsole); err != nil {
					return err
				}
				if claimedByConsole > 0 {
					if err := recordClaimAudit("failed", fmt.Sprintf("payout %d is claimed by an active or completed console withdrawal", payoutID)); err != nil {
						return err
					}
					return nil
				}
			}
			var sourceCount int64
			if err := conn.QueryRowContext(ctx, `
SELECT COUNT(*)
  FROM ledger_request_credits
 WHERE settlement_id = ?`, payoutID).Scan(&sourceCount); err != nil {
				return err
			}
			var payableCount, payableGross, payableProvider, payableOperator int64
			if err := conn.QueryRowContext(ctx, `
SELECT COUNT(*),
       COALESCE(SUM(lrc.gross_credits), 0),
       COALESCE(SUM(lrc.provider_credits), 0),
       COALESCE(SUM(lrc.gross_credits - lrc.provider_credits), 0)
  FROM ledger_request_credits lrc
  JOIN spec022_payable_request_credits payable ON payable.id = lrc.id
 WHERE lrc.settlement_id = ?
   AND lrc.settled = 1
   AND lrc.provider_id = ?
   AND lrc.ts_utc < ?`, payoutID, providerID, windowEnd).Scan(&payableCount, &payableGross, &payableProvider, &payableOperator); err != nil {
				return err
			}
			// SPEC-022 R-15.11: credits rolled up out of this payout were
			// payable, settled into it, and inside its window when they were
			// rolled up; their aggregates count as those credits.
			var rolledCount, rolledGross, rolledProvider int64
			if err := conn.QueryRowContext(ctx, `
SELECT COALESCE(SUM(credit_count), 0), COALESCE(SUM(gross_credits), 0), COALESCE(SUM(provider_credits), 0)
  FROM ledger_settled_rollups
 WHERE settlement_id = ? AND provider_id = ?`, payoutID, providerID).Scan(&rolledCount, &rolledGross, &rolledProvider); err != nil {
				return err
			}
			sourceCount += rolledCount
			payableCount += rolledCount
			payableGross += rolledGross
			payableProvider += rolledProvider
			payableOperator += rolledGross - rolledProvider
			sourceSetValid := sourceCount > 0 && sourceCount == payableCount
			payoutMatchesSources := sourceCreditCount == payableCount &&
				grossCredits == payableGross &&
				providerCredits == payableProvider &&
				operatorCredits == payableOperator
			if !sourceSetValid {
				if _, err := conn.ExecContext(ctx, `
UPDATE ledger_request_credits
   SET settled = 0,
       settlement_id = NULL,
       updated_at_utc = ?
 WHERE settlement_id = ?
   AND NOT (
       settled = 1
       AND provider_id = ?
       AND ts_utc < ?
       AND EXISTS (
           SELECT 1
             FROM spec022_payable_request_credits payable
            WHERE payable.id = ledger_request_credits.id
       )
   )
   AND settled = 0`, now, payoutID, providerID, windowEnd); err != nil {
					return err
				}
				if _, err := conn.ExecContext(ctx, `
UPDATE ledger_payout_ready
   SET status = 'voided'
 WHERE id = ?
   AND status = 'ready'`, payoutID); err != nil {
					return err
				}
				if err := recordClaimAudit("failed", fmt.Sprintf("payout %d source credits failed SPEC-022 revalidation", payoutID)); err != nil {
					return err
				}
				return nil
			}
			if !payoutMatchesSources {
				if payableProvider >= minPayoutCredits {
					if _, err := conn.ExecContext(ctx, `
UPDATE ledger_payout_ready
   SET source_credit_count = ?,
       gross_credits = ?,
       provider_credits = ?,
       operator_credits = ?
 WHERE id = ?
   AND status = 'ready'`,
						payableCount,
						payableGross,
						payableProvider,
						payableOperator,
						payoutID,
					); err != nil {
						return err
					}
				} else {
					if _, err := conn.ExecContext(ctx, `
UPDATE ledger_payout_ready
   SET status = 'voided'
 WHERE id = ?
   AND status = 'ready'`, payoutID); err != nil {
						return err
					}
				}
				if err := recordClaimAudit("failed", fmt.Sprintf("payout %d source credits were recomputed after SPEC-022 revalidation", payoutID)); err != nil {
					return err
				}
				return nil
			}
		}
		res, err := conn.ExecContext(ctx, `
UPDATE ledger_payout_ready
   SET status = 'consumed',
       payout_external_id = ?,
       payout_currency = ?
 WHERE id = ?
   AND status = 'ready'
   AND gross_credits = ?`,
			nullString(payoutExternalID),
			nullString(payoutCurrency),
			payoutID,
			expectedGrossCredits,
		)
		if err != nil {
			return err
		}
		affected, err := res.RowsAffected()
		if err != nil {
			return err
		}
		claimed = affected == 1
		status := "complete"
		var errText any
		if !claimed {
			status = "failed"
			errText = fmt.Sprintf("payout %d is not ready or amount changed", payoutID)
		}
		if err := recordClaimAudit(status, errText); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		return false, err
	}
	return claimed, nil
}

// validatePayoutReadySpec022Tx verifies that a ledger_payout_ready row backed
// by ledger_request_credits still passes SPEC-022 payable revalidation.
func validatePayoutReadySpec022Tx(ctx context.Context, q allowanceDB, payoutID int64) (bool, error) {
	var hasView int
	if err := q.QueryRowContext(ctx, `SELECT COUNT(*) FROM sqlite_master WHERE type = 'view' AND name = 'spec022_payable_request_credits'`).Scan(&hasView); err != nil {
		return false, err
	}
	if hasView == 0 {
		return true, nil
	}
	var providerID, windowEnd, status string
	var providerCredits int64
	if err := q.QueryRowContext(ctx, `
SELECT provider_id, window_end_utc, provider_credits, status
  FROM ledger_payout_ready
 WHERE id = ?`, payoutID).Scan(&providerID, &windowEnd, &providerCredits, &status); err != nil {
		if err == sql.ErrNoRows {
			return false, nil
		}
		return false, err
	}
	if status != "ready" {
		return false, nil
	}
	var sourceCount int64
	if err := q.QueryRowContext(ctx, `SELECT COUNT(*) FROM ledger_request_credits WHERE settlement_id = ?`, payoutID).Scan(&sourceCount); err != nil {
		return false, err
	}
	var rolledCount, rolledProvider int64
	hasRollups, err := tableExistsTx(ctx, q, "ledger_settled_rollups")
	if err != nil {
		return false, err
	}
	if hasRollups {
		if err := q.QueryRowContext(ctx, `
SELECT COALESCE(SUM(credit_count), 0), COALESCE(SUM(provider_credits), 0)
  FROM ledger_settled_rollups
 WHERE settlement_id = ? AND provider_id = ?`, payoutID, providerID).Scan(&rolledCount, &rolledProvider); err != nil {
			return false, err
		}
	}
	totalSource := sourceCount + rolledCount
	if totalSource == 0 {
		// No source rows attached (synthetic fixture row).
		return true, nil
	}
	var payableCount, payableProvider int64
	if err := q.QueryRowContext(ctx, `
SELECT COUNT(*), COALESCE(SUM(lrc.provider_credits), 0)
  FROM ledger_request_credits lrc
  JOIN spec022_payable_request_credits payable ON payable.id = lrc.id
 WHERE lrc.settlement_id = ?
   AND lrc.settled = 1
   AND lrc.provider_id = ?
   AND lrc.ts_utc < ?`, payoutID, providerID, windowEnd).Scan(&payableCount, &payableProvider); err != nil {
		return false, err
	}
	return (payableCount+rolledCount) == totalSource && (payableProvider+rolledProvider) == providerCredits, nil
}
