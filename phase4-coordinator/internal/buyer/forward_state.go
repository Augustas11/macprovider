package buyer

import (
	"net/http"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/poolmanifest"
	"github.com/augstar/macprovider-coordinator/internal/routing"
)

// forwardState collects the per-request state that the three transport
// loops mutate as they advance through retry attempts. M2-1c (this PR)
// threads this through three sequence-helper methods on *Server
// (forwardStreamSequence, forwardWSNonStreamSequence,
// forwardHTTPSequence) that share retry/failover/busy-marking
// decisions driven off transportResult flags + *forwardState. The
// three pre-refactor loop bodies at handleChatCompletions:1085-1170 /
// :1172-1257 / :1264-1356 collapse into thin dispatchers that call
// the appropriate sequence helper.
//
// Final-shape note: the M2-1B_DESIGN.md sketch referred to a single
// `forwardWithFailover` helper; M2-1c lands three transport-typed
// sequence helpers instead, because success/error/SSE rendering is
// genuinely different per transport (HTTP body read+write, SSE
// streaming, WS-tunneled bridge). The three helpers DO share the
// retry/failover/busy decision tree through *forwardState +
// transportResult flags — every retry-semantics edit now touches a
// single helper per transport, not three near-duplicate inline loop
// bodies. See audits/2026-06-10/REMAINING_WORK.md ARCH-1/CODE-1 for
// the "RESOLVED_DIFFERENTLY" status disposition.
//
// Shape locked in audits/2026-06-10/M2-1B_DESIGN.md §forwardState for retry
// state. SPEC-024 adds typed sticky outcome fields because cache billing must
// validate provider reports against the actual per-attempt sticky decision.
//
// Audit refs: REPO_AUDIT.md §3.1 item 3 (ARCH-1 / CODE-1),
// REMAINING_WORK.md M2-1.
type forwardState struct {
	// SPEC-042 R002/R005 tenant isolation. poolID is the selected Trusted
	// Pool ("" = global). poolMembers is the consistent membership snapshot
	// captured with poolGeneration at selection time (SPEC-042 R003 single
	// read). poolGeneration is re-validated as a dispatch fence (SPEC-042
	// R005) so a membership/revocation change between selection and dispatch
	// forces fresh selection instead of dispatching to a stale candidate.
	// poolGenSet distinguishes "no pool" from "generation 0".
	poolID      string
	poolMembers map[string]bool
	// shardRoute is the SPEC-051-R028 shard group route view captured at
	// selection; the slot queue re-applies it before reserving a queued
	// provider. The zero value (global) never admits a group head.
	shardRoute     shardGroupRoute
	poolGeneration uint64
	poolGenSet     bool
	// poolMinBinaryVersion is the selected pool's binary-version floor
	// (SPEC-042 R004), captured with the membership snapshot so the by-hand
	// dispatch paths (pinned/self-route/slot-queue) apply the same floor as
	// the ordinary filter. "" means no floor.
	poolMinBinaryVersion string
	// poolModelAllowlist is the selected pool's manifest model allowlist,
	// captured with the same pool snapshot as membership/generation. Empty
	// means no allowlist is configured.
	poolModelAllowlist []string
	// poolModelClass is the original request class used for Trusted Pool
	// model-allowlist authorization. It is intentionally not narrowed by
	// SPEC-018 tool-history routing, so a class alias cannot authorize a
	// partially allowlisted pool request.
	poolModelClass *config.ModelClassConfig
	// requestedModel and multiTurnToolHistory preserve the original request
	// predicate for slot-queue polling. A same-providerID reconnect may change
	// runtime class while queued, so polling must re-apply the SPEC-018 native
	// tool-history gate against the fresh provider session.
	requestedModel       string
	multiTurnToolHistory bool
	// nonStrictJSONSchema records a SPEC-019 §1a non-strict json_schema
	// request so a queued same-ID reconnect is re-checked against the CLI
	// capability gate.
	nonStrictJSONSchema bool
	toolSelection       *toolSelectionPolicy
	// toolCallsDroppedAccepted: the request declared tools under auto
	// tool_choice with no structured response_format, the only request a
	// provider may end in tool_calls_dropped (SPEC-018 §3.1.1).
	toolCallsDroppedAccepted bool
	hasVision                bool
	// poolRequiresSettlementEnforce is captured from the selected pool
	// snapshot. It is re-checked at the dispatch boundary so a coordinator
	// settlement-mode hot reload cannot downgrade an enforce-required pool
	// after selection but before provider relay.
	poolRequiresSettlementEnforce bool
	// poolManifestVersion and poolManifestCoreDigest are the SPEC-042 R006
	// routing-time labels of the manifest that authorized this route.
	poolManifestVersion    uint64
	poolManifestCoreDigest string
	// poolPriorManifestVersion/CoreDigest: the prior generation, set only
	// when it carries the requested pool model entry unchanged (#1816 F3).
	poolPriorManifestVersion    uint64
	poolPriorManifestCoreDigest string
	// SPEC-042-R004 external-runtime predicate inputs, captured from the same
	// consistent snapshot: the signed runtime allowlist, the pool creator's
	// account, and the creator-owned members.
	poolRuntimeAllowlist    []string
	poolCreatorAccountID    string
	poolCreatorOwnedMembers map[string]bool
	// SPEC-042-R015/R016 inputs of the same snapshot: the requested pool
	// model entry (nil unless the request names a pool/ id of this pool),
	// the creator's member attestations, and the members' recorded owner
	// accounts.
	poolModelEntry          *poolmanifest.PoolModelEntry
	poolAttestedMembers     []poolmanifest.AttestedMember
	poolMemberOwnerAccounts map[string]string
	// settlementTrailersNegotiated mirrors the recorder: the gateway
	// advertised signed settlement finality under the service token. A pool
	// route selects an external-runtime member only when it is set
	// (SPEC-022 R-12.8, E2E-F10).
	settlementTrailersNegotiated bool
	// routeSnapshotV2Negotiated: the gateway also settles route_snapshot_v2
	// finality. A pool-model route and an R016 attested member are pinned
	// to v2 and need it (#1816 VM A-1).
	routeSnapshotV2Negotiated bool
	// engineClass is the SPEC-042-R014 buyer engine selection, captured at
	// selection so the slot-queue poll re-applies it. "" means none.
	engineClass string

	// routingDone is the wall-clock at which the current provider was
	// selected. Updated on every advanceToNextProvider so the
	// request_log.routing_ms column reflects the latest routing
	// decision, not the original one (the audit-cited invariant —
	// the billing ledger keys routing_ms off the last selection).
	routingDone time.Time

	// queueWait records coordinator-side slot-queue wait time for the
	// active provider attempt. Queue delay is buyer-visible routing
	// latency, not provider billable work; request_log writes it
	// separately from token settlement so expired queued requests
	// remain non-billable.
	queueWait time.Duration

	// phaseTiming carries per-request spans that the gateway copies into
	// its completion log. It is kept with forwardState because retries and
	// failover already mutate the active route through this struct.
	phaseTiming requestPhaseTiming

	// slotReservationsEnabled is true for real chat forwarding requests.
	// Direct unit-test calls into selectProviderExcluding leave it false so
	// helper-level assertions do not retain request-scoped capacity leases.
	slotReservationsEnabled bool

	// queuedSlotProviderID is the slot key (slotKey) of the seat routing
	// reserved; for a provider without a warm set it is the provider id. It
	// is set when routing reserves a provider slot for
	// this request, either directly at selection time or after the slot queue
	// observes a recovered provider slot. It is released when the provider
	// has accepted the request (WS relay start / HTTP headers), so in-flight
	// occupancy comes from the Mac heartbeat instead of double-counting a
	// coordinator lease against slots_free. Failover/retry also releases
	// before selecting the next route.
	queuedSlotProviderID string

	// slotConsumedOnAccept is set when noteProviderAcceptedRequest decrements
	// the pool snapshot. Reconcile/defer restore that one slot (+1) and MUST
	// NOT republish the route-time slots_free hint. consumedProviderID /
	// consumedAssignedID survive failover so the prior Mac is restored
	// before the next route is selected.
	slotConsumedOnAccept bool
	consumedProviderID   string
	consumedAssignedID   string
	// consumedServedModelID is the served model the consumed seat was booked
	// for (pool.ConsumeForwardedSlotBooked, SPEC-002-R011); empty for a
	// provider without a warm set.
	consumedServedModelID string
	// acceptedOnUnconfirmedOccupancy records that the latest accepted
	// attempt took its seat while the coordinator, not a Mac report, owned
	// that provider's occupancy (pool.ConsumeForwardedSlotDetailed).
	acceptedOnUnconfirmedOccupancy bool

	// queueFullRequeueUntil bounds how long provider error_queue_full
	// refusals may send this request back to the same provider's slot queue.
	// Set at the first refusal to one slot-queue deadline; a refusal after it
	// excludes the provider like any other fault.
	queueFullRequeueUntil time.Time

	// capacityRefused records that a provider refused this request for
	// capacity (error_queue_full or relay backpressure). A later selection
	// that finds no route sheds as a SPEC-006 §7.8 capacity 429, not 503.
	capacityRefused bool

	// capacityShed429Negotiated records that the caller sent
	// capacityShed429CapabilityHeader, so a capacity shed is written as
	// the SPEC-006 §7.8 429 rather than the pre-#1906 503.
	capacityShed429Negotiated bool

	// explicitRetries is the retry counter the request_log.retried
	// column and the shouldRetry caps key off. Incremented by
	// advanceToNextProvider exactly once per advance; failover
	// (failoverCandidate) does NOT bump it — failover is a same-
	// attempt re-route, not a retry, per server.go pre-refactor
	// behaviour at lines 1119-1143 and 1217-1237.
	explicitRetries int

	// faultedProviders is the count of providers we've moved off due
	// to a transport-level fault (timeout, disconnect, queue full,
	// HTTP error). shouldRetry's fault-cap branch keys off this.
	// Bumped by advanceToNextProvider; failover does NOT bump it.
	faultedProviders int

	// faultedRoutes tracks the cross-loop "this route already failed
	// in an earlier loop" set. The HTTP loop seeds its `excluded`
	// from this so a WS loop that exhausted its options doesn't
	// re-pick the same WS routes in the HTTP fallback path. Pre-1a
	// behaviour at server.go:1083-1084 / :1108 / :1190 / :1216 /
	// :1260-1262 — preserved here verbatim.
	faultedRoutes map[string]struct{}

	// provider is the currently-active provider. Mutates on every
	// advance (failover or retry). The three forwardFn closures read
	// state.provider to drive their dispatch.
	provider pool.Provider

	// legacyModelAdmissionRouteGeneration is the durable provider admission
	// generation observed by the route eligibility decision for an unbound
	// legacy provider. The dispatch/snapshot guard rechecks this exact value
	// so an offer that lands after selection cannot be treated as fresh legacy
	// evidence.
	legacyModelAdmissionRouteProviderID string
	legacyModelAdmissionRouteGeneration uint64
	legacyModelAdmissionRouteSet        bool

	// dailyKey is the UTC YYYY-MM-DD bucket snapshot captured ONCE at
	// request start (handleChatCompletions, derived from startedAt
	// for atomic snapshot at the UTC-midnight boundary) and reused by
	// every retry attempt's seedForRequestWithKey derivation. This preserves
	// FR-SR-17 reproducibility for requests that span UTC midnight:
	// the daily-key component of (request_id, daily_key) → seed stays
	// sticky to the request, not to wall-clock time at the per-attempt
	// derivation point. (Each retry attempt's request_id IS distinct
	// — advanceToNextProvider rolls a fresh uuid per advance — so the
	// per-attempt seed values differ; what survives midnight is the
	// daily-key bucket each derivation consumes.) The bucket value
	// is NOT emitted as its own log field; downstream auditors
	// reproduce the seed by reading the request_log row's start
	// timestamp (which uses the same UTC date) and feeding it back
	// through seedForRequestWithKey alongside the per-attempt
	// request_id. Issue #266 T1 safety/correctness item.
	dailyKey string

	// estimatedTokens is the prompt-token estimate captured ONCE at
	// request start. The retry routing-decision log's PreflightResult
	// field is derived from this (vs s.preflightThreshold + whether
	// s.preflight is wired): when preflight ran, the just-selected
	// provider was accepted by it (else selectProviderExcluding would
	// have returned an error before afterAdvance fired); when
	// preflight was skipped (low estimate OR no preflight func), the
	// label is "not_applicable". Issue #266 T1 R1 audit MEDIUM fix.
	// #1570: this is the billed fallback estimate (bytes/4); routing,
	// preflight labels and route evidence use routingEstimatedTokens.
	estimatedTokens int
	// routingEstimatedTokens is the SPEC-006 §7.2.1 context-fit estimate
	// selectProviderExcluding routes and preflights on.
	routingEstimatedTokens int
	// perfHold defers the SPEC-002-R005 observation of an attempt recorded
	// before its body is written (the pre-#1690 non-streaming order) until
	// the write succeeds; pendingPerf holds it meanwhile.
	perfHold    bool
	pendingPerf *routing.PerfObservation
	// perfPinned marks a request that pins its provider
	// (X-MacProvider-Provider / X-MacProvider-Session): it feeds no
	// SPEC-002-R005 observation, because the buyer chose the target.
	perfPinned bool

	stickyResult     string
	stickyMissReason string

	// routeDecision is the SPEC-002-R006 phase decision of the latest ranked
	// selection; nil for pinned and slot-queue selections.
	routeDecision *routeDecision

	// conversationKeyed is true when the provider received a conversation key,
	// sticky or cache-only. The provider's reuse under that key is creditable
	// (SPEC-005-R014), also when its sticky affinity has expired.
	conversationKeyed bool
	// conversationKeyWithheld is true when forwardWS dispatched without the
	// request's conversation_key (providerAcceptsConversationKey, #1998). The
	// provider had no key, so it cannot hold a creditable prefix-cache hit.
	conversationKeyWithheld bool

	// declaredFunctionNames is the buyer-declared tools[] function.name set.
	// Used to recover Qwen function-XML that leaked into message.content when
	// the provider CLI failed to close </tool_call> (Pi then never runs bash).
	declaredFunctionNames map[string]struct{}
}

func newForwardState(startedAt time.Time) *forwardState {
	state := &forwardState{
		routingDone:             startedAt,
		faultedRoutes:           map[string]struct{}{},
		slotReservationsEnabled: true,
		// Snapshot the UTC daily-key bucket from startedAt (NOT a
		// second s.now() call) so the request-start timestamp and the
		// routing-seed bucket agree on the exact UTC-midnight boundary.
		// Without this, a long-running retry that crosses UTC midnight
		// produces a different seed than the first attempt, breaking
		// FR-SR-17 reproducibility for the request. Issue #266 T1,
		// R1 ARCHITECT audit LOW fix (atomic snapshot).
		dailyKey: startedAt.UTC().Format("2006-01-02"),
		// estimatedTokens is populated once the body is read + validated;
		// retry-path PreflightResult derivation reads it.
	}
	state.phaseTiming.init(startedAt)
	return state
}

// cacheCreditEligible reports whether provider-reported cached prompt tokens
// may be credited: a conversation key reached the provider.
func (state *forwardState) cacheCreditEligible() bool {
	return state != nil && !state.conversationKeyWithheld &&
		(state.stickyResult == "hit" || state.conversationKeyed)
}

// markConversationCacheOnly credits cache-only keys on HTTP dispatch; forwardWS
// sets conversationKeyed for each provider it dispatches to.
func (state *forwardState) markConversationCacheOnly(headers http.Header) {
	if state == nil || strings.HasPrefix(strings.TrimSpace(headers.Get("X-MacProvider-Internal-Conv")), "conv:") {
		return
	}
	state.conversationKeyed = strings.HasPrefix(strings.TrimSpace(headers.Get("X-MacProvider-Internal-Conv-Cache")), "conv:")
}
