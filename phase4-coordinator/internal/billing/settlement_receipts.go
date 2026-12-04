package billing

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/computeintegrity"
	"github.com/augstar/macprovider-coordinator/internal/poolmanifest"
	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
)

const (
	settlementReceiptEventIngested = "settlement_receipt_ingested"
	settlementReceiptEventVerdict  = "settlement_receipt_verdict"

	settlementReceiptIDPending              = "pending"
	settlementReceiptIDPendingUpdated       = "pending_updated"
	settlementReceiptIDFirstTerminal        = "first_terminal"
	settlementReceiptIDTerminalAfterPending = "terminal_after_pending"
	settlementReceiptIDTerminalNoop         = "terminal_noop"

	settlementReceiptProfileV04             = "spec015-v0.4"
	settlementReceiptNoMoneyMovementStep5   = "no_money_movement_step5"
	settlementReceiptPayoutExcludedUntil022 = "excluded_until_spec022_verified"
)

type SettlementReceiptIdentity struct {
	AccountScope string
	RequestID    string
	AttemptN     int64
	ProviderID   string
}

type SettlementReceiptIngestionInput struct {
	SettlementReceiptIdentity
	Header                string
	ProviderReceiptPubkey []byte
	// PoolLabels is the SPEC-042-R006 settlement-time view of the attempt's
	// pool labels. A pool_operator_attested attempt is cross-checked only
	// when these verify against its route snapshot (SPEC-022-R012.4/R-12.5).
	PoolLabels            *SettlementPoolLabels
	receiptReceivedUnixMS int64
}

type SettlementReceiptMissingInput struct {
	SettlementReceiptIdentity
	NowUnixMS int64
}

type SettlementReceiptState struct {
	SettlementReceiptIdentity
	ReceiptPresent                bool
	ReceiptVersion                string
	ReceiptResult                 string
	SettlementOutcome             string
	Reason                        string
	IdempotencyStatus             string
	Closed                        bool
	TerminalState                 string
	TerminalStateTSUnixMS         int64
	PendingDeadlineUnixMS         int64
	ReceivedAtUnixMS              int64
	RouteSnapshotDigest           string
	RouteSnapshotPolicyVersion    string
	RouteSnapshotMode             string
	PaidEntrypoint                string
	ProviderSessionID             string
	ProviderGenerationID          string
	Spec008HashStatus             string
	ProviderReportedModelHash     string
	ProviderReceiptKeyFingerprint string
	CatalogID                     string
	CatalogBodyDigest             string
	ExpectedCatalogModelHash      string
	ModelID                       string
	ModelHash                     string
	ReceiptProfile                string
	BuyerDebitOutcome             string
	ProviderSettlementOutcome     string
	PayoutExclusionOutcome        string
	PromptHash                    string
	OutputHash                    string
	UsageDigest                   string
	ReceiptTupleCanonicalSHA256   string
	Checks                        SettlementVerificationChecks
}

type SettlementReceiptAuthorization struct {
	SettlementReceiptIdentity
	ReceiptResult                 string
	SettlementOutcome             string
	Reason                        string
	PositiveSettlementCandidate   bool
	CandidateBlockedReason        string
	Closed                        bool
	TerminalState                 string
	TerminalStateTSUnixMS         int64
	PendingDeadlineUnixMS         int64
	ReceivedAtUnixMS              int64
	RouteSnapshotDigest           string
	RouteSnapshotPolicyVersion    string
	RouteSnapshotMode             string
	PaidEntrypoint                string
	ProviderSessionID             string
	ProviderGenerationID          string
	Spec008HashStatus             string
	ProviderReportedModelHash     string
	ProviderReceiptKeyFingerprint string
	CatalogID                     string
	CatalogBodyDigest             string
	ExpectedCatalogModelHash      string
	ModelID                       string
	ModelHash                     string
	ReceiptProfile                string
	BuyerDebitOutcome             string
	ProviderSettlementOutcome     string
	PayoutExclusionOutcome        string
	PromptHash                    string
	OutputHash                    string
	UsageDigest                   string
	Checks                        SettlementVerificationChecks
}

type settlementEvidence struct {
	route                   RouteSnapshot
	routeHash               string
	attempt                 settlementAttemptEvidence
	outputHashKey           []byte
	deadlineMS              int64
	computeIntegrityCapture *computeintegrity.Capture
}

type settlementAttemptEvidence struct {
	TerminalState          string
	TerminalStateTSUnixMS  int64
	OutputAvailable        bool
	OutputPrefixStartByte  int64
	OutputPrefixEndByte    int64
	OutputHash             string
	OutputHashKeyed        bool
	UsageHash              string
	Usage                  SettlementUsage
	UsageSource            string
	OverlappingOrDuplicate bool
}

type settlementReceiptPersisted struct {
	SettlementReceiptState
	checksJSON      string
	diagnosticsJSON string
	factsJSON       sql.NullString
}

func (s *Store) IngestSettlementReceipt(ctx context.Context, input SettlementReceiptIngestionInput) (SettlementReceiptState, error) {
	if err := input.SettlementReceiptIdentity.validate(); err != nil {
		return SettlementReceiptState{}, err
	}
	if input.Header == "" {
		return SettlementReceiptState{}, fmt.Errorf("receipt header is required")
	}
	if len(input.ProviderReceiptPubkey) == 0 {
		return SettlementReceiptState{}, fmt.Errorf("provider receipt pubkey is required")
	}
	receivedAt := input.receiptReceivedUnixMS
	if receivedAt == 0 {
		receivedAt = s.nowUTC().UnixMilli()
	}
	return s.applySettlementReceiptVerdict(ctx, input.SettlementReceiptIdentity, true, receivedAt, func(evidence settlementEvidence, alreadyTerminal bool) SettlementVerifyResult {
		return VerifySettlementReceipt(SettlementVerifyInput{
			Header:                   input.Header,
			ProviderReceiptPubkey:    input.ProviderReceiptPubkey,
			RouteSnapshot:            evidence.route,
			AccountScope:             input.AccountScope,
			RequestID:                input.RequestID,
			AttemptN:                 input.AttemptN,
			ProviderID:               input.ProviderID,
			ProviderReceiptKeyID:     evidence.route.ProviderReceiptKeyID,
			TerminalState:            evidence.attempt.TerminalState,
			TerminalStateTSUnixMS:    evidence.attempt.TerminalStateTSUnixMS,
			OutputHash:               evidence.attempt.OutputHash,
			OutputHashKey:            evidence.outputHashKey,
			OutputPrefixStartByte:    evidence.attempt.OutputPrefixStartByte,
			OutputPrefixEndByte:      evidence.attempt.OutputPrefixEndByte,
			ExpectedUsage:            evidence.attempt.Usage,
			UsageSource:              evidence.attempt.UsageSource,
			UsageCrossChecked:        evidence.attempt.UsageSource == UsageSourceCoordinatorObserved,
			OverlappingOrDuplicate:   evidence.attempt.OverlappingOrDuplicate,
			ReceiptReceivedUnixMS:    receivedAt,
			NowUnixMS:                receivedAt,
			CanonicalHashesAvailable: evidence.attempt.OutputAvailable && evidence.attempt.OutputHash != "",
			TerminalOutcomeFinal:     alreadyTerminal,
			ComputeIntegrityCapture:  evidence.computeIntegrityCapture,
		})
	})
}

// IngestPoolSettlementReceipt is IngestSettlementReceipt for an attempt routed
// through a SPEC-042 Trusted Pool (the caller holds settlement-time pool
// labels). It is identical except for the SPEC-022-R012.4 usage-source rule:
// a pool_operator_attested attempt is cross-checked only when its persisted
// route snapshot re-evaluates as R-12 at settlement (the durable pool records
// and an undisputed label, evaluated before the verdict transaction against
// the same snapshot digest). The usage must still match exactly. A separate
// function keeps the mapped IngestSettlementReceipt, and the conformance
// evidence bound to it, unchanged.
func (s *Store) IngestPoolSettlementReceipt(ctx context.Context, input SettlementReceiptIngestionInput) (SettlementReceiptState, error) {
	if err := input.SettlementReceiptIdentity.validate(); err != nil {
		return SettlementReceiptState{}, err
	}
	if input.Header == "" {
		return SettlementReceiptState{}, fmt.Errorf("receipt header is required")
	}
	if len(input.ProviderReceiptPubkey) == 0 {
		return SettlementReceiptState{}, fmt.Errorf("provider receipt pubkey is required")
	}
	receivedAt := input.receiptReceivedUnixMS
	if receivedAt == 0 {
		receivedAt = s.nowUTC().UnixMilli()
	}
	if err := s.MirrorRouteSnapshotForAttempt(ctx, input.SettlementReceiptIdentity); err != nil {
		return SettlementReceiptState{}, err
	}
	attestedRouteHash, attestedEligible, err := s.poolOperatorAttestedIngest(ctx, input.SettlementReceiptIdentity, input.PoolLabels)
	if err != nil {
		return SettlementReceiptState{}, err
	}
	return s.applySettlementReceiptVerdict(ctx, input.SettlementReceiptIdentity, true, receivedAt, func(evidence settlementEvidence, alreadyTerminal bool) SettlementVerifyResult {
		crossChecked := evidence.attempt.UsageSource == UsageSourceCoordinatorObserved ||
			(evidence.attempt.UsageSource == UsageSourcePoolOperatorAttested && attestedEligible && evidence.routeHash == attestedRouteHash)
		return VerifySettlementReceipt(SettlementVerifyInput{
			Header:                   input.Header,
			ProviderReceiptPubkey:    input.ProviderReceiptPubkey,
			RouteSnapshot:            evidence.route,
			AccountScope:             input.AccountScope,
			RequestID:                input.RequestID,
			AttemptN:                 input.AttemptN,
			ProviderID:               input.ProviderID,
			ProviderReceiptKeyID:     evidence.route.ProviderReceiptKeyID,
			TerminalState:            evidence.attempt.TerminalState,
			TerminalStateTSUnixMS:    evidence.attempt.TerminalStateTSUnixMS,
			OutputHash:               evidence.attempt.OutputHash,
			OutputHashKey:            evidence.outputHashKey,
			OutputPrefixStartByte:    evidence.attempt.OutputPrefixStartByte,
			OutputPrefixEndByte:      evidence.attempt.OutputPrefixEndByte,
			ExpectedUsage:            evidence.attempt.Usage,
			UsageSource:              evidence.attempt.UsageSource,
			UsageCrossChecked:        crossChecked,
			OverlappingOrDuplicate:   evidence.attempt.OverlappingOrDuplicate,
			ReceiptReceivedUnixMS:    receivedAt,
			NowUnixMS:                receivedAt,
			CanonicalHashesAvailable: evidence.attempt.OutputAvailable && evidence.attempt.OutputHash != "",
			TerminalOutcomeFinal:     alreadyTerminal,
			ComputeIntegrityCapture:  evidence.computeIntegrityCapture,
		})
	})
}

// WithReceivedAt carries the coordinator's first observation of the receipt
// through recovery retries, so a receipt that arrived before its pending
// deadline is never judged late because a verdict write had to be retried.
// Zero keeps the ingestion-time default.
func (in SettlementReceiptIngestionInput) WithReceivedAt(unixMS int64) SettlementReceiptIngestionInput {
	if unixMS > 0 {
		in.receiptReceivedUnixMS = unixMS
	}
	return in
}

// ReceiptObservedAtUnixMS is this store's clock reading for stamping a
// receipt's first observation.
func (s *Store) ReceiptObservedAtUnixMS() int64 {
	return s.nowUTC().UnixMilli()
}

// ObserveSettlementReceiptForRecovery atomically stamps the coordinator's
// first observation and installs the missing-receipt sweep fence. A sweep that
// observes no fence therefore linearizes before this observation; because the
// sweep is strict-after-deadline, it cannot close a receipt observed before
// the deadline.
func (s *Store) ObserveSettlementReceiptForRecovery(id SettlementReceiptIdentity) int64 {
	s.settlementReceiptRecoveryMu.Lock()
	defer s.settlementReceiptRecoveryMu.Unlock()
	observedAt := s.nowUTC().UnixMilli()
	if s.settlementReceiptRecovery == nil {
		s.settlementReceiptRecovery = make(map[SettlementReceiptIdentity]int)
	}
	s.settlementReceiptRecovery[id]++
	return observedAt
}

// BeginSettlementReceiptRecovery fences the missing-receipt sweeper while a
// signed receipt that the coordinator already observed is waiting for a
// bounded persistence retry. It intentionally records only the tuple identity.
func (s *Store) BeginSettlementReceiptRecovery(id SettlementReceiptIdentity) {
	s.settlementReceiptRecoveryMu.Lock()
	defer s.settlementReceiptRecoveryMu.Unlock()
	if s.settlementReceiptRecovery == nil {
		s.settlementReceiptRecovery = make(map[SettlementReceiptIdentity]int)
	}
	s.settlementReceiptRecovery[id]++
}

// EndSettlementReceiptRecovery releases the in-process sweep fence after the
// receipt commits or its bounded retry budget is exhausted.
func (s *Store) EndSettlementReceiptRecovery(id SettlementReceiptIdentity) {
	s.settlementReceiptRecoveryMu.Lock()
	if pending := s.settlementReceiptRecovery[id]; pending > 1 {
		s.settlementReceiptRecovery[id] = pending - 1
	} else {
		delete(s.settlementReceiptRecovery, id)
	}
	s.settlementReceiptRecoveryMu.Unlock()
}

func (s *Store) settlementReceiptRecoveryPending(id SettlementReceiptIdentity) bool {
	s.settlementReceiptRecoveryMu.RLock()
	pending := s.settlementReceiptRecovery[id]
	s.settlementReceiptRecoveryMu.RUnlock()
	return pending > 0
}

func (s *Store) RecordMissingSettlementReceipt(ctx context.Context, input SettlementReceiptMissingInput) (SettlementReceiptState, error) {
	if err := input.SettlementReceiptIdentity.validate(); err != nil {
		return SettlementReceiptState{}, err
	}
	now := input.NowUnixMS
	if now == 0 {
		now = s.nowUTC().UnixMilli()
	}
	state, err := s.applySettlementReceiptVerdict(ctx, input.SettlementReceiptIdentity, false, now, func(evidence settlementEvidence, alreadyTerminal bool) SettlementVerifyResult {
		return VerifySettlementReceipt(SettlementVerifyInput{
			RouteSnapshot:            evidence.route,
			AccountScope:             input.AccountScope,
			RequestID:                input.RequestID,
			AttemptN:                 input.AttemptN,
			ProviderID:               input.ProviderID,
			ProviderReceiptKeyID:     evidence.route.ProviderReceiptKeyID,
			TerminalState:            evidence.attempt.TerminalState,
			TerminalStateTSUnixMS:    evidence.attempt.TerminalStateTSUnixMS,
			OutputHash:               evidence.attempt.OutputHash,
			OutputHashKey:            evidence.outputHashKey,
			OutputPrefixStartByte:    evidence.attempt.OutputPrefixStartByte,
			OutputPrefixEndByte:      evidence.attempt.OutputPrefixEndByte,
			ExpectedUsage:            evidence.attempt.Usage,
			UsageSource:              evidence.attempt.UsageSource,
			UsageCrossChecked:        evidence.attempt.UsageSource == UsageSourceCoordinatorObserved,
			OverlappingOrDuplicate:   evidence.attempt.OverlappingOrDuplicate,
			ReceiptReceivedUnixMS:    now,
			NowUnixMS:                now,
			ReceiptMissing:           true,
			CanonicalHashesAvailable: evidence.attempt.OutputAvailable && evidence.attempt.OutputHash != "",
			TerminalOutcomeFinal:     alreadyTerminal,
			ComputeIntegrityCapture:  evidence.computeIntegrityCapture,
		})
	})
	if errors.Is(err, errSettlementAttemptOutputMissing) {
		return s.closeUnrecordedRelayBlindAttempt(ctx, input.SettlementReceiptIdentity, now, err)
	}
	return state, err
}

// errSettlementAttemptOutputMissing: the attempt has no attempt-output row.
var errSettlementAttemptOutputMissing = errors.New("settlement attempt output missing")

// closeUnrecordedRelayBlindAttempt is the missing-receipt writer for an
// enforce relay-blind attempt whose snapshot committed before dispatch but
// whose terminal, attempt output, and credit were never recorded (SPEC-022
// R-14.10). Its terminal is the latest the dispatch bound allows, so its
// deadline is that plus pending_deadline_seconds. Strictly past the deadline
// it writes one closed quarantined verdict, never payable; a verdict is
// terminal, so an output, credit, or receipt that arrives later cannot make
// the attempt payable. In every other case (any other snapshot, an output or
// credit, a receipt this process is still persisting, or a deadline not yet
// passed) it returns missingErr and writes nothing.
func (s *Store) closeUnrecordedRelayBlindAttempt(ctx context.Context, id SettlementReceiptIdentity, now int64, missingErr error) (SettlementReceiptState, error) {
	if s.settlementReceiptRecoveryPending(id) {
		return SettlementReceiptState{}, missingErr
	}
	var outcome SettlementReceiptState
	err := sqliteutil.TransactObserved(ctx, s.db, "settlement_receipt", s.sqliteMetric, func(ctx context.Context, conn *sql.Conn) error {
		existing, found, err := loadSettlementReceiptStateConn(ctx, conn, id)
		if err != nil {
			return err
		}
		if found {
			if !existing.Closed {
				return missingErr
			}
			outcome = existing
			return nil
		}
		route, routeHash, err := loadSettlementRouteSnapshotConn(ctx, conn, id)
		if err != nil {
			return err
		}
		if !RelayBlindSnapshot(route) || route.RouteSnapshotMode != RouteSnapshotModeEnforce {
			return missingErr
		}
		if _, err := loadSettlementAttemptOutputConn(ctx, conn, id); !errors.Is(err, errSettlementAttemptOutputMissing) {
			if err != nil {
				return err
			}
			return missingErr
		}
		var credited bool
		if err := conn.QueryRowContext(ctx, `
SELECT EXISTS (SELECT 1 FROM ledger_request_credits
                WHERE request_id = ? AND attempt_n = ? AND provider_id = ?)`,
			id.RequestID, id.AttemptN, id.ProviderID).Scan(&credited); err != nil {
			return err
		}
		if credited {
			return missingErr
		}
		terminalTS := s.relayBlindUnrecordedTerminalUnixMS(route.RouteDecisionTSUnixMS)
		evidence := settlementEvidence{
			route:     route,
			routeHash: routeHash,
			attempt: settlementAttemptEvidence{
				TerminalState:         TerminalStateUpstreamTransportDisconnect,
				TerminalStateTSUnixMS: terminalTS,
			},
			deadlineMS: terminalTS + route.PendingDeadlineSeconds*1000,
		}
		result := pendingUntilSettlementDeadline(SettlementVerifyInput{
			RouteSnapshot:         route,
			TerminalStateTSUnixMS: terminalTS,
			ReceiptReceivedUnixMS: now,
			NowUnixMS:             now,
		}, "missing_receipt")
		if result.Outcome != SettlementOutcomeQuarantined {
			return missingErr
		}
		result.Reason = RelayBlindAttemptUnrecordedReason
		state, err := settlementReceiptStateFromResult(id, evidence, result, false, now, false)
		if err != nil {
			return err
		}
		persisted, err := settlementReceiptPersistedFromState(state, result)
		if err != nil {
			return err
		}
		if err := insertSettlementReceiptStateConn(ctx, conn, persisted); err != nil {
			return err
		}
		if err := insertSettlementReceiptVerdictAuditConn(ctx, conn, state, now); err != nil {
			return err
		}
		outcome = state
		return nil
	})
	if err != nil {
		return SettlementReceiptState{}, err
	}
	return outcome, nil
}

func (s *Store) applySettlementReceiptVerdict(ctx context.Context, id SettlementReceiptIdentity, receiptPresent bool, receivedAtUnixMS int64, verify func(settlementEvidence, bool) SettlementVerifyResult) (SettlementReceiptState, error) {
	if err := s.MirrorRouteSnapshotForAttempt(ctx, id); err != nil {
		return SettlementReceiptState{}, err
	}
	// A provider credit may have committed with only its compact attempt-output
	// journal row materialized. Project that exact row on demand before loading
	// settlement evidence so transient background lag cannot be misclassified as
	// permanently missing evidence.
	if _, err := s.MaterializeSettlementAttemptOutputFor(ctx, id); err != nil {
		return SettlementReceiptState{}, err
	}
	var outcome SettlementReceiptState
	err := sqliteutil.TransactObserved(ctx, s.db, "settlement_receipt", s.sqliteMetric, func(ctx context.Context, conn *sql.Conn) error {
		existing, found, err := loadSettlementReceiptStateConn(ctx, conn, id)
		if err != nil {
			return err
		}
		if found && existing.Closed {
			existing.IdempotencyStatus = settlementReceiptIDTerminalNoop
			if err := hydrateSettlementReceiptRouteAuditFieldsConn(ctx, conn, &existing); err != nil {
				return err
			}
			if err := insertSettlementReceiptVerdictAuditConn(ctx, conn, existing, receivedAtUnixMS); err != nil {
				return err
			}
			outcome = existing
			return nil
		}
		if !receiptPresent && s.settlementReceiptRecoveryPending(id) {
			// A signed receipt was observed before this missing-receipt writer
			// acquired the SQLite writer. Leave an existing verdict pending, or
			// synthesize the same pending projection when the failed receipt write
			// never inserted its first verdict row. The bounded retry still owns
			// persistence and retains its original observation time.
			if found {
				existing.IdempotencyStatus = settlementReceiptIDPending
				if err := hydrateSettlementReceiptRouteAuditFieldsConn(ctx, conn, &existing); err != nil {
					return err
				}
				outcome = existing
				return nil
			}
			evidence, err := loadSettlementEvidenceConn(ctx, conn, id)
			if err != nil {
				return err
			}
			outcome, err = settlementReceiptStateFromResult(id, evidence, SettlementVerifyResult{
				Outcome:       SettlementOutcomePending,
				ReceiptResult: SettlementReceiptResultInconclusive,
				Reason:        "receipt_verdict_pending",
			}, false, receivedAtUnixMS, false)
			if err != nil {
				return err
			}
			return nil
		}
		evidence, err := loadSettlementEvidenceConn(ctx, conn, id)
		if err != nil {
			return err
		}

		result := verify(evidence, false)
		state, err := settlementReceiptStateFromResult(id, evidence, result, receiptPresent, receivedAtUnixMS, found)
		if err != nil {
			return err
		}
		persisted, err := settlementReceiptPersistedFromState(state, result)
		if err != nil {
			return err
		}
		if found {
			if err := updateSettlementReceiptStateConn(ctx, conn, persisted); err != nil {
				return err
			}
		} else if err := insertSettlementReceiptStateConn(ctx, conn, persisted); err != nil {
			return err
		}
		verdictID, err := settlementReceiptVerdictIDConn(ctx, conn, id)
		if err != nil {
			return err
		}
		if reason, err := s.syncVerifiedReceiptLedgerCreditForAttemptTx(ctx, conn, state.RequestID, state.AttemptN, state.ProviderID); err != nil {
			return err
		} else if reason != "" {
			state.ReceiptResult = SettlementReceiptResultInvalid
			state.SettlementOutcome = SettlementOutcomeQuarantined
			state.Reason = reason
			state.Closed = true
			if err := markSettlementReceiptCacheQuarantinedConn(ctx, conn, state, reason); err != nil {
				return err
			}
		}
		if receiptPresent {
			_, err := enqueueSettlementReceiptAuditOutboxConn(ctx, conn, verdictID, settlementReceiptEventIngested, state, receivedAtUnixMS)
			if err != nil {
				return err
			}
		}
		if err := insertSettlementReceiptVerdictAuditConn(ctx, conn, state, receivedAtUnixMS); err != nil {
			return err
		}
		outcome = state
		return nil
	})
	if err != nil {
		return SettlementReceiptState{}, err
	}
	return outcome, nil
}

type settlementReceiptCreditSyncDB interface {
	ExecContext(context.Context, string, ...any) (sql.Result, error)
	QueryRowContext(context.Context, string, ...any) *sql.Row
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
}

// PoolRouteFenceNotSettlementEligible is the quarantine reason for a verified
// receipt whose pool route no longer holds at final settlement: a durable
// revocation since routing (membership, delegation, R016 attestation, pool
// retired or frozen), a label or pool_manifest entry the durable records do
// not support, or a disputed settlement-time label (SPEC-042-R006/R015,
// SPEC-005-R015, SPEC-022-R013).
const PoolRouteFenceNotSettlementEligible = "pool_route_fence_not_settlement_eligible"

// poolRouteSettlementFenced reports whether final settlement of a route is
// gated by the durable pool fence: every loopback pool route (SPEC-022-R012)
// and every pool_manifest route (SPEC-022-R013), the two route kinds the hot
// path fences before it records any credit.
func poolRouteSettlementFenced(route RouteSnapshot) bool {
	return route.PoolID != "" && (route.RuntimeSource != "" || route.PoolManifestSourced())
}

// poolRouteSettlementDecision re-evaluates, through the ledger write
// transaction q, the durable fence and the settlement-time label of a fenced
// pool route. Nil holds. A decided failure wraps
// ErrPoolOperatorAttestationRejected (or Unavailable when trusted pools are
// off); any other error could not be read and leaves the receipt retryable.
func (s *Store) poolRouteSettlementDecision(ctx context.Context, q PoolFenceQueryer, route RouteSnapshot) error {
	source, ok := s.poolOperatorAttestationAuthority().(PoolRouteFenceSource)
	if !ok || source == nil {
		return ErrPoolOperatorAttestationUnavailable
	}
	if err := source.PoolRouteFenceHolds(ctx, q, poolAttestationClaimForRoute(route)); err != nil {
		return err
	}
	labels := s.settlementPoolLabels(route.PoolID, "")
	if labels == nil || !poolLabelRotationUndisputed(route.ManifestVersion, route.ManifestCoreDigest, labels) {
		return fmt.Errorf("%w: settlement-time pool label disputed or unverified", ErrPoolOperatorAttestationRejected)
	}
	return nil
}

// verifiedReceiptCreditRow is a ledger credit with a closed, payable,
// enforce-mode verified receipt whose route snapshot matches and whose
// attempt output does not overlap: the rows SPEC-005 §7.5b lets re-pricing
// touch.
type verifiedReceiptCreditRow struct {
	requestCreditID                      int64
	requestID, providerID                string
	attemptN                             int64
	model                                string
	cachedPromptTokens, configSnapshotID sql.NullInt64
	ledgerPrompt, ledgerCompletion       sql.NullInt64
	ledgerEstimate                       sql.NullInt64
	promptRate, completionRate           int64
	multiplier, share                    int64
	ledgerGross, ledgerProvider          int64
	accountScopeHash                     string
	ledgerUsageSource, faultFlag         string
	usageJSON, routeSnapshotJSON         string
}

func loadVerifiedReceiptCreditRowTx(ctx context.Context, db settlementReceiptCreditSyncDB, requestID string, attemptN int64, providerID string) (verifiedReceiptCreditRow, bool, error) {
	row := verifiedReceiptCreditRow{requestID: requestID, attemptN: attemptN, providerID: providerID}
	err := db.QueryRowContext(ctx, `
SELECT lrc.id, lrc.model, lrc.cached_prompt_tokens,
       lrc.prompt_tokens, lrc.completion_tokens, lrc.estimated_completion_tokens,
       lrc.prompt_rate_per_mtok, lrc.completion_rate_per_mtok,
       lrc.global_multiplier_ppm, lrc.provider_share_bps,
       lrc.gross_credits, lrc.provider_credits,
       lrc.settlement_account_scope_hash, lrc.usage_source, lrc.fault_flag,
       (
           SELECT lpis.config_snapshot_id
             FROM ledger_provider_identity_snapshots lpis
            WHERE lpis.request_id = lrc.request_id
              AND lpis.attempt_n = lrc.attempt_n
              AND lpis.provider_id = lrc.provider_id
              AND lpis.provider_assigned_id = lrc.provider_assigned_id
         ORDER BY lpis.id DESC
            LIMIT 1
       ) AS config_snapshot_id,
       sao.usage_canonical_json, srs.route_snapshot_json
  FROM ledger_request_credits lrc
  JOIN settlement_receipt_verdicts srv
    ON srv.account_scope_hash = lrc.settlement_account_scope_hash
   AND srv.request_id = lrc.request_id
   AND srv.attempt_n = lrc.attempt_n
   AND srv.provider_id = lrc.provider_id
   AND srv.route_snapshot_mode = 'enforce'
   AND srv.route_snapshot_policy_version = lrc.settlement_policy_version
   AND srv.closed = 1
  JOIN settlement_route_snapshots srs
    ON srs.request_id = lrc.request_id
   AND srs.attempt_n = lrc.attempt_n
   AND srs.provider_id = lrc.provider_id
   AND srs.route_snapshot_digest = srv.route_snapshot_digest
   AND srs.route_snapshot_mode = 'enforce'
   AND srs.route_snapshot_policy_version = lrc.settlement_policy_version
  JOIN settlement_attempt_outputs sao
    ON sao.account_scope = srs.account_scope
   AND sao.request_id = srs.request_id
   AND sao.attempt_n = srs.attempt_n
   AND sao.provider_id = srs.provider_id
   AND sao.overlapping_or_duplicate = 0
 WHERE lrc.request_id = ?
   AND lrc.attempt_n = ?
   AND lrc.provider_id = ?
   AND `+payableSettlementOutcomeSQL("srv", "srs")+`
   AND lrc.settlement_policy_mode = 'enforce'
   AND lrc.settlement_account_scope_hash IS NOT NULL
   AND lrc.settlement_policy_version IS NOT NULL
   AND lrc.quarantined = 0
   AND lrc.settled = 0
   AND lrc.settlement_id IS NULL
 LIMIT 1`,
		requestID,
		attemptN,
		providerID,
	).Scan(&row.requestCreditID, &row.model, &row.cachedPromptTokens, &row.ledgerPrompt, &row.ledgerCompletion, &row.ledgerEstimate, &row.promptRate, &row.completionRate, &row.multiplier, &row.share, &row.ledgerGross, &row.ledgerProvider, &row.accountScopeHash, &row.ledgerUsageSource, &row.faultFlag, &row.configSnapshotID, &row.usageJSON, &row.routeSnapshotJSON)
	if err != nil {
		if err == sql.ErrNoRows {
			return verifiedReceiptCreditRow{}, false, nil
		}
		return verifiedReceiptCreditRow{}, false, err
	}
	return row, true, nil
}

// verifiedReceiptCreditPlan is the outcome of re-pricing one row: either a
// quarantine reason or the re-priced credit and the estimate the row keeps.
type verifiedReceiptCreditPlan struct {
	quarantineReason string
	result           BilledRow
	keptEstimate     *int64
}

// planVerifiedReceiptCreditTx re-prices row from its receipt-bound usage
// against completionCeiling, reading (never writing) the pool fence and
// the cache config snapshot through db.
func (s *Store) planVerifiedReceiptCreditTx(ctx context.Context, db settlementReceiptCreditSyncDB, row verifiedReceiptCreditRow, completionCeiling *int64) (verifiedReceiptCreditPlan, error) {
	// SPEC-042-R015 / SPEC-005-R015 / SPEC-022-R012-R013: the terminal
	// verdict and its credit commit in this transaction, so the durable pool
	// fence and the settlement-time label are decided here, against the
	// state this commit is made against. A decided failure zero-bills and
	// quarantines; an unreadable state rolls the receipt back for a retry.
	var route RouteSnapshot
	if err := json.Unmarshal([]byte(row.routeSnapshotJSON), &route); err != nil {
		return verifiedReceiptCreditPlan{}, fmt.Errorf("decode settlement route snapshot: %w", err)
	}
	if poolRouteSettlementFenced(route) {
		if err := s.poolRouteSettlementDecision(ctx, db, route); err != nil {
			if !poolOperatorAttestationPermanent(err) {
				return verifiedReceiptCreditPlan{}, fmt.Errorf("%w: %v", ErrPoolOperatorAttestationTransient, err)
			}
			return verifiedReceiptCreditPlan{quarantineReason: PoolRouteFenceNotSettlementEligible}, nil
		}
	}
	var usage settlementUsageV04
	if err := json.Unmarshal([]byte(row.usageJSON), &usage); err != nil {
		return verifiedReceiptCreditPlan{}, fmt.Errorf("decode settlement receipt-bound usage: %w", err)
	}
	prompt := usage.BillableInputTokens
	chargedPrompt := prompt
	if row.ledgerPrompt.Valid && chargedPrompt > row.ledgerPrompt.Int64 {
		chargedPrompt = row.ledgerPrompt.Int64
	}
	completion := usage.BillableOutputTokens
	rateEntry := RateCardEntry{PromptCreditsPerMtok: row.promptRate, CompletionCreditsPerMtok: row.completionRate}
	var cached *int64
	if row.cachedPromptTokens.Valid && row.cachedPromptTokens.Int64 > 0 {
		if row.cachedPromptTokens.Int64 > chargedPrompt {
			return verifiedReceiptCreditPlan{quarantineReason: "invalid_cached_prompt_tokens"}, nil
		}
		if !row.configSnapshotID.Valid {
			return verifiedReceiptCreditPlan{quarantineReason: "missing_cache_config_snapshot"}, nil
		}
		rewards, snapshotMultiplier, snapshotShare, err := snapshotByIDQueryer(ctx, db, row.configSnapshotID.Int64)
		if err != nil {
			if !errors.Is(err, ErrNoSnapshot) {
				return verifiedReceiptCreditPlan{}, err
			}
			return verifiedReceiptCreditPlan{quarantineReason: "missing_cache_config_snapshot"}, nil
		}
		rateEntry = RateFor(rewards.RateCard, row.model)
		// SPEC-005-R015: a pool-model attempt's cache-hit rate is its route
		// snapshot's signed entry rate, never a rate-card lookup.
		if poolmanifest.IsPoolModelID(row.model) {
			rateEntry = poolModelRateEntryFromRouteJSON(row.routeSnapshotJSON)
		}
		if rateEntry.PromptCreditsPerMtok != row.promptRate ||
			rateEntry.CompletionCreditsPerMtok != row.completionRate ||
			snapshotMultiplier != row.multiplier ||
			snapshotShare != row.share {
			return verifiedReceiptCreditPlan{quarantineReason: "cache_config_snapshot_rate_mismatch"}, nil
		}
		current := ComputeCreditsWithCache(
			ppFromNull(row.ledgerPrompt),
			&row.cachedPromptTokens.Int64,
			cpFromNull(row.ledgerCompletion),
			intPtrFromNull(row.ledgerEstimate),
			row.ledgerUsageSource,
			row.faultFlag,
			rateEntry,
			row.multiplier,
			row.share,
		)
		if current.GrossCredits != row.ledgerGross ||
			current.ProviderCredits != row.ledgerProvider ||
			current.UsageSource != row.ledgerUsageSource ||
			current.FaultFlag != row.faultFlag {
			return verifiedReceiptCreditPlan{quarantineReason: "cache_config_snapshot_rate_mismatch"}, nil
		}
		cached = &row.cachedPromptTokens.Int64
	}
	result := ComputeCreditsWithCache(
		&chargedPrompt,
		cached,
		&completion,
		completionCeiling,
		UsageProviderReported,
		row.faultFlag,
		rateEntry,
		row.multiplier,
		row.share,
	)
	plan := verifiedReceiptCreditPlan{result: result}
	// A breaker-fault row prices at zero before the clamp, but its buyer still
	// owes the delivered completion, which this ceiling bounds.
	if result.UsageSource == UsageByteEstimated || result.FaultFlag == FaultBreakerQualifying {
		plan.keptEstimate = completionCeiling
	}
	return plan, nil
}

// applyVerifiedReceiptCreditTx writes a re-priced credit to the request
// credit and its linked operator credit. It reports whether the guarded
// request-credit UPDATE matched (the row is still unsettled and payable).
func applyVerifiedReceiptCreditTx(ctx context.Context, db settlementReceiptCreditSyncDB, requestCreditID int64, plan verifiedReceiptCreditPlan) (bool, error) {
	result := plan.result
	now := time.Now().UTC().Format(time.RFC3339Nano)
	res, err := db.ExecContext(ctx, `
		UPDATE ledger_request_credits
		   SET prompt_tokens = ?,
		       charged_prompt_tokens = ?,
		       completion_tokens = ?,
		       estimated_completion_tokens = ?,
		       usage_source = ?,
       gross_credits = ?,
       provider_credits = ?,
       fault_flag = ?,
       updated_at_utc = ?
		 WHERE id = ?
		   AND quarantined = 0
		   AND settled = 0
		   AND settlement_id IS NULL`,
		nullInt64(result.PromptTokens),
		nullInt64(result.PromptTokens),
		nullInt64(result.CompletionTokens),
		nullInt64(plan.keptEstimate),
		result.UsageSource,
		result.GrossCredits,
		result.ProviderCredits,
		result.FaultFlag,
		now,
		requestCreditID,
	)
	if err != nil {
		return false, err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return false, err
	}
	_, err = db.ExecContext(ctx, `
UPDATE ledger_operator_credits
   SET gross_credits = ?,
       operator_credits = ?,
       fault_flag = ?
 WHERE request_credit_id = ?`,
		result.GrossCredits,
		result.OperatorCredits,
		result.FaultFlag,
		requestCreditID,
	)
	return err == nil, err
}

func (s *Store) syncVerifiedReceiptLedgerCreditForAttemptTx(ctx context.Context, db settlementReceiptCreditSyncDB, requestID string, attemptN int64, providerID string) (string, error) {
	row, found, err := loadVerifiedReceiptCreditRowTx(ctx, db, requestID, attemptN, providerID)
	if err != nil || !found {
		return "", err
	}
	// SPEC-015/SPEC-005 completion clamp: a signed receipt proves its tuple,
	// not the delivered bytes, so final usage never exceeds the ledger's
	// independent byte-derived ceiling. The formula applies the hot path's
	// clamp to it (the lower value bills, as byte_estimated).
	plan, err := s.planVerifiedReceiptCreditTx(ctx, db, row, intPtrFromNull(row.ledgerEstimate))
	if err != nil {
		return "", err
	}
	if reason := plan.quarantineReason; reason != "" {
		if err := markVerifiedReceiptCacheQuarantinedTx(ctx, db, row.requestCreditID, reason); err != nil {
			return "", err
		}
		if err := markSettlementReceiptCacheQuarantinedTx(ctx, db, row.accountScopeHash, requestID, attemptN, providerID, reason); err != nil {
			return "", err
		}
		return reason, nil
	}
	_, err = applyVerifiedReceiptCreditTx(ctx, db, row.requestCreditID, plan)
	return "", err
}

func markVerifiedReceiptCacheQuarantinedTx(ctx context.Context, db settlementReceiptCreditSyncDB, requestCreditID int64, reason string) error {
	now := time.Now().UTC().Format(time.RFC3339Nano)
	if _, err := db.ExecContext(ctx, `
UPDATE ledger_request_credits
   SET quarantined = 1,
       quarantine_reason = ?,
       gross_credits = 0,
       provider_credits = 0,
       updated_at_utc = ?
 WHERE id = ?`, reason, now, requestCreditID); err != nil {
		return err
	}
	_, err := db.ExecContext(ctx, `
UPDATE ledger_operator_credits
   SET gross_credits = 0,
       operator_credits = 0
 WHERE request_credit_id = ?`, requestCreditID)
	return err
}

func markSettlementReceiptCacheQuarantinedTx(ctx context.Context, db settlementReceiptCreditSyncDB, accountScopeHash string, requestID string, attemptN int64, providerID string, reason string) error {
	_, err := db.ExecContext(ctx, `
UPDATE settlement_receipt_verdicts
   SET receipt_result = ?,
       settlement_outcome = ?,
       reason = ?,
       closed = 1,
       updated_at_utc = ?
 WHERE account_scope_hash = ?
   AND request_id = ?
   AND attempt_n = ?
   AND provider_id = ?`,
		SettlementReceiptResultInvalid,
		SettlementOutcomeQuarantined,
		reason,
		time.Now().UTC().Format(time.RFC3339Nano),
		accountScopeHash,
		requestID,
		attemptN,
		providerID,
	)
	return err
}

func markSettlementReceiptCacheQuarantinedConn(ctx context.Context, conn *sql.Conn, state SettlementReceiptState, reason string) error {
	_, err := conn.ExecContext(ctx, `
UPDATE settlement_receipt_verdicts
   SET receipt_result = ?,
       settlement_outcome = ?,
       reason = ?,
       closed = 1,
       updated_at_utc = ?
 WHERE account_scope_hash = ? AND request_id = ? AND attempt_n = ? AND provider_id = ?`,
		SettlementReceiptResultInvalid,
		SettlementOutcomeQuarantined,
		reason,
		time.Now().UTC().Format(time.RFC3339Nano),
		redactedAccountScopeHash(state.AccountScope),
		state.RequestID,
		state.AttemptN,
		state.ProviderID,
	)
	return err
}

func (id SettlementReceiptIdentity) validate() error {
	if id.AccountScope == "" {
		return fmt.Errorf("account_scope is required")
	}
	if id.RequestID == "" {
		return fmt.Errorf("request_id is required")
	}
	if id.AttemptN < 0 {
		return fmt.Errorf("attempt_n must be nonnegative")
	}
	if id.ProviderID == "" {
		return fmt.Errorf("provider_id is required")
	}
	return nil
}

func settlementReceiptStateFromResult(id SettlementReceiptIdentity, evidence settlementEvidence, result SettlementVerifyResult, receiptPresent bool, receivedAtUnixMS int64, updatingPending bool) (SettlementReceiptState, error) {
	checks := result.Checks
	closed := settlementOutcomeTerminal(result.Outcome)
	status := settlementReceiptIDPending
	if updatingPending && !closed {
		status = settlementReceiptIDPendingUpdated
	} else if updatingPending && closed {
		status = settlementReceiptIDTerminalAfterPending
	} else if closed {
		status = settlementReceiptIDFirstTerminal
	}
	state := SettlementReceiptState{
		SettlementReceiptIdentity:     id,
		ReceiptPresent:                receiptPresent,
		ReceiptVersion:                result.ReceiptVersion,
		ReceiptResult:                 result.ReceiptResult,
		SettlementOutcome:             result.Outcome,
		Reason:                        result.Reason,
		IdempotencyStatus:             status,
		Closed:                        closed,
		TerminalState:                 evidence.attempt.TerminalState,
		TerminalStateTSUnixMS:         evidence.attempt.TerminalStateTSUnixMS,
		PendingDeadlineUnixMS:         evidence.deadlineMS,
		ReceivedAtUnixMS:              receivedAtUnixMS,
		RouteSnapshotDigest:           evidence.routeHash,
		RouteSnapshotPolicyVersion:    evidence.route.RouteSnapshotPolicyVersion,
		RouteSnapshotMode:             evidence.route.RouteSnapshotMode,
		PaidEntrypoint:                evidence.route.PaidEntrypoint,
		ProviderSessionID:             derefString(evidence.route.ProviderSessionID),
		ProviderGenerationID:          derefString(evidence.route.ProviderGenerationID),
		Spec008HashStatus:             evidence.route.Spec008HashStatus,
		ProviderReportedModelHash:     evidence.route.ProviderReportedModelHash,
		ProviderReceiptKeyFingerprint: evidence.route.ProviderReceiptKeyID,
		CatalogID:                     evidence.route.CatalogID,
		CatalogBodyDigest:             evidence.route.CatalogBodyDigest,
		ExpectedCatalogModelHash:      evidence.route.ExpectedCatalogModelHash,
		ModelID:                       evidence.route.ModelID,
		ModelHash:                     evidence.route.ProviderReportedModelHash,
		ReceiptProfile:                settlementReceiptProfileFor(evidence.route),
		BuyerDebitOutcome:             settlementReceiptNoMoneyMovementStep5,
		ProviderSettlementOutcome:     settlementReceiptNoMoneyMovementStep5,
		PayoutExclusionOutcome:        settlementReceiptPayoutExcludedUntil022,
		PromptHash:                    evidence.route.PromptHash,
		OutputHash:                    evidence.attempt.OutputHash,
		UsageDigest:                   evidence.attempt.UsageHash,
		Checks:                        checks,
	}
	if result.Facts != nil {
		state.ReceiptVersion = result.Facts.ReceiptVersion
		state.ReceiptTupleCanonicalSHA256 = result.Facts.TupleCanonicalSHA256
	}
	if state.ReceiptResult == "" || state.SettlementOutcome == "" || state.Reason == "" {
		return SettlementReceiptState{}, fmt.Errorf("settlement verifier returned incomplete state")
	}
	return state, nil
}

// settlementReceiptProfileFor is the settlement-capable profile locked for
// the attempt's entrypoint (SPEC-022 R-4.7).
func settlementReceiptProfileFor(route RouteSnapshot) string {
	if RelayBlindSnapshot(route) {
		return RelayBlindSettlementReceiptVersion
	}
	return settlementReceiptProfileV04
}

func (s *Store) nowUTC() time.Time {
	if s.now == nil {
		return time.Now().UTC()
	}
	return s.now().UTC()
}

func (s *Store) GetSettlementReceiptAuthorization(ctx context.Context, id SettlementReceiptIdentity) (SettlementReceiptAuthorization, bool, error) {
	if err := id.validate(); err != nil {
		return SettlementReceiptAuthorization{}, false, err
	}
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return SettlementReceiptAuthorization{}, false, err
	}
	defer conn.Close()
	state, found, err := loadSettlementReceiptStateConn(ctx, conn, id)
	if err != nil || !found {
		return SettlementReceiptAuthorization{}, found, err
	}
	attempt, err := loadSettlementAttemptOutputConn(ctx, conn, id)
	if err != nil {
		return SettlementReceiptAuthorization{}, false, err
	}
	authorization := settlementReceiptAuthorizationFromState(state)
	if state.SettlementOutcome == SettlementOutcomeVerified && state.Closed && !attempt.OverlappingOrDuplicate {
		authorization.PositiveSettlementCandidate = true
		return authorization, true, nil
	}
	switch {
	case attempt.OverlappingOrDuplicate:
		authorization.CandidateBlockedReason = "overlapping_or_duplicate_output"
	case !state.Closed:
		authorization.CandidateBlockedReason = "receipt_verdict_not_terminal"
	case state.SettlementOutcome != SettlementOutcomeVerified:
		authorization.CandidateBlockedReason = state.Reason
	default:
		authorization.CandidateBlockedReason = "receipt_not_verified_candidate"
	}
	return authorization, true, nil
}

func settlementReceiptAuthorizationFromState(state SettlementReceiptState) SettlementReceiptAuthorization {
	return SettlementReceiptAuthorization{
		SettlementReceiptIdentity:     state.SettlementReceiptIdentity,
		ReceiptResult:                 state.ReceiptResult,
		SettlementOutcome:             state.SettlementOutcome,
		Reason:                        state.Reason,
		Closed:                        state.Closed,
		TerminalState:                 state.TerminalState,
		TerminalStateTSUnixMS:         state.TerminalStateTSUnixMS,
		PendingDeadlineUnixMS:         state.PendingDeadlineUnixMS,
		ReceivedAtUnixMS:              state.ReceivedAtUnixMS,
		RouteSnapshotDigest:           state.RouteSnapshotDigest,
		RouteSnapshotPolicyVersion:    state.RouteSnapshotPolicyVersion,
		RouteSnapshotMode:             state.RouteSnapshotMode,
		PaidEntrypoint:                state.PaidEntrypoint,
		Spec008HashStatus:             state.Spec008HashStatus,
		ProviderReportedModelHash:     state.ProviderReportedModelHash,
		ProviderReceiptKeyFingerprint: state.ProviderReceiptKeyFingerprint,
		CatalogID:                     state.CatalogID,
		CatalogBodyDigest:             state.CatalogBodyDigest,
		ExpectedCatalogModelHash:      state.ExpectedCatalogModelHash,
		ModelID:                       state.ModelID,
		ModelHash:                     state.ModelHash,
		ReceiptProfile:                state.ReceiptProfile,
		BuyerDebitOutcome:             state.BuyerDebitOutcome,
		ProviderSettlementOutcome:     state.ProviderSettlementOutcome,
		PayoutExclusionOutcome:        state.PayoutExclusionOutcome,
		PromptHash:                    state.PromptHash,
		OutputHash:                    state.OutputHash,
		UsageDigest:                   state.UsageDigest,
		Checks:                        state.Checks,
	}
}

// settlementVerdictDiagnosticsJSON is the value new and updated verdict rows
// store in verifier_diagnostics_json (SPEC-022 R-15.10).
const settlementVerdictDiagnosticsJSON = "{}"

func settlementReceiptPersistedFromState(state SettlementReceiptState, result SettlementVerifyResult) (settlementReceiptPersisted, error) {
	checksJSON, err := json.Marshal(state.Checks)
	if err != nil {
		return settlementReceiptPersisted{}, err
	}
	var facts sql.NullString
	if result.Facts != nil {
		raw, err := json.Marshal(result.Facts)
		if err != nil {
			return settlementReceiptPersisted{}, err
		}
		facts = sql.NullString{String: string(raw), Valid: true}
	}
	return settlementReceiptPersisted{
		SettlementReceiptState: state,
		checksJSON:             string(checksJSON),
		// SPEC-022 R-15.10: every member the diagnostics blob held is a typed
		// column (receipt_result, settlement_outcome, reason,
		// idempotency_status, closed); the NOT NULL column keeps an empty
		// object.
		diagnosticsJSON: settlementVerdictDiagnosticsJSON,
		factsJSON:       facts,
	}, nil
}

func settlementOutcomeTerminal(outcome string) bool {
	return outcome == SettlementOutcomeVerified || outcome == SettlementOutcomeQuarantined || outcome == SettlementOutcomeZeroSettled ||
		outcome == SettlementOutcomeRelayBlindSettled
}

func loadSettlementEvidenceConn(ctx context.Context, conn *sql.Conn, id SettlementReceiptIdentity) (settlementEvidence, error) {
	route, routeHash, err := loadSettlementRouteSnapshotConn(ctx, conn, id)
	if err != nil {
		return settlementEvidence{}, err
	}
	attempt, err := loadSettlementAttemptOutputConn(ctx, conn, id)
	if err != nil {
		return settlementEvidence{}, err
	}
	computeIntegrityCapture, err := loadComputeIntegrityCaptureConn(ctx, conn, id, route)
	if err != nil {
		return settlementEvidence{}, err
	}
	var outputHashKey []byte
	if !RelayBlindSnapshot(route) && attempt.OutputHashKeyed {
		outputHashKey, err = loadAccountContentHashKeyConn(ctx, conn, id.AccountScope)
		if err != nil {
			return settlementEvidence{}, err
		}
	}
	return settlementEvidence{
		route:                   route,
		routeHash:               routeHash,
		attempt:                 attempt,
		outputHashKey:           outputHashKey,
		deadlineMS:              attempt.TerminalStateTSUnixMS + route.PendingDeadlineSeconds*1000,
		computeIntegrityCapture: computeIntegrityCapture,
	}, nil
}

func loadSettlementRouteSnapshotConn(ctx context.Context, conn settlementReceiptCreditSyncDB, id SettlementReceiptIdentity) (RouteSnapshot, string, error) {
	var r RouteSnapshot
	var providerSession, providerGeneration sql.NullString
	var computeIntegrityHardwareDigest sql.NullString
	var digest string
	var routeSnapshotJSON string
	var computeIntegrityCaptureRequired, computeIntegritySamplingCovered int
	err := conn.QueryRowContext(ctx, `
SELECT provider_session_id, provider_generation_id, paid_entrypoint,
       provider_receipt_key_id, provider_receipt_key_source, model_id,
       provider_reported_model_hash, expected_catalog_model_hash, catalog_id,
       catalog_body_digest, catalog_signature_key_id,
       catalog_signature_pubkey_fingerprint, catalog_expires_at_unix_ms,
       spec008_hash_status, route_snapshot_policy_version, route_snapshot_mode,
       route_decision_ts_unix_ms, request_start_ts_unix_ms,
       pending_deadline_seconds, prompt_hash_basis, prompt_hash,
       compute_integrity_capture_required, compute_integrity_sampling_profile_covered,
       compute_integrity_hardware_runtime_class_digest,
       route_snapshot_digest, route_snapshot_json
FROM settlement_route_snapshots
WHERE account_scope = ? AND request_id = ? AND attempt_n = ? AND provider_id = ?`,
		id.AccountScope, id.RequestID, id.AttemptN, id.ProviderID,
	).Scan(
		&providerSession, &providerGeneration, &r.PaidEntrypoint,
		&r.ProviderReceiptKeyID, &r.ProviderReceiptKeySource, &r.ModelID,
		&r.ProviderReportedModelHash, &r.ExpectedCatalogModelHash, &r.CatalogID,
		&r.CatalogBodyDigest, &r.CatalogSignatureKeyID,
		&r.CatalogSignaturePubkeyFingerprint, &r.CatalogExpiresAtUnixMS,
		&r.Spec008HashStatus, &r.RouteSnapshotPolicyVersion, &r.RouteSnapshotMode,
		&r.RouteDecisionTSUnixMS, &r.RequestStartTSUnixMS,
		&r.PendingDeadlineSeconds, &r.PromptHashBasis, &r.PromptHash,
		&computeIntegrityCaptureRequired, &computeIntegritySamplingCovered,
		&computeIntegrityHardwareDigest,
		&digest, &routeSnapshotJSON,
	)
	if err != nil {
		if err == sql.ErrNoRows {
			return RouteSnapshot{}, "", fmt.Errorf("settlement route snapshot missing")
		}
		return RouteSnapshot{}, "", err
	}
	r.AccountScope = id.AccountScope
	r.RequestID = id.RequestID
	r.AttemptN = id.AttemptN
	r.ProviderID = id.ProviderID
	if providerSession.Valid {
		r.ProviderSessionID = &providerSession.String
	}
	if providerGeneration.Valid {
		r.ProviderGenerationID = &providerGeneration.String
	}
	var recovered struct {
		ProviderReported                     string `json:"provider_reported_model_hash_algorithm"`
		ExpectedCatalog                      string `json:"expected_catalog_model_hash_algorithm"`
		ModelAdmissionCandidateID            string `json:"model_admission_candidate_id"`
		ModelAdmissionCoordinatorEventID     string `json:"model_admission_coordinator_event_id"`
		ModelAdmissionServedModelRef         string `json:"model_admission_served_model_ref"`
		ModelAdmissionCatalogModelKey        string `json:"model_admission_catalog_model_key"`
		ModelAdmissionDiscoveryDigestSHA256  string `json:"model_admission_discovery_digest_sha256"`
		ModelAdmissionEvaluationDigestSHA256 string `json:"model_admission_evaluation_digest_sha256"`
		// SPEC-042 R006: pool_id is carried in route_snapshot_json (not a
		// column), so it MUST be recovered here before the digest recompute
		// below, or a pool snapshot's recompute-digest would omit pool_id and
		// mismatch the stored insert-digest.
		PoolID                string `json:"pool_id"`
		ManifestVersion       uint64 `json:"manifest_version"`
		ManifestCoreDigest    string `json:"manifest_core_digest"`
		RuntimeSource         string `json:"runtime_source"`
		PoolGeneration        uint64 `json:"pool_generation"`
		PoolOperatorAccountID string `json:"pool_operator_account_id"`
		// SPEC-010 v1.7 R007(d) / SPEC-047-R003: the six artifact values are
		// likewise json-carried and MUST be recovered before the recompute;
		// a snapshot whose evidence is missing or changed fails Validate()
		// (below, via Digest) and never settles — no current feed is consulted.
		ArtifactFeedSHA256             string `json:"artifact_feed_sha256"`
		ArtifactID                     string `json:"artifact_id"`
		ArtifactHash                   string `json:"artifact_hash"`
		ArtifactHashAlgorithm          string `json:"artifact_hash_algorithm"`
		ArtifactFeedSignerKeyID        string `json:"artifact_feed_signer_key_id"`
		ArtifactCandidateCatalogSHA256 string `json:"artifact_candidate_catalog_sha256"`
		// SPEC-022-R013: the pool-manifest source members are json-carried
		// too and recovered before the recompute; a catalog row has none.
		ExpectedModelHashSource            string `json:"expected_model_hash_source"`
		PoolModelID                        string `json:"pool_model_id"`
		PoolModelPromptRatePerMtok         int64  `json:"pool_model_prompt_rate_per_mtok"`
		PoolModelPromptCacheHitRatePerMtok int64  `json:"pool_model_prompt_cache_hit_rate_per_mtok"`
		PoolModelCompletionRatePerMtok     int64  `json:"pool_model_completion_rate_per_mtok"`
		PoolModelPricingBoundsSHA256       string `json:"pool_model_pricing_bounds_sha256"`
		PoolModelGlobalMultiplierPPM       int64  `json:"pool_model_global_multiplier_ppm"`
		PoolModelProviderShareBps          int64  `json:"pool_model_provider_share_bps"`
		PoolModelConfigSnapshotID          int64  `json:"pool_model_config_snapshot_id"`
		PoolMemberAccountID                string `json:"pool_member_account_id"`
	}
	if err := json.Unmarshal([]byte(routeSnapshotJSON), &recovered); err != nil {
		return RouteSnapshot{}, "", fmt.Errorf("settlement route snapshot identity metadata invalid: %w", err)
	}
	r.ProviderReportedModelHashAlgorithm = recovered.ProviderReported
	r.ExpectedCatalogModelHashAlgorithm = recovered.ExpectedCatalog
	r.ModelAdmissionCandidateID = recovered.ModelAdmissionCandidateID
	r.ModelAdmissionCoordinatorEventID = recovered.ModelAdmissionCoordinatorEventID
	r.ModelAdmissionServedModelRef = recovered.ModelAdmissionServedModelRef
	r.ModelAdmissionCatalogModelKey = recovered.ModelAdmissionCatalogModelKey
	r.ModelAdmissionDiscoveryDigestSHA256 = recovered.ModelAdmissionDiscoveryDigestSHA256
	r.ModelAdmissionEvaluationDigestSHA256 = recovered.ModelAdmissionEvaluationDigestSHA256
	r.PoolID = recovered.PoolID
	r.ManifestVersion = recovered.ManifestVersion
	r.ManifestCoreDigest = recovered.ManifestCoreDigest
	r.RuntimeSource = recovered.RuntimeSource
	r.PoolGeneration = recovered.PoolGeneration
	r.PoolOperatorAccountID = recovered.PoolOperatorAccountID
	r.ArtifactFeedSHA256 = recovered.ArtifactFeedSHA256
	r.ArtifactID = recovered.ArtifactID
	r.ArtifactHash = recovered.ArtifactHash
	r.ArtifactHashAlgorithm = recovered.ArtifactHashAlgorithm
	r.ArtifactFeedSignerKeyID = recovered.ArtifactFeedSignerKeyID
	r.ArtifactCandidateCatalogSHA256 = recovered.ArtifactCandidateCatalogSHA256
	r.ExpectedModelHashSource = recovered.ExpectedModelHashSource
	r.PoolModelID = recovered.PoolModelID
	r.PoolModelPromptRatePerMtok = recovered.PoolModelPromptRatePerMtok
	r.PoolModelPromptCacheHitRatePerMtok = recovered.PoolModelPromptCacheHitRatePerMtok
	r.PoolModelCompletionRatePerMtok = recovered.PoolModelCompletionRatePerMtok
	r.PoolModelPricingBoundsSHA256 = recovered.PoolModelPricingBoundsSHA256
	r.PoolModelGlobalMultiplierPPM = recovered.PoolModelGlobalMultiplierPPM
	r.PoolModelProviderShareBps = recovered.PoolModelProviderShareBps
	r.PoolModelConfigSnapshotID = recovered.PoolModelConfigSnapshotID
	r.PoolMemberAccountID = recovered.PoolMemberAccountID
	r.ComputeIntegrityCaptureRequired = computeIntegrityCaptureRequired == 1
	r.ComputeIntegritySamplingCovered = computeIntegritySamplingCovered == 1
	if computeIntegrityHardwareDigest.Valid {
		r.ComputeIntegrityHardwareDigest = computeIntegrityHardwareDigest.String
	}
	computed, _, err := r.Digest()
	if err != nil {
		return RouteSnapshot{}, "", err
	}
	if digest != computed {
		return RouteSnapshot{}, "", fmt.Errorf("settlement route snapshot digest mismatch")
	}
	return r, computed, nil
}

func loadSettlementAttemptOutputConn(ctx context.Context, conn *sql.Conn, id SettlementReceiptIdentity) (settlementAttemptEvidence, error) {
	var outputHash sql.NullString
	var usageJSON string
	var outputAvailable, outputHashKeyed, overlap int
	var attempt settlementAttemptEvidence
	err := conn.QueryRowContext(ctx, `
SELECT terminal_state, terminal_state_ts_unix_ms, output_available,
       output_prefix_start_byte, output_prefix_end_byte, output_hash, output_hash_keyed,
       usage_hash, usage_canonical_json, usage_source, overlapping_or_duplicate
FROM settlement_attempt_outputs
WHERE account_scope = ? AND request_id = ? AND attempt_n = ? AND provider_id = ?`,
		id.AccountScope, id.RequestID, id.AttemptN, id.ProviderID,
	).Scan(
		&attempt.TerminalState, &attempt.TerminalStateTSUnixMS, &outputAvailable,
		&attempt.OutputPrefixStartByte, &attempt.OutputPrefixEndByte, &outputHash, &outputHashKeyed,
		&attempt.UsageHash, &usageJSON, &attempt.UsageSource, &overlap,
	)
	if err != nil {
		if err == sql.ErrNoRows {
			return settlementAttemptEvidence{}, errSettlementAttemptOutputMissing
		}
		return settlementAttemptEvidence{}, err
	}
	var usage settlementUsageV04
	if err := json.Unmarshal([]byte(usageJSON), &usage); err != nil {
		return settlementAttemptEvidence{}, fmt.Errorf("decode settlement usage: %w", err)
	}
	attempt.OutputAvailable = outputAvailable == 1
	attempt.OutputHashKeyed = outputHashKeyed == 1
	if outputHash.Valid {
		attempt.OutputHash = outputHash.String
	}
	attempt.Usage = SettlementUsage{
		BillableInputTokens:  usage.BillableInputTokens,
		BillableOutputTokens: usage.BillableOutputTokens,
		DeliveredOutputBytes: usage.DeliveredOutputBytes,
		ObservedInputTokens:  usage.ObservedInputTokens,
		ObservedOutputTokens: usage.ObservedOutputTokens,
	}
	attempt.OverlappingOrDuplicate = overlap == 1
	return attempt, nil
}

func insertSettlementReceiptStateConn(ctx context.Context, conn *sql.Conn, state settlementReceiptPersisted) error {
	_, err := conn.ExecContext(ctx, `
INSERT INTO settlement_receipt_verdicts (
    account_scope_hash, request_id, attempt_n, provider_id, receipt_present,
    receipt_version, receipt_result, settlement_outcome, reason,
    idempotency_status, closed, terminal_state, terminal_state_ts_unix_ms,
    pending_deadline_unix_ms, received_at_unix_ms, route_snapshot_digest,
	    route_snapshot_policy_version, route_snapshot_mode, paid_entrypoint,
	    spec008_hash_status, provider_reported_model_hash, provider_receipt_key_fingerprint,
	    catalog_id, catalog_body_digest,
	    expected_catalog_model_hash, model_id, model_hash, receipt_profile,
	    buyer_debit_outcome, provider_settlement_outcome,
	    payout_exclusion_outcome, prompt_hash,
	    output_hash, usage_digest, receipt_tuple_canonical_sha256, checks_json,
	    verifier_diagnostics_json, facts_json, created_at_utc
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		redactedAccountScopeHash(state.AccountScope), state.RequestID, state.AttemptN, state.ProviderID, boolInt(state.ReceiptPresent),
		nullString(state.ReceiptVersion), state.ReceiptResult, state.SettlementOutcome, state.Reason,
		state.IdempotencyStatus, boolInt(state.Closed), state.TerminalState, state.TerminalStateTSUnixMS,
		state.PendingDeadlineUnixMS, state.ReceivedAtUnixMS, state.RouteSnapshotDigest,
		state.RouteSnapshotPolicyVersion, state.RouteSnapshotMode, state.PaidEntrypoint,
		state.Spec008HashStatus, state.ProviderReportedModelHash,
		state.ProviderReceiptKeyFingerprint, state.CatalogID, state.CatalogBodyDigest,
		state.ExpectedCatalogModelHash, state.ModelID, nullString(state.ModelHash),
		state.ReceiptProfile, state.BuyerDebitOutcome, state.ProviderSettlementOutcome,
		state.PayoutExclusionOutcome, state.PromptHash,
		nullString(state.OutputHash), nullString(state.UsageDigest), nullString(state.ReceiptTupleCanonicalSHA256), state.checksJSON,
		state.diagnosticsJSON, state.factsJSON, time.Now().UTC().Format(time.RFC3339Nano),
	)
	return err
}

func updateSettlementReceiptStateConn(ctx context.Context, conn *sql.Conn, state settlementReceiptPersisted) error {
	_, err := conn.ExecContext(ctx, `
UPDATE settlement_receipt_verdicts
   SET receipt_present = ?,
       receipt_version = ?,
       receipt_result = ?,
       settlement_outcome = ?,
       reason = ?,
       idempotency_status = ?,
       closed = ?,
       terminal_state = ?,
       terminal_state_ts_unix_ms = ?,
       pending_deadline_unix_ms = ?,
       received_at_unix_ms = ?,
	       route_snapshot_digest = ?,
	       route_snapshot_policy_version = ?,
	       route_snapshot_mode = ?,
	       paid_entrypoint = ?,
	       spec008_hash_status = ?,
	       provider_reported_model_hash = ?,
	       provider_receipt_key_fingerprint = ?,
	       catalog_id = ?,
	       catalog_body_digest = ?,
	       expected_catalog_model_hash = ?,
	       model_id = ?,
	       model_hash = ?,
	       receipt_profile = ?,
	       buyer_debit_outcome = ?,
	       provider_settlement_outcome = ?,
	       payout_exclusion_outcome = ?,
	       prompt_hash = ?,
       output_hash = ?,
       usage_digest = ?,
       receipt_tuple_canonical_sha256 = ?,
       checks_json = ?,
       verifier_diagnostics_json = ?,
       facts_json = ?,
       updated_at_utc = ?
 WHERE account_scope_hash = ? AND request_id = ? AND attempt_n = ? AND provider_id = ? AND closed = 0`,
		boolInt(state.ReceiptPresent), nullString(state.ReceiptVersion), state.ReceiptResult,
		state.SettlementOutcome, state.Reason, state.IdempotencyStatus, boolInt(state.Closed),
		state.TerminalState, state.TerminalStateTSUnixMS, state.PendingDeadlineUnixMS,
		state.ReceivedAtUnixMS, state.RouteSnapshotDigest, state.RouteSnapshotPolicyVersion,
		state.RouteSnapshotMode, state.PaidEntrypoint, state.Spec008HashStatus,
		state.ProviderReportedModelHash, state.ProviderReceiptKeyFingerprint, state.CatalogID,
		state.CatalogBodyDigest, state.ExpectedCatalogModelHash, state.ModelID,
		nullString(state.ModelHash), state.ReceiptProfile, state.BuyerDebitOutcome,
		state.ProviderSettlementOutcome, state.PayoutExclusionOutcome,
		state.PromptHash, nullString(state.OutputHash),
		nullString(state.UsageDigest), nullString(state.ReceiptTupleCanonicalSHA256),
		state.checksJSON, state.diagnosticsJSON, state.factsJSON,
		time.Now().UTC().Format(time.RFC3339Nano),
		redactedAccountScopeHash(state.AccountScope), state.RequestID, state.AttemptN, state.ProviderID,
	)
	return err
}

func loadSettlementReceiptStateConn(ctx context.Context, conn *sql.Conn, id SettlementReceiptIdentity) (SettlementReceiptState, bool, error) {
	var state SettlementReceiptState
	var receiptPresent, closed int
	var receiptVersion, modelHash, outputHash, usageDigest, tupleDigest sql.NullString
	var checksJSON string
	err := conn.QueryRowContext(ctx, `
SELECT receipt_present, receipt_version, receipt_result, settlement_outcome,
       reason, idempotency_status, closed, terminal_state,
       terminal_state_ts_unix_ms, pending_deadline_unix_ms,
       received_at_unix_ms, route_snapshot_digest,
	       route_snapshot_policy_version, route_snapshot_mode, paid_entrypoint,
	       spec008_hash_status, provider_reported_model_hash, provider_receipt_key_fingerprint,
	       catalog_id, catalog_body_digest,
	       expected_catalog_model_hash, model_id, model_hash, receipt_profile,
	       buyer_debit_outcome, provider_settlement_outcome,
	       payout_exclusion_outcome, prompt_hash,
	       output_hash, usage_digest, receipt_tuple_canonical_sha256, checks_json
FROM settlement_receipt_verdicts
WHERE account_scope_hash = ? AND request_id = ? AND attempt_n = ? AND provider_id = ?`,
		redactedAccountScopeHash(id.AccountScope), id.RequestID, id.AttemptN, id.ProviderID,
	).Scan(
		&receiptPresent, &receiptVersion, &state.ReceiptResult, &state.SettlementOutcome,
		&state.Reason, &state.IdempotencyStatus, &closed, &state.TerminalState,
		&state.TerminalStateTSUnixMS, &state.PendingDeadlineUnixMS,
		&state.ReceivedAtUnixMS, &state.RouteSnapshotDigest,
		&state.RouteSnapshotPolicyVersion, &state.RouteSnapshotMode,
		&state.PaidEntrypoint, &state.Spec008HashStatus, &state.ProviderReportedModelHash,
		&state.ProviderReceiptKeyFingerprint, &state.CatalogID, &state.CatalogBodyDigest,
		&state.ExpectedCatalogModelHash, &state.ModelID, &modelHash,
		&state.ReceiptProfile, &state.BuyerDebitOutcome, &state.ProviderSettlementOutcome,
		&state.PayoutExclusionOutcome, &state.PromptHash,
		&outputHash, &usageDigest, &tupleDigest, &checksJSON,
	)
	if err != nil {
		if err == sql.ErrNoRows {
			return SettlementReceiptState{}, false, nil
		}
		return SettlementReceiptState{}, false, err
	}
	state.SettlementReceiptIdentity = id
	state.ReceiptPresent = receiptPresent == 1
	state.Closed = closed == 1
	state.ReceiptVersion = receiptVersion.String
	state.ModelHash = modelHash.String
	state.OutputHash = outputHash.String
	state.UsageDigest = usageDigest.String
	state.ReceiptTupleCanonicalSHA256 = tupleDigest.String
	if err := json.Unmarshal([]byte(checksJSON), &state.Checks); err != nil {
		return SettlementReceiptState{}, false, fmt.Errorf("decode settlement receipt checks: %w", err)
	}
	return state, true, nil
}

func settlementReceiptVerdictIDConn(ctx context.Context, conn *sql.Conn, id SettlementReceiptIdentity) (int64, error) {
	var verdictID int64
	if err := conn.QueryRowContext(ctx, `
SELECT id
FROM settlement_receipt_verdicts
WHERE account_scope_hash = ? AND request_id = ? AND attempt_n = ? AND provider_id = ?`,
		redactedAccountScopeHash(id.AccountScope), id.RequestID, id.AttemptN, id.ProviderID,
	).Scan(&verdictID); err != nil {
		return 0, err
	}
	return verdictID, nil
}

func enqueueSettlementReceiptAuditOutboxConn(ctx context.Context, conn *sql.Conn, verdictID int64, eventType string, state SettlementReceiptState, attemptedReceivedAtUnixMS int64) (int64, error) {
	if attemptedReceivedAtUnixMS == 0 {
		attemptedReceivedAtUnixMS = state.ReceivedAtUnixMS
	}
	checksJSON, err := json.Marshal(state.Checks)
	if err != nil {
		return 0, err
	}
	result, err := conn.ExecContext(ctx, `
INSERT INTO settlement_receipt_audit_outbox (
    settlement_receipt_verdict_id, event_type, account_scope_hash,
    request_id, attempt_n, provider_id, attempted_received_at_unix_ms,
    idempotency_status, receipt_present, receipt_version, receipt_result,
    settlement_outcome, reason, closed, terminal_state,
    terminal_state_ts_unix_ms, pending_deadline_unix_ms, received_at_unix_ms,
    route_snapshot_digest, route_snapshot_policy_version, route_snapshot_mode,
    paid_entrypoint, provider_session_id, provider_generation_id,
    spec008_hash_status, provider_reported_model_hash, provider_receipt_key_fingerprint,
    catalog_id, catalog_body_digest, expected_catalog_model_hash,
    model_id, model_hash, receipt_profile, buyer_debit_outcome,
    provider_settlement_outcome, payout_exclusion_outcome, prompt_hash, output_hash,
    usage_digest, receipt_tuple_canonical_sha256, checks_json, created_at_utc
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		verdictID, eventType, redactedAccountScopeHash(state.AccountScope),
		state.RequestID, state.AttemptN, state.ProviderID, attemptedReceivedAtUnixMS,
		state.IdempotencyStatus, boolInt(state.ReceiptPresent), nullString(state.ReceiptVersion),
		state.ReceiptResult, state.SettlementOutcome, state.Reason, boolInt(state.Closed),
		state.TerminalState, state.TerminalStateTSUnixMS, state.PendingDeadlineUnixMS,
		state.ReceivedAtUnixMS, state.RouteSnapshotDigest, state.RouteSnapshotPolicyVersion,
		state.RouteSnapshotMode, state.PaidEntrypoint, nullString(state.ProviderSessionID),
		nullString(state.ProviderGenerationID), state.Spec008HashStatus,
		state.ProviderReportedModelHash, state.ProviderReceiptKeyFingerprint,
		state.CatalogID, state.CatalogBodyDigest, state.ExpectedCatalogModelHash,
		state.ModelID, state.ModelHash, state.ReceiptProfile, state.BuyerDebitOutcome,
		state.ProviderSettlementOutcome, state.PayoutExclusionOutcome, state.PromptHash,
		nullString(state.OutputHash), nullString(state.UsageDigest),
		nullString(state.ReceiptTupleCanonicalSHA256), string(checksJSON),
		time.Now().UTC().Format(time.RFC3339Nano),
	)
	if err != nil {
		return 0, err
	}
	return result.LastInsertId()
}

// SettlementReceiptAuditSink is the external audit writer used by the
// settlement receipt audit outbox. The money DB stores compact outbox rows;
// the sink owns the fat audit payload destination.
type SettlementReceiptAuditSink interface {
	InsertSettlementReceiptOutbox(context.Context, time.Time, string, string, string, int64) (bool, error)
}

type settlementReceiptAuditOutboxConflict interface {
	SettlementReceiptAuditOutboxConflict() bool
}

// SettlementReceiptAuditOutboxStats is the low-cardinality health surface for
// the compact money-DB audit outbox.
type SettlementReceiptAuditOutboxStats struct {
	PendingRows             int64
	PoisonedRows            int64
	RetainedPoisonedRows    int64
	OldestPendingCreatedAt  time.Time
	HasOldestPendingCreated bool
}

type SettlementReceiptAuditOutboxDrainResult struct {
	DrainedRows  int
	PoisonedRows int
}

func (r SettlementReceiptAuditOutboxDrainResult) ProgressedRows() int {
	return r.DrainedRows + r.PoisonedRows
}

func insertSettlementReceiptVerdictAuditConn(ctx context.Context, conn *sql.Conn, state SettlementReceiptState, attemptedReceivedAtUnixMS int64) error {
	verdictID, err := settlementReceiptVerdictIDConn(ctx, conn, state.SettlementReceiptIdentity)
	if err != nil {
		return err
	}
	_, err = enqueueSettlementReceiptAuditOutboxConn(ctx, conn, verdictID, settlementReceiptEventVerdict, state, attemptedReceivedAtUnixMS)
	return err
}

// DrainSettlementReceiptAuditOutbox drains pending settlement receipt audit
// events after the hot receipt transaction commits. It is safe to call at
// startup or from a background loop.
func (s *Store) DrainSettlementReceiptAuditOutbox(ctx context.Context, sink SettlementReceiptAuditSink, limit int) (SettlementReceiptAuditOutboxDrainResult, error) {
	if sink == nil {
		return SettlementReceiptAuditOutboxDrainResult{}, fmt.Errorf("settlement receipt audit sink is required")
	}
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.reader().QueryContext(ctx, `
SELECT id
FROM settlement_receipt_audit_outbox
WHERE drained_at_utc IS NULL
  AND poisoned_at_utc IS NULL
ORDER BY id
	LIMIT ?`, limit)
	if err != nil {
		return SettlementReceiptAuditOutboxDrainResult{}, err
	}
	ids := []int64{}
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id); err != nil {
			_ = rows.Close()
			return SettlementReceiptAuditOutboxDrainResult{}, err
		}
		ids = append(ids, id)
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return SettlementReceiptAuditOutboxDrainResult{}, err
	}
	if err := rows.Close(); err != nil {
		return SettlementReceiptAuditOutboxDrainResult{}, err
	}
	return s.drainSettlementReceiptAuditOutboxIDs(ctx, sink, ids)
}

func (s *Store) SettlementReceiptAuditOutboxStats(ctx context.Context) (SettlementReceiptAuditOutboxStats, error) {
	var stats SettlementReceiptAuditOutboxStats
	reader := s.reader()
	err := reader.QueryRowContext(ctx, `
SELECT COUNT(*)
FROM settlement_receipt_audit_outbox
WHERE drained_at_utc IS NULL
  AND poisoned_at_utc IS NULL`).Scan(&stats.PendingRows)
	if err != nil {
		return stats, err
	}
	var oldest sql.NullString
	if err := reader.QueryRowContext(ctx, `
SELECT created_at_utc
FROM settlement_receipt_audit_outbox INDEXED BY idx_srao_pending_created
WHERE drained_at_utc IS NULL
  AND poisoned_at_utc IS NULL
ORDER BY julianday(created_at_utc), id
LIMIT 1`).Scan(&oldest); err != nil && err != sql.ErrNoRows {
		return stats, err
	}
	if err := reader.QueryRowContext(ctx, `
SELECT COUNT(*)
FROM settlement_receipt_audit_outbox
WHERE poisoned_at_utc IS NOT NULL
  AND poison_acknowledged_at_utc IS NULL`).Scan(&stats.PoisonedRows); err != nil {
		return stats, err
	}
	if err := reader.QueryRowContext(ctx, `
SELECT COUNT(*)
FROM settlement_receipt_audit_outbox
WHERE poisoned_at_utc IS NOT NULL`).Scan(&stats.RetainedPoisonedRows); err != nil {
		return stats, err
	}
	if oldest.Valid && oldest.String != "" {
		createdAt, err := time.Parse(time.RFC3339Nano, oldest.String)
		if err != nil {
			return stats, fmt.Errorf("parse settlement receipt audit outbox oldest pending created_at_utc: %w", err)
		}
		stats.OldestPendingCreatedAt = createdAt
		stats.HasOldestPendingCreated = true
	}
	return stats, nil
}

func (s *Store) drainSettlementReceiptAuditOutboxIDs(ctx context.Context, sink SettlementReceiptAuditSink, ids []int64) (SettlementReceiptAuditOutboxDrainResult, error) {
	var result SettlementReceiptAuditOutboxDrainResult
	var firstErr error
	for _, id := range ids {
		outcome, err := s.drainSettlementReceiptAuditOutboxID(ctx, sink, id)
		switch outcome {
		case settlementReceiptAuditOutboxDrainOutcomeDrained:
			result.DrainedRows++
		case settlementReceiptAuditOutboxDrainOutcomePoisoned:
			result.PoisonedRows++
		}
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
	}
	return result, firstErr
}

// PruneSettlementReceiptAuditOutbox deletes up to limit rows that were
// drained into the audit database before cutoff (SPEC-022 R-15.10). A
// poisoned or undelivered row is never deleted.
func (s *Store) PruneSettlementReceiptAuditOutbox(ctx context.Context, cutoff time.Time, limit int) (int64, error) {
	if limit <= 0 {
		limit = 500
	}
	res, err := s.db.ExecContext(ctx, `
DELETE FROM settlement_receipt_audit_outbox
 WHERE id IN (
       SELECT id
         FROM settlement_receipt_audit_outbox INDEXED BY idx_srao_drained_retention
        WHERE drained_at_utc IS NOT NULL
          AND poisoned_at_utc IS NULL
          AND julianday(drained_at_utc) < julianday(?)
     ORDER BY julianday(drained_at_utc), id
        LIMIT ?
 )`,
		cutoff.UTC().Format(time.RFC3339Nano), limit)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

type settlementReceiptAuditOutboxDrainOutcome string

const (
	settlementReceiptAuditOutboxDrainOutcomeNone     settlementReceiptAuditOutboxDrainOutcome = ""
	settlementReceiptAuditOutboxDrainOutcomeDrained  settlementReceiptAuditOutboxDrainOutcome = "drained"
	settlementReceiptAuditOutboxDrainOutcomePoisoned settlementReceiptAuditOutboxDrainOutcome = "poisoned"
)

func (s *Store) drainSettlementReceiptAuditOutboxID(ctx context.Context, sink SettlementReceiptAuditSink, outboxID int64) (settlementReceiptAuditOutboxDrainOutcome, error) {
	eventType, accountScopeHash, state, attemptedReceivedAtUnixMS, eventTime, found, err := s.loadSettlementReceiptAuditOutbox(ctx, outboxID)
	if err != nil || !found {
		return settlementReceiptAuditOutboxDrainOutcomeNone, err
	}
	verdict := eventType == settlementReceiptEventVerdict
	var checks *SettlementVerificationChecks
	if verdict {
		checks = &state.Checks
	}
	payload, err := settlementReceiptAuditPayloadForAccountHash(accountScopeHash, state, checks, verdict, attemptedReceivedAtUnixMS, outboxID)
	if err != nil {
		return settlementReceiptAuditOutboxDrainOutcomeNone, err
	}
	if _, err := sink.InsertSettlementReceiptOutbox(ctx, eventTime, eventType, state.ProviderID, payload, outboxID); err != nil {
		if settlementReceiptAuditConflict(err) {
			poisoned, markErr := s.markSettlementReceiptAuditOutboxPoisoned(ctx, outboxID, err)
			if markErr != nil {
				return settlementReceiptAuditOutboxDrainOutcomeNone, fmt.Errorf("%w; mark poison outbox: %v", err, markErr)
			}
			if poisoned {
				return settlementReceiptAuditOutboxDrainOutcomePoisoned, err
			}
			return settlementReceiptAuditOutboxDrainOutcomeNone, err
		}
		return settlementReceiptAuditOutboxDrainOutcomeNone, err
	}
	drained, err := s.markSettlementReceiptAuditOutboxDrained(ctx, outboxID)
	if drained {
		return settlementReceiptAuditOutboxDrainOutcomeDrained, err
	}
	return settlementReceiptAuditOutboxDrainOutcomeNone, err
}

func settlementReceiptAuditConflict(err error) bool {
	var marker settlementReceiptAuditOutboxConflict
	return errors.As(err, &marker) && marker.SettlementReceiptAuditOutboxConflict()
}

func (s *Store) markSettlementReceiptAuditOutboxPoisoned(ctx context.Context, outboxID int64, cause error) (bool, error) {
	reason := "audit_sink_conflict"
	if cause != nil {
		reason = cause.Error()
	}
	if len(reason) > 512 {
		reason = reason[:512]
	}
	poisoned := false
	err := sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `
UPDATE settlement_receipt_audit_outbox
   SET poisoned_at_utc = ?,
       poison_reason = ?
 WHERE id = ?
   AND drained_at_utc IS NULL
   AND poisoned_at_utc IS NULL`,
			time.Now().UTC().Format(time.RFC3339Nano), reason, outboxID)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return err
		}
		poisoned = n > 0
		return nil
	})
	return poisoned, err
}

func (s *Store) loadSettlementReceiptAuditOutbox(ctx context.Context, outboxID int64) (string, string, SettlementReceiptState, int64, time.Time, bool, error) {
	var eventType, accountScopeHash string
	var state SettlementReceiptState
	var attemptedReceivedAtUnixMS int64
	var eventTime time.Time
	conn, err := s.reader().Conn(ctx)
	if err != nil {
		return eventType, accountScopeHash, state, attemptedReceivedAtUnixMS, eventTime, false, err
	}
	defer conn.Close()
	eventType, accountScopeHash, state, attemptedReceivedAtUnixMS, eventTime, found, err := loadSettlementReceiptAuditOutboxConn(ctx, conn, outboxID)
	return eventType, accountScopeHash, state, attemptedReceivedAtUnixMS, eventTime, found, err
}

func (s *Store) markSettlementReceiptAuditOutboxDrained(ctx context.Context, outboxID int64) (bool, error) {
	drained := false
	err := sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `
UPDATE settlement_receipt_audit_outbox
   SET drained_at_utc = ?
 WHERE id = ?
   AND drained_at_utc IS NULL
   AND poisoned_at_utc IS NULL`,
			time.Now().UTC().Format(time.RFC3339Nano), outboxID)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return err
		}
		drained = n > 0
		return nil
	})
	return drained, err
}

func loadSettlementReceiptAuditOutboxConn(ctx context.Context, conn *sql.Conn, outboxID int64) (string, string, SettlementReceiptState, int64, time.Time, bool, error) {
	var state SettlementReceiptState
	var eventType, accountScopeHash, checksJSON, createdAtUTC string
	var attemptedReceivedAtUnixMS int64
	var receiptPresent, closed int
	var receiptVersion, outputHash, usageDigest, tupleDigest, providerSession, providerGeneration sql.NullString
	err := conn.QueryRowContext(ctx, `
SELECT event_type, account_scope_hash, attempted_received_at_unix_ms,
       request_id, attempt_n, provider_id, idempotency_status,
       receipt_present, receipt_version, receipt_result, settlement_outcome,
       reason, closed, terminal_state, terminal_state_ts_unix_ms,
       pending_deadline_unix_ms, received_at_unix_ms, route_snapshot_digest,
       route_snapshot_policy_version, route_snapshot_mode, paid_entrypoint,
       provider_session_id, provider_generation_id, spec008_hash_status,
       provider_reported_model_hash, provider_receipt_key_fingerprint,
       catalog_id, catalog_body_digest, expected_catalog_model_hash,
       model_id, model_hash, receipt_profile, buyer_debit_outcome,
       provider_settlement_outcome, payout_exclusion_outcome, prompt_hash,
       output_hash, usage_digest, receipt_tuple_canonical_sha256, checks_json,
       created_at_utc
  FROM settlement_receipt_audit_outbox o
 WHERE o.id = ?
   AND o.drained_at_utc IS NULL
   AND o.poisoned_at_utc IS NULL`, outboxID).Scan(
		&eventType, &accountScopeHash, &attemptedReceivedAtUnixMS,
		&state.RequestID, &state.AttemptN, &state.ProviderID, &state.IdempotencyStatus,
		&receiptPresent,
		&receiptVersion, &state.ReceiptResult, &state.SettlementOutcome,
		&state.Reason, &closed, &state.TerminalState,
		&state.TerminalStateTSUnixMS, &state.PendingDeadlineUnixMS,
		&state.ReceivedAtUnixMS, &state.RouteSnapshotDigest,
		&state.RouteSnapshotPolicyVersion, &state.RouteSnapshotMode,
		&state.PaidEntrypoint, &providerSession, &providerGeneration,
		&state.Spec008HashStatus,
		&state.ProviderReportedModelHash, &state.ProviderReceiptKeyFingerprint,
		&state.CatalogID, &state.CatalogBodyDigest,
		&state.ExpectedCatalogModelHash, &state.ModelID, &state.ModelHash,
		&state.ReceiptProfile, &state.BuyerDebitOutcome,
		&state.ProviderSettlementOutcome, &state.PayoutExclusionOutcome,
		&state.PromptHash, &outputHash, &usageDigest,
		&tupleDigest, &checksJSON, &createdAtUTC,
	)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return "", "", SettlementReceiptState{}, 0, time.Time{}, false, nil
		}
		return "", "", SettlementReceiptState{}, 0, time.Time{}, false, err
	}
	eventTime, err := time.Parse(time.RFC3339Nano, createdAtUTC)
	if err != nil {
		return "", "", SettlementReceiptState{}, 0, time.Time{}, false, fmt.Errorf("parse settlement receipt audit outbox created_at_utc: %w", err)
	}
	state.ReceiptPresent = receiptPresent == 1
	state.Closed = closed == 1
	state.ReceiptVersion = receiptVersion.String
	state.OutputHash = outputHash.String
	state.UsageDigest = usageDigest.String
	state.ReceiptTupleCanonicalSHA256 = tupleDigest.String
	if providerSession.Valid {
		state.ProviderSessionID = providerSession.String
	}
	if providerGeneration.Valid {
		state.ProviderGenerationID = providerGeneration.String
	}
	if err := json.Unmarshal([]byte(checksJSON), &state.Checks); err != nil {
		return "", "", SettlementReceiptState{}, 0, time.Time{}, false, fmt.Errorf("decode settlement receipt checks: %w", err)
	}
	return eventType, accountScopeHash, state, attemptedReceivedAtUnixMS, eventTime, true, nil
}

// settlementReceiptAuditPayloadForAccountHash builds the audit-database
// payload of one outbox event (SPEC-022 R-11.1, SPEC-015 §11). An ingested
// event names the attempt and the receipt; the verdict event of the same
// attempt carries every R-11.1 field. Fields that repeat another field, or
// that the attempt identity already gives, are not written, and verifier
// diagnostics are redacted to the names of the unmet checks.
func settlementReceiptAuditPayloadForAccountHash(accountScopeHash string, state SettlementReceiptState, checks *SettlementVerificationChecks, verdict bool, attemptedReceivedAtUnixMS int64, outboxID int64) (string, error) {
	payload := map[string]any{
		"account_scope_hash":               accountScopeHash,
		"request_id":                       state.RequestID,
		"attempt_n":                        state.AttemptN,
		"provider_id":                      state.ProviderID,
		"receipt_version":                  state.ReceiptVersion,
		"receipt_profile":                  state.ReceiptProfile,
		"route_snapshot_digest":            state.RouteSnapshotDigest,
		"provider_receipt_key_fingerprint": state.ProviderReceiptKeyFingerprint,
		"received_at_unix_ms":              state.ReceivedAtUnixMS,
	}
	if outboxID > 0 {
		payload["settlement_receipt_audit_outbox_id"] = outboxID
	}
	if verdict {
		if attemptedReceivedAtUnixMS == 0 {
			attemptedReceivedAtUnixMS = state.ReceivedAtUnixMS
		}
		payload["terminal_state"] = state.TerminalState
		payload["route_snapshot_policy_version"] = state.RouteSnapshotPolicyVersion
		payload["route_snapshot_mode"] = state.RouteSnapshotMode
		payload["paid_entrypoint"] = state.PaidEntrypoint
		payload["spec008_hash_status"] = state.Spec008HashStatus
		payload["catalog_id"] = state.CatalogID
		payload["catalog_body_digest"] = state.CatalogBodyDigest
		payload["model_id"] = state.ModelID
		payload["provider_reported_model_hash"] = state.ProviderReportedModelHash
		payload["model_hash"] = state.ModelHash
		payload["expected_catalog_model_hash"] = state.ExpectedCatalogModelHash
		payload["prompt_hash"] = state.PromptHash
		payload["output_hash"] = state.OutputHash
		payload["usage_digest"] = state.UsageDigest
		if state.ProviderSessionID != "" {
			payload["provider_session_id"] = state.ProviderSessionID
		}
		if state.ProviderGenerationID != "" {
			payload["provider_generation_id"] = state.ProviderGenerationID
		}
		payload["receipt_result"] = state.ReceiptResult
		payload["settlement_outcome"] = state.SettlementOutcome
		payload["reason"] = state.Reason
		payload["deadline_unix_ms"] = state.PendingDeadlineUnixMS
		payload["idempotency_status"] = state.IdempotencyStatus
		payload["attempted_received_at_unix_ms"] = attemptedReceivedAtUnixMS
		payload["buyer_debit_outcome"] = state.BuyerDebitOutcome
		payload["provider_settlement_outcome"] = state.ProviderSettlementOutcome
		payload["payout_exclusion_outcome"] = state.PayoutExclusionOutcome
		if checks != nil {
			if unmet := unmetSettlementChecks(*checks); len(unmet) > 0 {
				payload["unmet_checks"] = unmet
			}
			if checks.ComputeIntegrityReason != "" {
				payload["compute_integrity_reason"] = checks.ComputeIntegrityReason
			}
		}
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}

// unmetSettlementChecks names the verifier checks that did not pass, in a
// fixed order: the audit form of the verifier diagnostics. The full checks
// stay in the verdict row and its R-15 archive.
func unmetSettlementChecks(c SettlementVerificationChecks) []string {
	all := []struct {
		name string
		ok   bool
	}{
		{"signature_verified", c.SignatureVerified},
		{"route_snapshot_matched", c.RouteSnapshotMatched},
		{"prompt_hash_matched", c.PromptHashMatched},
		{"output_hash_matched", c.OutputHashMatched},
		{"usage_matched", c.UsageMatched},
		{"usage_cross_checked", c.UsageCrossChecked},
		{"no_overlap", c.NoOverlap},
		{"terminal_state_matched", c.TerminalStateMatched},
		{"timestamp_window_valid", c.TimestampWindowValid},
		{"compute_integrity_gate", c.ComputeIntegrityGate},
		{"compute_integrity_payable", c.ComputeIntegrityPayable},
	}
	var out []string
	for _, check := range all {
		if !check.ok {
			out = append(out, check.name)
		}
	}
	return out
}

func hydrateSettlementReceiptRouteAuditFieldsConn(ctx context.Context, conn *sql.Conn, state *SettlementReceiptState) error {
	var providerSession, providerGeneration sql.NullString
	err := conn.QueryRowContext(ctx, `
SELECT provider_session_id, provider_generation_id
FROM settlement_route_snapshots
WHERE account_scope = ? AND request_id = ? AND attempt_n = ? AND provider_id = ?`,
		state.AccountScope, state.RequestID, state.AttemptN, state.ProviderID,
	).Scan(&providerSession, &providerGeneration)
	if err != nil {
		return err
	}
	if providerSession.Valid {
		state.ProviderSessionID = providerSession.String
	}
	if providerGeneration.Valid {
		state.ProviderGenerationID = providerGeneration.String
	}
	return nil
}

func derefString(value *string) string {
	if value == nil {
		return ""
	}
	return *value
}

func redactedAccountScopeHash(accountScope string) string {
	return SettlementAccountScopeHash(accountScope)
}

// poolModelRateEntryFromRouteJSON is the trusted SPEC-005-R015 price a
// pool_manifest route snapshot recorded. Any other or unreadable snapshot
// yields a negative sentinel rate that can never match a ledger row, so the
// caller's rate-contract check fails closed.
func poolModelRateEntryFromRouteJSON(raw string) RateCardEntry {
	var route RouteSnapshot
	if err := json.Unmarshal([]byte(raw), &route); err == nil {
		if entry, ok := route.PoolModelRateEntry(); ok {
			return entry
		}
	}
	return RateCardEntry{PromptCreditsPerMtok: -1, CompletionCreditsPerMtok: -1}
}
