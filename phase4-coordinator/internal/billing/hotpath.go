package billing

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/poolmanifest"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
)

type HotPathInput struct {
	RequestID                    string
	AttemptN                     int
	ProviderAssignedID           string
	ProviderID                   string
	Model                        string
	Status                       int
	Stream                       bool
	TSUtc                        time.Time
	PromptTokens                 *int64
	PromptTokenUpperBound        *int64
	ProviderReportedPromptTokens *int64
	CachedPromptTokens           *int64
	CompletionTokens             *int64
	EstimatedCompTokens          *int64
	ErrorCode                    string
	FaultFlag                    string
	StickyResult                 string
	StickyMissReason             string
	ConversationKeyed            bool
	// ConversationKeyWithheld marks an attempt dispatched without its
	// conversation_key (#1998); no cached prompt tokens are creditable.
	ConversationKeyWithheld      bool
	ConfigSnapshotID             int64
	RateEntry                    RateCardEntry
	RateCard                     map[string]RateCardEntry
	MultiplierPPM                int64
	ProviderShareBps             int64
	SettlementAccountScopeHash   string
	SettlementPolicyMode         string
	SettlementPolicyVersion      string
	SettlementEvidenceGapReason  string
	RoutingDecisionLog           func(CacheBillingRoutingDecision)
	RequestedPrivacyMode         string
	EffectivePrivacyOutcome      string
	PositiveVerificationExcluded bool
	RewardsExcluded              bool
	// ProviderRuntimeSource is the serving session's hello-time
	// runtime_source. A SPEC-046 loopback source relays usage from an
	// operator-controlled runtime, so it is never coordinator_observed.
	ProviderRuntimeSource string
	// PoolOperatorAttested is set only for an attempt the recorder derived as
	// SPEC-022-R012 pool_operator_attested. With the pool runtime's reported
	// PromptTokens and CompletionTokens it is the single case in which a
	// loopback-served attempt may carry ledger credit; settlement still has
	// to verify a receipt before that credit becomes payable.
	PoolOperatorAttested bool
	// PoolAttestationFence is the pool state that decision used. The ledger
	// transaction re-reads it and keeps the credit only if it still holds.
	PoolAttestationFence *PoolAttestationFence
	// PoolManifestRoute marks an attempt whose route snapshot takes its
	// expected identity and price from a SPEC-042-R015 pool entry
	// (SPEC-022-R013 pool_manifest). PoolManifestVerified is set only when
	// the recorder re-evaluated that route against the durable pool records
	// (the exact entry in the immutable accepted core, membership, an
	// undisputed label) and PoolAttestationFence pins that decision. Without
	// both, a pool-manifest attempt carries no credit (SPEC-005-R015).
	PoolManifestRoute    bool
	PoolManifestVerified bool
	// SettlementAttemptOutput is the compact immutable evidence event that
	// commits with the provider credit. The asynchronous materializer projects
	// it into settlement_attempt_outputs after this transaction commits.
	SettlementAttemptOutput *SettlementAttemptOutput
}

// PoolManifestRouteNotSettlementEligible is the ledger quarantine reason for
// a pool-model attempt whose SPEC-022-R013 pool_manifest route could not be
// re-verified (or a pool/ model id with no pool_manifest route at all).
const PoolManifestRouteNotSettlementEligible = "pool_manifest_route_not_settlement_eligible"

// poolManifestAttemptBillable is the ledger-boundary SPEC-005-R015 rule: an
// attempt for a pool/ model id, or on a pool_manifest route, earns and bills
// only behind a verified pool_manifest decision whose fence still holds.
// Every other attempt is unaffected.
func poolManifestAttemptBillable(in HotPathInput, fenceHolds bool) bool {
	if !in.PoolManifestRoute && !poolmanifest.IsPoolModelID(in.Model) {
		return true
	}
	return in.PoolManifestRoute && in.PoolManifestVerified && fenceHolds
}

// LoopbackRuntimeNotSettlementEligible is the ledger quarantine reason for an
// attempt served by a SPEC-046 loopback runtime outside an authorizing
// SPEC-042 pool route (SPEC-047-R003(iv), SPEC-022-R012.6).
const LoopbackRuntimeNotSettlementEligible = "loopback_runtime_not_settlement_eligible"

// IsLoopbackRuntimeSource reports whether a hello runtime_source is a SPEC-046
// loopback adapter: an operator-controlled external process whose reported
// usage is provider-only (SPEC-015 §N.6).
// IsNativeRuntimeSource reports whether a runtime_source is the coordinator's
// native MLX runtime: an empty value (pre-runtime_source sessions) or
// mlx_cache. Every other value, recognised or not, is not native.
func IsNativeRuntimeSource(value string) bool {
	return value == "" || value == "mlx_cache"
}

func IsLoopbackRuntimeSource(value string) bool {
	switch value {
	case "ollama_loopback", "lmstudio_loopback", "llamacpp_loopback", "openai_compatible_loopback", "mlxlm_loopback", "omlx_loopback", "tensorfold_loopback", "vllm_loopback":
		return true
	default:
		return false
	}
}

type CacheBillingRoutingDecision struct {
	RequestID          string
	AttemptN           int
	ProviderID         string
	ProviderAssignedID string
	CachedPromptTokens int64
	StickyResult       string
	StickyMissReason   string
	ValidationReason   string
}

// LedgerCreditExists reports whether this attempt already has a provider
// credit. A hot-path retry uses it so a commit that the caller observed as
// a deadline is not paid a second time. The lookup matches the ledger
// unique key so an earlier attempt cannot hide a missing current credit.
func (s *Store) LedgerCreditExists(ctx context.Context, requestID string, attemptN int, providerID string) (bool, error) {
	if s == nil || requestID == "" || providerID == "" || attemptN < 0 {
		return false, nil
	}
	var one int
	err := s.db.QueryRowContext(ctx, `
SELECT 1 FROM ledger_request_credits
WHERE request_id = ? AND attempt_n = ? AND provider_id = ?
LIMIT 1`, requestID, attemptN, providerID).Scan(&one)
	if err == sql.ErrNoRows {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, nil
}

func (s *Store) WriteHotPath(ctx context.Context, reqLogStore *requestlog.Store, reqRow requestlog.Row, in HotPathInput) error {
	return s.writeHotPath(ctx, reqLogStore, nil, reqRow, in)
}

func (s *Store) WriteHotPathForAccount(ctx context.Context, reqLogStore *requestlog.Store, account requestlog.AuthenticatedAccount, reqRow requestlog.Row, in HotPathInput) error {
	return s.writeHotPath(ctx, reqLogStore, &account, reqRow, in)
}

func (s *Store) writeHotPath(ctx context.Context, reqLogStore *requestlog.Store, account *requestlog.AuthenticatedAccount, reqRow requestlog.Row, in HotPathInput) error {
	boundProviderReportedPromptTokens(&in)
	reqRow = requestLogRowWithBoundedPrompt(reqRow, in)
	if account != nil {
		reqRow.AccountID = account.ID()
	}
	err := sqliteutil.TransactObserved(ctx, s.db, "billing_hot_path", s.sqliteMetric, func(ctx context.Context, conn *sql.Conn) error {
		if err := reqLogStore.InsertExec(ctx, conn, reqRow); err != nil {
			return err
		}
		if in.ProviderAssignedID == "" {
			return nil
		}
		if in.SettlementAccountScopeHash == "" {
			in.SettlementAccountScopeHash = SettlementAccountScopeHashForAccountID(reqRow.AccountID)
		}
		if in.SettlementPolicyMode == "" {
			in.SettlementPolicyMode = "legacy"
		}
		// SPEC-002 v1.5.0 / issue #211 money-path defense-in-depth:
		// scope the AttemptN-derivation COUNT by (account_id, request_id)
		// using SQLite `IS` semantics so all three sites (this one,
		// recovery.go, endpoints.go admin-reconcile) compute the same
		// attempt ordinal for any given row. Note that request_log.request_id
		// is coordinator-internal (server-minted UUID v4); the buyer-
		// supplied #211 collision class lives on external_request_id and
		// is addressed by the composite (account_id, external_request_id)
		// reconciliation key. This account scoping is defense-in-depth:
		// if a UUID v4 collision or retry-loop bug ever causes the same
		// internal request_id to recur across accounts, each account's
		// attempt sequence is computed within its own scope. NULL-
		// account_id legacy rows cluster with NULL-account_id legacy
		// rows only (NULL = NULL under `IS`). For an empty in-memory
		// AccountID, pass an explicit nil so SQLite matches IS NULL.
		var accountIDArg any
		if reqRow.AccountID != "" {
			accountIDArg = reqRow.AccountID
		}
		var requestCount int
		countErr := conn.QueryRowContext(ctx, `SELECT COUNT(*) FROM request_log WHERE account_id IS ? AND request_id = ?`, accountIDArg, in.RequestID).Scan(&requestCount)
		if countErr == nil && requestCount > 0 {
			if derived := requestCount - 1; derived > in.AttemptN {
				if in.AttemptN != derived {
					in.AttemptN = derived
					if in.TSUtc.IsZero() {
						in.TSUtc = time.Now().UTC()
					}
					if in.FaultFlag == "" {
						in.FaultFlag = FaultNone
					}
					result := ComputeCredits(
						in.PromptTokens,
						in.CompletionTokens,
						in.EstimatedCompTokens,
						usageFor(in.ErrorCode, in.EstimatedCompTokens),
						in.FaultFlag,
						hotPathRateEntry(in),
						in.MultiplierPPM,
						in.ProviderShareBps,
					)
					result = zeroCredits(result)
					now := time.Now().UTC().Format(time.RFC3339Nano)
					if _, err := insertRequestCreditTx(ctx, conn, in, result, "hot_path", now, true, "ambiguous_attempt_n"); err != nil {
						return err
					}
					if err := insertProviderIdentitySnapshotTx(ctx, conn, in, now); err != nil {
						return err
					}
					return s.journalHotPathSettlementAttemptOutput(ctx, conn, in, false)
				}
				in.AttemptN = derived
			}
		}
		if in.TSUtc.IsZero() {
			in.TSUtc = time.Now().UTC()
		}
		if in.FaultFlag == "" {
			in.FaultFlag = FaultNone
		}
		cacheQuarantineReason := normalizeCachedPromptTokens(&in)
		logCacheBillingRoutingDecision(in, cacheQuarantineReason)
		// SPEC-005 v0.3.3 / SPEC-002 v1.5.2 (issue #168) quarantine rule:
		// with persisted monotonic attempt_n, row 3+ (attempt_n >= 2) is
		// credited normally — the v0.3.1 "row 3+ MUST quarantine until
		// SPEC-002 gains monotonic attempt_n" rule is now satisfied. The
		// remaining quarantine class is attempt_n==1 with retried==0:
		// legitimate-retry-without-explicit-marker that cannot be safely
		// distinguished from a buggy duplicate INSERT. This narrowing is
		// safe in the hot path because reqRow.AttemptN here is the value
		// just persisted by InsertExec (v1.5.2 always writes a non-NULL
		// value); the in.AttemptN was already aligned to the persisted
		// value by the post-INSERT COUNT-1 derivation above.
		// SPEC-047-R003(iv) / SPEC-022-R012.6 at the ledger boundary: a
		// loopback-served attempt earns nothing and bills nothing unless the
		// recorder derived it pool_operator_attested. This holds whatever
		// routing decided, so a routing regression can never pay loopback
		// usage. Attested usage is the pool runtime's own reported usage
		// (R-12); an attempt without it, such as a cancelled stream whose
		// runtime never reported usage, is byte_estimated and zero billable
		// even on an authorizing pool route.
		// The pool state that decision used is re-read inside this
		// transaction, so a manifest, membership, or lifecycle change, or
		// trusted pools going off, before the commit zero-bills it.
		// The fence is read once per attempt: a loopback pool-model attempt
		// is both pool_operator_attested and pool_manifest, and both rules
		// decide on the same read.
		fenceHolds := (in.PoolOperatorAttested || in.PoolManifestRoute) &&
			s.poolAttestationFenceHolds(ctx, conn, in.PoolAttestationFence)
		poolAttestedUsage := in.PoolOperatorAttested && in.PromptTokens != nil && in.CompletionTokens != nil && fenceHolds
		// SPEC-005-R015 / SPEC-022-R013: a pool-model attempt is priced only
		// from its verified pool_manifest route, never a rate-card fallback.
		if !poolManifestAttemptBillable(in, fenceHolds) {
			result := zeroCredits(ComputeCredits(
				in.PromptTokens,
				in.CompletionTokens,
				in.EstimatedCompTokens,
				usageFor(in.ErrorCode, in.EstimatedCompTokens),
				in.FaultFlag,
				hotPathRateEntry(in),
				in.MultiplierPPM,
				in.ProviderShareBps,
			))
			now := time.Now().UTC().Format(time.RFC3339Nano)
			if _, err := insertRequestCreditTx(ctx, conn, in, result, "hot_path", now, true, PoolManifestRouteNotSettlementEligible); err != nil {
				return err
			}
			return insertProviderIdentitySnapshotTx(ctx, conn, in, now)
		}
		// Only a known-native runtime bills as before; any other value,
		// recognised or not, could be loopback and fails closed, the rule
		// ledger recovery applies (recoveredLoopbackAttemptBillable).
		if !IsNativeRuntimeSource(in.ProviderRuntimeSource) && !poolAttestedUsage {
			result := zeroCredits(ComputeCredits(
				in.PromptTokens,
				in.CompletionTokens,
				in.EstimatedCompTokens,
				usageFor(in.ErrorCode, in.EstimatedCompTokens),
				in.FaultFlag,
				hotPathRateEntry(in),
				in.MultiplierPPM,
				in.ProviderShareBps,
			))
			now := time.Now().UTC().Format(time.RFC3339Nano)
			if _, err := insertRequestCreditTx(ctx, conn, in, result, "hot_path", now, true, LoopbackRuntimeNotSettlementEligible); err != nil {
				return err
			}
			if err := insertProviderIdentitySnapshotTx(ctx, conn, in, now); err != nil {
				return err
			}
			return s.journalHotPathSettlementAttemptOutput(ctx, conn, in, false)
		}
		if in.AttemptN == 1 && reqRow.Retried == 0 {
			result := ComputeCredits(
				in.PromptTokens,
				in.CompletionTokens,
				in.EstimatedCompTokens,
				usageFor(in.ErrorCode, in.EstimatedCompTokens),
				in.FaultFlag,
				hotPathRateEntry(in),
				in.MultiplierPPM,
				in.ProviderShareBps,
			)
			result = zeroCredits(result)
			now := time.Now().UTC().Format(time.RFC3339Nano)
			if _, err := insertRequestCreditTx(ctx, conn, in, result, "hot_path", now, true, "ambiguous_attempt_n"); err != nil {
				return err
			}
			if err := insertProviderIdentitySnapshotTx(ctx, conn, in, now); err != nil {
				return err
			}
			return s.journalHotPathSettlementAttemptOutput(ctx, conn, in, poolAttestedUsage)
		}
		result := ComputeCreditsWithCache(
			in.PromptTokens,
			in.CachedPromptTokens,
			in.CompletionTokens,
			in.EstimatedCompTokens,
			usageFor(in.ErrorCode, in.EstimatedCompTokens),
			in.FaultFlag,
			hotPathRateEntry(in),
			in.MultiplierPPM,
			in.ProviderShareBps,
		)
		now := time.Now().UTC().Format(time.RFC3339Nano)
		if cacheQuarantineReason != "" {
			result = zeroCredits(result)
			if _, err := insertRequestCreditTx(ctx, conn, in, result, "hot_path", now, true, cacheQuarantineReason); err != nil {
				return err
			}
			if err := insertProviderIdentitySnapshotTx(ctx, conn, in, now); err != nil {
				return err
			}
			return s.journalHotPathSettlementAttemptOutput(ctx, conn, in, poolAttestedUsage)
		}
		requestCreditID, err := insertRequestCreditTx(ctx, conn, in, result, "hot_path", now, false, in.SettlementEvidenceGapReason)
		if err != nil {
			return err
		}
		if err := insertOperatorCreditTx(ctx, conn, requestCreditID, in, result, now); err != nil {
			return err
		}
		if err := insertProviderIdentitySnapshotTx(ctx, conn, in, now); err != nil {
			return err
		}
		if _, err := s.syncVerifiedReceiptLedgerCreditForAttemptTx(ctx, conn, in.RequestID, int64(in.AttemptN), in.ProviderID); err != nil {
			return err
		}
		return s.journalHotPathSettlementAttemptOutput(ctx, conn, in, poolAttestedUsage)
	})
	if errors.Is(err, errSettlementAttemptOutputJournalPoison) && in.SettlementAttemptOutput != nil {
		attempt := *in.SettlementAttemptOutput
		markCtx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		if markErr := s.markSettlementAttemptOutputJournalPoisoned(markCtx, SettlementReceiptIdentity{
			AccountScope: attempt.AccountScope,
			RequestID:    in.RequestID,
			AttemptN:     int64(in.AttemptN),
			ProviderID:   in.ProviderID,
		}, err); markErr != nil {
			return fmt.Errorf("%w; retain attempt-output conflict: %v", err, markErr)
		}
	}
	return err
}

func (s *Store) journalHotPathSettlementAttemptOutput(ctx context.Context, conn *sql.Conn, in HotPathInput, poolAttestedUsage bool) error {
	if in.SettlementAttemptOutput == nil {
		return nil
	}
	attempt := *in.SettlementAttemptOutput
	// AttemptN can be derived from the request-log row inside this transaction.
	// Bind the evidence identity to the exact ledger identity that is committing,
	// not to the caller's pre-derivation hint.
	attempt.RequestID = in.RequestID
	attempt.AttemptN = int64(in.AttemptN)
	attempt.ProviderID = in.ProviderID
	if !IsNativeRuntimeSource(in.ProviderRuntimeSource) && poolAttestedUsage {
		// SPEC-022-R012.4 / R-3.4.2: the evidence must equal what the
		// provider signs, which is its runtime's own prompt count. The
		// prompt cap with template headroom (boundProviderReportedPromptTokens) caps
		// only the ledger amount; verified credit sync re-bounds billable to
		// the ledger prompt, so the unbounded evidence credits nothing more.
		prompt, completion := in.ProviderReportedPromptTokens, in.CompletionTokens
		if prompt == nil {
			prompt = in.PromptTokens
		}
		if attempt.Output.ObservedInputTokens != nil && attempt.Output.ObservedOutputTokens != nil {
			prompt, completion = attempt.Output.ObservedInputTokens, attempt.Output.ObservedOutputTokens
		}
		if prompt != nil && completion != nil {
			attempt.UsageSource = UsageSourcePoolOperatorAttested
			attempt.Usage.ObservedInputTokens = *prompt
			attempt.Usage.ObservedOutputTokens = *completion
			attempt.Usage.BillableInputTokens = *prompt
			attempt.Usage.BillableOutputTokens = *completion
			if attempt.Output.TerminalState != TerminalStateNormalDone && attempt.Usage.DeliveredOutputBytes == 0 {
				attempt.Usage.BillableInputTokens = 0
				attempt.Usage.BillableOutputTokens = 0
			}
		}
	}
	return s.JournalSettlementAttemptOutputConn(ctx, conn, attempt)
}

// hotPathRateEntry is the rate the caller resolved before the write started
// (buyer economicsSnapshotForModel, or recovery's generation lookup). The hot
// path never re-resolves a model against a table: a table swap between the
// caller's resolution and this write must not change the price
// (SPEC-005-R013 I2).
func hotPathRateEntry(in HotPathInput) RateCardEntry {
	return in.RateEntry
}

func normalizeCachedPromptTokens(in *HotPathInput) string {
	if in.CachedPromptTokens == nil {
		return ""
	}
	cached := *in.CachedPromptTokens
	if cached < 0 || in.PromptTokens == nil || cached > *in.PromptTokens {
		in.CachedPromptTokens = nil
		return "invalid_cached_prompt_tokens"
	}
	if in.AttemptN > 0 {
		in.CachedPromptTokens = nil
		return ""
	}
	if in.ConversationKeyWithheld {
		in.CachedPromptTokens = nil
		if cached > 0 {
			return "ambiguous_cache"
		}
		return ""
	}
	if in.ConversationKeyed {
		return ""
	}
	if in.StickyResult != "hit" {
		if cached > 0 {
			in.CachedPromptTokens = nil
			return "ambiguous_cache"
		}
		in.CachedPromptTokens = nil
		return ""
	}
	return ""
}

func boundProviderReportedPromptTokens(in *HotPathInput) {
	in.ProviderReportedPromptTokens = cloneInt64Ptr(in.PromptTokens)
	if in.PromptTokens == nil || in.PromptTokenUpperBound == nil {
		return
	}
	bound := *in.PromptTokenUpperBound
	if bound < 0 {
		bound = 0
	}
	if *in.PromptTokens > bound {
		slog.Warn("provider reported prompt tokens exceeded independent bound; charging bounded prompt tokens",
			"request_id", in.RequestID,
			"attempt_n", in.AttemptN,
			"provider_id", in.ProviderID,
			"provider_reported_prompt_tokens", *in.PromptTokens,
			"charged_prompt_tokens", bound,
		)
		in.PromptTokens = &bound
	}
}

func cloneInt64Ptr(v *int64) *int64 {
	if v == nil {
		return nil
	}
	cloned := *v
	return &cloned
}

func logCacheBillingRoutingDecision(in HotPathInput, validationReason string) {
	if in.RoutingDecisionLog == nil {
		return
	}
	effectiveCached := int64(0)
	if in.CachedPromptTokens != nil {
		effectiveCached = *in.CachedPromptTokens
	}
	in.RoutingDecisionLog(CacheBillingRoutingDecision{
		RequestID:          in.RequestID,
		AttemptN:           in.AttemptN,
		ProviderID:         in.ProviderID,
		ProviderAssignedID: in.ProviderAssignedID,
		CachedPromptTokens: effectiveCached,
		StickyResult:       in.StickyResult,
		StickyMissReason:   in.StickyMissReason,
		ValidationReason:   validationReason,
	})
}

func (s *Store) WriteRequestLogWithIdentity(ctx context.Context, reqLogStore *requestlog.Store, reqRow requestlog.Row, in HotPathInput) error {
	return s.writeRequestLogWithIdentity(ctx, reqLogStore, nil, reqRow, in)
}

func (s *Store) WriteRequestLogWithIdentityForAccount(ctx context.Context, reqLogStore *requestlog.Store, account requestlog.AuthenticatedAccount, reqRow requestlog.Row, in HotPathInput) error {
	return s.writeRequestLogWithIdentity(ctx, reqLogStore, &account, reqRow, in)
}

func (s *Store) writeRequestLogWithIdentity(ctx context.Context, reqLogStore *requestlog.Store, account *requestlog.AuthenticatedAccount, reqRow requestlog.Row, in HotPathInput) error {
	if in.ProviderReportedPromptTokens == nil {
		in.ProviderReportedPromptTokens = cloneInt64Ptr(in.PromptTokens)
		if in.ProviderReportedPromptTokens == nil {
			in.ProviderReportedPromptTokens = cloneInt64Ptr(reqRow.PromptTokens)
		}
	}
	reqRow = requestLogRowWithBoundedPrompt(reqRow, in)
	if account != nil {
		reqRow.AccountID = account.ID()
	}
	return sqliteutil.TransactObserved(ctx, s.db, "request_log_identity", s.sqliteMetric, func(ctx context.Context, conn *sql.Conn) error {
		if err := reqLogStore.InsertExec(ctx, conn, reqRow); err != nil {
			return err
		}
		if in.ProviderAssignedID != "" && in.ProviderID != "" {
			now := time.Now().UTC().Format(time.RFC3339Nano)
			if err := insertProviderIdentitySnapshotTx(ctx, conn, in, now); err != nil {
				return err
			}
		}
		return nil
	})
}

func requestLogRowWithBoundedPrompt(row requestlog.Row, in HotPathInput) requestlog.Row {
	if row.PromptTokens == nil || in.PromptTokenUpperBound == nil {
		return row
	}
	bound := *in.PromptTokenUpperBound
	if bound < 0 {
		bound = 0
	}
	if *row.PromptTokens <= bound {
		return row
	}
	reported := *row.PromptTokens
	row.PromptTokens = &bound
	if row.CachedPromptTokens != nil && *row.CachedPromptTokens > bound {
		row.CachedPromptTokens = nil
	}
	slog.Warn("provider reported prompt tokens exceeded independent bound during request_log identity fallback; writing bounded prompt tokens for recovery",
		"request_id", in.RequestID,
		"attempt_n", in.AttemptN,
		"provider_id", in.ProviderID,
		"provider_reported_prompt_tokens", reported,
		"charged_prompt_tokens", bound,
	)
	return row
}

func insertProviderIdentitySnapshotTx(ctx context.Context, db sqlExecutor, in HotPathInput, now string) error {
	_, err := db.ExecContext(ctx, `
	INSERT INTO ledger_provider_identity_snapshots (
	    request_id, attempt_n, provider_assigned_id, provider_id, resolved_from,
	    pool_session_started_at_utc, config_snapshot_id, provider_reported_prompt_tokens,
	    runtime_source, created_at_utc
	) VALUES (?, ?, ?, ?, 'pool_entry', NULL, ?, ?, ?, ?)
	ON CONFLICT(request_id, attempt_n, provider_assigned_id) DO NOTHING`,
		in.RequestID, in.AttemptN, in.ProviderAssignedID, in.ProviderID, nullPositiveInt64(in.ConfigSnapshotID), nullInt64(in.ProviderReportedPromptTokens), in.ProviderRuntimeSource, now,
	)
	return err
}

type sqlExecutor interface {
	ExecContext(context.Context, string, ...any) (sql.Result, error)
}

func insertRequestCreditTx(ctx context.Context, db sqlExecutor, in HotPathInput, result BilledRow, source, now string, quarantined bool, quarantineReason string) (int64, error) {
	res, err := db.ExecContext(ctx, `
INSERT INTO ledger_request_credits (
    request_id, attempt_n, provider_id, provider_assigned_id, ts_utc, model,
    status, stream, prompt_tokens, charged_prompt_tokens, provider_reported_prompt_tokens,
    cached_prompt_tokens, completion_tokens, estimated_completion_tokens,
    usage_source, prompt_rate_per_mtok, completion_rate_per_mtok,
    global_multiplier_ppm, gross_credits, provider_share_bps, provider_credits,
    fault_flag, settlement_account_scope_hash, settlement_policy_mode,
    settlement_policy_version, recovery_source, created_at_utc, quarantined,
    quarantine_reason, requested_privacy_mode, effective_privacy_outcome,
    positive_verification_excluded, rewards_excluded
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		in.RequestID,
		in.AttemptN,
		in.ProviderID,
		nullString(in.ProviderAssignedID),
		sqliteTimeText(in.TSUtc),
		in.Model,
		in.Status,
		boolInt(in.Stream),
		nullInt64(result.PromptTokens),
		nullInt64(result.PromptTokens),
		nullInt64(in.ProviderReportedPromptTokens),
		nullInt64(result.CachedPromptTokens),
		nullInt64(result.CompletionTokens),
		nullInt64(result.EstimatedCompTokens),
		result.UsageSource,
		result.PromptRatePerMtok,
		result.CompletionRatePerMtok,
		result.GlobalMultiplierPPM,
		result.GrossCredits,
		result.ProviderShareBps,
		result.ProviderCredits,
		result.FaultFlag,
		nullString(in.SettlementAccountScopeHash),
		settlementPolicyModeOrLegacy(in.SettlementPolicyMode),
		nullString(in.SettlementPolicyVersion),
		source,
		now,
		boolInt(quarantined),
		nullString(quarantineReason),
		privacyModeOrNone(in.RequestedPrivacyMode),
		privacyOutcomeOrPlaintext(in.EffectivePrivacyOutcome),
		boolInt(in.PositiveVerificationExcluded),
		boolInt(in.RewardsExcluded),
	)
	if err != nil {
		return 0, err
	}
	return res.LastInsertId()
}

func privacyModeOrNone(value string) string {
	if value == "relay_blind_required" {
		return value
	}
	return "none"
}

func privacyOutcomeOrPlaintext(value string) string {
	switch value {
	case "provider_leg_encrypted", "relay_blind_satisfied", "relay_blind_unavailable":
		return value
	default:
		return "plaintext"
	}
}

func settlementPolicyModeOrLegacy(mode string) string {
	switch mode {
	case "observe", "enforce":
		return mode
	default:
		return "legacy"
	}
}

func insertOperatorCreditTx(ctx context.Context, db sqlExecutor, requestCreditID int64, in HotPathInput, result BilledRow, now string) error {
	_, err := db.ExecContext(ctx, `
INSERT INTO ledger_operator_credits (
    request_credit_id, request_id, attempt_n, provider_id, ts_utc,
    gross_credits, operator_share_bps, operator_credits, fault_flag, created_at_utc
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		requestCreditID,
		in.RequestID,
		in.AttemptN,
		in.ProviderID,
		sqliteTimeText(in.TSUtc),
		result.GrossCredits,
		10000-result.ProviderShareBps,
		result.OperatorCredits,
		result.FaultFlag,
		now,
	)
	return err
}
