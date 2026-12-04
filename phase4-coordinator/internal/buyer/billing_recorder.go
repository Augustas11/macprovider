package buyer

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	"github.com/augstar/macprovider-coordinator/internal/sourceevidence"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
)

const settlementRouteSnapshotMirrorTimeout = 25 * time.Millisecond

// settlementOutputWriteContextForTest, when set, replaces the detached
// context used for the post-credit settlement-output write. attempt is 1
// for the first try and 2 for the deadline retry. Production leaves it nil.
var settlementOutputWriteContextForTest func(attempt int, ctx context.Context) context.Context

// settlementRouteSnapshotMirrorContextForTest, when set, replaces the
// detached context used for the pre-output route-snapshot mirror.
var settlementRouteSnapshotMirrorContextForTest func(ctx context.Context) context.Context

// hotPathWriteContextForTest replaces the context for a provider-credit
// write. attempt is 1 for the first try and 2 for the deadline retry.
var hotPathWriteContextForTest func(attempt int, ctx context.Context) context.Context

// settlementOutputWriteErrForTest, when set, fails the settlement-output
// write after the credit is stored. A non-deadline error still fails the buyer.
var settlementOutputWriteErrForTest error

// settlementRouteSnapshotMirrorErrForTest, when set, fails the route-snapshot
// mirror attempt before the settlement output is inserted.
var settlementRouteSnapshotMirrorErrForTest error

// markSettlementOutputMissingErrForTest, when set, makes the missing-output
// mark fail after its write.
var markSettlementOutputMissingErrForTest error

// quarantineUndeliveredErrForTest, when set, makes every quarantine attempt
// after a delivered attempt's evidence failure fail.
var quarantineUndeliveredErrForTest error

// billingRecorder is the typed extraction of the previously-inline
// logRowWithBilling closure from handleChatCompletions. M3-10
// (2026-06-10 repo audit, ARCH-6) hoisted the closure into
// this struct so the per-request orchestration of request_log +
// billing-ledger writes is no longer hidden inside a handler closure.
//
// Lifecycle: exactly one billingRecorder per handleChatCompletions
// invocation, constructed up front and passed by pointer through the
// three transport sequence helpers (forwardStreamSequence,
// forwardWSNonStreamSequence, forwardHTTPSequence). Single-goroutine
// per request — the recorder is NOT shared across requests, so its
// mutable fields (attemptN, model, stream, requestID) are unguarded
// by design, matching the pre-refactor closure's capture semantics.
//
// Byte-identical preservation: every field written, every operation
// order, every NULL-vs-zero treatment matches the pre-refactor
// closure. The only structural change is that captured outer-scope
// variables become struct fields, and the closure body becomes the
// recordRow method. The hot-path-then-fallback flow inside
// WriteHotPath / WriteRequestLogWithIdentity is unchanged.
//
// Mutation contract:
//   - attemptN auto-increments on every provider-bound recordRow call
//     (providerAssignedID != ""), regardless of write outcome — the
//     deferred increment fires even when the hot-path or fallback
//     write errors. Matches the pre-refactor `defer billingAttemptN++`
//     semantics: the counter tracks provider-bound record attempts,
//     not successful row writes.
//   - model / stream / requestID are setters called from
//     handleChatCompletions as the request parses (the closure read
//     these by-reference from outer scope; the recorder updates the
//     field on Set). All sets land BEFORE the first provider-bound
//     recordRow call, preserving the pre-refactor value-at-fire-time
//     contract.
type billingRecorder struct {
	server        *Server
	state         *forwardState
	req           *http.Request
	startedAt     time.Time
	ownerSelfTest bool

	// Late-bound per-request fields. Set as the request parses, before
	// any provider-bound recordRow call. Pre-refactor these were
	// captured outer-scope variables (requestLogModel, requestLogStream,
	// originalRequestID).
	model     string
	stream    bool
	requestID string
	// externalRequestID is the inbound X-Request-ID per SPEC-002 §11 /
	// v1.4.2 R-2 — preserved into request_log.external_request_id so
	// out-of-process auditors can join gateway usage_events with
	// coordinator request_log by a stable shared id. Empty when the
	// inbound request carried no X-Request-ID.
	externalRequestID string
	// accountID is the gateway-forwarded X-MacProvider-Account (SPEC-002
	// v1.5.0, SPEC-006 v0.9.1, issue #211). Preserved into
	// request_log.account_id so reconciliation can use the composite
	// (account_id, external_request_id) key instead of
	// external_request_id alone — the latter is ambiguous on
	// cross-account X-Request-ID collisions after #196. Empty when the
	// inbound request carried no header (direct legacy buyer, demo
	// without gateway, pre-v0.9.1 gateway).
	accountID               string
	authenticatedAccount    requestlog.AuthenticatedAccount
	hasAuthenticatedAccount bool
	// settlementTrailersNegotiated: the gateway advertised non-streaming
	// trailer finality (settlement_trailers.go). Without it non-streaming
	// keeps the pre-#1690 record-before-write order and header finality.
	settlementTrailersNegotiated bool
	// settlementFinalityMACActive: this response declared MAC'd finality
	// trailers, so every finality tuple set on it is signed.
	settlementFinalityMACActive bool
	// lastProviderAttemptN / lastProviderID name the ledger attempt of the
	// last provider-bound recordRow, so a post-delivery evidence failure can
	// quarantine that credit (settlement_trailers.go).
	lastProviderAttemptN   int
	lastProviderID         string
	hasLastProviderAttempt bool
	promptTokenUpperBound  *int64

	// attemptN is the running per-provider-attempt counter. Pre-refactor
	// this was billingAttemptN, incremented via deferred closure on
	// every successful provider-bound record.
	attemptN int
	// providerCredited is the LEDGER-EXACT "a provider has been payable-credited
	// in this request" signal that drives the item-18 no-charge
	// marker (see noPriorDispatchResponseWriter). It is set true INSIDE
	// recordRow at the exact point a provider-bound billing/settlement row is
	// durably persisted with a payable status (providerAssignedID != "",
	// status != 503, and not breaker-qualified to zero) — never on a
	// 503/no_provider/queue-full row, never on a buyer/routing row, and never
	// on provider-fault rows whose credits are forced to zero. It is monotonic
	// within a request: once a payable credit lands it stays true, so a later
	// terminal write is correctly treated as following a billed attempt.
	providerCredited bool
	// dispatchedThisAttempt is the per-attempt companion to providerCredited.
	// It answers "did the CURRENT attempt dispatch to a provider before it
	// produced its terminal response?" — needed because a single attempt's
	// own billing row is recorded AFTER its terminal HTTP write on the WS
	// paths (handleNonRetryableTerminal runs post-write), so providerCredited
	// is not yet set when the marker is stamped. It is reset to false at the
	// top of every forwardWithFailover loop iteration (beginDispatchAttempt)
	// and set true immediately before the provider relay (markProviderDispatched).
	// The marker wrapper combines it with the write status: a dispatched
	// attempt that writes a non-503 terminal WILL be billed (recordRow bills
	// iff status != 503), so it must not carry the no-charge marker.
	dispatchedThisAttempt bool
	// dispatchedThisAttemptFaultFlag is the latest current-attempt fault flag
	// recorded before the buyer terminal was written. Breaker-qualified
	// provider failures persist a ledger row but force provider/buyer credits
	// to zero, so they may still carry the no-charge marker.
	dispatchedThisAttemptFaultFlag string
	// routeSnapshotAttemptN is the pre-dispatch provider-dispatch
	// ordinal used by settlement_route_snapshots. It advances at the
	// dispatch boundary, not at request_log write time, so streaming
	// failover-before-first-chunk and HTTP/WS retries share one
	// monotonic attempt identity surface for later receipt settlement.
	routeSnapshotAttemptN int
	// terminal is the per-request single-terminal-wins arbiter (#766).
	// OBSERVE-ONLY: it latches the buyer-visible terminal at the first
	// committed write and records every credited row, then asserts the two
	// agree. It NEVER gates a billing row. May be nil on recorders built by
	// direct struct construction in tests — every call site nil-guards.
	terminal                *requestTerminal
	outputCursorByte        int64
	settlementAttemptN      int
	hasSettlementAttemptN   bool
	settlementPolicyMode    string
	settlementPolicyVersion string
	// settlementRouteSnapshotDigest is the route snapshot digest recorded at
	// routing time for the current settlement attempt (SPEC-042 R006
	// route_snapshot_hash).
	settlementRouteSnapshotDigest string
	// settlementRouteSnapshot is the recorded route snapshot of the current
	// attempt, kept only for a SPEC-022-R012 external-runtime attempt so the
	// usage source is derived from its digested values.
	settlementRouteSnapshot    *billing.RouteSnapshot
	routeSnapshotStorePressure bool
	relayBlind                 *relayBlindAuditFields
	// relayBlindSettlement is the SPEC-001-R005 metadata of the current
	// relay-blind attempt's R-14 route snapshot; nil when it has none.
	relayBlindSettlement *providerws.RelayBlindSettlementMetadata
	// lastRecordedSettlementSubject latches whether the MOST RECENTLY recorded
	// row was a leg the coordinator settles at all. It is the single expression
	// that recordRow's two billing branches gate on: a settlement attempt
	// output is attempted only for a provider-bound row with a billable status,
	// never for a 503 (provider queue-full / no-capacity) leg, which served
	// zero bytes and is owed nothing. ingestSettlementReceipt reads it so that
	// asking for a *missing* receipt on an unsettled leg is a silent no-op
	// instead of a guaranteed "settlement attempt output missing" error.
	//
	// It deliberately means "this leg was a settlement subject", NOT "the
	// attempt-output write succeeded": a billable leg whose attempt output
	// failed to persist must stay loud, because that is a real evidence gap
	// that makes the request non-payable under SPEC-022. Issue #1578.
	//
	// settlementOutputMissingAfterCredit is the one exception. The credit
	// row is already committed. A SQLite deadline or lock on the output
	// write must not turn the buyer response into a 500: the gateway then
	// settles prompt-only while the ledger keeps the completion credit
	// (issue #1675). Hard failures (missing table, constraint) still return.
	lastRecordedSettlementSubject      bool
	settlementOutputMissingAfterCredit bool
	// pendingReceipt is the provider receipt of the attempt being recorded,
	// set only for the ledger write. A loopback attempt is credited only
	// behind a receipt bound to it whose billable usage is the recorded usage.
	pendingReceipt pendingSettlementReceipt
	// allowanceFunding is the SPEC-050 funding this request was admitted
	// under ("allowance" or "paid" for an account with an allowance today,
	// "" otherwise). An allowance funding runs the SPEC-050-R010
	// self-dealing check before the ledger insert.
	allowanceFunding string
	// prepaid marks a request the SPEC-052 balance pays for.
	prepaid bool
}

type pendingSettlementReceipt struct {
	header     string
	providerID string
	// pubkey is the provider's current receipt key, the one the route
	// snapshot pins and receipt ingestion, recovery and the settlement
	// verifier check. SPEC-022 R-4.4.1 quarantines any other key, the
	// SPEC-015 rotation-grace previous key included: that grace serves buyer
	// verification only, and a provider signs every receipt after a
	// rotation with the new key (SPEC-015 section 7.5 step 7).
	pubkey []byte
}

// withPendingReceipt runs a ledger write with the attempt's receipt in view.
func (b *billingRecorder) withPendingReceipt(provider pool.Provider, header string, write func() error) error {
	b.pendingReceipt = pendingSettlementReceipt{header: normalizeReceiptHeaderValue(header), providerID: provider.ProviderID, pubkey: provider.ReceiptPubkey}
	defer func() { b.pendingReceipt = pendingSettlementReceipt{} }()
	return write()
}

type relayBlindAuditFields struct {
	Outcome               string
	EnvelopeDigest        string
	KeyRecordDigest       string
	KID                   string
	ProviderBindingDigest string
	InputTokenUpperBound  int64
	MaxOutputTokens       int64
}

func (b *billingRecorder) setRelayBlindAudit(reservation relayBlindAuditFields) {
	b.relayBlind = &reservation
}

// newBillingRecorder constructs the per-request recorder. Called once
// from handleChatCompletions before any logging fires. state is the
// forwardState pointer the sequence helpers will mutate; the recorder
// reads state.routingDone at write time to compute RoutingMs (matching
// the pre-refactor closure's live-capture semantics).
func (s *Server) newBillingRecorder(r *http.Request, state *forwardState, startedAt time.Time, requestID, externalRequestID, accountID string, authenticatedAccount requestlog.AuthenticatedAccount, hasAuthenticatedAccount bool) *billingRecorder {
	ownerSelfTest := r != nil && isOwnerSelfTest(r.Context())
	return &billingRecorder{
		server:                  s,
		state:                   state,
		req:                     r,
		startedAt:               startedAt,
		ownerSelfTest:           ownerSelfTest,
		requestID:               requestID,
		externalRequestID:       externalRequestID,
		accountID:               accountID,
		authenticatedAccount:    authenticatedAccount,
		hasAuthenticatedAccount: hasAuthenticatedAccount,
		terminal:                newRequestTerminal(&s.log, requestID, accountID),
	}
}

// claimBuyerTerminal latches the buyer-visible terminal status. Called from
// noPriorDispatchResponseWriter.mark at the first committed write (#766).
func (b *billingRecorder) claimBuyerTerminal(code int) {
	if b == nil || b.terminal == nil {
		return
	}
	b.terminal.claimBuyer(code)
}

// noteLateBuyerTerminal records a buyer write that arrived after the terminal
// was latched. Telemetry only — net/http already discarded it.
func (b *billingRecorder) noteLateBuyerTerminal(code int) {
	if b == nil || b.terminal == nil {
		return
	}
	b.terminal.noteLateBuyerWrite(code)
}

// noteBillableRow publishes a durably-credited provider row to the arbiter.
func (b *billingRecorder) noteBillableRow(status, attemptN int, faultFlag string) {
	if b == nil || b.terminal == nil {
		return
	}
	b.terminal.noteBillableRow(status, attemptN, faultFlag)
}

// evaluateTerminalAgreement runs once per request, deferred from
// handleChatCompletions so it observes the WS paths' post-write billing rows.
// Observe-only: it emits warn logs + bumps package counters, and never changes
// the response or the ledger.
func (b *billingRecorder) evaluateTerminalAgreement() {
	if b == nil || b.terminal == nil {
		return
	}
	billingEnabled := false
	if b.server != nil {
		store, _, _ := b.server.billingState()
		billingEnabled = store != nil && b.server.reqLog != nil
	}
	b.terminal.evaluateEndOfRequest(billingEnabled)
	if b.server != nil && b.server.terminalObserver != nil {
		b.server.terminalObserver(b.terminal)
	}
}

func (s *Server) logCacheBillingRoutingDecision(d billing.CacheBillingRoutingDecision) {
	event := s.log.Info().
		Str("event", "routing_decision").
		Str("request_id", d.RequestID).
		Int("attempt_n", d.AttemptN).
		Str("provider_id", d.ProviderID).
		Str("provider_assigned_id", d.ProviderAssignedID).
		Int64("cached_prompt_tokens", d.CachedPromptTokens)
	if d.StickyResult != "" {
		event = event.Str("sticky_result", d.StickyResult)
	}
	if d.StickyMissReason != "" {
		event = event.Str("sticky_miss_reason", d.StickyMissReason)
	}
	if d.ValidationReason != "" {
		event = event.Str("cache_validation_reason", d.ValidationReason).Str("cache_json_type", "invalid_or_policy_rejected")
	}
	event.Msg("routing_decision")
}

// setModel updates the model field. Called from handleChatCompletions
// after body parse, before any provider-bound recordRow fires. The
// pre-refactor closure read this from a captured outer-scope variable;
// the setter preserves the same "latest value at fire time" contract.
func (b *billingRecorder) setModel(model string) {
	b.model = model
}

// setStream updates the stream field. See setModel for contract.
func (b *billingRecorder) setStream(stream bool) {
	b.stream = stream
}

func (b *billingRecorder) setPromptTokenUpperBound(tokens int64) {
	if tokens < 0 {
		tokens = 0
	}
	b.promptTokenUpperBound = &tokens
}

// beginDispatchAttempt clears the per-attempt dispatched flag at the start
// of every forwardWithFailover iteration. providerCredited is deliberately
// NOT reset — it accumulates billed credits across the whole request.
func (b *billingRecorder) beginDispatchAttempt() {
	b.dispatchedThisAttempt = false
	b.dispatchedThisAttemptFaultFlag = ""
}

// markProviderDispatched records that the current attempt is about to relay
// to a selected provider. Called immediately before the provider relay in
// each transport's dispatch callback, i.e. AFTER a successful route-snapshot
// write — so a pre-dispatch failure (route_snapshot_failed) leaves the flag
// false and the response carries the item-18 no-charge marker.
func (b *billingRecorder) markProviderDispatched() {
	b.dispatchedThisAttempt = true
	// Monotonic twin for the arbiter's end-of-request "served but unpaid"
	// predicate — dispatchedThisAttempt resets above on every failover
	// iteration, so it cannot answer "did this REQUEST ever dispatch?".
	if b.terminal != nil {
		b.terminal.noteDispatch()
	}
}

// setRequestID updates the requestID field after idempotency-key
// reservation may have rewritten it. Pre-refactor the closure read
// `originalRequestID` from outer scope; the setter preserves the same
// post-idempotency-rewrite semantics.
func (b *billingRecorder) setRequestID(requestID string) {
	b.requestID = requestID
	if b.terminal != nil {
		b.terminal.setRequestID(requestID)
	}
}

// recordRow is the typed equivalent of the pre-refactor
// logRowWithBilling closure. Behaviour preserved byte-identical:
//   - reqLog nil → no-op nil return (early exit).
//   - attemptN snapshot before deferred increment matches the
//     pre-refactor `attemptN := billingAttemptN` + `defer ...++`
//     pattern; increment fires only when providerAssignedID != "".
//   - row construction reads state.routingDone live, so RoutingMs
//     reflects the latest routing decision (M2-1c invariant).
//   - billing hot-path branch: providerAssignedID set AND status !=
//     503 AND both stores present → resolve stableProviderID, call
//     WriteHotPath, fall back to WriteRequestLogWithIdentity on
//     hot-path error.
//   - non-hot-path branch: fall through to reqLog.Insert.
func (b *billingRecorder) recordRow(
	providerAssignedID string,
	providerID string,
	providerRuntimeSource string,
	status int,
	promptTok, cachedPromptTok, completionTok *int64,
	errMsg, errCode string,
	retried int,
	estimatedCompTokens *int64,
	faultFlag string,
	settlementOutput *billing.SettlementOutput,
) error {
	s := b.server
	// Reset before any early return so a stale latch from a previous attempt
	// can never be read by this attempt's ingestSettlementReceipt (#1578).
	b.lastRecordedSettlementSubject = false
	// Likewise the missing-evidence latches belong to one attempt: a
	// failed-over attempt's latch must not skip the ingest of, or refund, the
	// attempt that later succeeds.
	b.settlementOutputMissingAfterCredit = false
	b.observeServedPerformance(providerAssignedID, providerID, status, cachedPromptTok, settlementOutput, errMsg, errCode, faultFlag)
	if s.reqLog == nil {
		return nil
	}
	if b.relayBlind != nil {
		promptTok = boundedTokenPointer(promptTok, b.relayBlind.InputTokenUpperBound)
		completionTok = boundedTokenPointer(completionTok, b.relayBlind.MaxOutputTokens)
		estimatedCompTokens = boundedTokenPointer(estimatedCompTokens, b.relayBlind.MaxOutputTokens)
	}
	attemptN := b.attemptN
	if providerAssignedID != "" {
		b.lastProviderAttemptN, b.lastProviderID, b.hasLastProviderAttempt = attemptN, providerID, true
		defer func() {
			b.attemptN++
		}()
	}
	recoveryCachedPromptTok, cacheQuarantineReason := requestLogCacheRecoveryFields(cachedPromptTok, promptTok, b.state, attemptN)
	var ttftMs, decodeMs *float64
	if providerAssignedID != "" {
		phaseTiming := b.state.phaseTiming.snapshot()
		if phaseTiming.matchesProviderAssignedID(providerAssignedID) {
			ttftMs = phaseTiming.requestLogTTFTMs()
			decodeMs = phaseTiming.requestLogDecodeMs()
		}
	}
	row := requestlog.Row{
		TSUtc:                 b.startedAt,
		RequestID:             b.requestID,
		ExternalRequestID:     b.externalRequestID,
		AccountID:             b.accountID,
		PoolID:                b.state.poolID, // SPEC-042 R002 per-pool attribution ("" = global)
		Model:                 sanitizeRequestLogText(b.model),
		ProviderAssignedID:    providerAssignedID,
		PromptTokens:          promptTok,
		CachedPromptTokens:    recoveryCachedPromptTok,
		CompletionTokens:      completionTok,
		EstimatedCompTokens:   estimatedCompTokens,
		LatencyMs:             float64(time.Since(b.startedAt).Milliseconds()),
		RoutingMs:             float64(b.state.routingDone.Sub(b.startedAt).Milliseconds()),
		QueueWaitMs:           float64(b.state.queueWait.Milliseconds()),
		TTFTMs:                ttftMs,
		DecodeMs:              decodeMs,
		Status:                status,
		Stream:                b.stream,
		BuyerIP:               buyerIP(b.req.RemoteAddr),
		Error:                 sanitizeRequestLogText(errMsg),
		ErrorCode:             errCode,
		CacheQuarantineReason: cacheQuarantineReason,
		PrefHeader:            sanitizeRequestLogText(b.req.Header.Get("X-MacProvider-Pref")),
		ProviderHeader:        sanitizeRequestLogText(b.req.Header.Get("X-MacProvider-Provider")),
		Retried:               retried,
	}
	if b.relayBlind != nil {
		inputCap, outputCap := b.relayBlind.InputTokenUpperBound, b.relayBlind.MaxOutputTokens
		row.RequestedPrivacyMode = "relay_blind_required"
		row.EffectivePrivacyOutcome = b.relayBlind.Outcome
		row.RelayBlindEnvelopeDigest = b.relayBlind.EnvelopeDigest
		row.RelayBlindKeyRecordDigest = b.relayBlind.KeyRecordDigest
		row.RelayBlindKID = b.relayBlind.KID
		row.RelayBlindProviderBindingDigest = b.relayBlind.ProviderBindingDigest
		row.RelayBlindInputTokenUpperBound = &inputCap
		row.RelayBlindMaxOutputTokens = &outputCap
		row.PositiveVerificationExcluded = true
		row.RewardsExcluded = true
	}
	// SPEC-005-R013 I2: resolve the price before the write deadline starts, so
	// a wait on an in-flight economics publication never shortens it. The
	// write bills this resolution as-is.
	economics := s.economicsSnapshotForModel(row.Model)
	if b.ownerSelfTest {
		row.OwnerSelfTest = true
		row.PositiveVerificationExcluded = true
		row.RewardsExcluded = true
	}
	ctx, cancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
	defer cancel()
	// FR-CAN23 observed-serving residual: stamp successful buyer relays whenever
	// we have a stable provider identity (independent of billing store wiring).
	// Related: #2560 Track 4a — owner self-probes never refresh LastBuyerSuccessAt.
	if !b.ownerSelfTest && status >= 200 && status < 300 && s.pool != nil {
		stampID := providerID
		if stampID == "" && providerAssignedID != "" {
			for _, p := range s.pool.Snapshot() {
				if p.AssignedID == providerAssignedID {
					stampID = p.ProviderID
					break
				}
			}
		}
		if stampID != "" {
			s.pool.NoteBuyerSuccess(stampID, time.Now().UTC())
		}
	}
	billingStore, _, _ := s.billingState()
	// The one expression both billing branches gate on: this is exactly when a
	// settlement attempt output is attempted, and therefore exactly when a
	// settlement receipt has something to bind to. The hot path below
	// additionally requires s.reqLogStore; the fallback branch at the bottom of
	// this function takes over otherwise. See the field comment (#1578).
	// Related: #2560 Track 4a — owner self-probes never credit providers or
	// emit MALIBU, while still recording request_log with owner_self_test=1.
	settlementSubject := !b.ownerSelfTest && billingStore != nil && providerAssignedID != "" && status != http.StatusServiceUnavailable
	b.lastRecordedSettlementSubject = settlementSubject
	if settlementSubject && s.reqLogStore != nil {
		stableProviderID := providerID
		if stableProviderID == "" {
			for _, p := range s.pool.Snapshot() {
				if p.AssignedID == providerAssignedID {
					stableProviderID = p.ProviderID
					break
				}
			}
		}
		if stableProviderID == "" {
			s.log.Warn().Str("request_id", b.requestID).Str("provider_assigned_id", providerAssignedID).Msg("billing hot-path skipped without stable provider identity")
			return fmt.Errorf("billing hot-path missing stable provider identity")
		}
		if faultFlag == "" {
			faultFlag = billing.FaultNone
		}
		b.dispatchedThisAttemptFaultFlag = faultFlag
		// SPEC-050-R010: an allowance-funded attempt served by a provider
		// that is self-dealing for the staking account earns no MALIBU. The
		// flag is insert-only, so it is decided before the ledger write.
		if b.allowanceFunding == billing.AllowanceFundingAllowance && !row.RewardsExcluded &&
			billingStore.AllowanceSelfDealing(ctx, b.accountID, b.externalRequestID, stableProviderID) {
			row.RewardsExcluded = true
		}
		accountScope := accountScopeForSettlement(b.accountID)
		settlementMode, settlementVersion := b.settlementPolicyForLedger()
		poolAttested, poolFence := b.poolOperatorAttestation(ctx, billingStore, stableProviderID, providerRuntimeSource, promptTok, cachedPromptTok, completionTok)
		// SPEC-005-R015 / SPEC-022-R013: a pool-model attempt is priced from
		// its recorded snapshot's signed entry rates (never the rate card)
		// and is billable only behind a verified, fenced pool_manifest route.
		poolManifestRoute, poolManifestVerified, poolManifestFence := b.poolManifestVerification(ctx, billingStore, stableProviderID, poolAttested, poolFence)
		if poolManifestRoute != nil {
			if entry, ok := poolManifestRoute.PoolModelRateEntry(); ok {
				economics.rateEntry = entry
			}
			// SPEC-005-R015: bill the multiplier, share, and config
			// generation frozen in the route snapshot at dispatch.
			if multiplier, share, snapshotID, ok := poolManifestRoute.PoolModelEconomics(); ok {
				economics.multiplierPPM, economics.providerShareBps, economics.snapshotID = multiplier, share, snapshotID
			}
			poolFence = poolManifestFence
		}
		billingInput := billing.HotPathInput{
			RequestID:                    row.RequestID,
			AttemptN:                     attemptN,
			ProviderAssignedID:           providerAssignedID,
			ProviderRuntimeSource:        providerRuntimeSource,
			PoolOperatorAttested:         poolAttested,
			PoolAttestationFence:         poolFence,
			PoolManifestRoute:            poolManifestRoute != nil,
			PoolManifestVerified:         poolManifestVerified,
			ProviderID:                   stableProviderID,
			Model:                        row.Model,
			Status:                       status,
			Stream:                       row.Stream,
			TSUtc:                        row.TSUtc,
			PromptTokens:                 promptTok,
			PromptTokenUpperBound:        b.promptTokenUpperBound,
			CachedPromptTokens:           cachedPromptTok,
			CompletionTokens:             completionTok,
			EstimatedCompTokens:          estimatedCompTokens,
			ErrorCode:                    errCode,
			FaultFlag:                    faultFlag,
			StickyResult:                 b.state.stickyResult,
			StickyMissReason:             b.state.stickyMissReason,
			ConversationKeyed:            b.state.conversationKeyed,
			ConversationKeyWithheld:      b.state.conversationKeyWithheld,
			ConfigSnapshotID:             economics.snapshotID,
			RateEntry:                    economics.rateEntry,
			MultiplierPPM:                economics.multiplierPPM,
			ProviderShareBps:             economics.providerShareBps,
			SettlementAccountScopeHash:   billing.SettlementAccountScopeHash(accountScope),
			SettlementPolicyMode:         settlementMode,
			SettlementPolicyVersion:      settlementVersion,
			SettlementEvidenceGapReason:  routeSnapshotGapReason(b.routeSnapshotStorePressure),
			RoutingDecisionLog:           s.logCacheBillingRoutingDecision,
			RequestedPrivacyMode:         row.RequestedPrivacyMode,
			EffectivePrivacyOutcome:      row.EffectivePrivacyOutcome,
			PositiveVerificationExcluded: row.PositiveVerificationExcluded,
			RewardsExcluded:              row.RewardsExcluded,
		}
		attemptOutput, nextOutputCursor := b.buildSettlementAttemptOutput(billingInput, settlementOutput, false)
		billingInput.SettlementAttemptOutput = &attemptOutput
		if err := b.writeProviderHotPath(ctx, billingStore, row, billingInput); err != nil {
			s.log.Warn().Err(err).Str("request_id", b.requestID).Msg("billing hot-path insert failed")
			fallbackCtx, fallbackCancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
			defer fallbackCancel()
			var fallbackErr error
			if b.hasAuthenticatedAccount {
				fallbackErr = billingStore.WriteRequestLogWithIdentityForAccount(fallbackCtx, s.reqLogStore, b.authenticatedAccount, row, billingInput)
			} else {
				fallbackErr = billingStore.WriteRequestLogWithIdentity(fallbackCtx, s.reqLogStore, row, billingInput)
			}
			if fallbackErr != nil {
				s.log.Warn().Err(fallbackErr).Str("request_id", b.requestID).Msg("request_log identity fallback insert failed")
				return fmt.Errorf("billing hot-path insert failed: %w; fallback failed: %v", err, fallbackErr)
			}
			// The fallback saves the request log only. It does not pay the
			// provider. Do not mark this leg credited.
			return err
		}
		// The compact attempt-output event committed in the same transaction as
		// the provider credit. Advancing the cursor now is therefore safe even if
		// the projection materializer is temporarily delayed.
		b.outputCursorByte = nextOutputCursor
		// A provider-bound, payable row is now durably persisted — the provider
		// has been credited. Mark BEFORE the
		// settlement-output bookkeeping so a settlement-persist hiccup still
		// leaves the ledger-exact "credited" signal set (conservative vs
		// under-charge: the gateway settles rather than erasing real credit).
		if faultFlag != billing.FaultBreakerQualifying {
			b.providerCredited = true
		}
		// #766 observe-only: publish the credited row to the request arbiter
		// so the buyer terminal / ledger agreement is checkable. Placed with
		// providerCredited (i.e. BEFORE the settlement-output bookkeeping) so
		// the arbiter sees exactly what the ledger credited.
		b.noteBillableRow(status, attemptN, faultFlag)
		if err := b.persistSettlementAttemptOutput(billingStore, billingInput, settlementOutput); err != nil {
			return err
		}
		return nil
	}
	var err error
	if b.hasAuthenticatedAccount {
		err = s.reqLog.InsertForAccount(ctx, b.authenticatedAccount, row)
	} else {
		err = s.reqLog.Insert(ctx, row)
	}
	if err != nil {
		s.log.Warn().Err(err).Str("request_id", b.requestID).Msg("request_log insert failed")
		return err
	}
	if settlementSubject {
		if faultFlag == "" {
			faultFlag = billing.FaultNone
		}
		b.dispatchedThisAttemptFaultFlag = faultFlag
		// Same ledger-exact credit signal as the hot-path branch: a
		// provider-bound payable row has persisted (reqLog.Insert above
		// succeeded) and settlement is being recorded now.
		if faultFlag != billing.FaultBreakerQualifying {
			b.providerCredited = true
		}
		// #766 observe-only, same contract as the hot-path site above.
		b.noteBillableRow(status, attemptN, faultFlag)
		accountScope := accountScopeForSettlement(b.accountID)
		settlementMode, settlementVersion := b.settlementPolicyForLedger()
		billingInput := billing.HotPathInput{
			RequestID:                    row.RequestID,
			AttemptN:                     attemptN,
			ProviderAssignedID:           providerAssignedID,
			ProviderRuntimeSource:        providerRuntimeSource,
			PoolOperatorAttested:         b.poolOperatorAttestedAttempt(ctx, billingStore, providerID, providerRuntimeSource, promptTok, cachedPromptTok, completionTok),
			ProviderID:                   providerID,
			Model:                        row.Model,
			Status:                       status,
			Stream:                       row.Stream,
			TSUtc:                        row.TSUtc,
			PromptTokens:                 promptTok,
			PromptTokenUpperBound:        b.promptTokenUpperBound,
			CachedPromptTokens:           cachedPromptTok,
			CompletionTokens:             completionTok,
			EstimatedCompTokens:          estimatedCompTokens,
			ErrorCode:                    errCode,
			FaultFlag:                    faultFlag,
			SettlementAccountScopeHash:   billing.SettlementAccountScopeHash(accountScope),
			SettlementPolicyMode:         settlementMode,
			SettlementPolicyVersion:      settlementVersion,
			RequestedPrivacyMode:         row.RequestedPrivacyMode,
			EffectivePrivacyOutcome:      row.EffectivePrivacyOutcome,
			PositiveVerificationExcluded: row.PositiveVerificationExcluded,
			RewardsExcluded:              row.RewardsExcluded,
		}
		if err := b.persistSettlementAttemptOutput(billingStore, billingInput, settlementOutput); err != nil {
			return err
		}
	}
	return nil
}

// writeProviderHotPath writes the request log and the provider credit
// together. A database deadline gets one fresh retry. If the first try
// actually committed, the retry is skipped so the provider is not paid
// twice. If both tries fail, the caller must not treat the provider as paid.
func (b *billingRecorder) writeProviderHotPath(ctx context.Context, store *billing.Store, row requestlog.Row, in billing.HotPathInput) error {
	call := func(attempt int, parent context.Context) error {
		writeCtx := parent
		if hotPathWriteContextForTest != nil {
			writeCtx = hotPathWriteContextForTest(attempt, parent)
		}
		if b.hasAuthenticatedAccount {
			return store.WriteHotPathForAccount(writeCtx, b.server.reqLogStore, b.authenticatedAccount, row, in)
		}
		return store.WriteHotPath(writeCtx, b.server.reqLogStore, row, in)
	}
	err := call(1, ctx)
	if err == nil || !settlementOutputPersistFailedAfterCredit(err) {
		return err
	}
	b.server.log.Warn().Err(err).Str("request_id", b.requestID).Msg("billing hot-path insert failed; retrying provider credit")
	retryCtx, retryCancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
	defer retryCancel()
	exists, lookErr := store.LedgerCreditExists(retryCtx, in.RequestID, in.AttemptN, in.ProviderID)
	if lookErr != nil {
		b.server.log.Warn().Err(lookErr).Str("request_id", b.requestID).Msg("billing hot-path credit lookup failed; not retrying")
		return err
	}
	if exists {
		if in.SettlementAttemptOutput != nil {
			accountScope, evidenceAttemptN := b.settlementEvidenceIdentity(in)
			evidenceExists, evidenceErr := store.SettlementAttemptOutputEvidenceExists(retryCtx, billing.SettlementReceiptIdentity{
				AccountScope: accountScope,
				RequestID:    in.RequestID,
				AttemptN:     evidenceAttemptN,
				ProviderID:   in.ProviderID,
			})
			if evidenceErr != nil {
				return fmt.Errorf("billing hot-path credit exists but evidence lookup failed: %w", evidenceErr)
			}
			if !evidenceExists {
				return fmt.Errorf("billing hot-path credit exists without settlement attempt-output evidence")
			}
		}
		b.server.log.Warn().Str("request_id", b.requestID).Msg("billing hot-path credit already stored after deadline")
		return nil
	}
	return call(2, retryCtx)
}

// persistSettlementAttemptOutput projects the settlement evidence after the
// credit and its compact journal event have committed atomically. It uses its
// own timeout so a slow credit insert cannot eat the projection budget. A
// deadline or lock leaves the durable journal row pending for the background
// materializer; any integrity error still fails the request. The nil-journal
// branch remains for callers that do not use the shared hot path.
func (b *billingRecorder) persistSettlementAttemptOutput(store *billing.Store, in billing.HotPathInput, output *billing.SettlementOutput) error {
	if err := b.mirrorRouteSnapshotBeforeSettlementOutput(store, in); err != nil {
		return err
	}
	if in.SettlementAttemptOutput != nil {
		accountScope, evidenceAttemptN := b.settlementEvidenceIdentity(in)
		id := billing.SettlementReceiptIdentity{
			AccountScope: accountScope,
			RequestID:    in.RequestID,
			AttemptN:     evidenceAttemptN,
			ProviderID:   in.ProviderID,
		}
		materializeCtx, cancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
		defer cancel()
		if settlementOutputWriteContextForTest != nil {
			materializeCtx = settlementOutputWriteContextForTest(1, materializeCtx)
		}
		var err error
		if settlementOutputWriteErrForTest != nil {
			err = settlementOutputWriteErrForTest
		} else {
			_, err = store.MaterializeSettlementAttemptOutputFor(materializeCtx, id)
		}
		if err == nil {
			return confirmSettlementAttemptOutputEvidence(store, id)
		}
		if settlementOutputPersistFailedAfterCredit(err) {
			if confirmErr := confirmSettlementAttemptOutputEvidence(store, id); confirmErr != nil {
				return confirmErr
			}
			// The journal row is already durable. Projection pressure is handled by
			// the bounded background materializer and is not missing evidence.
			return nil
		}
		return err
	}
	call := func(attempt int) error {
		if attempt == 1 && settlementOutputWriteErrForTest != nil {
			return settlementOutputWriteErrForTest
		}
		outputCtx, outputCancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
		defer outputCancel()
		if settlementOutputWriteContextForTest != nil {
			outputCtx = settlementOutputWriteContextForTest(attempt, outputCtx)
		}
		return b.recordSettlementAttemptOutput(outputCtx, store, in, output)
	}
	err := call(1)
	if err == nil || !settlementOutputPersistFailedAfterCredit(err) {
		return err
	}
	accountScope, evidenceAttemptN := b.settlementEvidenceIdentity(in)
	retryCtx, retryCancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
	defer retryCancel()
	exists, lookErr := store.SettlementAttemptOutputExists(retryCtx, accountScope, in.RequestID, evidenceAttemptN, in.ProviderID)
	if lookErr != nil {
		b.server.log.Warn().Err(lookErr).Str("request_id", b.requestID).Msg("settlement attempt output lookup failed; not retrying")
	} else if exists {
		return nil
	} else if retryErr := call(2); retryErr == nil {
		return nil
	} else if !settlementOutputPersistFailedAfterCredit(retryErr) {
		return retryErr
	} else {
		err = retryErr
	}
	markCtx, markCancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
	defer markCancel()
	marked, markErr := store.MarkSettlementOutputMissing(markCtx, in.RequestID, in.AttemptN, in.ProviderID)
	if markSettlementOutputMissingErrForTest != nil {
		marked, markErr = false, markSettlementOutputMissingErrForTest
	}
	if markErr != nil {
		b.server.log.Warn().Err(markErr).Str("request_id", b.requestID).Msg("settlement attempt output missing mark failed")
	}
	// Per attempt (reset in recordRow): the ingest skip (#1675), and for a
	// delivered negotiated attempt the evidence-failure rule
	// (setSettlementEvidenceFailedFinality). The evidence is missing whether
	// or not the mark itself landed.
	b.settlementOutputMissingAfterCredit = true
	b.server.log.Warn().
		Err(err).
		Bool("credit_marked", marked).
		Str("request_id", b.requestID).
		Str("event", "settlement_output_persist_failed_after_credit").
		Msg("settlement attempt output missing after provider credit; buyer response kept")
	return nil
}

func confirmSettlementAttemptOutputEvidence(store *billing.Store, id billing.SettlementReceiptIdentity) error {
	lookupCtx, cancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
	defer cancel()
	exists, err := store.SettlementAttemptOutputEvidenceExists(lookupCtx, id)
	if err != nil {
		// Do not preserve transient classification here: accepting an ambiguous
		// lookup would recreate the evidence gap this journal is meant to remove.
		return fmt.Errorf("settlement attempt-output evidence could not be confirmed: %v", err)
	}
	if !exists {
		return fmt.Errorf("settlement attempt-output journal and projection are both missing")
	}
	return nil
}

func (b *billingRecorder) mirrorRouteSnapshotBeforeSettlementOutput(store *billing.Store, in billing.HotPathInput) error {
	if store == nil || in.ProviderID == "" {
		return nil
	}
	accountScope, evidenceAttemptN := b.settlementEvidenceIdentity(in)
	ctx, cancel := context.WithTimeout(context.Background(), settlementRouteSnapshotMirrorTimeout)
	defer cancel()
	if settlementRouteSnapshotMirrorContextForTest != nil {
		ctx = settlementRouteSnapshotMirrorContextForTest(ctx)
	}
	err := store.MirrorRouteSnapshotForAttempt(ctx, billing.SettlementReceiptIdentity{
		AccountScope: accountScope,
		RequestID:    in.RequestID,
		AttemptN:     evidenceAttemptN,
		ProviderID:   in.ProviderID,
	})
	if settlementRouteSnapshotMirrorErrForTest != nil {
		err = settlementRouteSnapshotMirrorErrForTest
	}
	if err == nil {
		return nil
	}
	if billing.IsRouteSnapshotStorePressure(err) {
		if b.server != nil {
			b.server.log.Warn().
				Err(err).
				Str("request_id", b.requestID).
				Str("event", "settlement_route_snapshot_mirror_pressure").
				Msg("route snapshot mirror pressure before settlement output; output write continues")
		}
		return nil
	}
	return err
}

func settlementOutputPersistFailedAfterCredit(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		return true
	}
	msg := err.Error()
	return strings.Contains(msg, "context deadline exceeded") ||
		strings.Contains(msg, "SQLITE_BUSY") ||
		strings.Contains(msg, "SQLITE_LOCKED") ||
		strings.Contains(msg, "database is locked")
}

func boundedTokenPointer(value *int64, limit int64) *int64 {
	if value == nil {
		return nil
	}
	bounded := *value
	if bounded < 0 {
		bounded = 0
	}
	if bounded > limit {
		bounded = limit
	}
	return &bounded
}

func (b *billingRecorder) settlementEvidenceIdentity(in billing.HotPathInput) (string, int64) {
	attemptN := int64(in.AttemptN)
	if b.hasSettlementAttemptN {
		attemptN = int64(b.settlementAttemptN)
	}
	return accountScopeForSettlement(b.accountID), attemptN
}

func (b *billingRecorder) settlementPolicyForLedger() (string, string) {
	if !b.hasSettlementAttemptN && !b.routeSnapshotStorePressure {
		return "legacy", ""
	}
	mode := b.settlementPolicyMode
	if mode == "" {
		mode = billing.RouteSnapshotModeObserve
	}
	version := b.settlementPolicyVersion
	if version == "" {
		version = billing.RouteSnapshotPolicyVersion
	}
	return mode, version
}

func routeSnapshotGapReason(pressure bool) string {
	if pressure {
		return "route_snapshot_store_pressure"
	}
	return ""
}

// poolOperatorAttestedAttempt decides, once per attempt, whether an attempt
// served by an external runtime is SPEC-022-R012 pool_operator_attested. It
// reads only the attempt's recorded route snapshot (its digested values) and
// the durable pool records they name, then runs the SPEC-042-R006 label
// comparison against the live registry, which can only take the source away
// (condition 5). Everything else, including every global attempt, is false.
func (b *billingRecorder) poolOperatorAttestedAttempt(ctx context.Context, store *billing.Store, providerID, providerRuntimeSource string, promptTok, cachedPromptTok, completionTok *int64) bool {
	attested, _ := b.poolOperatorAttestation(ctx, store, providerID, providerRuntimeSource, promptTok, cachedPromptTok, completionTok)
	return attested
}

// poolOperatorAttestation is poolOperatorAttestedAttempt plus the pool fence
// the decision used: the route-time claim, checked against the durable
// revocation records (never the current manifest version, #1816 F2). The
// ledger write transaction re-evaluates it and keeps the credit only if it
// still holds.
func (b *billingRecorder) poolOperatorAttestation(ctx context.Context, store *billing.Store, providerID, providerRuntimeSource string, promptTok, cachedPromptTok, completionTok *int64) (bool, *billing.PoolAttestationFence) {
	if b == nil || store == nil || !providerws.IsBYOMLoopbackRuntimeSource(providerRuntimeSource) {
		return false, nil
	}
	snap := b.settlementRouteSnapshot
	if snap == nil || !b.hasSettlementAttemptN || snap.RuntimeSource != providerRuntimeSource ||
		snap.ProviderID != providerID || snap.AttemptN != int64(b.settlementAttemptN) {
		return false, nil
	}
	// A loopback runtime's numbers are billable only when the provider
	// signed a v0.4 receipt bound to this attempt whose billable usage is
	// exactly the usage being recorded (independent review HIGH).
	if !b.pendingReceiptBacksUsage(providerID, promptTok, cachedPromptTok, completionTok) {
		if b.server != nil {
			b.server.log.Warn().
				Str("event", "pool_operator_attestation_unreceipted").
				Str("pool_id", snap.PoolID).
				Str("request_id", b.requestID).
				Str("provider_id", providerID).
				Msg("external-runtime attempt recorded byte_estimated: no bound receipt backs its usage")
		}
		return false, nil
	}
	fence, ok := store.PoolAttestationFenceFor(ctx, *snap)
	if !ok || !billing.PoolAttestationFenceMatchesRoute(fence, *snap) {
		if b.server != nil {
			b.server.log.Warn().
				Str("event", "pool_operator_attestation_unfenced").
				Str("pool_id", snap.PoolID).
				Str("request_id", b.requestID).
				Str("provider_id", providerID).
				Msg("external-runtime attempt recorded byte_estimated: pool membership, attestation, or lifecycle revoked since routing, or pool state unreadable")
		}
		return false, nil
	}
	if err := store.PoolOperatorAttestationEligible(ctx, *snap); err != nil {
		if b.server != nil {
			b.server.log.Warn().Err(err).
				Str("event", "pool_operator_attestation_rejected").
				Str("pool_id", snap.PoolID).
				Str("request_id", b.requestID).
				Str("provider_id", providerID).
				Msg("external-runtime attempt recorded byte_estimated: durable pool records do not support pool_operator_attested")
		}
		return false, nil
	}
	if !billing.PoolOperatorAttestedLabelVerified(*snap, b.settlementRouteSnapshotDigest, b.settlementPoolLabels()) {
		if b.server != nil {
			b.server.log.Warn().
				Str("event", "trusted_pool_label_disputed").
				Str("pool_id", snap.PoolID).
				Str("request_id", b.requestID).
				Str("provider_id", providerID).
				Msg("external-runtime attempt recorded byte_estimated: pool label disputed at recording")
		}
		return false, nil
	}
	return true, fence
}

// pendingReceiptBacksUsage reports whether the attempt's receipt is a v0.4
// receipt bound to this attempt, signed by the provider's current receipt
// key (the one the final verifier pins), whose billable usage equals the
// usage being recorded. The v0.4 tuple signs no cached count, so a cached
// count is bound as a part of the receipted prompt: it must lie within
// [0, prompt].
func (b *billingRecorder) pendingReceiptBacksUsage(providerID string, promptTok, cachedPromptTok, completionTok *int64) bool {
	receipt := b.pendingReceipt
	if promptTok == nil || completionTok == nil || receipt.header == "" || receipt.providerID != providerID {
		return false
	}
	if cachedPromptTok != nil && (*cachedPromptTok < 0 || *cachedPromptTok > *promptTok) {
		return false
	}
	id := billing.SettlementReceiptIdentity{
		AccountScope: accountScopeForSettlement(b.accountID),
		RequestID:    b.requestID,
		AttemptN:     int64(b.settlementAttemptN),
		ProviderID:   providerID,
	}
	billableInput, billableOutput, ok := billing.BoundSettlementReceiptUsage(receipt.header, receipt.pubkey, id, b.settlementRouteSnapshotDigest)
	return ok && billableInput == *promptTok && billableOutput == *completionTok
}

func (b *billingRecorder) recordSettlementAttemptOutput(ctx context.Context, store *billing.Store, in billing.HotPathInput, output *billing.SettlementOutput) error {
	if store == nil || in.ProviderID == "" {
		return nil
	}
	poolAttested := false
	if !billing.IsNativeRuntimeSource(in.ProviderRuntimeSource) && in.PoolOperatorAttested {
		poolAttested = store.PoolAttestedCreditRecorded(ctx, in.RequestID, in.AttemptN, in.ProviderID)
	}
	attempt, nextOutputCursor := b.buildSettlementAttemptOutput(in, output, poolAttested)
	_, err := store.InsertSettlementAttemptOutput(ctx, attempt)
	if err == nil {
		b.outputCursorByte = nextOutputCursor
	}
	return err
}

func (b *billingRecorder) buildSettlementAttemptOutput(in billing.HotPathInput, output *billing.SettlementOutput, poolAttested bool) (billing.SettlementAttemptOutput, int64) {
	if output == nil {
		output = settlementOutputForContent("", nil, nil, terminalStateFromAttempt(in.Status, "", in.ErrorCode))
	}
	out := *output
	outputAvailable := !settlementOutputIsUnavailable(output)
	delivered := out.OutputPrefixEndByte - out.OutputPrefixStartByte
	start := b.outputCursorByte
	if outputAvailable {
		out.OutputPrefixStartByte = b.outputCursorByte
		out.OutputPrefixEndByte = b.outputCursorByte + delivered
	} else {
		delivered = 0
		out.OutputPrefixStartByte = 0
		out.OutputPrefixEndByte = 0
	}

	observedInput := int64(0)
	observedOutput := int64(0)
	usageSource := billing.UsageSourceByteEstimated
	// SPEC-015 §N.6 / SPEC-047-R003(iv) v0.1.10: a loopback runtime's token
	// counts are relayed unchanged from an operator-controlled process, so
	// they are provider-only usage and never coordinator_observed. The
	// attempt falls to the byte-estimated branch: zero billable, never
	// settlement-capable.
	loopback := !billing.IsNativeRuntimeSource(in.ProviderRuntimeSource)
	promptObserved, completionObserved := in.PromptTokens, in.CompletionTokens
	if out.ObservedInputTokens != nil && out.ObservedOutputTokens != nil {
		promptObserved, completionObserved = out.ObservedInputTokens, out.ObservedOutputTokens
	}
	// The evidence follows the ledger commit: an attempt whose fenced
	// attestation did not hold at commit is byte_estimated here too.
	if loopback && poolAttested && promptObserved != nil && completionObserved != nil {
		// SPEC-042-R005 site (5) / SPEC-022-R012: the pool operator's own
		// reported usage, recorded as pool_operator_attested (never
		// coordinator_observed). It settles only through a verified receipt
		// whose usage matches exactly (R-12.4).
		observedInput = *promptObserved
		observedOutput = *completionObserved
		usageSource = billing.UsageSourcePoolOperatorAttested
	} else if !loopback && promptObserved != nil && completionObserved != nil {
		// A native pool-model attempt is coordinator_observed only while its
		// verified pool_manifest credit holds in the atomic hot-path transaction;
		// a failed fence commits neither provider credit nor this journal event
		// (SPEC-005-R015).
		observedInput = *promptObserved
		observedOutput = *completionObserved
		usageSource = billing.UsageSourceCoordinatorObserved
	} else if outputAvailable {
		coordinatorOutputEstimate := b.server.estimatedCompletionTokensFromBytes(int(delivered))
		if coordinatorOutputEstimate != nil {
			observedOutput = *coordinatorOutputEstimate
		} else if in.EstimatedCompTokens != nil {
			observedOutput = *in.EstimatedCompTokens
		}
	}
	billableInput := observedInput
	billableOutput := observedOutput
	// The settlement evidence tuple must mirror what an honest provider signs in
	// its receipt, because tupleUsageMatchesLedger requires the coordinator's
	// ExpectedUsage to EXACTLY equal the provider receipt's 5 usage fields for
	// EVERY terminal state (settlement_verifier.go), and SPEC-015 (receipts
	// terminal-state table) fixes billable_input_tokens == observed_input_tokens
	// for the fully consumed prompt (== for normal_done; the delivered prefix on
	// positive-money partial/error states also bills the whole input).
	//
	// The prompt-token upper bound is a byte heuristic with template headroom
	// (see promptTokenUpperBound), an anti-inflation cap for the buyer LEDGER money amount
	// (billing.boundProviderReportedPromptTokens). It MUST NOT be applied to the
	// settlement evidence here: the provider cannot reproduce the coordinator's
	// heuristic cap, so capping billable_input below observed_input produces a
	// tuple no honest receipt can match -> usage_mismatch -> quarantine of EVERY
	// settlement for prompts whose tokenization exceeds the heuristic cap
	// (Llama-3.2/3.1, gpt-oss). This is evidence-only and changes no credited
	// amount: verified settlement credit sync re-bounds billable to the ledger
	// prompt (syncVerifiedReceiptLedgerCreditForAttemptTx) and the ledger prompt is
	// itself independently capped in the hot path.
	//
	// Byte-estimated usage is not settlement-capable (UsageCrossChecked is false),
	// and non-normal_done zero-prefix attempts bill nothing: both zero billable
	// below, which is what an honest provider also reports for those cases.
	if usageSource == billing.UsageSourceByteEstimated {
		billableInput = 0
		billableOutput = 0
	}
	if out.TerminalState != billing.TerminalStateNormalDone && delivered == 0 {
		billableInput = 0
		billableOutput = 0
	}
	terminalTS := out.TerminalStateTSUnixMS
	if terminalTS <= 0 {
		terminalTS = time.Now().UTC().UnixMilli()
	}
	accountScope, settlementAttemptN := b.settlementEvidenceIdentity(in)
	attempt := billing.SettlementAttemptOutput{
		AccountScope:          accountScope,
		RequestID:             in.RequestID,
		AttemptN:              settlementAttemptN,
		ProviderID:            in.ProviderID,
		Output:                out,
		OutputAvailable:       outputAvailable,
		UsageSource:           usageSource,
		TerminalStateTSUnixMS: terminalTS,
		Usage: billing.SettlementUsage{
			BillableInputTokens:  billableInput,
			BillableOutputTokens: billableOutput,
			DeliveredOutputBytes: delivered,
			ObservedInputTokens:  observedInput,
			ObservedOutputTokens: observedOutput,
		},
	}
	return attempt, start + delivered
}

// logRow is the convenience wrapper matching the pre-refactor `logRow`
// closure shape. Used at no-provider sites (route errors, buyer
// failures) where providerID is unknown and faultFlag is implicitly
// FaultNone.
func (b *billingRecorder) logRow(
	providerAssignedID string,
	status int,
	promptTok, completionTok *int64,
	errMsg, errCode string,
	retried int,
) {
	_ = b.recordRow(providerAssignedID, "", "", status, promptTok, nil, completionTok, errMsg, errCode, retried, nil, billing.FaultNone, nil)
}

func (b *billingRecorder) logNoDispatchClosure(terminalKind string, status int, msg string) {
	if b == nil {
		return
	}
	b.model = ""
	if b.server == nil || b.server.sourceEvidence == nil || b.server.reqLogStore == nil || b.state == nil || b.req == nil {
		b.logBuyerFailure(status, msg)
		return
	}
	row := requestlog.Row{
		TSUtc:                 b.startedAt,
		RequestID:             b.requestID,
		ExternalRequestID:     b.externalRequestID,
		AccountID:             b.accountID,
		PoolID:                b.state.poolID,
		Model:                 sanitizeRequestLogText(b.model),
		LatencyMs:             float64(time.Since(b.startedAt).Milliseconds()),
		RoutingMs:             float64(b.state.routingDone.Sub(b.startedAt).Milliseconds()),
		QueueWaitMs:           float64(b.state.queueWait.Milliseconds()),
		Status:                status,
		Stream:                b.stream,
		BuyerIP:               buyerIP(b.req.RemoteAddr),
		Error:                 sanitizeRequestLogText(msg),
		CacheQuarantineReason: "",
		PrefHeader:            sanitizeRequestLogText(b.req.Header.Get("X-MacProvider-Pref")),
		ProviderHeader:        sanitizeRequestLogText(b.req.Header.Get("X-MacProvider-Provider")),
		Retried:               0,
	}
	if b.relayBlind != nil {
		inputCap, outputCap := b.relayBlind.InputTokenUpperBound, b.relayBlind.MaxOutputTokens
		row.RequestedPrivacyMode = "relay_blind_required"
		row.EffectivePrivacyOutcome = b.relayBlind.Outcome
		row.RelayBlindEnvelopeDigest = b.relayBlind.EnvelopeDigest
		row.RelayBlindKeyRecordDigest = b.relayBlind.KeyRecordDigest
		row.RelayBlindKID = b.relayBlind.KID
		row.RelayBlindProviderBindingDigest = b.relayBlind.ProviderBindingDigest
		row.RelayBlindInputTokenUpperBound = &inputCap
		row.RelayBlindMaxOutputTokens = &outputCap
		row.PositiveVerificationExcluded = true
		row.RewardsExcluded = true
	}
	if b.ownerSelfTest {
		row.OwnerSelfTest = true
		row.PositiveVerificationExcluded = true
		row.RewardsExcluded = true
	}
	ctx, cancel := context.WithTimeout(context.Background(), requestLogWriteTimeout)
	defer cancel()
	if err := b.server.sourceEvidence.RecordNoDispatch(ctx, sourceevidence.ClosureInput{TerminalKind: terminalKind, Row: row}); err != nil {
		b.server.log.Warn().Err(err).Str("event", "source_evidence_closure_skipped").Msg("source evidence no-dispatch closure skipped")
		b.logBuyerFailure(status, msg)
	}
}

// logBuyerFailure mirrors the pre-refactor `logBuyerFailure` closure.
func (b *billingRecorder) logBuyerFailure(status int, msg string) {
	b.logRow("", status, nil, nil, msg, "", 0)
}

// logProviderRow mirrors the pre-refactor `logProviderRow` closure.
func (b *billingRecorder) logProviderRow(
	provider pool.Provider,
	status int,
	promptTok, completionTok *int64,
	errMsg, errCode string,
	retried int,
) error {
	return b.recordRow(provider.AssignedID, provider.ProviderID, provider.RuntimeSource, status, promptTok, nil, completionTok, errMsg, errCode, retried, nil, billing.FaultNone, nil)
}

func (b *billingRecorder) logProviderRowWithEstimateAndOutput(
	provider pool.Provider,
	status int,
	promptTok, completionTok *int64,
	errMsg, errCode string,
	retried int,
	estimatedCompTokens *int64,
	output *billing.SettlementOutput,
) error {
	return b.recordRow(provider.AssignedID, provider.ProviderID, provider.RuntimeSource, status, promptTok, nil, completionTok, errMsg, errCode, retried, estimatedCompTokens, billing.FaultNone, output)
}

func (b *billingRecorder) logProviderRowWithCacheEstimateAndOutput(
	provider pool.Provider,
	status int,
	promptTok, cachedPromptTok, completionTok *int64,
	errMsg, errCode string,
	retried int,
	estimatedCompTokens *int64,
	output *billing.SettlementOutput,
) error {
	return b.recordRow(provider.AssignedID, provider.ProviderID, provider.RuntimeSource, status, promptTok, cachedPromptTok, completionTok, errMsg, errCode, retried, estimatedCompTokens, billing.FaultNone, output)
}
