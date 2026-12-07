package billing

import (
	"context"
	"database/sql"
	"math"
	"strings"
	"time"
)

// GenesisPaidCreditRow is one verified, non-self-dealing, buyer-paid credit row
// owned by billing (ADR-002) and consumed by Season 1 Genesis Points scoring.
type GenesisPaidCreditRow struct {
	ProviderID       string
	TSUTC            string
	PromptTokens     int64
	CompletionTokens int64
	ProviderCredits  int64
}

type genesisBillingTables struct {
	spec022PayableCredits  bool
	requestLog             bool
	prepaidHolds           bool
	prepaidPayments        bool
	allowanceRequestSplits bool
	allowanceGrants        bool
	routedBillingCharges   bool
	providerOwnership      bool
	providerPayoutAddrs    bool
	referralIssuers        bool
	referralRedemptions    bool
	accountGithubLinks     bool
}

// QueryGenesisPaidCredits returns verified buyer-paid credit rows from
// spec022_payable_request_credits (preserving SPEC-022 payability including
// matured force_credit quarantine resolutions), safely coalescing NULL token
// counts (e.g. mid-stream disconnects using estimated_completion_tokens),
// deduplicated 1-to-1 against request_log attempts so retried requests are
// never double-counted, bounded to ts_utc >= sinceUTC when non-zero, and
// filtered via billing's canonical fail-closed self-dealing checks (ownership,
// payout wallets, payer wallets, and referral-cluster BFS).
//
// Callers MUST pass a read-only DB pool (billingReadDB) so periodic reads
// never contend with the single-connection request_log writer.
func QueryGenesisPaidCredits(ctx context.Context, readDB *sql.DB, sinceUTC time.Time) ([]GenesisPaidCreditRow, error) {
	if readDB == nil {
		return nil, nil
	}
	flags, err := inspectGenesisBillingTables(ctx, readDB)
	if err != nil {
		return nil, err
	}
	if !flags.spec022PayableCredits || !flags.requestLog {
		return nil, nil
	}
	// Fail closed (matching AllowanceSelfDealing): if core self-dealing tables
	// are absent, we cannot prove traffic is non-self-dealing, so earn 0.
	if !flags.providerOwnership || !flags.providerPayoutAddrs || !flags.referralIssuers || !flags.referralRedemptions {
		return nil, nil
	}

	var paidClauses []string
	if flags.prepaidHolds {
		paidClauses = append(paidClauses, `EXISTS (
			SELECT 1 FROM prepaid_holds ph
			 WHERE ph.account_id = rl.account_id
			   AND ph.request_id = rl.external_request_id
			   AND lrc.id > ph.after_credit_id
			   AND ph.status = 'charged'
			   AND ph.charged_credits > 0
		)`)
	}
	if flags.allowanceRequestSplits {
		paidClauses = append(paidClauses, `EXISTS (
			SELECT 1 FROM allowance_request_splits ars
			 WHERE ars.request_id = lrc.request_id
			   AND ars.attempt_n = lrc.attempt_n
			   AND ars.provider_id = lrc.provider_id
			   AND ars.funding = 'paid'
			   AND ars.paid_credits > 0
			   AND ars.rewards_excluded = 0
		)`)
	}
	if flags.routedBillingCharges {
		// Strictly scope routed_billing_charges to the SAME account_id and
		// internal request_id (never buyer-chosen external_request_id across accounts).
		paidClauses = append(paidClauses, `EXISTS (
			SELECT 1 FROM routed_billing_charges rbc
			 WHERE rbc.account_id = rl.account_id
			   AND rbc.request_id = rl.request_id
			   AND rbc.funding = 'prepaid'
			   AND rbc.gross_credits > 0
		)`)
	}
	if len(paidClauses) == 0 {
		return nil, nil
	}

	allowanceExclusion := ""
	if flags.allowanceRequestSplits {
		allowanceExclusion = `
   AND NOT EXISTS (
        SELECT 1 FROM allowance_request_splits ars_free
         WHERE ars_free.request_id = lrc.request_id
           AND ars_free.attempt_n = lrc.attempt_n
           AND ars_free.provider_id = lrc.provider_id
           AND ars_free.funding = 'allowance'
   )`
	}

	providerWallets := make(map[string]map[string]struct{})
	if err := loadProviderPayoutWallets(ctx, readDB, providerWallets); err != nil {
		return nil, err
	}

	buyerOwners := make(map[string]map[int64]struct{})
	if flags.allowanceGrants {
		if err := loadAccountGithubOwners(ctx, readDB, `SELECT DISTINCT account_id, github_user_id FROM allowance_grants WHERE github_user_id > 0 AND COALESCE(account_id, '') != ''`, buyerOwners); err != nil {
			return nil, err
		}
	}
	if flags.accountGithubLinks {
		if err := loadAccountGithubOwners(ctx, readDB, `SELECT DISTINCT account_id, github_user_id FROM account_github_links WHERE github_user_id > 0 AND COALESCE(account_id, '') != ''`, buyerOwners); err != nil {
			return nil, err
		}
	}

	buyerWallets := make(map[string]map[string]struct{})
	if flags.prepaidPayments {
		if err := loadAccountPayerWallets(ctx, readDB, buyerWallets); err != nil {
			return nil, err
		}
	}

	var args []any
	sinceFilter := ""
	if !sinceUTC.IsZero() {
		sinceFilter = "\n   AND lrc.ts_utc >= ?"
		args = append(args, sinceUTC.UTC().Format(time.RFC3339))
	}

	// Match each spec022_payable_request_credits row to AT MOST ONE request_log
	// row via exact attempt_n match (falling back to latest NULL-attempt legacy
	// row) so retried requests with multiple request_log rows are never
	// double-counted. Token counts use the billed amounts (charged_prompt_tokens
	// when present, and MIN(completion_tokens, estimated_completion_tokens) when
	// both are present) so inflated self-reported token counts cannot farm points.
	query := `
SELECT lrc.provider_id,
       rl.account_id,
       lrc.ts_utc,
       CASE
           WHEN lrc.charged_prompt_tokens IS NOT NULL THEN lrc.charged_prompt_tokens
           ELSE COALESCE(lrc.prompt_tokens, 0)
       END,
       CASE
           WHEN lrc.completion_tokens IS NOT NULL AND lrc.estimated_completion_tokens IS NOT NULL
               THEN MIN(lrc.completion_tokens, lrc.estimated_completion_tokens)
           ELSE COALESCE(lrc.completion_tokens, lrc.estimated_completion_tokens, 0)
       END,
       lrc.provider_credits
  FROM spec022_payable_request_credits lrc
  JOIN request_log rl
    ON rl.id = (
        SELECT rl2.id
          FROM request_log rl2
         WHERE rl2.request_id = lrc.request_id
           AND (rl2.attempt_n = lrc.attempt_n OR rl2.attempt_n IS NULL)
         ORDER BY CASE WHEN rl2.attempt_n = lrc.attempt_n THEN 0 ELSE 1 END, rl2.id DESC
         LIMIT 1
    )
 WHERE COALESCE(lrc.fault_flag, 'none') = 'none'
   AND COALESCE(lrc.rewards_excluded, 0) = 0
   AND COALESCE(lrc.positive_verification_excluded, 0) = 0
   AND lrc.provider_credits > 0` + sinceFilter + `
   AND COALESCE(rl.owner_self_test, 0) = 0
   AND COALESCE(rl.rewards_excluded, 0) = 0
   AND COALESCE(rl.account_id, '') != ''
   AND lower(rl.account_id) NOT LIKE 'demo:%'` + allowanceExclusion + `
   AND (` + strings.Join(paidClauses, " OR ") + `)`

	rows, err := readDB.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}

	type rawCandidate struct {
		row    GenesisPaidCreditRow
		acctID string
	}
	var scanned []rawCandidate
	for rows.Next() {
		var r GenesisPaidCreditRow
		var acctID string
		var promptTok, completionTok, provCredits sql.NullInt64
		if err := rows.Scan(&r.ProviderID, &acctID, &r.TSUTC, &promptTok, &completionTok, &provCredits); err != nil {
			rows.Close()
			return nil, err
		}
		r.ProviderID = strings.TrimSpace(r.ProviderID)
		acctID = strings.TrimSpace(acctID)
		if r.ProviderID == "" || acctID == "" || !provCredits.Valid || provCredits.Int64 <= 0 {
			continue
		}
		if promptTok.Valid && promptTok.Int64 > 0 {
			r.PromptTokens = promptTok.Int64
		}
		if completionTok.Valid && completionTok.Int64 > 0 {
			r.CompletionTokens = completionTok.Int64
		}
		r.ProviderCredits = provCredits.Int64
		scanned = append(scanned, rawCandidate{row: r, acctID: acctID})
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	// Release the SQLite connection BEFORE issuing nested self-dealing queries
	// so single-connection read pools never deadlock.
	rows.Close()

	// Reuse billing.Store's canonical fail-closed self-dealing engine
	// (ownership + shared payout wallet + 8-hop referral cluster BFS) on readDB.
	roStore := &Store{db: readDB}
	now := time.Now()

	out := make([]GenesisPaidCreditRow, 0, len(scanned))
	for _, cand := range scanned {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		selfDealt, err := isGenesisBuyerSelfDealing(ctx, roStore, cand.row.ProviderID, cand.acctID, buyerOwners, providerWallets, buyerWallets, now)
		if err != nil {
			return nil, err
		}
		if selfDealt {
			continue
		}
		out = append(out, cand.row)
	}
	return out, nil
}

// isGenesisBuyerSelfDealing delegates GitHub-owner, payout-wallet, and
// referral-cluster checks to billing.Store.allowanceSelfDealing (fail-closed on
// non-cancellation lookup errors, while propagating context cancellation so a
// cancelled refresh aborts instead of publishing a truncated leaderboard).
func isGenesisBuyerSelfDealing(
	ctx context.Context,
	roStore *Store,
	providerID, buyerAccountID string,
	buyerOwners map[string]map[int64]struct{},
	providerWallets map[string]map[string]struct{},
	buyerWallets map[string]map[string]struct{},
	now time.Time,
) (bool, error) {
	if err := ctx.Err(); err != nil {
		return false, err
	}
	// 1. Canonical billing self-dealing (owned provider, shared payout wallet, or referral cluster).
	for gid := range buyerOwners[buyerAccountID] {
		if err := ctx.Err(); err != nil {
			return false, err
		}
		if dealt, ok := roStore.selfDealMemo.get(gid, providerID, now); ok {
			if dealt {
				return true, nil
			}
			continue
		}
		dealt, err := roStore.allowanceSelfDealing(ctx, gid, providerID)
		if err != nil {
			if ctx.Err() != nil {
				return false, ctx.Err()
			}
			return true, nil
		}
		if dealt {
			return true, nil
		}
		roStore.selfDealMemo.put(gid, providerID, false, now)
	}
	// 2. Direct Base deposit payer wallet == provider payout address.
	if pWallets := providerWallets[providerID]; pWallets != nil {
		if bWallets := buyerWallets[buyerAccountID]; bWallets != nil {
			for w := range pWallets {
				if _, match := bWallets[w]; match {
					return true, nil
				}
			}
		}
	}
	return false, nil
}

// EffectiveGenesisTokens computes prompt-stuffing-resistant weighted tokens for one verified paid request.
func EffectiveGenesisTokens(promptTokens, completionTokens int64) float64 {
	if promptTokens < 0 {
		promptTokens = 0
	}
	if completionTokens < 0 {
		completionTokens = 0
	}
	cappedPrompt := math.Min(float64(promptTokens), float64(4*completionTokens+256))
	return float64(completionTokens) + 0.25*cappedPrompt
}

// ProvidersShareOwnerOrWallet returns canonical ownership and payout-wallet maps
// plus a fail-closed boolean indicating whether the underlying tables are present.
func ProvidersShareOwnerOrWallet(ctx context.Context, readDB *sql.DB) (map[string]int64, map[string]map[string]struct{}, bool, error) {
	owners := make(map[string]int64)
	wallets := make(map[string]map[string]struct{})
	if readDB == nil {
		return owners, wallets, false, nil
	}
	flags, err := inspectGenesisBillingTables(ctx, readDB)
	if err != nil {
		return owners, wallets, false, err
	}
	if !flags.providerOwnership || !flags.providerPayoutAddrs {
		return owners, wallets, false, nil
	}
	if err := loadProviderOwners(ctx, readDB, owners); err != nil {
		return owners, wallets, false, err
	}
	if err := loadProviderPayoutWallets(ctx, readDB, wallets); err != nil {
		return owners, wallets, false, err
	}
	return owners, wallets, true, nil
}

func inspectGenesisBillingTables(ctx context.Context, db *sql.DB) (genesisBillingTables, error) {
	rows, err := db.QueryContext(ctx, `SELECT name FROM sqlite_master WHERE type IN ('table', 'view')`)
	if err != nil {
		return genesisBillingTables{}, err
	}
	defer rows.Close()
	present := make(map[string]bool)
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return genesisBillingTables{}, err
		}
		present[strings.ToLower(strings.TrimSpace(name))] = true
	}
	if err := rows.Err(); err != nil {
		return genesisBillingTables{}, err
	}
	return genesisBillingTables{
		spec022PayableCredits:  present["spec022_payable_request_credits"],
		requestLog:             present["request_log"],
		prepaidHolds:           present["prepaid_holds"],
		prepaidPayments:        present["prepaid_payments"],
		allowanceRequestSplits: present["allowance_request_splits"],
		allowanceGrants:        present["allowance_grants"],
		routedBillingCharges:   present["routed_billing_charges"],
		providerOwnership:      present["provider_ownership"],
		providerPayoutAddrs:    present["provider_payout_addresses"],
		referralIssuers:        present["referral_issuers"],
		referralRedemptions:    present["referral_redemptions"],
		accountGithubLinks:     present["account_github_links"],
	}, nil
}

func loadProviderOwners(ctx context.Context, db *sql.DB, out map[string]int64) error {
	rows, err := db.QueryContext(ctx, `SELECT provider_id, github_user_id FROM provider_ownership WHERE github_user_id > 0`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var pid string
		var gid int64
		if err := rows.Scan(&pid, &gid); err != nil {
			return err
		}
		if pid = strings.TrimSpace(pid); pid != "" {
			out[pid] = gid
		}
	}
	return rows.Err()
}

func loadProviderPayoutWallets(ctx context.Context, db *sql.DB, out map[string]map[string]struct{}) error {
	rows, err := db.QueryContext(ctx, `SELECT provider_id, lower(address) FROM provider_payout_addresses WHERE COALESCE(address, '') != ''`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var pid, addr string
		if err := rows.Scan(&pid, &addr); err != nil {
			return err
		}
		pid = strings.TrimSpace(pid)
		addr = strings.TrimSpace(addr)
		if pid == "" || addr == "" {
			continue
		}
		if out[pid] == nil {
			out[pid] = make(map[string]struct{})
		}
		out[pid][addr] = struct{}{}
	}
	return rows.Err()
}

func loadAccountGithubOwners(ctx context.Context, db *sql.DB, q string, out map[string]map[int64]struct{}) error {
	rows, err := db.QueryContext(ctx, q)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var acct string
		var gid int64
		if err := rows.Scan(&acct, &gid); err != nil {
			return err
		}
		acct = strings.TrimSpace(acct)
		if acct == "" || gid <= 0 {
			continue
		}
		if out[acct] == nil {
			out[acct] = make(map[int64]struct{})
		}
		out[acct][gid] = struct{}{}
	}
	return rows.Err()
}

func loadAccountPayerWallets(ctx context.Context, db *sql.DB, out map[string]map[string]struct{}) error {
	rows, err := db.QueryContext(ctx, `SELECT DISTINCT account_id, lower(payer) FROM prepaid_payments WHERE COALESCE(account_id, '') != '' AND COALESCE(payer, '') != ''`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var acct, payer string
		if err := rows.Scan(&acct, &payer); err != nil {
			return err
		}
		acct = strings.TrimSpace(acct)
		payer = strings.TrimSpace(payer)
		if acct == "" || payer == "" {
			continue
		}
		if out[acct] == nil {
			out[acct] = make(map[string]struct{})
		}
		out[acct][payer] = struct{}{}
	}
	return rows.Err()
}
