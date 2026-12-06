package buyer

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"io"
	"math"
	mrand "math/rand"
	"net"
	"net/http"
	"net/netip"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/computeintegrity"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/fleetcache"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/poolmanifest"
	"github.com/augstar/macprovider-coordinator/internal/providerhttp"
	"github.com/augstar/macprovider-coordinator/internal/relayblind"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	"github.com/augstar/macprovider-coordinator/internal/routing"
	"github.com/augstar/macprovider-coordinator/internal/routing/sticky"
	"github.com/augstar/macprovider-coordinator/internal/sourceevidence"
	"github.com/augstar/macprovider-coordinator/internal/tier2"
	"github.com/augstar/macprovider-coordinator/internal/trustpool"
	"github.com/augstar/macprovider-coordinator/internal/versionfloor"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
	"github.com/go-chi/chi/v5"
	"github.com/google/uuid"
	"github.com/rs/zerolog"
)

var errBodyTooLarge = errors.New("upstream response body too large")

const (
	maxToolCallArgumentsBytes          = 1_048_576
	maxToolCallArgumentsResponseBytes  = 2_097_152
	maxToolCallArgumentsDepth          = 32
	maxJSONSchemaBytes                 = 16_384
	maxJSONSchemaDepth                 = 32
	maxToolResultBytes                 = 256 * 1024
	maxToolResultsAggregateBytes       = 1_048_576
	maxAssistantToolCalls              = 128
	maxSettlementTerminalTimestampSkew = time.Minute
	settlementMetadataHeaderName       = "X-MacProvider-Settlement-Metadata"
	effectiveMaxOutputTokensHeader     = "X-MacProvider-Internal-Max-Output-Tokens"
	providerMaxOutputTokensHeader      = "X-MacProvider-Max-Output-Tokens"
	receiptTerminalStateTSHeaderName   = "X-MacProvider-Receipt-Terminal-State-TS-Unix-MS"
)

// spec018RetryableByCode enumerates the explicit retryability of every
// buyer-visible error code. A code absent from this table falls through to
// Go's zero value (false) via spec018Retryable, so transient availability
// codes MUST be listed here explicitly or they wrongly report non-retryable.
// See SPEC-006 §5.2: transient availability/timeout codes are retryable=true;
// permanent/client (validation, capacity, shape) codes are retryable=false.
var spec018RetryableByCode = map[string]bool{
	// Transient availability/timeout — the buyer should retry (SPEC-006 §5.2).
	"no_provider_available":         true,
	"provider_error":                true,
	"provider_timeout":              true,
	"provider_disconnected":         true,
	"provider_failed":               true,
	"provisional_quota_exceeded":    true, // 429, ships Retry-After: 3600 (writeErrorTypedParam)
	"preflight_rejected":            true, // 503, all providers rejected/timed out during preflight
	"idempotency_unavailable":       true, // 503, durable request logging unavailable
	"fleet_cache_purge_unavailable": true, // 503, durable purge authority/status storage unavailable
	// 503, #768: every candidate for the model is below its minimum binary
	// version. Retryable — the fleet self-updates, so the same request can
	// succeed once a provider upgrades and reconnects.
	"model_version_floor_unmet":   true,
	"vision_capacity_unavailable": true,
	"rate_limited":                true, // 429, Tier-2 disclosure endpoints already ship Retry-After: 1
	// SPEC-050-R007/R014 allowance admission. Exhaustion lasts until the
	// next 00:00 UTC refresh (X-RateLimit-Reset); an unavailable admission
	// store is transient.
	"allowance_exhausted":   false,
	"quota_exhausted":       false,
	"insufficient_balance":  false,
	"allowance_unavailable": true,
	// BYOM admission states below settlement_capable are intentionally
	// terminal for the current request: retrying the same paid route must not
	// imply earning or catalog-priced settlement.
	"byom_non_settlement_unavailable": false,
	// SPEC-042 R005/R010 tenant isolation.
	"pool_state_stale":                     true,  // 409, pool membership changed during routing; re-select
	"pool_unavailable":                     false, // 503, unknown/unauthorized/disabled/non-active pool; same request must not be retried unchanged
	"pool_policy_stale":                    true,  // 503, authorized pool policy/status freshness expired; retry after refresh
	"pool_no_eligible_member":              false, // 503, no member satisfies the pool; same reservation must not be retried
	"pool_provider_capability_unsatisfied": false, // 503, pool members exist but no current session advertises pool support
	"pool_binary_too_old":                  false, // 503, members exist but all below the pool binary floor; retry cannot make a binary newer
	"pool_model_not_allowed":               false, // 400, requested model is outside the selected pool manifest allowlist
	"pool_attestation_unsatisfied":         false, // 503, pool members exist but none satisfy the required attestation tier
	"pool_encrypted_leg_unsatisfied":       false, // 503, pool members exist but none satisfy the encrypted provider-leg requirement
	"pool_settlement_mode_unsatisfied":     false, // 503, pool members exist but none satisfy enforce-mode settlement prerequisites
	// SPEC-006-R016 / SPEC-042-R014 buyer engine selection.
	"engine_unavailable":       false, // 503, the selected engine cannot serve this route; never served by another engine
	"invalid_engine_selection": false, // 400, internal engine header outside the closed runtime classes
	// Permanent/client errors — retrying will not help (SPEC-006 §5.2).
	"model_not_found":                                         false,
	"request_canceled":                                        false,
	"context_exceeds_capacity":                                false,
	"context_length_exceeded":                                 false,
	"unsupported_content_shape":                               false,
	"unsupported_media":                                       false,
	"invalid_image_input":                                     false,
	"image_input_too_large":                                   false,
	"invalid_request":                                         false,
	"invalid_internal_max_output_tokens":                      false,
	"invalid_json":                                            false,
	"byte_cap_exceeded":                                       false,
	"response_byte_cap_exceeded":                              false,
	"malformed_tool_call_final_json":                          true,
	"provider_stream_downgraded":                              true,
	"json_schema_missing_name":                                false,
	"json_schema_missing_schema":                              false,
	"json_schema_invalid_name":                                false,
	"json_schema_non_strict_unsupported":                      false,
	"streaming_json_schema_unsupported":                       false,
	"streaming_json_object_unsupported":                       false,
	"json_schema_unsupported_keyword":                         false,
	"json_schema_strict_requires_additional_properties_false": false,
	"json_schema_strict_requires_all_properties_required":     false,
	"json_schema_invalid_const_or_enum_type":                  false,
	"json_schema_too_deep":                                    false,
	"json_schema_too_large":                                   false,
	"request_content_encoding_unsupported":                    false,
	"malformed_json_response":                                 true,
	"json_schema_validation_failed":                           true,
	"request_body_too_large":                                  false,
	"request_too_large":                                       false,
	"tool_result_too_large":                                   false,
	"tool_results_aggregate_too_large":                        false,
	"tool_call_arguments_too_large":                           false,
	"tool_call_arguments_aggregate_too_large":                 false,
	"messages_too_long":                                       false,
	"too_many_tool_calls":                                     false,
	"invalid_tool_call_id":                                    false,
	"tool_call_id_not_found":                                  false,
	"duplicate_tool_call_id":                                  false,
	"tool_call_result_out_of_order":                           false,
	"unsupported_modelID_for_multi_turn":                      false,
	"tools_unsupported_for_model":                             false,
	"tool_grammar_provider_unavailable":                       true,
	// Round-2 3-lane re-audit sweep of PR #548: the codes below were
	// emitted (writeError/writeErrorWithParam/routeError literal call
	// sites) but had no explicit entry, relying on Go's map zero-value
	// (false) — the exact shape H1/H-R2 warned about. Each was reviewed
	// against the sweep's rule (does the path set a Retry-After/reset
	// header, or does the message promise "retry"/"temporarily"?); none
	// do, so false is confirmed correct and now explicit rather than
	// implicit. TestCoordinatorErrorCodeCompleteness enforces every
	// emitted code has an explicit entry going forward.
	"catalog_not_found":                false, // resource lookup, permanent
	"provider_not_found":               false, // config/admin lookup, permanent
	"provider_response_too_large":      false, // cap-violation family (response_byte_cap_exceeded sibling)
	"not_found":                        false, // internal settlement-finality lookup, coordinator-authorization gated
	"unauthorized":                     false, // internal/coordinator-authorization errors, not a buyer retry signal
	"request_log_failed":               false, // internal durable-logging fault, ambiguous — not an availability signal
	"settlement_finality_failed":       false, // internal settlement-finality fault, coordinator-authorization gated
	"settlement_receipt_lookup_failed": false, // internal buyer-receipt lookup fault, coordinator-authorization gated
	"forbidden":                        false, // internal settlement-receipt ownership denial, coordinator-authorization gated
	"idempotency_key_body_mismatch":    false, // client reused Idempotency-Key with a different body
	"idempotency_key_replayed":         false, // request already recorded, not an error to retry
	"idempotency_reservation_failed":   false, // internal store-contention fault, ambiguous
	"malformed_settlement_stream":      false, // internal settlement-protocol fault
	"tool_call_final_close_failed":     false, // validation-shape error, permanent
	"malformed_tool_call":              false, // validation-shape error, permanent
	"stream_output_exceeded":           false, // cap-violation family, same bucket as response_byte_cap_exceeded
	"session_ended":                    false, // pinned session no longer exists, permanent
	// Tier-2 attestation/security-policy codes: conservatively false.
	// tier2_hash_verified_required / tier2_encrypted_leg_required /
	// tier2_attestation_required ("no attested/encrypted/hash-verified
	// provider available") are structurally availability-shaped, but
	// reclassifying a security-policy code requires SPEC-015 context this
	// sweep does not have — a wrong call here has different risk
	// characteristics than an availability code, so left false pending a
	// dedicated SPEC-015 review rather than guessed at here.
	"tier2_hash_verified_required":    false,
	"tier2_encrypted_leg_required":    false,
	"tier2_attestation_required":      false,
	"tier2_hard_pin_predicate_failed": false,
	"tier2_hash_mismatch":             false,
	"tier2_aead_decrypt_failed":       false,
	"tier2_output_encoding_invalid":   false,
	// Round-3 codex re-audit: an independent write-site sweep found these
	// three emitted but present in neither this map nor the round-2
	// completeness test's inventory (autotune_feeds.go:120's sibling
	// rate_limited entry above was already covered; :124 was not).
	"autotune_feed_not_found":          false, // Tier-2 feed disabled/unconfigured, permanent
	"invalid_tools":                    false,
	"invalid_tool_choice":              false,
	"unsupported_tool_choice":          false,
	"unsupported_tool_schema":          false,
	"tool_selection_validation_failed": false, // guaranteed tool selection the output broke; the same request fails the same way
	"tool_calls_dropped":               false, // SPEC-018 §3.1.1: billed completed turn whose tool calls were all dropped
	"pool_status_not_found":            false, // pool status lookup is non-enumerating for unknown/unauthorized pools
	"pool_status_unavailable":          true,  // transient durable status reconstruction/read fault
	"pool_policy_not_found":            false, // pool policy lookup is non-enumerating for unknown/unauthorized pools
	"pool_policy_unavailable":          true,  // transient durable policy reconstruction/read fault
	// route_snapshot_failed is a pre-dispatch durable-store write failure
	// (route_snapshot.go:149) — a retry can succeed once storage recovers,
	// unlike the other internal-fault codes above which are left false.
	"route_snapshot_failed": true,
}

func spec018Retryable(code string) bool {
	return spec018RetryableByCode[code]
}

type Server struct {
	buyerOwnership BuyerOwnershipLookup
	pool           *pool.Registry
	// trustPools holds SPEC-042 Trusted Pool membership/revocation state.
	// Nil unless WithPoolMembership is supplied. Without a pool authority
	// header, default deployments stay byte-identical; with one, nil fails
	// closed so pool-selected traffic cannot downgrade to global routing.
	trustPools           *trustpool.Registry
	trustPoolStatusStore *trustpool.Store
	// poolModelPricingBounds is the SPEC-005-R015 configured pool-model
	// pricing bounds source; nil fails every pool model closed.
	poolModelPricingBounds func() *poolmanifest.PoolModelPricingBounds
	// poolRejectionTimingFloor is the SPEC-043-R007 active minimum for
	// pool_unavailable rejection paths. Zero defaults to 50 ms.
	poolRejectionTimingFloor time.Duration
	log                      zerolog.Logger
	// ownershipLookupRefusals and ownedProviderRefusals count buyer-ownership
	// refusals (SPEC-002-R008) by cause.
	ownershipLookupRefusals        atomic.Int64
	ownedProviderRefusals          atomic.Int64
	createdAt                      int64
	preflight                      PreflightFunc
	preflightThreshold             int
	preflightTimeout               time.Duration
	recoveryBackoff                time.Duration
	recoveryMaxRetries             int
	recoveryProbe                  bool
	breakerThreshold               int
	breakerWindow                  time.Duration
	relay                          RelayFunc
	settlementRelay                SettlementRelayFunc
	admission                      *providerws.AdmissionManager
	modelAdmissionStore            providerws.ModelAdmissionStore
	modelAdmissionRouteGuard       ModelAdmissionRouteGuard
	modelAdmissionLegacyRouteCache sync.Map
	// intakeObserver receives unmatched-model requests (SPEC-017 v0.2.1
	// §5.2b.2); nil disables the hook.
	intakeObserver    IntakeObserver
	intakeExcluded    map[string]struct{}
	requestTimeout    time.Duration
	failoverEnabled   bool
	failoverTimeout   time.Duration
	defaultObjective  string
	tiebreakRandomize bool
	tiebreakEpsilon   float64
	// perf is the SPEC-002-R005 measured-performance store; routeMetrics
	// counts SPEC-002-R007 selections (nil = not wired).
	perf         *routing.PerfStore
	routeMetrics RouteSelectionMetrics
	// routingMu guards defaultObjective, modelClasses, visionQualifications,
	// and minProviderThroughput, which are hot-swapped on SIGHUP when routing
	// config changes (issue #266 T1 + min_provider_throughput_tps).
	// Pre-SIGHUP readers (handleModels iteration at modelEntry build;
	// resolveModelClass/objectiveForRequest per-request hot paths;
	// providerMeetsRoutingQuality) MUST take a read lock or use the snapshot
	// accessors below — never read those fields directly outside the routingMu
	// critical section.
	routingMu            sync.RWMutex
	modelClasses         map[string]config.ModelClassConfig
	visionQualifications []config.VisionQualificationConfig
	// buyerUXConformance caps /v1/models capabilities by each model's
	// buyer-UX conformance record (SPEC-023 §16.11), keyed by lower-case model id.
	buyerUXConformance map[string]buyerUXCapabilities
	// buyerUXConformanceSHA256 is the SHA-256 of the record file in force.
	buyerUXConformanceSHA256 string

	maxRetries             int
	retryPerAttemptTimeout time.Duration
	maxFaultedPerRequest   int
	stickyEnabled          bool
	stickyTTL              time.Duration
	stickyMaxEntries       int
	stickyMap              *sticky.Map
	swarmAffinityMap       *sticky.Map
	// stickyMismatchLimiter throttles the sticky_account_mismatch
	// warn-log per conversation_key to defend against hostile-gateway
	// log flooding. Issue #266 T1 operational-hygiene item.
	stickyMismatchLimiter *stickyMismatchLimiter
	operatorKey           string
	gatewayServiceToken   string
	// ciProbeAccounts are the SPEC-036 FR-20 verification accounts, reused
	// per provider like returning buyers (compute_integrity_probe.go).
	ciProbeAccounts       computeIntegrityProbeAccounts
	requireGatewayContext bool
	tier2Mu               sync.RWMutex
	tier2                 config.Tier2Config
	// modelVersionFloors is the #768 per-model minimum-binary-version map
	// (model_id -> minimum version). Read-only after construction; nil/empty
	// means no floors, which is byte-identical to pre-#768 routing.
	modelVersionFloors      map[string]string
	reqLog                  requestLogInserter
	reqLogStore             *requestlog.Store
	fleetCache              *fleetcache.Store
	dispatchFleetCachePurge func(fleetcache.Purge)
	sourceEvidence          *sourceevidence.Store
	provisionalWeight       float64
	maxChatBodyBytes        int64
	recovering              sync.Map
	poolCheckMu             sync.Mutex
	poolCheckLast           map[string]time.Time
	poolReadinessSources    map[string]receiptKeysBucket
	poolReadinessLimiters   map[string]receiptKeysBucket
	poolCheckMaxEntries     int
	poolCheckTTL            time.Duration
	receiptKeysMu           sync.Mutex
	receiptKeysLimiters     map[string]receiptKeysBucket
	receiptKeysMaxEntries   int
	receiptKeysTTL          time.Duration
	publicTrustPoolWork     chan struct{}
	streamingDowngrade      *streamingDowngradeStore
	streamingTiming         *streamingTimingCollector
	slotQueue               *slotQueue
	slotQueueDeadline       time.Duration
	slotQueuePollInterval   time.Duration
	minProviderThroughput   float64
	// trustedProxies is the parsed CIDR set whose X-Forwarded-For /
	// X-Real-IP headers the rate-limit keying honors. Pre-parsed at
	// construction (config.go TrustedProxyPrefixes) so the hot path
	// never re-parses. Default loopback-only — see WithTrustedProxies.
	// Issue #125.
	trustedProxies []netip.Prefix
	// economicsMu makes the request pricing inputs (billingCfg,
	// billingSnapshotID, rateCardUSDPerM) and the served signed feed bytes
	// switch as ONE step (SPEC-005-R013 I2). Readers: economicsSnapshotForModel
	// and rateCardServeSnapshot, which take nothing else but billingMu /
	// autotuneFeedsMu and never run under the ws release read lock. Writer:
	// SetBillingConfig / PublishEconomics / the SetAutotuneFeeds commit, pure
	// in-memory assignments only. Lock order: ws release write lock →
	// economicsMu → billingMu | autotuneFeedsMu; never reversed.
	economicsMu       sync.RWMutex
	billingMu         sync.RWMutex
	billing           *billing.Store
	billingCfg        config.RewardsConfig
	billingSnapshotID int64
	rateCardUSDPerM   float64
	autotuneFeedsMu   sync.RWMutex
	autotuneFeeds     AutotuneFeeds
	// autotuneFeedsObserver is notified after every runtime feed publish
	// (SPEC-010 v1.7 R007 index rebuild on SIGHUP).
	autotuneFeedsObserver func(AutotuneFeeds, func())
	now                   func() time.Time
	version               string
	// terminalObserver is the #766 arbiter observation seam. Nil in
	// production — no Option sets it and nothing in the serving path reads
	// the arbiter's state; the production surface is the warn logs plus the
	// package counters in terminal_arbiter.go. Tests set it directly to
	// assert per-request claim/row ordering, which is not otherwise
	// reachable because the arbiter is owned by a request-scoped recorder.
	terminalObserver                 func(*requestTerminal)
	relayBlind                       *relayBlindService
	privacyAuthority                 *relayblind.PrivacyAuthority
	privacyClassEnabled              bool
	settlementReceiptRecoveryMu      sync.Mutex
	settlementReceiptRecoveryPending []settlementReceiptRecoveryItem
	settlementReceiptRecoveryKeys    map[string]struct{}
	settlementReceiptRecoveryWorkers int
	settlementReceiptPersist         settlementReceiptPersistFunc
	// settlementPoolLabelRecord stamps SPEC-042 R006 labels (a test seam);
	// settlementPoolLabelRetries counts background label retries in flight.
	settlementPoolLabelRecord  settlementPoolLabelRecordFunc
	settlementPoolLabelRetries atomic.Int32
}

type receiptKeysBucket struct {
	tokens float64
	last   time.Time
}

type PreflightResult struct {
	Accepted bool
	Reason   string
}

type PreflightFunc func(provider pool.Provider, requestID string, estimatedTokens int, timeout time.Duration) (PreflightResult, bool, error)
type RelayFunc func(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool) (*providerws.RelayStream, error)
type SettlementRelayFunc func(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool, settlement *providerws.SettlementReceiptMetadata) (*providerws.RelayStream, error)
type RelayBlindRelayFunc func(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool, relayContext providerws.RelayBlindDispatchContext) (*providerws.RelayStream, error)

type Option func(*Server)

func applyTier2OutputGuard(guard *tier2.PillarDGuard, output []byte) ([]byte, string, error) {
	filtered, err := guard.CheckNonStreamingBody(output)
	if err != nil {
		return nil, "tier2_output_encoding_invalid", err
	}
	return filtered, "", nil
}

type requestLogInserter interface {
	Insert(context.Context, requestlog.Row) error
	InsertForAccount(context.Context, requestlog.AuthenticatedAccount, requestlog.Row) error
}

type wsForwardResult string

type requestLogAttempt struct {
	PromptTokens        *int64
	CachedPromptTokens  *int64
	CompletionTokens    *int64
	Status              int
	Error               string
	ErrorCode           string
	EstimatedCompTokens *int64
	FaultFlag           string
	SettlementOutput    *billing.SettlementOutput
	SettlementReceipt   string
	Logged              bool
}

const (
	maxRequestLogUsageTokens     = int64(10000000)
	maxUpstreamResponseBodyBytes = int64(16 << 20)
	requestLogWriteTimeout       = 6 * time.Second
	// Receipt verification is recoverable after provider credit and attempt
	// output are durable. Keep its synchronous budget short so transient money
	// DB pressure cannot hold an already-complete buyer response for the full
	// request-log write budget; bounded background recovery gets fresh 6s tries.
	settlementReceiptSynchronousTimeout = time.Second
	// Keep pre-dispatch route snapshot pressure bounded with enough headroom for
	// the gateway to return OpenRouter-facing capacity sheds inside the TTFT SLO.
	routeSnapshotDispatchTimeout = 1400 * time.Millisecond
	slotQueueDefaultMaxPending   = 4
	// One 30B decode is ~3–10s. A 3s deadline sheds wholesale while the Mac
	// is still working; 10s covers one decode after dispatch-release.
	slotQueueDefaultDeadline     = 10 * time.Second
	slotQueueDefaultPollInterval = 25 * time.Millisecond
	// SPEC-006 §7.8 capacity shed: retryable 429, SPEC-006 §5.2 type, and
	// the same one-second backoff the gateway uses for no_provider_available.
	capacityShedErrorType         = "rate_limit_exceeded"
	capacityShedRetryAfterSeconds = "1"
	// capacityShed429CapabilityHeader is how a gateway that handles the
	// capacity 429 opts in. Without it the coordinator answers a capacity
	// shed with the pre-#1906 503 no_provider_available, because an older
	// gateway settles an unknown 429 as a provider error. It only changes
	// the status shape of the caller's own request, so it is not gated on
	// the service token.
	capacityShed429CapabilityHeader = "X-MacProvider-Capacity-Shed-429"
	// decodeProgressCapabilityHeader is how a gateway that consumes decode
	// progress opts in (SPEC-001-R015, SPEC-006-R026). Only then does an
	// incremental stream carry decodeProgressSSEComment lines, at most one per
	// decodeProgressMinInterval, while the provider holds a tool call. Like
	// the capacity-shed header it changes only the caller's own stream, so
	// it is not gated on the service token.
	decodeProgressCapabilityHeader = "X-MacProvider-Decode-Progress"
	decodeProgressSSEComment       = ": macprovider-decode-progress\n"
	decodeProgressMinInterval      = time.Second
)

const (
	wsForwardComplete                      wsForwardResult = "complete"
	wsForwardFailed                        wsForwardResult = "failed"
	wsForwardQueueFull                     wsForwardResult = "queue_full"
	wsForwardTimedOut                      wsForwardResult = "timed_out"
	wsForwardCancelled                     wsForwardResult = "cancelled"
	wsForwardUnavailable                   wsForwardResult = "unavailable"
	wsForwardProviderDisconnected          wsForwardResult = "provider_disconnected"
	wsForwardProviderDisconnectedCommitted wsForwardResult = "provider_disconnected_committed"
	// wsForwardContextExceeded is a pre-commit streaming
	// error_context_exceeded: the request, not the provider, is at fault,
	// so it renders the non-streaming 413 context_exceeds_capacity and is
	// neither retried nor breaker-qualifying.
	wsForwardContextExceeded wsForwardResult = "context_exceeded"
	// wsForwardRequestTooLarge is a request whose inference_request frame
	// exceeds the selected provider's WebSocket message limit
	// (SPEC-001-R012). Nothing was sent and the provider session is intact;
	// it renders 413 request_too_large and is neither retried nor
	// breaker-qualifying.
	wsForwardRequestTooLarge wsForwardResult = "request_too_large"
	// wsForwardEntryNotLoaded is a warm-set entry's model_not_loaded answer
	// before any byte reached the buyer (SPEC-002-R011): the entry is closed
	// until its next heartbeat and the request fails over like queue-full,
	// without the queue-full hold and without a breaker fault.
	wsForwardEntryNotLoaded wsForwardResult = "entry_not_loaded"
)

const providerFrameTooLargeMessage = "Request is too large for the selected provider's transport"

type breakerFault string

const (
	breakerFaultDeadWS              breakerFault = "dead_ws_mid_inference"
	breakerFaultRelayTimeout        breakerFault = "relay_timeout_mid_inference"
	breakerFaultZeroTokenCompletion breakerFault = "zero_token_completion"
	breakerFaultHTTPStreamDead      breakerFault = "http_stream_disconnected_mid_inference"
	breakerFaultHTTPStreamTimeout   breakerFault = "http_stream_timed_out_mid_inference"
	// breakerFaultProviderCancel is a provider that ended a stream
	// "cancelled" while the buyer was still connected.
	breakerFaultProviderCancel breakerFault = "provider_cancelled_mid_inference"
	// breakerFaultRepeatedEntryNotLoaded is a warm-set entry that keeps
	// answering model_not_loaded while advertised warm (SPEC-002-R011).
	breakerFaultRepeatedEntryNotLoaded breakerFault = "repeated_warm_entry_model_not_loaded"
)

func WithPreflight(fn PreflightFunc) Option {
	return func(s *Server) {
		s.preflight = fn
	}
}

func WithPreflightConfig(thresholdTokens int, timeout time.Duration) Option {
	return func(s *Server) {
		if thresholdTokens > 0 {
			s.preflightThreshold = thresholdTokens
		}
		if timeout > 0 {
			s.preflightTimeout = timeout
		}
	}
}

func WithRecoveryConfig(backoff time.Duration, maxRetries int, enabled bool) Option {
	return func(s *Server) {
		if backoff > 0 {
			s.recoveryBackoff = backoff
		}
		if maxRetries > 0 {
			s.recoveryMaxRetries = maxRetries
		}
		s.recoveryProbe = enabled
	}
}

func WithBreakerConfig(threshold int, window time.Duration) Option {
	return func(s *Server) {
		if threshold > 0 {
			s.breakerThreshold = threshold
		}
		if window > 0 {
			s.breakerWindow = window
		}
	}
}

func WithFailoverConfig(enabled bool, timeout time.Duration) Option {
	return func(s *Server) {
		s.failoverEnabled = enabled
		if timeout > 0 {
			s.failoverTimeout = timeout
		}
	}
}

func WithRoutingConfig(cfg config.RoutingConfig) Option {
	return func(s *Server) {
		s.SetSlotQueueConfig(
			cfg.SlotQueueMaxPendingPerProvider,
			time.Duration(cfg.SlotQueueDeadlineS)*time.Second,
			time.Duration(cfg.SlotQueuePollIntervalMS)*time.Millisecond,
		)
		s.tiebreakRandomize = cfg.TiebreakRandomize
		s.tiebreakEpsilon = cfg.TiebreakEpsilon
		s.routingMu.Lock()
		s.minProviderThroughput = cfg.MinProviderThroughputTPS
		if cfg.DefaultObjective != "" {
			s.defaultObjective = cfg.DefaultObjective
		}
		s.modelClasses = cloneModelClasses(cfg.ModelClasses)
		s.visionQualifications = append([]config.VisionQualificationConfig(nil), cfg.VisionQualifications...)
		s.routingMu.Unlock()
		// SPEC-023 §16.11: conformance records cap /v1/models capabilities.
		// An unreadable file publishes no records and logs why; SIGHUP
		// applies the path again (cmd/coordinator reloadCoordinatorConfig).
		if _, err := s.ReloadBuyerUXConformance(cfg.BuyerUXConformancePath); err != nil {
			s.log.Error().Err(err).Str("path", cfg.BuyerUXConformancePath).Msg("routing.buyer_ux_conformance_path unreadable; no conformance records applied")
		}
		s.maxRetries = cfg.MaxRetries
		if cfg.RetryPerAttemptTimeoutS > 0 {
			s.retryPerAttemptTimeout = time.Duration(cfg.RetryPerAttemptTimeoutS) * time.Second
		}
		s.maxFaultedPerRequest = cfg.MaxProvidersFaultedPerRequest
		if s.maxFaultedPerRequest == 0 && cfg.MaxRetries > 0 {
			s.maxFaultedPerRequest = min(2, cfg.MaxRetries)
		}
		s.stickyEnabled = cfg.StickyEnabled
		if cfg.StickyTTLS > 0 {
			s.stickyTTL = time.Duration(cfg.StickyTTLS) * time.Second
		}
		if cfg.StickyMaxEntries > 0 {
			s.stickyMaxEntries = cfg.StickyMaxEntries
		}
	}
}

func WithTier2Config(cfg config.Tier2Config) Option {
	return func(s *Server) {
		s.SetTier2Config(cfg)
	}
}

func WithLimitsConfig(cfg config.LimitsConfig) Option {
	return func(s *Server) {
		if cfg.MaxChatRequestBodyBytes > 0 {
			s.maxChatBodyBytes = cfg.MaxChatRequestBodyBytes
		}
	}
}

// WithTrustedProxies sets the parsed trusted-proxy CIDR set the
// rate-limit keying honors. When r.RemoteAddr falls inside one of
// these prefixes, the coordinator parses X-Forwarded-For (rightmost
// untrusted hop) / X-Real-IP to derive the per-source key for
// /v1/pool/check, /v1/receipt-keys/*, and /catalog/* buckets;
// otherwise r.RemoteAddr is used unmodified so an attacker on the
// open internet cannot spoof their bucket key by sending those
// headers themselves. Issue #125.
//
// Pass the result of config.Config.TrustedProxyPrefixes(); Validate
// already rejected malformed CIDRs at Load time. A nil/empty list
// trusts NO proxy — only direct connections, matching the strictest
// possible production posture.
func WithTrustedProxies(prefixes []netip.Prefix) Option {
	return func(s *Server) {
		s.trustedProxies = append(s.trustedProxies[:0], prefixes...)
	}
}

func WithStreamingMetricsMaxSamples(maxSamples int) Option {
	return func(s *Server) {
		s.streamingDowngrade = newStreamingDowngradeStoreWithLimit(maxSamples)
		s.streamingTiming = newStreamingTimingCollectorWithLimit(maxSamples)
	}
}

// WithPoolMembership wires the SPEC-042 Trusted Pool registry that the R005
// tenant-isolation gate consults. When not supplied the pool feature is OFF:
// requests without a pool authority header stay byte-identical, while any
// inbound pool authority header fails closed instead of downgrading to global
// routing.
func WithPoolMembership(r *trustpool.Registry) Option {
	return func(s *Server) {
		s.trustPools = r
	}
}

// WithTrustPoolStatusStore wires the durable SPEC-043 policy/status source.
// Buyer-authenticated fetches also require WithPoolMembership because
// authorization must consult the live routeable registry before reconstructing
// buyer-visible promises. Public fetches use only this store, but remain
// rate-limited, globally work-limited, and digest-gated by durable replay.
func WithTrustPoolStatusStore(store *trustpool.Store) Option {
	return func(s *Server) {
		s.trustPoolStatusStore = store
	}
}

// WithPoolRejectionTimingFloor sets the SPEC-043-R007 active pool_unavailable
// timing floor. Values <= 0 keep the normative 50 ms default. Positive values
// below 50 ms are clamped to 50 ms so option wiring cannot undercut R007.
func WithPoolRejectionTimingFloor(floor time.Duration) Option {
	return func(s *Server) {
		if floor > 0 && floor < 50*time.Millisecond {
			floor = 50 * time.Millisecond
		}
		s.poolRejectionTimingFloor = floor
	}
}

// WithModelVersionFloors installs the #768 per-model minimum-binary-version
// map. Unset (or empty) keeps routing byte-identical to pre-#768 behavior.
func WithModelVersionFloors(floors map[string]string) Option {
	return func(s *Server) {
		if len(floors) == 0 {
			s.modelVersionFloors = nil
			return
		}
		copied := make(map[string]string, len(floors))
		for modelID, floor := range floors {
			copied[modelID] = floor
		}
		s.modelVersionFloors = copied
	}
}

// providerMeetsModelVersionFloor is the buyer-plane entry point to the ONE
// #768 gate. Three call sites share it — the public routing filter
// (eligibilityCtx.ProviderMeetsModelVersionFloor), the self-route / hard-pin
// preflight path (validatePinnedProviderForRequest), and the slot-queue
// candidate list — and internal/ws calls the same versionfloor.Check for the
// warm-pool gates, so a box we would refuse to route to is never warmed.
func (s *Server) providerMeetsModelVersionFloor(p pool.Provider) bool {
	result := versionfloor.Check(s.modelVersionFloors, p.ModelID, p.BinaryVersion)
	if result.Allowed {
		return true
	}
	// A provider reporting an unparseable version while a floor is in force is
	// suspect, not merely stale — that warns. An honestly-old build is routine
	// and is evaluated per provider per request, so it stays at debug; the
	// operator-visible signal for that case is the `model_version_floor_unmet`
	// 503 envelope plus the per-request routing decision log.
	event := s.log.Debug()
	if result.Malformed {
		event = s.log.Warn()
	}
	event.
		Str("event", "model_version_floor_excluded").
		Str("provider_id", p.ProviderID).
		Str("assigned_id", p.AssignedID).
		Str("model_id", p.ModelID).
		Str("binary_version", p.BinaryVersion).
		Str("required_binary_version", result.Floor).
		Bool("binary_version_malformed", result.Malformed).
		Msg("provider excluded by per-model binary version floor")
	return false
}

func (s *Server) providerMeetsRoutingQuality(p pool.Provider) bool {
	s.routingMu.RLock()
	floor := s.minProviderThroughput
	s.routingMu.RUnlock()
	if floor <= 0 {
		return true
	}
	// SPEC-002-R005: the floor compares routed throughput (untiered),
	// evaluated when the check runs, including the slot-queue re-check.
	routed, measured := routing.RoutedThroughput(p, s.perf, s.now())
	if routed >= floor {
		return true
	}
	source := routing.ThroughputSourceReported
	if measured {
		source = routing.ThroughputSourceMeasured
	}
	s.log.Debug().
		Str("event", "provider_throughput_floor_excluded").
		Str("provider_id", p.ProviderID).
		Str("assigned_id", p.AssignedID).
		Str("model_id", p.ModelID).
		Float64("throughput_tps_estimate", p.ThroughputTPSEstimate).
		Float64("routed_throughput_tps", routed).
		Str("throughput_source", source).
		Float64("min_provider_throughput_tps", floor).
		Msg("provider excluded by routing throughput floor")
	return false
}

// modelVersionFloorFor reports the configured floor for a provider's model,
// empty when none applies. Used only to build operator-legible error text.
func (s *Server) modelVersionFloorFor(p pool.Provider) string {
	return versionfloor.Check(s.modelVersionFloors, p.ModelID, p.BinaryVersion).Floor
}

func (s *Server) SetTier2Config(cfg config.Tier2Config) {
	s.tier2Mu.Lock()
	defer s.tier2Mu.Unlock()
	s.tier2 = cfg
}

func (s *Server) tier2Config() config.Tier2Config {
	s.tier2Mu.RLock()
	defer s.tier2Mu.RUnlock()
	return s.tier2
}

// WithOperatorKey sets the human-operator credential used by buyer-plane
// endpoints that expose privileged deployment evidence. It is deliberately
// separate from gatewayServiceToken and is never accepted by /internal/*.
func WithOperatorKey(key string) Option {
	return func(s *Server) {
		s.operatorKey = strings.TrimSpace(key)
	}
}

// WithGatewayServiceToken sets the credential required on `/internal/*`
// paths (M3-2 / SECU-4 / codex PR #73 HIGH-1). After PR #172 merges,
// this is the SOLE accepted credential on `/internal/routing` and
// `/internal/sticky`; the merge gate remains tracked in
// audits/2026-06-10/M3-2_LEGACY_FALLBACK_REMOVAL.md.
// The audit-log line continues to emit `key=service_token` for
// continuity with the operator's existing journald grep watchers.
//
// IMPORTANT: this credential is intentionally NOT accepted on any
// `/admin/*` or `/poolz` endpoint. That class of route is human-admin
// only (per the codex audit), to ensure rotating operator_key does NOT
// silently leak admin power to a service token.
func WithGatewayServiceToken(token string) Option {
	return func(s *Server) {
		s.gatewayServiceToken = strings.TrimSpace(token)
	}
}

func WithRequireGatewayContext(require bool) Option {
	return func(s *Server) {
		s.requireGatewayContext = require
	}
}

func WithRelay(fn RelayFunc, timeout time.Duration) Option {
	return func(s *Server) {
		s.relay = fn
		if timeout > 0 {
			s.requestTimeout = timeout
		}
	}
}

func WithSettlementRelay(fn SettlementRelayFunc) Option {
	return func(s *Server) {
		s.settlementRelay = fn
	}
}

func WithAdmission(admission *providerws.AdmissionManager, provisionalWeight float64) Option {
	return func(s *Server) {
		s.admission = admission
		if provisionalWeight > 0 {
			s.provisionalWeight = provisionalWeight
		}
	}
}

func WithModelAdmissionStore(store providerws.ModelAdmissionStore) Option {
	return func(s *Server) {
		s.modelAdmissionStore = store
	}
}

// WithModelAdmissionRouteGuard wires the coordinator's SPEC-047-R001
// route-time compare-and-insert for BYOM-bound routes.
func WithModelAdmissionRouteGuard(guard ModelAdmissionRouteGuard) Option {
	return func(s *Server) {
		s.modelAdmissionRouteGuard = guard
	}
}

func WithRequestLog(store requestLogInserter) Option {
	return func(s *Server) {
		s.reqLog = store
		if typed, ok := store.(*requestlog.Store); ok {
			s.reqLogStore = typed
		}
	}
}

func WithFleetCache(store *fleetcache.Store, dispatch func(fleetcache.Purge)) Option {
	return func(s *Server) {
		s.fleetCache = store
		s.dispatchFleetCachePurge = dispatch
	}
}

func WithSourceEvidence(store *sourceevidence.Store) Option {
	return func(s *Server) {
		s.sourceEvidence = store
	}
}

func WithBilling(store *billing.Store, cfg config.RewardsConfig) Option {
	return func(s *Server) {
		s.billingMu.Lock()
		defer s.billingMu.Unlock()
		s.billing = store
		s.billingCfg = cfg
		if store != nil && s.buyerOwnership == nil {
			s.buyerOwnership = store.BuyerOwnedProviders
		}
	}
}

func WithVersion(v string) Option {
	return func(s *Server) {
		if v != "" {
			s.version = v
		}
	}
}

func WithBillingSnapshotID(snapshotID int64) Option {
	return func(s *Server) {
		s.billingMu.Lock()
		defer s.billingMu.Unlock()
		s.billingSnapshotID = snapshotID
	}
}

func WithRateCardUSDPerMillionCredits(v float64) Option {
	return func(s *Server) {
		s.billingMu.Lock()
		defer s.billingMu.Unlock()
		if v >= 0 && !math.IsNaN(v) && !math.IsInf(v, 0) {
			s.rateCardUSDPerM = v
		}
	}
}

func WithPoolCheckLimiter(maxEntries int, ttl time.Duration) Option {
	return func(s *Server) {
		if maxEntries > 0 {
			s.poolCheckMaxEntries = maxEntries
		}
		if ttl > 0 {
			s.poolCheckTTL = ttl
		}
	}
}

func WithSlotQueueConfig(maxPendingPerProvider int, deadline, pollInterval time.Duration) Option {
	return func(s *Server) {
		s.SetSlotQueueConfig(maxPendingPerProvider, deadline, pollInterval)
	}
}

// SetBillingConfig publishes a request pricing table and its committed
// snapshot id. A reload that also publishes feeds uses PublishEconomics so the
// table and the served signed card switch together.
func (s *Server) SetBillingConfig(cfg config.RewardsConfig, snapshotID int64, usdPerMillionCredits float64) {
	s.economicsMu.Lock()
	defer s.economicsMu.Unlock()
	s.setBillingConfigLocked(cfg, snapshotID, usdPerMillionCredits)
}

// setBillingConfigLocked requires economicsMu held for writing.
func (s *Server) setBillingConfigLocked(cfg config.RewardsConfig, snapshotID int64, usdPerMillionCredits float64) {
	s.billingMu.Lock()
	defer s.billingMu.Unlock()
	s.billingCfg = cfg
	s.billingSnapshotID = snapshotID
	if usdPerMillionCredits >= 0 && !math.IsNaN(usdPerMillionCredits) && !math.IsInf(usdPerMillionCredits, 0) {
		s.rateCardUSDPerM = usdPerMillionCredits
	}
}

func (s *Server) billingState() (*billing.Store, config.RewardsConfig, int64) {
	s.billingMu.RLock()
	defer s.billingMu.RUnlock()
	return s.billing, s.billingCfg, s.billingSnapshotID
}

func (s *Server) recommendationRateCardState() (config.RewardsConfig, float64) {
	s.billingMu.RLock()
	defer s.billingMu.RUnlock()
	return s.billingCfg, s.rateCardUSDPerM
}

func NewServer(registry *pool.Registry, logger zerolog.Logger, startedAt time.Time, opts ...Option) *Server {
	s := &Server{
		pool:                     registry,
		log:                      logger,
		createdAt:                startedAt.Unix(),
		preflightThreshold:       4096,
		preflightTimeout:         5 * time.Second,
		recoveryBackoff:          30 * time.Second,
		recoveryMaxRetries:       3,
		recoveryProbe:            true,
		breakerThreshold:         2,
		breakerWindow:            120 * time.Second,
		requestTimeout:           300 * time.Second,
		failoverEnabled:          true,
		failoverTimeout:          5 * time.Second,
		defaultObjective:         "default",
		perf:                     routing.NewPerfStore(),
		retryPerAttemptTimeout:   60 * time.Second,
		stickyTTL:                30 * time.Minute,
		stickyMaxEntries:         10000,
		modelClasses:             map[string]config.ModelClassConfig{},
		provisionalWeight:        0.3,
		maxChatBodyBytes:         config.Default().Limits.MaxChatRequestBodyBytes,
		poolCheckLast:            map[string]time.Time{},
		poolReadinessSources:     map[string]receiptKeysBucket{},
		poolReadinessLimiters:    map[string]receiptKeysBucket{},
		poolCheckMaxEntries:      4096,
		poolCheckTTL:             time.Minute,
		receiptKeysLimiters:      map[string]receiptKeysBucket{},
		receiptKeysMaxEntries:    4096,
		receiptKeysTTL:           5 * time.Minute,
		publicTrustPoolWork:      make(chan struct{}, 4),
		streamingDowngrade:       newStreamingDowngradeStore(),
		streamingTiming:          newStreamingTimingCollector(),
		slotQueue:                newSlotQueue(slotQueueDefaultMaxPending),
		slotQueueDeadline:        slotQueueDefaultDeadline,
		slotQueuePollInterval:    slotQueueDefaultPollInterval,
		poolRejectionTimingFloor: 50 * time.Millisecond,
		// Default trusted-proxy set mirrors config.Default()'s
		// loopback-only posture so callers that construct via NewServer
		// without WithTrustedProxies keep the production nginx-on-
		// loopback behavior (X-Real-IP / X-Forwarded-For honored only
		// when r.RemoteAddr is 127.0.0.0/8 or ::1). WithTrustedProxies
		// replaces this set. Issue #125.
		trustedProxies:                []netip.Prefix{netip.MustParsePrefix("127.0.0.0/8"), netip.MustParsePrefix("::1/128")},
		rateCardUSDPerM:               1.0,
		now:                           func() time.Time { return time.Now().UTC() },
		version:                       "dev",
		settlementReceiptRecoveryKeys: make(map[string]struct{}),
		settlementReceiptPersist:      persistSettlementReceiptDirect,
		settlementPoolLabelRecord:     recordSettlementPoolLabelsDirect,
	}
	for _, opt := range opts {
		opt(s)
	}
	// Initialize sticky.Map AFTER options have applied final
	// stickyTTL/stickyMaxEntries (WithBuyerConfig may override
	// defaults). Always construct it; sticky path callers gate
	// reads/writes on s.stickyEnabled, but Lookup/Update/Purge
	// on a constructed map are no-ops when keys never land.
	s.stickyMap = sticky.NewMap(sticky.Options{
		TTL:        s.stickyTTL,
		MaxEntries: s.stickyMaxEntries,
		Now:        s.now,
	})
	s.swarmAffinityMap = sticky.NewMap(sticky.Options{
		TTL:        defaultSwarmAffinityTTL,
		MaxEntries: defaultSwarmAffinityMaxEntries,
		Now:        s.now,
	})
	// stickyMismatchLimiter capacity mirrors stickyMap so a hostile
	// gateway cannot grow the limiter map beyond the affinity map's
	// own bound. 1-minute window matches the SPEC-004 §7 operational-
	// hygiene budget for cross-account refresh warns.
	s.stickyMismatchLimiter = newStickyMismatchLimiter(time.Minute, s.stickyMaxEntries)
	// SPEC-022 R-14.10: requestTimeout bounds every relay-blind dispatch, so
	// the billing store measures an unrecorded attempt's deadline from it.
	if s.billing != nil {
		s.billing.SetRelayBlindAttemptTimeout(s.requestTimeout)
	}
	return s
}

func (s *Server) Handler() http.Handler {
	r := chi.NewRouter()
	r.Get("/healthz", s.handleHealthz)
	// HEAD returns the same status/headers as GET with no body (Go's server
	// discards the body for HEAD), so probes using curl -I / k8s / UptimeRobot
	// are not rejected with 405.
	r.Head("/healthz", s.handleHealthz)
	r.Get("/v1/models", s.handleModels)
	r.Get("/v1/rate-card", s.handleRateCard)
	r.Get("/v1/rate-card.sig", s.handleRateCardSig)
	r.Get("/v1/demand-rank", s.handleDemandRank)
	r.Get("/v1/demand-rank.sig", s.handleDemandRankSig)
	r.Get("/v1/autotune-candidates", s.handleAutotuneCandidates)
	r.Get("/v1/autotune-candidates.sig", s.handleAutotuneCandidatesSig)
	r.Get("/v1/continuous-batching-policy", s.handleContinuousBatchingPolicy)
	r.Get("/v1/continuous-batching-policy.sig", s.handleContinuousBatchingPolicySig)
	r.Get("/v1/catalog-artifacts", s.handleCatalogArtifacts)
	r.Get("/v1/catalog-artifacts.sig", s.handleCatalogArtifactsSig)
	r.Get("/v1/autotune-release", s.handleAutotuneRelease)
	r.Get("/v1/catalog-release", s.handleCatalogRelease)
	r.Get("/v1/catalog-release.sig", s.handleCatalogReleaseSig)
	r.Get("/v1/native-mtp-admission", s.handleNativeMTPAdmission)
	r.Get("/v1/native-mtp-admission.sig", s.handleNativeMTPAdmissionSig)
	r.Get("/v1/native-mtp-artifact-manifest", s.handleNativeMTPArtifactManifest)
	r.Get("/v1/native-mtp-selftest-bank", s.handleNativeMTPSelftestBank)
	r.Get("/v1/native-mtp-selftest-bank.sig", s.handleNativeMTPSelftestBankSig)
	r.Get("/v1/native-mtp-revocations.*", s.handleNativeMTPRevocations)
	r.Get("/v1/public/trust-pools/{pool_id}/pool_policy.json", s.handlePublicTrustPoolPolicy)
	r.Get("/v1/public/trust-pools/{pool_id}/policy", s.handlePublicTrustPoolPolicy)
	r.Get("/v1/public/trust-pools/{pool_id}/pool_status.json", s.handlePublicTrustPoolStatus)
	r.Get("/v1/public/trust-pools/{pool_id}/status", s.handlePublicTrustPoolStatus)
	r.With(s.gatewayContextMiddleware).Get("/v1/trust-pools/{pool_id}/pool_policy.json", s.handleTrustPoolPolicy)
	r.With(s.gatewayContextMiddleware).Get("/v1/trust-pools/{pool_id}/policy", s.handleTrustPoolPolicy)
	r.With(s.gatewayContextMiddleware).Get("/v1/trust-pools/{pool_id}/pool_status.json", s.handleTrustPoolStatus)
	r.With(s.gatewayContextMiddleware).Get("/v1/trust-pools/{pool_id}/status", s.handleTrustPoolStatus)
	r.With(s.gatewayContextMiddleware).Post("/v1/relay-blind/route-reservations", s.handleRelayBlindReservation)
	r.With(s.gatewayContextMiddleware).Post("/v1/relay-blind/consume", s.handleRelayBlindConsume)
	r.With(s.gatewayContextMiddleware).Post("/v1/relay-blind/status", s.handleRelayBlindStatus)
	r.With(s.gatewayContextMiddleware).Get("/v1/privacy-class/directory", s.handlePrivacyDirectory)
	r.With(s.gatewayContextMiddleware).Get("/v1/privacy-class/directory/log", s.handlePrivacyDirectoryLog)
	r.With(s.gatewayServiceMiddleware).Get("/v1/relay-blind/capabilities", s.handleRelayBlindCapabilities)
	r.Get("/v1/pool/check", s.handlePoolCheck)
	r.Get("/v1/receipt-keys/{provider_id}", s.handleReceiptKeys)
	// SPEC-015 §M.4 — SPEC-002 v1.6 candidate annotations.
	// Public, unauthenticated, rate-limited; serve the literal
	// signed catalog file and the catalog signing pubkey so a buyer-
	// side verifier or public installer can run the §M.3.2 catalog-
	// check path against this coordinator without reading /poolz.
	r.Get("/catalog/current", s.handleCatalogCurrent)
	r.Get("/catalog/pubkey", s.handleCatalogPubkey)
	r.Get("/catalog/{catalog_id}", s.handleCatalogFile)
	r.Get("/metrics/streaming", s.handleStreamingMetrics)
	r.With(s.gatewayContextMiddleware).Post("/v1/chat/completions", s.handleChatCompletions)
	return r
}

type authenticatedAccountContextKey struct{}

func (s *Server) gatewayContextMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !s.requireGatewayContext && !s.internalBearerAuthorizedRemote(r.Header, r.RemoteAddr) {
			next.ServeHTTP(w, r)
			return
		}
		if !s.internalBearerAuthorizedRemote(r.Header, r.RemoteAddr) {
			writeError(w, http.StatusUnauthorized, "unauthorized", "Gateway context is required")
			return
		}
		accountID := sanitizeAccountID(r.Header.Get("X-MacProvider-Account"))
		account, err := requestlog.NewAuthenticatedAccount(accountID)
		if err != nil {
			if !s.requireGatewayContext {
				next.ServeHTTP(w, r)
				return
			}
			writeError(w, http.StatusUnauthorized, "unauthorized", "Gateway account context is required")
			return
		}
		ctx := context.WithValue(r.Context(), authenticatedAccountContextKey{}, account)
		ctx = context.WithValue(ctx, routingIdentityContextKey{}, parseRoutingIdentity(r.Header))
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

// gatewayServiceMiddleware authenticates gateway-owned aggregate reads that
// do not carry an end-user account. It deliberately does not synthesize an
// account context: callers of these routes may only observe global metadata.
func (s *Server) gatewayServiceMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !s.requireGatewayContext {
			next.ServeHTTP(w, r)
			return
		}
		if !s.internalBearerAuthorizedRemote(r.Header, r.RemoteAddr) {
			writeError(w, http.StatusUnauthorized, "unauthorized", "Gateway authentication is required")
			return
		}
		next.ServeHTTP(w, r)
	})
}

func authenticatedAccountFromContext(ctx context.Context) (requestlog.AuthenticatedAccount, bool) {
	account, ok := ctx.Value(authenticatedAccountContextKey{}).(requestlog.AuthenticatedAccount)
	return account, ok
}

func (s *Server) handleTrustPoolStatus(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	account, ok := authenticatedAccountFromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthorized", "Gateway account context is required")
		return
	}
	poolID := sanitizeAccountID(chi.URLParam(r, "pool_id"))
	doc, found, err := trustpool.BuildStatusDocumentWithLiveProviders(r.Context(), s.trustPoolStatusStore, s.trustPools, poolID, account.ID(), s.now(), s.trustPoolStatusLiveProviders())
	if err != nil {
		s.disableTrustPoolsOnMalformedDurableState(err)
		s.log.Warn().Err(err).Str("pool_id", poolID).Msg("trusted pool status reconstruction failed")
		writeError(w, http.StatusServiceUnavailable, "pool_status_unavailable", "Pool status unavailable")
		return
	}
	if !found {
		writeError(w, http.StatusNotFound, "pool_status_not_found", "Pool status not found")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(doc); err != nil {
		s.log.Warn().Err(err).Str("pool_id", poolID).Msg("trusted pool status encode failed")
	}
}

func (s *Server) handlePublicTrustPoolStatus(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if !s.allowReceiptKeys(r) {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "Trusted pool public document rate limit exceeded")
		return
	}
	release, ok := s.acquirePublicTrustPoolWork()
	if !ok {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "Trusted pool public document work limit exceeded")
		return
	}
	defer release()
	poolID := sanitizeAccountID(chi.URLParam(r, "pool_id"))
	generatedAt := s.now()
	doc, found, err := trustpool.BuildPublicStatusDocumentWithLiveProviders(r.Context(), s.trustPoolStatusStore, s.trustPools, poolID, generatedAt, s.trustPoolStatusLiveProviders())
	if err != nil {
		s.disableTrustPoolsOnMalformedDurableState(err)
		s.log.Warn().Err(err).Str("pool_id", poolID).Msg("public trusted pool status reconstruction failed")
		writeError(w, http.StatusServiceUnavailable, "pool_status_unavailable", "Pool status unavailable")
		return
	}
	if !found {
		writeError(w, http.StatusNotFound, "pool_status_not_found", "Pool status not found")
		return
	}
	if !publicTrustPoolDocumentFresh(doc.FreshUntilUTC, s.now()) {
		writeError(w, http.StatusNotFound, "pool_status_not_found", "Pool status not found")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(doc); err != nil {
		s.log.Warn().Err(err).Str("pool_id", poolID).Msg("public trusted pool status encode failed")
	}
}

func (s *Server) trustPoolStatusLiveProviders() trustpool.StatusLiveProviderSet {
	if s == nil || s.pool == nil {
		return trustpool.StatusLiveProviderSet{}
	}
	providers := s.pool.Snapshot()
	out := make([]trustpool.StatusLiveProvider, 0, len(providers))
	for _, provider := range providers {
		out = append(out, trustpool.StatusLiveProvider{
			ProviderID: provider.ProviderID,
			// SPEC-036 FR-26: a scorer-only session is no serving capacity.
			ServingCapable: provider.ServingCapable() && !provider.ComputeScoreReference,
			BinaryVersion:  provider.BinaryVersion,
		})
	}
	return trustpool.StatusLiveProviderSet{Providers: out}
}

func (s *Server) handlePublicTrustPoolPolicy(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if !s.allowReceiptKeys(r) {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "Trusted pool public document rate limit exceeded")
		return
	}
	release, ok := s.acquirePublicTrustPoolWork()
	if !ok {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "Trusted pool public document work limit exceeded")
		return
	}
	defer release()
	poolID := sanitizeAccountID(chi.URLParam(r, "pool_id"))
	generatedAt := s.now()
	doc, found, err := trustpool.BuildPublicPolicyDocument(r.Context(), s.trustPoolStatusStore, poolID, generatedAt)
	if err != nil {
		s.disableTrustPoolsOnMalformedDurableState(err)
		s.log.Warn().Err(err).Str("pool_id", poolID).Msg("public trusted pool policy reconstruction failed")
		writeError(w, http.StatusServiceUnavailable, "pool_policy_unavailable", "Pool policy unavailable")
		return
	}
	if !found {
		writeError(w, http.StatusNotFound, "pool_policy_not_found", "Pool policy not found")
		return
	}
	if !publicTrustPoolDocumentFresh(doc.FreshUntilUTC, s.now()) {
		writeError(w, http.StatusNotFound, "pool_policy_not_found", "Pool policy not found")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(doc); err != nil {
		s.log.Warn().Err(err).Str("pool_id", poolID).Msg("public trusted pool policy encode failed")
	}
}

func publicTrustPoolDocumentFresh(freshUntilUTC string, observedAt time.Time) bool {
	freshUntil, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(freshUntilUTC))
	if err != nil {
		return false
	}
	observedAt = observedAt.UTC()
	if observedAt.IsZero() {
		observedAt = time.Now().UTC()
	}
	return freshUntil.After(observedAt)
}

func (s *Server) acquirePublicTrustPoolWork() (func(), bool) {
	if s == nil || s.publicTrustPoolWork == nil {
		return func() {}, true
	}
	select {
	case s.publicTrustPoolWork <- struct{}{}:
		return func() { <-s.publicTrustPoolWork }, true
	default:
		return nil, false
	}
}

func (s *Server) handleTrustPoolPolicy(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	account, ok := authenticatedAccountFromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthorized", "Gateway account context is required")
		return
	}
	poolID := sanitizeAccountID(chi.URLParam(r, "pool_id"))
	doc, found, err := trustpool.BuildPolicyDocument(r.Context(), s.trustPoolStatusStore, s.trustPools, poolID, account.ID(), s.now())
	if err != nil {
		s.disableTrustPoolsOnMalformedDurableState(err)
		s.log.Warn().Err(err).Str("pool_id", poolID).Msg("trusted pool policy reconstruction failed")
		writeError(w, http.StatusServiceUnavailable, "pool_policy_unavailable", "Pool policy unavailable")
		return
	}
	if !found {
		writeError(w, http.StatusNotFound, "pool_policy_not_found", "Pool policy not found")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(doc); err != nil {
		s.log.Warn().Err(err).Str("pool_id", poolID).Msg("trusted pool policy encode failed")
	}
}

func (s *Server) disableTrustPoolsOnMalformedDurableState(err error) {
	if s != nil && s.trustPools != nil && errors.Is(err, trustpool.ErrMalformedDurableEvent) {
		s.trustPools.Disable()
	}
}

// authorizeTrustPoolFromDurableState replays durable pool state and authorizes
// the buyer only from a registry proven to hold that replay's revision (the
// registry republishes a newer replay, and the fence and read share one
// lock), so a delayed or failed mutation publication can never let routing
// authorize revoked or superseded pool state.
func (s *Server) authorizeTrustPoolFromDurableState(ctx context.Context, poolID, accountID string) (trustpool.Snapshot, bool, error) {
	if s == nil || s.trustPoolStatusStore == nil {
		if s != nil && s.trustPools != nil {
			s.trustPools.Disable()
		}
		return trustpool.Snapshot{}, false, trustpool.ErrStoreClosed
	}
	state, err := s.trustPoolStatusStore.Reconstruct(ctx)
	if err != nil {
		// Only malformed durable state disables routing. A transient replay
		// failure (a timeout on a busy connection) fails this request closed:
		// every request replays, so nothing stale is authorized (#1816 VM
		// acceptance A-8).
		s.disableTrustPoolsOnMalformedDurableState(err)
		return trustpool.Snapshot{}, false, err
	}
	return s.trustPools.AuthorizeAtDurableRevision(state.Revision, state.RouteableSnapshots(), poolID, accountID)
}

func (s *Server) handleStreamingMetrics(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	var downgradeEvictions int64
	if s.streamingDowngrade != nil {
		downgradeEvictions = s.streamingDowngrade.evictionsForTest()
	}
	_, _ = w.Write([]byte(s.streamingTiming.prometheusText(downgradeEvictions)))
	writeServedPathMetrics(w)
	_, _ = fmt.Fprintf(w, "# HELP macprovider_buyer_ownership_refusals_total Buyer requests refused by the SPEC-002-R008 ownership fence.\n# TYPE macprovider_buyer_ownership_refusals_total counter\nmacprovider_buyer_ownership_refusals_total{reason=\"lookup_unavailable\"} %d\nmacprovider_buyer_ownership_refusals_total{reason=\"owned_provider\"} %d\n",
		s.ownershipLookupRefusals.Load(), s.ownedProviderRefusals.Load())
}

func (s *Server) InternalHandler() http.Handler {
	r := chi.NewRouter()
	r.Get("/internal/sticky", s.handleInternalStickyStatus)
	r.Delete("/internal/sticky", s.handleInternalStickyDelete)
	r.Get("/internal/routing", s.handleInternalRouting)
	r.Get("/internal/settlement/finality", s.handleInternalSettlementFinality)
	r.Get("/internal/settlement/receipts", s.handleInternalSettlementReceipts)
	return r
}

func (s *Server) handleInternalStickyStatus(w http.ResponseWriter, r *http.Request) {
	if !s.internalBearerAuthorizedFull(r.Header, r.RemoteAddr, r.URL.Path) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "Internal sticky status requires coordinator authorization")
		return
	}
	accountID := strings.TrimSpace(r.URL.Query().Get("account_id"))
	if accountID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "Missing account_id")
		return
	}
	if s.fleetCache == nil {
		writeError(w, http.StatusServiceUnavailable, "fleet_cache_purge_unavailable", "Conversation cache purge storage unavailable")
		return
	}
	pending, err := s.fleetCache.PendingForAccount(r.Context(), accountID)
	if err != nil {
		s.log.Error().Err(err).Str("account_id", accountID).Msg("conversation cache purge status lookup failed")
		writeError(w, http.StatusServiceUnavailable, "fleet_cache_purge_unavailable", "Conversation cache purge storage unavailable")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"purged": len(pending) == 0, "pending": len(pending) != 0,
		"pending_acknowledgements": len(pending),
	})
}

func (s *Server) handleInternalRouting(w http.ResponseWriter, r *http.Request) {
	if !s.internalBearerAuthorizedFull(r.Header, r.RemoteAddr, r.URL.Path) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "Internal routing metadata requires coordinator authorization")
		return
	}
	pools := map[string]any{
		"enabled": s.trustPools != nil,
	}
	if s.trustPools != nil {
		accountPools, generation := s.trustPools.BuyerAuthorizations()
		pools["account_pools"] = accountPools
		pools["buyer_authorization_generation"] = generation
		// SPEC-043-R007: a static account_pools gateway refuses a configured
		// pool outside this set locally, like an unknown pool.
		pools["routeable_pools"] = s.trustPools.RouteablePoolIDs()
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"sticky": map[string]any{
			"enabled":     s.stickyEnabled,
			"ttl_seconds": int(s.stickyTTL.Seconds()),
		},
		"retry": map[string]any{
			"max_retries":                   s.maxRetries,
			"retry_per_attempt_timeout_s":   int(s.retryPerAttemptTimeout.Seconds()),
			"max_providers_faulted_request": s.maxFaultedPerRequest,
		},
		// SPEC-042-R010 positive pool-capability advertisement. The gateway
		// refuses to emit a pool-required dispatch unless this reads true, so
		// an old coordinator (which omits the block and cannot understand
		// pool_id) fails the gateway closed instead of silently routing pool
		// traffic from the global snapshot. trustPools is the pool-feature
		// handle (WithPoolMembership): nil = feature off = advertise false.
		"pools": pools,
		"tier2": s.internalTier2Metadata(),
	})
}

func (s *Server) handleInternalSettlementFinality(w http.ResponseWriter, r *http.Request) {
	if !s.internalBearerAuthorizedFull(r.Header, r.RemoteAddr, r.URL.Path) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "Internal settlement finality requires coordinator authorization")
		return
	}
	accountID := sanitizeAccountID(r.URL.Query().Get("account_id"))
	requestID := sanitizeExternalRequestID(r.URL.Query().Get("request_id"))
	if accountID == "" || requestID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "account_id and request_id are required")
		return
	}
	requiredInternalRequestID := ""
	if values, present := r.URL.Query()["required_internal_request_id"]; present {
		if len(values) != 1 || sanitizeExternalRequestID(values[0]) == "" {
			writeError(w, http.StatusBadRequest, "invalid_request", "required_internal_request_id must be a single valid request id")
			return
		}
		requiredInternalRequestID = sanitizeExternalRequestID(values[0])
	}
	reservationCreatedAtUnixMS := int64(0)
	if raw := strings.TrimSpace(r.URL.Query().Get("reservation_created_at_unix_ms")); raw != "" {
		parsed, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || parsed < 0 {
			writeError(w, http.StatusBadRequest, "invalid_request", "reservation_created_at_unix_ms must be a non-negative unix millisecond timestamp")
			return
		}
		reservationCreatedAtUnixMS = parsed
	}
	if requiredInternalRequestID != "" && reservationCreatedAtUnixMS == 0 {
		writeError(w, http.StatusBadRequest, "invalid_request", "A required internal request id requires a positive reservation_created_at_unix_ms")
		return
	}
	billingStore, _, _ := s.billingState()
	if billingStore == nil {
		writeError(w, http.StatusNotFound, "not_found", "Settlement finality is unavailable")
		return
	}
	// SPEC-022 R-14: a relay-blind recovery names its attempt's binding and
	// envelope digests, and the coordinator answers whether that attempt was
	// enforce-covered. Only an explicit observe answer lets the gateway use
	// its status-row recovery; an unknown attempt is not found (hold).
	relayBlindBinding := strings.TrimSpace(r.URL.Query().Get("relay_blind_provider_binding_digest"))
	relayBlindEnvelope := strings.TrimSpace(r.URL.Query().Get("relay_blind_envelope_digest"))
	relayBlindLookup := relayBlindBinding != "" || relayBlindEnvelope != ""
	if relayBlindLookup && (requiredInternalRequestID == "" || !relayBlindLookupDigest(relayBlindBinding) || !relayBlindLookupDigest(relayBlindEnvelope)) {
		writeError(w, http.StatusBadRequest, "invalid_request", "A relay-blind finality lookup requires the internal request id and both digests")
		return
	}
	coverage := ""
	if relayBlindLookup {
		var err error
		coverage, err = billingStore.RelayBlindSettlementCoverage(r.Context(), accountID, requestID, requiredInternalRequestID, relayBlindBinding, relayBlindEnvelope)
		if err != nil {
			s.log.Warn().Err(err).Str("request_id", requestID).Str("account_id", accountID).Msg("relay-blind settlement coverage lookup failed")
			writeError(w, http.StatusInternalServerError, "settlement_finality_failed", "Could not load settlement finality")
			return
		}
		switch coverage {
		case billing.RelayBlindCoverageObserve:
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(billing.RequestSettlementFinality{
				RequestID: requestID, RequiredInternalRequestID: requiredInternalRequestID,
				RelayBlindSettlementCoverage: billing.RelayBlindCoverageObserve,
			})
			return
		case billing.RelayBlindCoverageEnforce:
		default:
			writeError(w, http.StatusNotFound, "not_found", "Settlement finality not found")
			return
		}
	}
	var finality billing.RequestSettlementFinality
	var found bool
	var err error
	if requiredInternalRequestID != "" {
		finality, found, err = billingStore.RequestSettlementFinalityForAccountBound(r.Context(), accountID, requestID, requiredInternalRequestID, s.now().UnixMilli(), reservationCreatedAtUnixMS)
	} else {
		finality, found, err = billingStore.RequestSettlementFinalityForAccount(r.Context(), accountID, requestID, s.now().UnixMilli(), reservationCreatedAtUnixMS)
	}
	if err != nil {
		s.log.Warn().Err(err).Str("request_id", requestID).Str("account_id", accountID).Msg("internal settlement finality lookup failed")
		writeError(w, http.StatusInternalServerError, "settlement_finality_failed", "Could not load settlement finality")
		return
	}
	if !found {
		writeError(w, http.StatusNotFound, "not_found", "Settlement finality not found")
		return
	}
	finality.RelayBlindSettlementCoverage = coverage
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(finality)
}

// relayBlindLookupDigest accepts a SPEC-041 binding or envelope digest: 43
// canonical unpadded base64url characters.
func relayBlindLookupDigest(value string) bool {
	if len(value) != 43 {
		return false
	}
	for _, c := range value {
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}

func (s *Server) handleInternalSettlementReceipts(w http.ResponseWriter, r *http.Request) {
	if !s.internalBearerAuthorizedFull(r.Header, r.RemoteAddr, r.URL.Path) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "Internal settlement receipts require coordinator authorization")
		return
	}
	accountID := sanitizeAccountID(r.URL.Query().Get("account_id"))
	requestID := sanitizeExternalRequestID(r.URL.Query().Get("request_id"))
	operator := strings.TrimSpace(r.URL.Query().Get("operator")) == "1"
	if requestID == "" || (!operator && accountID == "") {
		writeError(w, http.StatusBadRequest, "invalid_request", "request_id is required")
		return
	}
	billingStore, _, _ := s.billingState()
	if billingStore == nil {
		writeError(w, http.StatusNotFound, "not_found", "Settlement receipts are unavailable")
		return
	}
	view, status, err := billingStore.LookupBuyerReceipt(r.Context(), accountID, requestID, operator)
	if err != nil {
		s.log.Warn().Err(err).Str("request_id", requestID).Str("account_id", accountID).Msg("internal settlement receipt lookup failed")
		writeError(w, http.StatusInternalServerError, "settlement_receipt_lookup_failed", "Could not load settlement receipt")
		return
	}
	switch status {
	case http.StatusForbidden:
		writeError(w, http.StatusForbidden, "forbidden", "Receipt does not belong to this account")
		return
	case http.StatusNotFound:
		writeError(w, http.StatusNotFound, "not_found", "Receipt not found")
		return
	case http.StatusOK:
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(view)
		return
	default:
		writeError(w, http.StatusInternalServerError, "settlement_receipt_lookup_failed", "Could not load settlement receipt")
	}
}

func (s *Server) internalTier2Metadata() map[string]any {
	cfg := s.tier2Config()
	active := s.pillarAActive()
	observedModelHash := s.observedModelHashEvidence()
	modelHashState := "none"
	if active {
		providers := s.pool.Snapshot()
		var verified, mismatched, uncatalogued int
		for _, p := range providers {
			if !hasAvailableSlot(p) {
				continue
			}
			switch s.effectiveHashStatus(p, cfg) {
			case pool.HashStatusVerified:
				verified++
			case pool.HashStatusMismatch, pool.HashStatusInvalid:
				mismatched++
			case pool.HashStatusUncatalogued, pool.HashStatusCatalogUnavailable:
				uncatalogued++
			}
		}
		total := verified + mismatched + uncatalogued
		switch {
		case total == 0:
			if cfg.RequireHashVerified {
				modelHashState = "required"
			}
		case verified == total:
			modelHashState = "all"
		case verified > 0:
			modelHashState = "partial"
		default:
			modelHashState = "none"
		}
	}
	providers := s.pool.Snapshot()
	encryptedLeg := encryptedLegStateForProviders(providers)
	attestation := attestationStateForProviders(providers)
	return map[string]any{
		"phase": tier2.PhaseForConfigWithModelHashEvidence(cfg, observedModelHash),
		"model_hash": map[string]any{
			"active":              active,
			"state":               modelHashState,
			"require_verified":    cfg.RequireHashVerified,
			"catalog_configured":  strings.TrimSpace(cfg.CatalogPath) != "",
			"catalog_available":   tier2.Active(),
			"catalog_load_failed": tier2.LoadFailed(),
		},
		"encrypted_leg": map[string]any{
			"state":                      encryptedLeg.state,
			"encrypted_provider_count":   encryptedLeg.positive,
			"unencrypted_provider_count": encryptedLeg.negative,
			"mixed":                      encryptedLeg.state == "partial",
			"scope":                      "coordinator_to_provider_only",
		},
		"attestation": map[string]any{
			"state":                      attestation.state,
			"attested_provider_count":    attestation.positive,
			"unsupported_provider_count": attestation.negative,
			"mixed":                      attestation.state == "partial",
		},
		"behavioral_safety": map[string]any{
			"state":                behavioralSafetyState(cfg),
			"size_cap":             cfg.BehavioralSafetyEnabled && cfg.OutputSizeCapBytes > 0,
			"encoding_validation":  cfg.BehavioralSafetyEnabled && cfg.EncodingValidationEnabled,
			"ttft_anomaly_logging": cfg.BehavioralSafetyEnabled && cfg.ResponseTimeAnomalyEnabled,
		},
	}
}

type tier2PredicateState struct {
	state    string
	positive int
	negative int
}

func encryptedLegStateForProviders(providers []pool.Provider) tier2PredicateState {
	var encrypted, unencrypted int
	for _, p := range providers {
		if p.State != pool.StateReady {
			continue
		}
		if p.EncryptedLeg {
			encrypted++
		} else {
			unencrypted++
		}
	}
	total := encrypted + unencrypted
	state := "none"
	switch {
	case total == 0:
		state = "none"
	case encrypted == total:
		state = "all"
	case encrypted > 0:
		state = "partial"
	default:
		state = "none"
	}
	return tier2PredicateState{state: state, positive: encrypted, negative: unencrypted}
}

func attestationStateForProviders(providers []pool.Provider) tier2PredicateState {
	var attested, unsupported, total int
	for _, p := range providers {
		if p.State != pool.StateReady {
			continue
		}
		total++
		// Only hardware-rooted attestation counts: a self-signed SE key
		// satisfies AttestationStatusAttested but proves key custody, not
		// hardware trust, and must not be surfaced as attested.
		if p.AttestationStatus == pool.AttestationStatusAttested && p.AttestationTier == pool.AttestationTierHardware {
			attested++
		} else {
			unsupported++
		}
	}
	state := "none"
	switch {
	case total == 0:
		state = "none"
	case attested == total:
		state = "all"
	case attested > 0:
		state = "partial"
	case unsupported == total:
		state = "unsupported"
	default:
		state = "none"
	}
	return tier2PredicateState{state: state, positive: attested, negative: unsupported}
}

func behavioralSafetyState(cfg config.Tier2Config) string {
	return tier2.BehavioralSafetyState(cfg)
}

func (s *Server) observedModelHashEvidence() bool {
	for _, p := range s.pool.Snapshot() {
		if strings.TrimSpace(p.ModelHash) != "" && p.HashStatus != "" {
			return true
		}
	}
	return false
}

func (s *Server) handleInternalStickyDelete(w http.ResponseWriter, r *http.Request) {
	if !s.internalBearerAuthorizedFull(r.Header, r.RemoteAddr, r.URL.Path) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "Internal sticky purge requires coordinator authorization")
		return
	}
	accountID := strings.TrimSpace(r.URL.Query().Get("account_id"))
	if accountID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "Missing account_id")
		return
	}
	entries := 0
	if s.stickyEnabled {
		entries = s.purgeStickyAccount(accountID)
	}
	if s.fleetCache == nil {
		// Legacy/test embeddings without the fleet authority retain the
		// pre-v0.2 affinity-only contract. Production main always wires the
		// authority and fails startup if its migration cannot open.
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"purged": true, "entries": entries})
		return
	}
	purge, err := s.fleetCache.PurgeAccount(r.Context(), accountID)
	if err != nil {
		s.log.Error().Err(err).Str("account_id", accountID).Msg("conversation cache purge persistence failed")
		writeError(w, http.StatusServiceUnavailable, "fleet_cache_purge_unavailable", "Conversation cache purge storage unavailable")
		return
	}
	for _, pending := range purge.Pending {
		if s.dispatchFleetCachePurge != nil {
			s.dispatchFleetCachePurge(pending)
		}
	}
	if len(purge.Pending) != 0 {
		if current, err := s.fleetCache.PendingForAccount(r.Context(), accountID); err != nil {
			s.log.Error().Err(err).Str("account_id", accountID).Msg("conversation cache purge status lookup failed")
			writeError(w, http.StatusServiceUnavailable, "fleet_cache_purge_unavailable", "Conversation cache purge storage unavailable")
			return
		} else {
			purge.Pending = current
		}
	}
	s.log.Info().Str("event", "sticky_purged_account").Str("account_id", accountID).Int("entries", entries).Msg("sticky affinity purged")
	w.Header().Set("Content-Type", "application/json")
	if len(purge.Pending) != 0 {
		w.WriteHeader(http.StatusAccepted)
	}
	_ = json.NewEncoder(w).Encode(map[string]any{
		"purged": len(purge.Pending) == 0, "pending": len(purge.Pending) != 0,
		"pending_acknowledgements": len(purge.Pending), "entries": entries,
	})
}

func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	providers := s.pool.Snapshot()
	resp := struct {
		Status          string `json:"status"`
		UptimeS         int64  `json:"uptime_s"`
		PoolSize        int    `json:"pool_size"`
		PoolReady       int    `json:"pool_ready"`
		PoolBusy        int    `json:"pool_busy"`
		PoolDegraded    int    `json:"pool_degraded"`
		PoolDraining    int    `json:"pool_draining"`
		PoolUnavailable int    `json:"pool_unavailable"`
		RequestsTotal   int    `json:"requests_total"`
		RequestsActive  int    `json:"requests_active"`
		Version         string `json:"version"`
	}{
		Status:   "ok",
		UptimeS:  int64(time.Since(time.Unix(s.createdAt, 0)).Seconds()),
		PoolSize: len(providers),
		Version:  s.version,
	}
	for _, p := range providers {
		switch p.State {
		case pool.StateReady:
			if p.CapacityEligible() {
				resp.PoolReady++
			}
		case pool.StateBusy:
			// A busy provider in service is serving, not degraded (#2371); a
			// busy one that is not (e.g. compute-integrity suspended) is.
			if p.InService() {
				resp.PoolBusy++
			} else {
				resp.PoolDegraded++
			}
		case pool.StateDegraded:
			resp.PoolDegraded++
		case pool.StateDraining:
			resp.PoolDraining++
		case pool.StateUnavailable:
			resp.PoolUnavailable++
		}
	}
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(resp); err != nil {
		s.log.Warn().Err(err).Msg("write healthz response failed")
	}
}

type poolCheckResponse struct {
	ProviderID             string     `json:"provider_id"`
	AssignedID             string     `json:"assigned_id,omitempty"`
	Tier                   pool.Tier  `json:"tier"`
	State                  pool.State `json:"state"`
	BuyerServing           *bool      `json:"buyer_serving,omitempty"`
	CatalogAdmissionMode   string     `json:"catalog_admission_mode,omitempty"`
	CatalogReleaseID       string     `json:"catalog_release_id,omitempty"`
	CatalogPolicyVersion   string     `json:"catalog_policy_version,omitempty"`
	CandidateCatalogSHA256 string     `json:"catalog_candidate_sha256,omitempty"`
	CatalogSignerKeyID     string     `json:"catalog_signer_key_id,omitempty"`
	CandidateRowIdentity   string     `json:"catalog_row_identity,omitempty"`
	CatalogEvidenceSource  string     `json:"catalog_evidence_source,omitempty"`
	// BuyerServingHold is set only with buyer_serving=false on the readiness
	// path: a closed reason the provider must hold its session through
	// (`model_admission_pending`, see byomBuyerServingHold, or
	// `catalog_material_missing`, see providerBuyerServingVerdict).
	BuyerServingHold   string                  `json:"buyer_serving_hold,omitempty"`
	VerificationTier   string                  `json:"verification_tier,omitempty"`
	ProbedCapabilities []pool.ProbedCapability `json:"probed_capabilities,omitempty"`
}

type receiptKeysResponse struct {
	ProviderID        string                     `json:"provider_id"`
	ReceiptPubkey     *string                    `json:"receipt_pubkey"`
	ReceiptPubkeyPrev *receiptKeysPreviousPubkey `json:"receipt_pubkey_prev"`
	FetchedAt         string                     `json:"fetched_at"`
}

type receiptKeysPreviousPubkey struct {
	Pubkey    string `json:"pubkey"`
	RotatedAt string `json:"rotated_at"`
	ExpiresAt string `json:"expires_at"`
}

func (s *Server) handlePoolCheck(w http.ResponseWriter, r *http.Request) {
	if !s.allowPoolCheck(r) {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "Pool check rate limit exceeded")
		return
	}
	providerID := sanitizeRequestLogText(r.URL.Query().Get("provider_id"))
	if providerID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "Missing provider_id")
		return
	}
	details := r.URL.Query().Get("details")
	includeDeploymentEvidence := details == "deployment"
	includeReadinessEvidence := details == "readiness"
	assignedID := sanitizeRequestLogText(r.URL.Query().Get("assigned_id"))
	if includeReadinessEvidence && assignedID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "Missing assigned_id for readiness evidence")
		return
	}
	if includeDeploymentEvidence && !auth.OperatorOnlyBearerMatches(r.Header, s.operatorKey) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "Deployment pool evidence requires coordinator authorization")
		return
	}
	// Resolve is O(1) and does not copy the full pool. Snapshot clones every
	// provider, including hardware/safety telemetry, while holding the registry
	// lock. CLI /v1/status awaits this on a 2s timeout; a full-pool copy was
	// turning readiness checks into buyer_serving_unknown flaps.
	p, ok := s.pool.Resolve(providerID, assignedID)
	if !ok {
		s.log.Info().Str("provider_id", providerID).Msg("pool check miss")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"error":       "provider_not_found",
			"provider_id": providerID,
		})
		return
	}
	// A busy provider is serving with no free slot: report it as busy, not
	// degraded (#2371).
	state := p.State
	s.log.Info().Str("provider_id", providerID).Str("state", string(state)).Msg("pool check hit")
	w.Header().Set("Content-Type", "application/json")
	response := poolCheckResponse{
		ProviderID:         p.ProviderID,
		AssignedID:         p.AssignedID,
		Tier:               p.Tier,
		State:              state,
		VerificationTier:   pool.NormalizeVerificationTier(p.VerificationTier),
		ProbedCapabilities: p.ProbedCapabilities,
	}
	if includeDeploymentEvidence || includeReadinessEvidence {
		// SPEC-002-R004: an exact revocation is update-only and not
		// buyer-routable. The shipped CLI treats buyer_serving=false with no
		// hold it knows as a websocket reconnect, which would drop the socket
		// this reload keeps open. Omitting the field is the indeterminate
		// verdict that CLI already leaves connected. RoutingEligible stays
		// false because ServingCapable is false for update_bridge.
		if p.CatalogAdmissionMode != "update_bridge" {
			buyerServing, catalogMaterialOnly := s.providerBuyerServingVerdict(p)
			if catalogMaterialOnly && includeReadinessEvidence && !p.CatalogMaterialHoldV1 {
				// SPEC-022-R002 R-2.7 compatibility exception: a CLI that did not
				// advertise catalog_material_hold_v1 drops an unknown hold and
				// treats a bare false as a websocket reconnect, so it would
				// reconnect on every poll without ever becoming routable. It keeps
				// the pre-R-2.7 verdict; routing still excludes the session.
				// Retire this branch (with the SPEC-022 R-2.7 paragraph) once the
				// SPEC-020 fleet floor advertises catalog_material_hold_v1.
				buyerServing = true
			}
			response.BuyerServing = &buyerServing
			if !buyerServing && includeReadinessEvidence {
				if catalogMaterialOnly {
					response.BuyerServingHold = buyerServingHoldCatalogMaterialMissing
				} else {
					holdCtx, cancel := context.WithTimeout(r.Context(), requestLogWriteTimeout)
					response.BuyerServingHold = s.byomBuyerServingHold(holdCtx, p)
					cancel()
				}
			}
		}
		response.CatalogAdmissionMode = p.CatalogAdmissionMode
		response.CatalogReleaseID = p.CatalogReleaseID
		response.CatalogPolicyVersion = p.CatalogPolicyVersion
		response.CandidateCatalogSHA256 = p.CandidateCatalogSHA256
		response.CatalogSignerKeyID = p.CatalogSignerKeyID
		response.CandidateRowIdentity = p.CandidateRowIdentity
		// Catalog values are the exact envelope admitted from the provider
		// session. The coordinator validates them against its verified
		// catalog, but they are still provider-reported evidence rather than
		// an independent observation of files installed on that Mac.
		response.CatalogEvidenceSource = "provider_reported"
	}
	if err := json.NewEncoder(w).Encode(response); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("write pool check response failed")
	}
}

// providerBuyerServingVerdict is the /v1/pool/check buyer_serving verdict.
// catalogMaterialOnly is true when SPEC-022-R002 R-2.7 (enforce mode, no
// Tier-2 route-snapshot material for the served model) is the ONLY reason the
// session is not buyer-serving; the caller names that hold, or keeps the
// legacy verdict for a CLI that cannot hold through it.
func (s *Server) providerBuyerServingVerdict(p pool.Provider) (serving bool, catalogMaterialOnly bool) {
	// The BYOM settlement gate must apply here too: readiness/deployment
	// surfaces (/v1/pool/check) publish buyer_serving from this helper, and the
	// provider CLI turns that into a "buyer_serving" network-state claim. Without
	// this gate a non-settlement BYOM provider (catalog_priced, offer_submitted,
	// withdrawn, revoked, ...) would advertise paid-serving readiness before it is
	// settlement_capable, diverging from the main routing paths that all apply it.
	//
	// routing.min_provider_throughput_tps is intentionally omitted. That floor
	// is a public-dispatch skip, not a session-liveness gate. CLI 1.8.123
	// treats authoritative buyer_serving=false (no model_admission_pending
	// hold) as a websocket reconnect; Pearl 2026-09-18 showed a 10.0 floor
	// flapping every 3B Mac under 10 TPS about every 35s.
	serving = p.ServingCapable() && !s.tier2ProviderExcluded(p) && s.checkQuota(p) && s.byomDefaultPaidRoutingEligible(p)
	if serving && s.catalogMaterialMissingUnderEnforce(p) {
		return false, true
	}
	return serving, false
}

func (s *Server) handleReceiptKeys(w http.ResponseWriter, r *http.Request) {
	if !s.allowReceiptKeys(r) {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "Receipt keys rate limit exceeded")
		return
	}
	providerID := strings.TrimSpace(chi.URLParam(r, "provider_id"))
	if providerID == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "Missing provider_id")
		return
	}
	provider, ok := s.pool.Resolve(providerID, "")
	if !ok {
		writeError(w, http.StatusNotFound, "provider_not_found", "Provider not found")
		return
	}

	now := s.now().UTC()
	resp := receiptKeysResponse{
		ProviderID: provider.ProviderID,
		FetchedAt:  now.Format(time.RFC3339),
	}
	if len(provider.ReceiptPubkey) > 0 {
		pubkey := base64.StdEncoding.EncodeToString(provider.ReceiptPubkey)
		resp.ReceiptPubkey = &pubkey
	}
	if provider.ReceiptPubkeyPrev != nil && now.Before(provider.ReceiptPubkeyPrev.ExpiresAt) {
		resp.ReceiptPubkeyPrev = &receiptKeysPreviousPubkey{
			Pubkey:    base64.StdEncoding.EncodeToString(provider.ReceiptPubkeyPrev.Pubkey),
			RotatedAt: provider.ReceiptPubkeyPrev.RotatedAt.UTC().Format(time.RFC3339),
			ExpiresAt: provider.ReceiptPubkeyPrev.ExpiresAt.UTC().Format(time.RFC3339),
		}
	}

	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "public, max-age=300")
	if err := json.NewEncoder(w).Encode(resp); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("write receipt keys response failed")
	}
}

// SPEC-015 §M.4 — serve the verified signed catalog bytes under the
// effectively-active catalog's id. Public, unauthenticated, rate-
// limited (shares the receipt-keys bucket so a single attacker
// cannot starve the buyer surface). 404 when (a) no catalog
// configured, (b) catalog failed to load/verify, OR (c) the path
// segment does not match the active catalog_id.
func (s *Server) handleCatalogFile(w http.ResponseWriter, r *http.Request) {
	s.serveCatalogFile(w, r, strings.TrimSpace(chi.URLParam(r, "catalog_id")))
}

// handleCatalogCurrent serves the effectively-active catalog without requiring
// clients to discover catalog_id through operator-only /poolz.
func (s *Server) handleCatalogCurrent(w http.ResponseWriter, r *http.Request) {
	s.serveCatalogFile(w, r, "")
}

func (s *Server) serveCatalogFile(w http.ResponseWriter, r *http.Request, requested string) {
	if !s.allowReceiptKeys(r) {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "Catalog endpoint rate limit exceeded")
		return
	}
	active, data, ok := tier2.CatalogSnapshot()
	if !ok {
		writeError(w, http.StatusNotFound, "catalog_not_found", "Catalog not found")
		return
	}
	if requested != "" && requested != active {
		writeError(w, http.StatusNotFound, "catalog_not_found", "Catalog not found")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "public, max-age=300")
	if _, err := w.Write(data); err != nil {
		s.log.Warn().Err(err).Str("catalog_id", active).Msg("write catalog file response failed")
	}
}

// SPEC-015 §M.4 — serve the catalog signing pubkey.
// `{"pubkey":"<43-char base64url-unpadded>","alg":"Ed25519"}`. The
// pubkey comes from Tier2Config.CatalogPublicKey, which the
// coordinator already uses to verify the loaded catalog — so the
// trust root is the same operator-configured key (§M.3.3 operator-
// mutable trust posture, inherited from §10.7).
func (s *Server) handleCatalogPubkey(w http.ResponseWriter, r *http.Request) {
	if !s.allowReceiptKeys(r) {
		w.Header().Set("Retry-After", "1")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "Catalog endpoint rate limit exceeded")
		return
	}
	cfg := s.tier2Config()
	pubkey := strings.TrimSpace(cfg.CatalogPublicKey)
	if !tier2.Active() || pubkey == "" {
		writeError(w, http.StatusNotFound, "catalog_not_found", "Catalog not found")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "public, max-age=300")
	if err := json.NewEncoder(w).Encode(map[string]any{
		"pubkey": pubkey,
		"alg":    "Ed25519",
	}); err != nil {
		s.log.Warn().Err(err).Msg("write catalog pubkey response failed")
	}
}

func (s *Server) allowPoolCheck(r *http.Request) bool {
	key := s.poolCheckClientKey(r)
	now := s.now()
	s.poolCheckMu.Lock()
	defer s.poolCheckMu.Unlock()
	s.evictPoolCheckEntries(now)
	if r.URL.Query().Get("details") == "readiness" {
		const (
			readinessSourceRatePerSecond = 20.0
			readinessSourceBurst         = 60.0
			readinessRatePerSecond       = 2.0
			readinessBurst               = 6.0
		)
		providerID := strings.TrimSpace(r.URL.Query().Get("provider_id"))
		if len(providerID) > 128 {
			providerID = "invalid"
		}
		// Readiness is provider-scoped so independent providers behind the
		// same NAT do not suppress each other's serving verdicts. The client
		// IP remains part of the key to bound arbitrary cross-source probing.
		providerKey := key + "\x00readiness\x00" + providerID
		bucket, ok := s.poolReadinessLimiters[providerKey]
		if !ok {
			bucket = receiptKeysBucket{tokens: readinessBurst, last: now}
		}
		if elapsed := now.Sub(bucket.last).Seconds(); elapsed > 0 {
			bucket.tokens = math.Min(readinessBurst, bucket.tokens+elapsed*readinessRatePerSecond)
			bucket.last = now
		}
		if bucket.tokens < 1 {
			// A noisy provider cannot consume the shared NAT allowance once its
			// own fair-share bucket is exhausted.
			s.poolReadinessLimiters[providerKey] = bucket
			return false
		}

		// Bound the aggregate work and provider-bucket cardinality that one
		// source can create by rotating attacker-controlled provider IDs. Keep
		// both debits transactional: a source rejection does not create or
		// consume a new provider bucket.
		sourceKey := key + "\x00readiness-source"
		sourceBucket, ok := s.poolReadinessSources[sourceKey]
		if !ok {
			sourceBucket = receiptKeysBucket{tokens: readinessSourceBurst, last: now}
		}
		if elapsed := now.Sub(sourceBucket.last).Seconds(); elapsed > 0 {
			sourceBucket.tokens = math.Min(readinessSourceBurst, sourceBucket.tokens+elapsed*readinessSourceRatePerSecond)
			sourceBucket.last = now
		}
		if sourceBucket.tokens < 1 {
			s.poolReadinessSources[sourceKey] = sourceBucket
			return false
		}
		sourceBucket.tokens--
		sourceBucket.last = now
		s.poolReadinessSources[sourceKey] = sourceBucket
		bucket.tokens--
		bucket.last = now
		s.poolReadinessLimiters[providerKey] = bucket
		s.evictPoolCheckEntries(now)
		return true
	}
	if prev, ok := s.poolCheckLast[key]; ok {
		if now.Sub(prev) < time.Second {
			return false
		}
	}
	s.poolCheckLast[key] = now
	s.evictPoolCheckEntries(now)
	return true
}

func (s *Server) allowReceiptKeys(r *http.Request) bool {
	const (
		receiptKeysRatePerSecond = 10.0
		receiptKeysBurst         = 10.0
	)
	key := s.poolCheckClientKey(r)
	now := s.now()
	s.receiptKeysMu.Lock()
	defer s.receiptKeysMu.Unlock()
	s.evictReceiptKeyEntries(now)

	bucket, ok := s.receiptKeysLimiters[key]
	if !ok {
		bucket = receiptKeysBucket{tokens: receiptKeysBurst, last: now}
	}
	if bucket.last.IsZero() {
		bucket.last = now
	}
	if elapsed := now.Sub(bucket.last).Seconds(); elapsed > 0 {
		bucket.tokens = math.Min(receiptKeysBurst, bucket.tokens+elapsed*receiptKeysRatePerSecond)
		bucket.last = now
	}
	if bucket.tokens < 1 {
		s.receiptKeysLimiters[key] = bucket
		return false
	}
	bucket.tokens--
	bucket.last = now
	s.receiptKeysLimiters[key] = bucket
	s.evictReceiptKeyEntries(now)
	return true
}

func (s *Server) evictPoolCheckEntries(now time.Time) {
	cutoff := now.Add(-s.poolCheckTTL)
	for key, seen := range s.poolCheckLast {
		if seen.Before(cutoff) {
			delete(s.poolCheckLast, key)
		}
	}
	for len(s.poolCheckLast) > s.poolCheckMaxEntries {
		var oldestKey string
		var oldest time.Time
		for key, seen := range s.poolCheckLast {
			if oldestKey == "" || seen.Before(oldest) {
				oldestKey = key
				oldest = seen
			}
		}
		if oldestKey == "" {
			return
		}
		delete(s.poolCheckLast, oldestKey)
	}
	for key, bucket := range s.poolReadinessSources {
		if bucket.last.Before(cutoff) {
			delete(s.poolReadinessSources, key)
		}
	}
	for len(s.poolReadinessSources) > s.poolCheckMaxEntries {
		var oldestKey string
		var oldest time.Time
		for key, bucket := range s.poolReadinessSources {
			if oldestKey == "" || bucket.last.Before(oldest) {
				oldestKey = key
				oldest = bucket.last
			}
		}
		if oldestKey == "" {
			return
		}
		delete(s.poolReadinessSources, oldestKey)
	}
	for key, bucket := range s.poolReadinessLimiters {
		if bucket.last.Before(cutoff) {
			delete(s.poolReadinessLimiters, key)
		}
	}
	for len(s.poolReadinessLimiters) > s.poolCheckMaxEntries {
		var oldestKey string
		var oldest time.Time
		for key, bucket := range s.poolReadinessLimiters {
			if oldestKey == "" || bucket.last.Before(oldest) {
				oldestKey = key
				oldest = bucket.last
			}
		}
		if oldestKey == "" {
			return
		}
		delete(s.poolReadinessLimiters, oldestKey)
	}
}

func (s *Server) evictReceiptKeyEntries(now time.Time) {
	cutoff := now.Add(-s.receiptKeysTTL)
	for key, bucket := range s.receiptKeysLimiters {
		if bucket.last.Before(cutoff) {
			delete(s.receiptKeysLimiters, key)
		}
	}
	for len(s.receiptKeysLimiters) > s.receiptKeysMaxEntries {
		var oldestKey string
		var oldest time.Time
		for key, bucket := range s.receiptKeysLimiters {
			if oldestKey == "" || bucket.last.Before(oldest) {
				oldestKey = key
				oldest = bucket.last
			}
		}
		if oldestKey == "" {
			return
		}
		delete(s.receiptKeysLimiters, oldestKey)
	}
}

// poolCheckClientKey returns the per-source key used for the
// /poolz, /v1/receipt-keys/*, and /catalog/* rate-limit buckets.
//
// When r.RemoteAddr falls inside the configured trusted-proxy CIDR
// set (`proxy.trusted_proxies`; default `["127.0.0.0/8", "::1/128"]`
// covers the production nginx-on-localhost topology) the helper
// honors the forwarded-for chain:
//
//  1. `X-Forwarded-For`: rightmost-untrusted hop — the closest IP in
//     the chain that is NOT itself in the trusted-proxy set. This is
//     the standard "rightmost untrusted" pattern (`MDN
//     X-Forwarded-For`); it survives chained trusted proxies (LB →
//     nginx → coordinator) without admitting a buyer-supplied
//     leftmost IP into the bucket key.
//  2. `X-Real-IP`: nginx's single-hop alias if the operator's nginx
//     site sets it (`proxy_set_header X-Real-IP $remote_addr`) but
//     does NOT set `X-Forwarded-For`.
//  3. Fallback to r.RemoteAddr (the trusted-proxy's IP) if neither
//     header is usable.
//
// When r.RemoteAddr is OUTSIDE the trusted set, the helper IGNORES
// both forwarded headers entirely and returns r.RemoteAddr's IP. An
// attacker on the open internet cannot spoof their bucket key by
// sending `X-Forwarded-For` / `X-Real-IP` themselves; only operators
// who explicitly trust a proxy CIDR opt their setup into header-
// based keying.
//
// Issue #125. Mirrors ws.remoteIPForUnauthSemaphore in shape (which
// still implements the narrower loopback-only X-Real-IP path; that
// path is deliberately not unified into this helper because the WS
// admission semaphore lives in a different package and its surface
// is intentionally minimal — a future PR may converge both onto a
// shared `httpip` helper).
func (s *Server) poolCheckClientKey(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil || host == "" {
		host = r.RemoteAddr
	}
	hostAddr, parseErr := netip.ParseAddr(host)
	if parseErr != nil {
		// Unparseable r.RemoteAddr — never trust the forwarded headers
		// in this case; return whatever we have so the bucket key is
		// at least deterministic per malformed peer.
		if host == "" {
			return r.RemoteAddr
		}
		return host
	}
	if !isTrustedProxy(hostAddr, s.trustedProxies) {
		// Direct (untrusted) connection — IGNORE X-Forwarded-For /
		// X-Real-IP, key on the actual peer.
		return host
	}
	// Trusted proxy. Walk X-Forwarded-For right-to-left for the first
	// non-trusted hop; that is the buyer-visible IP we want to key on.
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		if client := rightmostUntrustedXFF(xff, s.trustedProxies); client != "" {
			return client
		}
	}
	// X-Real-IP: parse via netip.ParseAddr to canonicalize and reject
	// junk (issue #125 security-lane L1). nginx's standard
	// `proxy_set_header X-Real-IP $remote_addr` produces a bare IP
	// without port, so a port-bearing value is treated as malformed
	// and falls through. An attacker who sneaks a non-IP value past a
	// trusted proxy cannot poison the bucket key — we use the canonical
	// addr.String() form instead.
	if realIP := strings.TrimSpace(r.Header.Get("X-Real-IP")); realIP != "" {
		if addr, err := netip.ParseAddr(realIP); err == nil {
			return addr.String()
		}
	}
	return host
}

// isTrustedProxy reports whether addr falls inside any of the
// configured trusted-proxy prefixes. Pure function — both
// poolCheckClientKey and rightmostUntrustedXFF call it so the
// prefix-membership check is in exactly one place (architect-lane
// follow-up to issue #125). A nil/empty trusted slice returns false
// — strictest possible posture (no proxy is trusted; always key on
// r.RemoteAddr).
func isTrustedProxy(addr netip.Addr, trusted []netip.Prefix) bool {
	for _, p := range trusted {
		if p.Contains(addr) {
			return true
		}
	}
	return false
}

// rightmostUntrustedXFF walks X-Forwarded-For from RIGHT to LEFT
// (last hop nearest the coordinator → first hop nearest the buyer)
// and returns the first entry whose IP is NOT in the trusted-proxy
// set. That entry is the buyer-visible IP — survives chained trusted
// proxies (LB → nginx → coordinator) without admitting a buyer-
// supplied leftmost IP.
//
// Behavior:
//   - Returns "" on empty header / unparseable hops / all-hops-trusted
//     (the caller's fallback path then runs).
//   - Each hop is trimmed; brackets stripped if present
//     ([2001:db8::1]:443 → 2001:db8::1).
//   - Hops with attached :port are split via net.SplitHostPort before
//     the prefix check; bare IPs (no port) keep their literal value;
//     either way the final IP is parsed via netip.ParseAddr.
//
// MDN: "Take care when leftmost values are user-controlled. Use the
// rightmost-untrusted entry instead." We do exactly that.
func rightmostUntrustedXFF(header string, trusted []netip.Prefix) string {
	hops := strings.Split(header, ",")
	for i := len(hops) - 1; i >= 0; i-- {
		raw := strings.TrimSpace(hops[i])
		if raw == "" {
			continue
		}
		// Strip optional [v6]:port or v4:port suffix.
		host := raw
		if h, _, err := net.SplitHostPort(raw); err == nil {
			host = h
		}
		// Strip lone IPv6 brackets if no port was present.
		host = strings.Trim(host, "[]")
		addr, err := netip.ParseAddr(host)
		if err != nil {
			continue
		}
		if !isTrustedProxy(addr, trusted) {
			return addr.String()
		}
	}
	return ""
}

type modelsResponse struct {
	Object string         `json:"object"`
	Data   []modelEntry   `json:"data"`
	Tier2  map[string]any `json:"tier2,omitempty"`
}

type modelEntry struct {
	Aliases          []string                    `json:"aliases,omitempty"`
	ID               string                      `json:"id"`
	Object           string                      `json:"object"`
	Created          int64                       `json:"created"`
	OwnedBy          string                      `json:"owned_by"`
	ProviderCount    int                         `json:"provider_count"`
	MaxContextTokens int                         `json:"max_context_tokens"`
	TotalSlots       int                         `json:"total_slots"`
	Objective        string                      `json:"objective,omitempty"`
	Members          []string                    `json:"members,omitempty"`
	ComputeIntegrity modelComputeIntegrityStatus `json:"compute_integrity"`
	HashVerified     interface{}                 `json:"hash_verified,omitempty"`
	HashVerification *hashVerification           `json:"hash_verification,omitempty"`
	// PoolModel is the SPEC-006-R018 closed macprovider_pool_model object,
	// present only in an authorized pool view.
	PoolModel *poolModelListEntry `json:"macprovider_pool_model,omitempty"`
	// Capabilities and SupportedParameters advertise what the model serves
	// (SPEC-006 §21, #2107 D6), derived from the predicates the coordinator
	// and provider enforce.
	Capabilities        *modelCapabilities `json:"capabilities,omitempty"`
	SupportedParameters []string           `json:"supported_parameters,omitempty"`
	VerificationTier    string             `json:"verification_tier,omitempty"`
}

type modelComputeIntegrityStatus struct {
	SchemaVersion          string `json:"schema_version"`
	Status                 string `json:"status"`
	Mode                   string `json:"mode"`
	SettlementEffect       string `json:"settlement_effect"`
	LiveTelemetryAvailable bool   `json:"live_telemetry_available"`
	Reason                 string `json:"reason"`
	Disclosure             string `json:"disclosure"`
}

type hashVerification struct {
	Status                    string `json:"status"`
	VerifiedProviderCount     int    `json:"verified_provider_count"`
	UncataloguedProviderCount int    `json:"uncatalogued_provider_count"`
	MismatchProviderCount     int    `json:"mismatch_provider_count"`
	InvalidProviderCount      int    `json:"invalid_provider_count"`
	Catalogued                bool   `json:"catalogued"`
}

const buyerComputeIntegrityUnavailableDisclosure = computeintegrity.StatusCopyV1 + " Per-model buyer status is unavailable until live sanitized telemetry is wired; this field is not derived from static spec/package availability."

func unavailableModelComputeIntegrityStatus() modelComputeIntegrityStatus {
	return modelComputeIntegrityStatus{
		SchemaVersion:          "buyer_compute_integrity_status_v1",
		Status:                 "unavailable",
		Mode:                   "unavailable",
		SettlementEffect:       "not_evaluated",
		LiveTelemetryAvailable: false,
		Reason:                 "live_status_source_unavailable",
		Disclosure:             buyerComputeIntegrityUnavailableDisclosure,
	}
}

func (s *Server) handleModels(w http.ResponseWriter, r *http.Request) {
	models := map[string]modelEntry{}
	// SPEC-002-R011: each (provider, model) entry lists its model, so a
	// model served only by a further warm member is available.
	providers := s.pool.EntrySnapshot()
	// listed holds the providers that passed every listing gate below; the
	// Pillar A hash state is computed over exactly these.
	listed := make([]pool.Provider, 0, len(providers))
	cfg := s.tier2Config()
	pillarAActive := tier2.ModelHashActive(cfg)
	tier2Active := tier2.ConfigActive(cfg)
	for _, p := range providers {
		// SPEC-002 FR-B1: a provider at capacity (every slot in flight, or
		// busy) still lists its model; only the free-slot term of routing
		// eligibility is ignored here. Selection is unchanged.
		if pillarAActive && !p.ListingEligible() {
			continue
		}
		if !pillarAActive && (!p.CapacityEligible() || (p.State == pool.StateBusy && !p.ListingEligible())) {
			continue
		}
		if !s.byomDefaultPaidRoutingEligible(p) {
			continue
		}
		// Related: #2560 Track 1 — custom-tier BYOM providers are pinned-only
		// and must never advertise global pool availability in /v1/models.
		if p.IsCustomVerificationTier() {
			continue
		}
		listed = append(listed, p)
		excluded := tier2Active && s.tier2ProviderExcludedForConfig(p, cfg)
		entry := models[p.ModelID]
		if entry.ID == "" {
			entry = modelEntry{
				ID:               p.ModelID,
				Object:           "model",
				Created:          s.createdAt,
				OwnedBy:          "macprovider",
				ComputeIntegrity: unavailableModelComputeIntegrityStatus(),
				VerificationTier: pool.VerificationTierVerified,
			}
		}
		if !excluded {
			entry.ProviderCount++
			if p.MaxContextTokens > entry.MaxContextTokens {
				entry.MaxContextTokens = p.MaxContextTokens
			}
			entry.TotalSlots += p.SlotsTotal
			entry.Capabilities = mergeModelCapabilities(entry.Capabilities, p, s.providerSupportsVision(p))
		}
		models[p.ModelID] = entry
	}

	data := make([]modelEntry, 0, len(models))
	for _, entry := range models {
		entry.Aliases = billing.ModelAliases(entry.ID)
		s.applyBuyerUXConformance(&entry)
		finishModelCapabilities(&entry)
		data = append(data, entry)
	}
	// SPEC-006-R018: an authenticated request carrying an authorized pool
	// selection also lists that pool's signed model entries; the default
	// list never does, and an unauthorized selection fails closed.
	selectedPoolView := strings.TrimSpace(r.Header.Get("X-MacProvider-Pool")) != ""
	if selectedPoolView {
		poolModels, err := s.poolModelListEntries(r)
		if err != nil {
			s.writePoolUnavailable(w, s.now())
			return
		}
		data = poolModels
	} else {
		for name, class := range s.snapshotModelClasses() {
			data = append(data, modelEntry{
				ID: name, Object: "model", Created: s.createdAt, OwnedBy: "macprovider",
				Objective: class.Objective, Members: append([]string(nil), modelClassMembers(&class)...),
				ComputeIntegrity: unavailableModelComputeIntegrityStatus(),
			})
		}
		if pillarAActive {
			for i := range data {
				if data[i].Objective != "" {
					continue
				}
				s.applyHashVerification(&data[i], listed, cfg)
			}
		}
	}
	sort.Slice(data, func(i, j int) bool {
		return data[i].ID < data[j].ID
	})

	w.Header().Set("Content-Type", "application/json")
	resp := modelsResponse{Object: "list", Data: data}
	if tier2Active {
		resp.Tier2 = s.internalTier2Metadata()
	}
	if err := json.NewEncoder(w).Encode(resp); err != nil {
		s.log.Warn().Err(err).Msg("write models response failed")
	}
}

func (s *Server) pillarAActive() bool {
	return tier2.ModelHashActive(s.tier2Config())
}

func (s *Server) applyHashVerification(entry *modelEntry, providers []pool.Provider, cfg config.Tier2Config) {
	modelProviders := make([]pool.Provider, 0)
	catalogUnavailable := false
	for _, p := range providers {
		// Hash-verification buckets are per served binary (literal ModelID),
		// not per catalog-key billing equivalence. modelIDEqual/#900 aliases
		// must not cross-contaminate /v1/models Pillar-A status across
		// distinct HF ids that share a rate-card key.
		// providers is the set handleModels listed (every listing gate,
		// BYOM included); saturation does not change a model's hash state
		// (SPEC-002 FR-B1).
		if !strings.EqualFold(p.ModelID, entry.ID) {
			continue
		}
		status := s.effectiveHashStatus(p, cfg)
		if status == pool.HashStatusCatalogUnavailable {
			catalogUnavailable = true
		}
		p.HashStatus = status
		modelProviders = append(modelProviders, p)
	}
	counts := tier2.CountsForProviders(entry.ID, modelProviders)
	status := "all_uncatalogued"
	hashVerified := interface{}("uncatalogued")
	switch {
	case catalogUnavailable || tier2.CatalogUnavailable():
		status = "catalog_unavailable"
		hashVerified = false
	case counts.Mismatch > 0 || counts.Invalid > 0:
		status = "mismatch"
		hashVerified = false
	case counts.Verified > 0 && counts.Uncatalogued == 0:
		status = "all_verified"
		hashVerified = true
	case counts.Verified > 0:
		status = "partial"
		hashVerified = false
	default:
		status = "all_uncatalogued"
		hashVerified = "uncatalogued"
	}
	entry.HashVerified = hashVerified
	entry.HashVerification = &hashVerification{
		Status:                    status,
		VerifiedProviderCount:     counts.Verified,
		UncataloguedProviderCount: counts.Uncatalogued,
		MismatchProviderCount:     counts.Mismatch,
		InvalidProviderCount:      counts.Invalid,
		Catalogued:                tier2.Catalogued(entry.ID),
	}
}

type chatRequest struct {
	toolSelection *toolSelectionPolicy
	Model         string        `json:"model"`
	Messages      []chatMessage `json:"messages"`
	Stream        bool          `json:"stream"`
	hasVision     bool
	raw           json.RawMessage
	// poolID is the SPEC-042 Trusted Pool selected for this request (from
	// the authorized X-MacProvider-Pool header). "" means global (poolless)
	// routing — the default — which keeps selection byte-identical.
	poolID          string
	poolSnapshot    trustpool.Snapshot
	poolSnapshotSet bool
	// engineClass is the SPEC-006-R016 buyer engine selection as a runtime
	// class (from the gateway's X-MacProvider-Internal-Engine). "" means no
	// selection, which keeps selection byte-identical.
	engineClass string
	// maxTokens is the body's validated max_tokens (0 = absent), read by the
	// SPEC-002-R006 phase classifier.
	maxTokens int
	// multiTurnToolHistory records SPEC-018 §3.8 tool history (role:"tool"
	// or non-empty assistant tool_calls) or declared tools, so class
	// selection can drop members without a tool grammar.
	multiTurnToolHistory bool
	// declaresTools records a non-empty `tools` array (SPEC-018 §3.2 gate).
	declaresTools bool
	// structuredOutput records a json_object or json_schema response_format.
	structuredOutput bool
	// nonStrictSchemaLegacyRejection is set when response_format runs in
	// SPEC-019 §1a non-strict mode. It holds the pre-inference 400 a coordinator
	// and provider CLI before v0.3.0 returned for the same body, which selection
	// returns when no provider that supports non-strict mode remains.
	nonStrictSchemaLegacyRejection *schemaValidationError
}

type chatMessage struct {
	Role       string          `json:"role"`
	Content    json.RawMessage `json:"content"`
	ToolCallID string          `json:"tool_call_id"`
	ToolCalls  json.RawMessage `json:"tool_calls"`
}

type chatContentPart struct {
	Type     string          `json:"type"`
	Text     json.RawMessage `json:"text"`
	ImageURL json.RawMessage `json:"image_url"`
}

type requestToolCall struct {
	ID        string
	Name      string
	Arguments string
	MsgIndex  int
}

func (s *Server) handleChatCompletions(w http.ResponseWriter, r *http.Request) {
	externalRequestID := sanitizeExternalRequestID(r.Header.Get("X-Request-ID"))
	// SPEC-002 v1.5.0 / issue #211: gateway-forwarded account id.
	// Persisted into request_log.account_id so reconciliation can use
	// the composite (account_id, external_request_id) key (composite-PK
	// addendum from #196). Empty for direct legacy buyer calls and for
	// pre-SPEC-006 v0.9.1 gateways that only emit this header on the
	// sticky path.
	accountID := sanitizeAccountID(r.Header.Get("X-MacProvider-Account"))
	authenticatedAccount, hasAuthenticatedAccount := authenticatedAccountFromContext(r.Context())
	if hasAuthenticatedAccount {
		accountID = authenticatedAccount.ID()
	}
	requestID := requestIDForBuyerRequest()
	routingRequestID := uuid.NewString()
	originalRequestID := requestID
	startedAt := s.now()
	// state is allocated up-front so the billingRecorder captures the
	// pointer — pre-1c the inline logRowWithBilling closure read
	// mutable locals (routingDone, explicitRetries); post-1c those
	// locals migrated into forwardState; M3-10 hoists the closure
	// itself into *billingRecorder. The recorder still needs the live
	// state values at log-write time, so it holds *forwardState.
	state := newForwardState(startedAt)
	state.markConversationCacheOnly(r.Header)
	// SPEC-002-R005: the buyer chose the target of a pinned request, so none
	// of its attempts is a routing measurement.
	state.perfPinned = hasPinnedRoute(r.Header)
	state.capacityShed429Negotiated = strings.TrimSpace(r.Header.Get(capacityShed429CapabilityHeader)) == "1"
	w = &phaseTimingResponseWriter{ResponseWriter: w, state: state, now: s.now}
	// M3-10 (ARCH-6 close-out): the previously-inline logRowWithBilling
	// closure now lives as *billingRecorder. setModel / setStream /
	// setRequestID land before the first provider-bound recordRow call,
	// preserving the pre-refactor closure's "latest value at fire time"
	// semantics for what used to be captured outer-scope variables.
	rec := s.newBillingRecorder(r, state, startedAt, originalRequestID, externalRequestID, accountID, authenticatedAccount, hasAuthenticatedAccount)
	rec.settlementTrailersNegotiated = s.gatewayNegotiatedSettlementTrailers(r.Header) && rec.accountID != ""
	state.settlementTrailersNegotiated = rec.settlementTrailersNegotiated
	state.routeSnapshotV2Negotiated = rec.settlementTrailersNegotiated && s.gatewayNegotiatedRouteSnapshotV2(r.Header)
	// Runs before net/http sends the trailers (settlement_trailers.go).
	defer finalizeNegotiatedSettlementFinality(w.Header(), rec)
	// #766 single-terminal-wins arbiter (observe-only). Deferred here so the
	// agreement check runs after the whole request has settled — the WS paths
	// record their billing row AFTER the terminal write, so an end-of-handler
	// evaluation is the only point where both sides are known. It never
	// touches the response or the ledger.
	defer rec.evaluateTerminalAgreement()
	// Item 18: centrally stamp the positive no-prior-dispatch marker on any
	// terminal response written while no provider has been billably credited
	// for this request (rec.providerCredited false, and — for the current
	// terminal attempt whose billing row lands after its write on the WS paths
	// — dispatchedThisAttempt with a non-503 terminal). Wrapped after the
	// recorder so mark() reads the live billing state at write time; outermost
	// so it covers every downstream write path.
	w = &noPriorDispatchResponseWriter{ResponseWriter: w, rec: rec}
	// SPEC-050: admit the request against the account's allowance before any
	// attempt is dispatched (a refusal carries the no-prior-dispatch marker,
	// so the gateway refunds), and close the hold after the last attempt.
	if !s.admitAllowance(w, r, rec, accountID, externalRequestID, hasAuthenticatedAccount) {
		return
	}
	defer s.closeAllowance(rec, accountID, externalRequestID)
	if strings.TrimSpace(r.Header.Get(relayBlindExecutionAuthorizationHeader)) != "" {
		s.handleRelayBlindChat(w, r, rec, originalRequestID)
		return
	}
	if !contentEncodingSupported(r.Header.Values("Content-Encoding")) {
		msg := "v0.1.0 accepts `Content-Encoding: identity` or no `Content-Encoding` header; compressed request bodies are deferred to v0.2 per §10."
		rec.logBuyerFailure(http.StatusUnsupportedMediaType, msg)
		writeErrorWithParam(w, http.StatusUnsupportedMediaType, "request_content_encoding_unsupported", msg, "Content-Encoding")
		return
	}
	maxBodyBytes := s.maxChatBodyBytes
	body, err := io.ReadAll(io.LimitReader(r.Body, maxBodyBytes+1))
	if err != nil {
		rec.logBuyerFailure(http.StatusBadRequest, "Could not read request body")
		writeError(w, http.StatusBadRequest, "invalid_request", "Could not read request body")
		return
	}
	rec.setModel(modelForRequestLog(body))
	if int64(len(body)) > maxBodyBytes {
		rec.logBuyerFailure(http.StatusRequestEntityTooLarge, "Request body too large")
		writeError(w, http.StatusRequestEntityTooLarge, "request_body_too_large", "Request body too large")
		return
	}
	if relayBlindEnvelopeNamespace(body) {
		rec.logBuyerFailure(http.StatusBadRequest, "Relay-blind execution authorization is required")
		writeRelayBlindError(w, "relay_blind_downgrade_rejected", "Relay-blind execution authorization is required")
		return
	}
	if present, _ := privacyRequested(r); present {
		rec.logBuyerFailure(http.StatusBadRequest, "Privacy class marker is not valid for a plaintext request")
		writePrivacyClassError(w, privacyClassDowngrade, "Privacy class marker is not valid for a plaintext request")
		return
	}
	req, status, code, msg, param := validateChatRequestDetailed(body)
	if status != 0 {
		rec.logBuyerFailure(status, msg)
		if param != "" {
			writeErrorWithParam(w, status, code, msg, param)
		} else {
			writeError(w, status, code, msg)
		}
		return
	}
	if limit, ok, err := effectiveMaxOutputTokens(r.Header); err != nil {
		rec.logBuyerFailure(http.StatusBadRequest, "Invalid authenticated output limit")
		writeError(w, http.StatusBadRequest, "invalid_internal_max_output_tokens", "Invalid authenticated output limit")
		return
	} else if ok && req.maxTokens > limit {
		// SPEC-006 v0.9.84: the gateway clamps max_tokens into this header and
		// forwards the body unchanged, so the phase classifier reads the
		// clamped budget, not the body's.
		req.maxTokens = limit
	}
	rec.setModel(req.Model)
	rec.setStream(req.Stream)
	// SPEC-042 R002: honor the authorized pool selection header only when the
	// pool feature and durable store are configured, the request carries an
	// authenticated (gateway-context) account, durable replay verifies cleanly,
	// and the registry, fenced to that replay's revision under the same lock
	// as the read, authorizes that account for the selected pool. Defense in depth:
	// X-MacProvider-Pool is also in hasInternalRoutingHeader, so an unauthorized
	// buyer-port request carrying it is rejected before routing. A non-empty
	// authenticated pool header with no registry MUST fail closed here, not be
	// silently downgraded to global routing during gateway/coordinator rollback
	// races. Default byte-identical behavior is preserved only for requests with
	// no pool authority header.
	rawPoolHeader := strings.TrimSpace(r.Header.Get("X-MacProvider-Pool"))
	poolHeader := sanitizeAccountID(rawPoolHeader)
	if rawPoolHeader != "" && poolHeader == "" {
		rec.logNoDispatchClosure(sourceevidence.TerminalPoolUnavailable, http.StatusServiceUnavailable, "Pool unavailable")
		s.writePoolUnavailable(w, startedAt)
		return
	}
	if rawPoolHeader != "" && !hasAuthenticatedAccount {
		rec.logNoDispatchClosure(sourceevidence.TerminalPoolUnavailable, http.StatusServiceUnavailable, "Pool unavailable")
		s.writePoolUnavailable(w, startedAt)
		return
	}
	if rawPoolHeader != "" && s.trustPools == nil {
		rec.logNoDispatchClosure(sourceevidence.TerminalPoolUnavailable, http.StatusServiceUnavailable, "Pool unavailable")
		s.writePoolUnavailable(w, startedAt)
		return
	}
	if rawPoolHeader != "" {
		snap, authorized, err := s.authorizeTrustPoolFromDurableState(r.Context(), poolHeader, accountID)
		if err != nil {
			s.log.Warn().Err(err).Str("pool_id", poolHeader).Msg("trusted pool routing durable verification failed")
			rec.logNoDispatchClosure(sourceevidence.TerminalPoolUnavailable, http.StatusServiceUnavailable, "Pool unavailable")
			s.writePoolUnavailable(w, startedAt)
			return
		}
		if !authorized || !snap.Exists {
			rec.logNoDispatchClosure(sourceevidence.TerminalPoolUnavailable, http.StatusServiceUnavailable, "Pool unavailable")
			s.writePoolUnavailable(w, startedAt)
			return
		}
		if !snap.Routeable {
			if snap.RouteableExpired {
				rec.logBuyerFailure(http.StatusServiceUnavailable, "Pool policy/status freshness is stale")
				writeError(w, http.StatusServiceUnavailable, "pool_policy_stale", "Pool policy/status freshness is stale")
				return
			}
			rec.logNoDispatchClosure(sourceevidence.TerminalPoolUnavailable, http.StatusServiceUnavailable, "Pool unavailable")
			s.writePoolUnavailable(w, startedAt)
			return
		}
		req.poolID = poolHeader
		state.poolID = poolHeader
		req.poolSnapshot = snap
		req.poolSnapshotSet = true
	}
	// SPEC-006-R016: honor the engine selection only on a gateway-authenticated
	// request and only as a closed runtime class; anything else fails closed
	// before routing. SPEC-042-R014 filtering happens at every selection.
	engineClass, engineOK := internalEngineSelection(r.Header)
	if !engineOK || (engineClass != "" && !hasAuthenticatedAccount) {
		rec.logBuyerFailure(http.StatusBadRequest, "Invalid engine selection")
		writeError(w, http.StatusBadRequest, "invalid_engine_selection", "Invalid engine selection")
		return
	}
	req.engineClass = engineClass
	req.declaresTools = requestDeclaresTools(req.raw)
	// Declared tools need a tool grammar exactly as tool history does, so
	// class narrowing and per-candidate filtering cover first turns too.
	req.multiTurnToolHistory = hasMultiTurnToolData(req.Messages) || req.declaresTools
	// SPEC-042-R015: a name shared by several builds becomes one exact entry
	// here, so everything after this line sees only that entry.
	if req.poolSnapshotSet && poolmanifest.IsPoolModelID(req.Model) {
		if build, ok := s.resolvePoolModelBuild(r.Context(), r.Header, req); ok && build != req.Model {
			raw, err := routing.RewriteModel(req.raw, req.Model, build)
			if err != nil {
				rec.logBuyerFailure(http.StatusBadRequest, "Invalid model field")
				writeError(w, http.StatusBadRequest, "invalid_request", "Invalid model field")
				return
			}
			req.raw, req.Model = raw, build
			rec.setModel(build)
		}
	}
	var poolRuntimeAllowlist []string
	if req.poolSnapshotSet {
		poolRuntimeAllowlist = req.poolSnapshot.RuntimeAllowlist
	}
	if status, code, msg := unsupportedToolsModel(req, tier2.Default().ModelIDs, s.resolveModelClass(req.Model), poolRuntimeAllowlist); status != 0 {
		rec.logBuyerFailure(status, msg)
		writeErrorWithParam(w, status, code, msg, "tools")
		return
	}
	if status, code, msg := unsupportedMultiTurnToolModel(req, tier2.Default().ModelIDs, s.resolveModelClass(req.Model), poolRuntimeAllowlist); status != 0 {
		rec.logBuyerFailure(status, msg)
		writeError(w, status, code, msg)
		return
	}
	if idempotencyKey := normalizeIdempotencyKey(r.Header.Get("Idempotency-Key")); idempotencyKey != "" {
		if s.reqLogStore == nil {
			rec.logBuyerFailure(http.StatusServiceUnavailable, "Idempotency-Key requires durable request logging")
			writeError(w, http.StatusServiceUnavailable, "idempotency_unavailable", "Idempotency-Key requires durable request logging")
			return
		}
		bodyHash := sha256.Sum256(body)
		var reservedRequestID string
		var replay bool
		var err error
		if hasAuthenticatedAccount {
			reservedRequestID, replay, err = s.reqLogStore.ReserveIdempotencyKeyForAccount(r.Context(), authenticatedAccount, idempotencyKey, hex.EncodeToString(bodyHash[:]), originalRequestID, startedAt)
		} else {
			reservedRequestID, replay, err = s.reqLogStore.ReserveIdempotencyKey(r.Context(), accountID, idempotencyKey, hex.EncodeToString(bodyHash[:]), originalRequestID, startedAt)
		}
		if err != nil {
			if errors.Is(err, requestlog.ErrIdempotencyConflict) {
				rec.logBuyerFailure(http.StatusConflict, "Idempotency-Key was already used with a different request body")
				writeError(w, http.StatusConflict, "idempotency_key_body_mismatch", "Idempotency-Key was already used with a different request body")
				return
			}
			s.log.Warn().Err(err).Msg("idempotency reservation failed")
			rec.logBuyerFailure(http.StatusInternalServerError, "Could not reserve idempotency key")
			writeError(w, http.StatusInternalServerError, "idempotency_reservation_failed", "Could not reserve idempotency key")
			return
		}
		// A replay keeps its own id in the request log. Under the first request's
		// id, which may still be running, it would read as a second attempt and
		// void that request's credit.
		if replay {
			w.Header().Set("X-Request-ID", reservedRequestID)
			rec.logBuyerFailure(http.StatusConflict, "Idempotency-Key request is already recorded")
			writeError(w, http.StatusConflict, "idempotency_key_replayed", "Idempotency-Key request is already recorded")
			return
		}
		originalRequestID = reservedRequestID
		requestID = reservedRequestID
		routingRequestID = reservedRequestID
		rec.setRequestID(reservedRequestID)
	}
	// Coordinator-owned initial metadata binds recovery independently of
	// settlement trailers and follows any idempotency-assigned internal ID.
	w.Header().Set("X-MacProvider-Internal-Request-ID", requestID)
	// SPEC-017 v0.2.1 §5.2b.2: every authenticated request that reached
	// model resolution and whose key is not an admitted catalog row feeds
	// the intake aggregator — whether or not a provider serves it. The
	// aggregator retains neither the string nor the account.
	s.observeUnmatchedModel(req.Model, accountID, hasAuthenticatedAccount)
	if req.hasVision && req.Model != visionModelID {
		rec.setModel("")
		rec.logBuyerFailure(http.StatusBadRequest, "Image input is supported only by the qualified vision model")
		writeError(w, http.StatusBadRequest, "unsupported_media", "Image input is supported only by the qualified vision model")
		return
	}
	// SPEC-006-R018 / SPEC-042-R015: a pool/ model id exists only on its own
	// authorized pool route; anywhere else it answers as an unknown model.
	poolModelRequested := false
	if poolmanifest.IsPoolModelID(req.Model) {
		if _, ok := requestedPoolModelEntry(req.Model, req.poolID, req.poolSnapshot); !ok || !req.poolSnapshotSet {
			rec.setModel("")
			rec.logNoDispatchClosure(sourceevidence.TerminalModelNotFound, http.StatusNotFound, "No provider has advertised the requested model")
			writeError(w, http.StatusNotFound, "model_not_found", "No provider has advertised the requested model")
			return
		}
		poolModelRequested = true
	}
	if !poolModelRequested && !s.pool.ModelKnown(req.Model) && s.resolveModelClass(req.Model) == nil {
		if req.hasVision {
			writeError(w, http.StatusBadRequest, "unsupported_media", "Image input is supported only by the qualified vision model")
			return
		}
		// The buyer-supplied string of an unserved model is never persisted:
		// the request-log row carries a blank model and a constant message.
		rec.setModel("")
		rec.logNoDispatchClosure(sourceevidence.TerminalModelNotFound, http.StatusNotFound, "No provider has advertised the requested model")
		writeError(w, http.StatusNotFound, "model_not_found", "No provider has advertised the requested model")
		return
	}
	// logAttempt's retried argument is supplied by the caller — M2-1c
	// inlines state.explicitRetries at each call site instead of having
	// the closure capture the outer-scope `explicitRetries`. Pre-1c the
	// closure read from the captured variable; post-1c the three
	// unified-loop helpers (forwardStreamSequence, forwardWSNonStream-
	// Sequence, forwardHTTPSequence) bump state.explicitRetries and
	// pass it in, which keeps every log row consistent with the
	// transport's view of "what retry am I on" without relying on
	// closure-by-reference semantics that wouldn't survive the helper
	// boundary.
	//
	// M3-10: logAttempt stays as a local closure because the
	// estimated-prompt-token computation reads req.raw (the chat
	// request body), which is local to handleChatCompletions. The
	// closure delegates the actual row write to rec.recordRow, so the
	// billing/request-log orchestration that ARCH-6 flagged still
	// lives in *billingRecorder — only the per-attempt token-estimate
	// adapter remains here.
	gatewayStreamDeadline := time.Time{}
	// buyerCancelledAt is when the gateway's cancel arrived, not when the
	// row is logged: a cancel waits for the provider's terminal first.
	// cancelRecorded closes once the AfterFunc stored it; AfterFunc runs
	// asynchronously, so a row logged right after the cancel waits for it.
	var buyerCancelledAt atomic.Int64
	var cancelRecorded chan struct{}
	if hasAuthenticatedAccount && req.Stream {
		gatewayStreamDeadline, _ = unixMillisHeader(r.Header, gatewayStreamDeadlineHeader)
		if !gatewayStreamDeadline.IsZero() {
			cancelRecorded = make(chan struct{})
			stop := context.AfterFunc(r.Context(), func() {
				buyerCancelledAt.Store(s.now().UnixNano())
				close(cancelRecorded)
			})
			defer stop()
		}
	}
	cancelArrival := func() int64 {
		if cancelRecorded == nil || r.Context().Err() == nil {
			return 0
		}
		<-cancelRecorded
		return buyerCancelledAt.Load()
	}
	logAttemptWithReceiptState := func(provider pool.Provider, fallbackStatus int, attempt requestLogAttempt, retried int) (billing.SettlementReceiptState, bool, error) {
		if attempt.Logged {
			return billing.SettlementReceiptState{}, false, nil
		}
		status := attempt.Status
		if status == 0 {
			status = fallbackStatus
		}
		if attempt.PromptTokens == nil && attempt.ErrorCode == "" && (attempt.EstimatedCompTokens != nil || status == http.StatusBadGateway || status == http.StatusGatewayTimeout) {
			estimatedPrompt := int64(estimateRequestTokens(req.raw, req.hasVision))
			attempt.PromptTokens = &estimatedPrompt
		}
		if attempt.SettlementOutput == nil {
			attempt.SettlementOutput = settlementOutputForContent("", nil, nil, terminalStateFromAttempt(status, attempt.Error, attempt.ErrorCode))
		}
		// Labelled after the prompt estimate and terminal state above, which
		// read ErrorCode: the label changes neither, and billing's usageFor
		// treats request_timeout like an empty code.
		if at := cancelArrival(); at != 0 && gatewayStreamDeadlineReached(attempt, gatewayStreamDeadline, time.Unix(0, at)) {
			attempt.ErrorCode = requestTimeoutErrorCode
		}
		if err := rec.withPendingReceipt(provider, attempt.SettlementReceipt, func() error {
			return rec.recordRow(provider.AssignedID, provider.ProviderID, provider.RuntimeSource, status, attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens, attempt.Error, attempt.ErrorCode, retried, attempt.EstimatedCompTokens, attempt.FaultFlag, attempt.SettlementOutput)
		}); err != nil {
			return billing.SettlementReceiptState{}, false, err
		}
		return rec.ingestSettlementReceipt(provider, attempt.SettlementReceipt)
	}
	logAttempt := func(provider pool.Provider, fallbackStatus int, attempt requestLogAttempt, retried int) error {
		_, _, err := logAttemptWithReceiptState(provider, fallbackStatus, attempt, retried)
		return err
	}
	shouldLogAttempt := func(attempt requestLogAttempt) bool {
		return attempt.Status != 0 || attempt.PromptTokens != nil || attempt.CachedPromptTokens != nil || attempt.CompletionTokens != nil || attempt.EstimatedCompTokens != nil || attempt.Error != "" || attempt.ErrorCode != ""
	}
	// Snapshot prompt-token estimate so retry-path logRoutingDecisionRetry
	// can derive PreflightResult ("accepted" vs "not_applicable") without
	// re-tokenising req.raw on each advance. Issue #266 T1 R1 audit
	// MEDIUM fix.
	state.estimatedTokens = estimateRequestTokens(req.raw, req.hasVision)
	state.routingEstimatedTokens = routingRequestPromptTokenEstimate(req.raw, req.hasVision)
	rec.setPromptTokenUpperBound(requestPromptTokenUpperBound(req.raw, req.hasVision))
	provider, routeErr := s.selectProvider(r.Context(), routingRequestID, req, r.Header, state.dailyKey, state)
	if routeErr != nil {
		state.routingDone = s.now()
		state.phaseTiming.markCoordRoutingDone(state.routingDone)
		if poolModelRequested {
			rec.setModel("")
		}
		routeErr = buyerRouteError(routeErr, state)
		rec.logRow("", routeErr.status, nil, nil, routeErr.message, "", 0)
		writeRouteError(w, routeErr)
		return
	}
	state.routingDone = s.now()
	state.phaseTiming.markCoordRoutingDone(state.routingDone)
	state.provider = provider
	// SPEC-002-R007: trace the first selection for operators and the buyer.
	w.Header().Set(routeTraceHeader, s.noteRouteTrace(routingRequestID, req, r.Header, provider, state.routeDecision, state.routingEstimatedTokens))
	// SPEC-042 R005 generation fence is enforced centrally at the top of the
	// forwardWithFailover dispatch loop (covering initial, retry, and failover
	// dispatches) — see forward_with_failover.go.
	defer s.releaseQueuedSlotReservation(state) // safety net; accept-path releases earlier
	defer s.restoreConsumedForwardedSlot(state) // safety net; success-path restores earlier
	// M2-1c: the three transport loops (streaming, WS-non-streaming, HTTP)
	// previously duplicated the retry/failover/busy-marking decision tree.
	// They now share three thin helpers (forwardStreamSequence,
	// forwardWSNonStreamSequence, forwardHTTPSequence) that drive all
	// transition decisions off transportResult flags + *forwardState.
	// Per-loop scratch (excluded, failoverAttempted) lives here in
	// handleChatCompletions' local scope per audits/2026-06-10/
	// M2-1B_DESIGN.md §forwardState — not on the state struct, because
	// each call into the helpers is one transport sequence and scratch
	// does not survive transport boundaries.
	if req.Stream {
		excluded := map[string]struct{}{}
		s.forwardStreamSequence(w, r, req, requestID, originalRequestID, externalRequestID, startedAt, state, excluded, rec, logAttempt, logAttemptWithReceiptState, shouldLogAttempt)
		return
	}
	if state.provider.IsWSTunneled() {
		excluded := map[string]struct{}{}
		shouldFallThroughToHTTP := s.forwardWSNonStreamSequence(w, r, req, requestID, originalRequestID, externalRequestID, startedAt, state, excluded, rec, logAttempt, logAttemptWithReceiptState, shouldLogAttempt)
		if !shouldFallThroughToHTTP {
			return
		}
	}
	excluded := map[string]struct{}{}
	for key := range state.faultedRoutes {
		excluded[key] = struct{}{}
	}
	excluded[state.provider.SortKey()] = struct{}{}
	s.forwardHTTPSequence(w, r, req, requestID, originalRequestID, startedAt, state, excluded, rec)
}

// forwardStreamSequence is the unified loop body for streaming requests
// (req.Stream=true). It dispatches per-attempt to either forwardWS
// (WS-tunneled streaming) or forwardStreaming (HTTP streaming), pipes
// the native result through the appropriate classifier, and then drives
// retry / failover / busy-marking / committed-early-exit decisions off
// the resulting transportResult flags — the M2-1c unification of the
// three previously-duplicated transport loops at server.go:1085-1170.
//
// Audit-flagged invariants preserved:
//   - attempt_n numbering: identical across all transport types (logAttempt
//     consults explicitRetries which is bumped exclusively by
//     advanceToNextProvider, never by failoverCandidate).
//   - logAttempt row sequence: emitted once per non-cancelled attempt
//     before any branch decision, matching pre-refactor behaviour.
//   - HTTP-only per-attempt context timeout: STAYS inside forwardStreaming,
//     not in the unified loop (the loop never knows about it).
//   - WS-streaming pre-first-chunk failoverEligible + retryable=true is
//     branched on the classifier flags, not on transport kind — the
//     classifier already encoded this divergence in M2-1b.
func (s *Server) forwardStreamSequence(
	w http.ResponseWriter,
	r *http.Request,
	req chatRequest,
	requestID, originalRequestID, externalRequestID string,
	startedAt time.Time,
	state *forwardState,
	excluded map[string]struct{},
	rec *billingRecorder,
	logAttempt func(pool.Provider, int, requestLogAttempt, int) error,
	logAttemptWithReceiptState func(pool.Provider, int, requestLogAttempt, int) (billing.SettlementReceiptState, bool, error),
	shouldLogAttempt func(requestLogAttempt) bool,
) {
	// M2-1e (issue #94): thin wrapper that builds streaming callbacks
	// and delegates the decision tree to forwardWithFailover. Audit-
	// flagged INTENTIONAL invariants preserved inside the callbacks:
	//   - Streaming `failoverEligible` carries `retryable=true` (per
	//     classifyStreamResult); onFailoverMiss returns handled=false
	//     so the core falls through to shouldRetry — the audit-cited
	//     intentional divergence vs WS-non-streaming's fast-fail.
	//   - committed early-exit (renderCommitted): post-first-chunk
	//     disconnect / cancelled get final-OK semantics with
	//     stream_terminal logging (WS-tunneled disconnect only).
	//   - logRoutingDecisionRetry fires after every successful advance
	//     across ALL three transports (streaming + HTTP + WS-non-
	//     streaming) per issue #266 T1 — the pre-#266 asymmetry where
	//     WS-non-streaming skipped the emission was the SPEC-004 §7
	//     audit-explainability gap closed in this PR.
	cbs := transportCallbacks{
		dispatch: func(w http.ResponseWriter, r *http.Request, req chatRequest, requestID, _ string, _ time.Time, state *forwardState, rec *billingRecorder) (dispatchedAttempt, bool) {
			dispatchBody, err := s.dispatchBodyForProviderChecked(req, state.provider)
			if err != nil {
				if errors.Is(err, errVisionCapacityUnavailable) {
					rec.logRow(state.provider.AssignedID, http.StatusServiceUnavailable, nil, nil, "No qualified provider currently serves image input for the requested model", "", state.explicitRetries)
					writeError(w, http.StatusServiceUnavailable, "vision_capacity_unavailable", "No qualified provider currently serves image input for the requested model")
					return dispatchedAttempt{}, false
				}
				rec.logRow(state.provider.AssignedID, http.StatusBadGateway, nil, nil, "Selected provider failed; buyer should retry", "", state.explicitRetries)
				writeError(w, http.StatusBadGateway, "provider_failed", "Selected provider failed; buyer should retry")
				return dispatchedAttempt{}, false
			}
			// Buyer stream+tools stay stream=true so the Mac can flush role /
			// name-open while generating. concatSafeToolStream holds
			// function.arguments until they are one complete JSON object so
			// fleet 1.8.123's "{}"-then-object shape cannot reach Pi.
			providerStream := true
			if chatRequestDeclaresTools(req.raw) {
				state.declaredFunctionNames = declaredFunctionNames(req.raw)
			}
			settlementMetadata, err := rec.recordRouteSnapshot(dispatchBody, state.provider)
			if err != nil {
				writeRouteSnapshotError(w, rec, err)
				return dispatchedAttempt{}, false
			}
			// A negotiating gateway gets signed finality on every stream
			// (settlement_trailers.go); any other caller keeps the
			// unsigned trailers of an attempt with a route snapshot.
			if !prepareStreamingSettlementFinality(w.Header(), rec, settlementMetadata != nil) && settlementMetadata != nil {
				declareInternalSettlementOutcomeTrailers(w.Header(), rec)
			}
			endPoolDelivery, ok := s.beginPoolDelivery(state)
			if !ok {
				s.releaseQueuedSlotReservation(state)
				rec.logRow("", http.StatusConflict, nil, nil, "pool membership changed during routing", "pool_state_stale", state.explicitRetries)
				if !rec.providerCredited {
					w.Header().Set(settlementNoPriorDispatchHeader, "1")
				}
				writeError(w, http.StatusConflict, "pool_state_stale", "Pool membership changed during routing; please retry")
				return dispatchedAttempt{}, false
			}
			defer endPoolDelivery()
			// Settlement pre-dispatch guard passed; dispatching to the provider
			// now (item 18 no-charge marker: any non-503 terminal from here bills).
			rec.markProviderDispatched()
			wsTunneled := state.provider.IsWSTunneled()
			var tr transportResult
			var nativeResult wsForwardResult
			if wsTunneled {
				result, attempt := s.forwardWS(w, r, requestID, dispatchBody, state.provider, providerStream, s.attemptTimeout(r), nil, nil, settlementMetadata, state, rec.attemptN)
				tr = classifyStreamResult(result, statusForForwardResult(result), attempt)
				nativeResult = result
			} else {
				result, status, attempt := s.forwardStreaming(w, r, requestID, dispatchBody, state.provider, req.Model, s.attemptTimeout(r), settlementMetadata, state, rec.attemptN)
				tr = classifyStreamResult(result, status, attempt)
				nativeResult = result
			}
			if tr.attempt.ErrorCode == "tool_selection_validation_failed" || tr.attempt.ErrorCode == toolCallsDroppedCode {
				tr.retryable = false
				tr.failoverEligible = false
			}
			// Pre-refactor streaming gated the failoverCandidate
			// same-attempt re-route on `tr.failoverEligible && wsTunneled`
			// (server.go:1337). The classifier sets failoverEligible for
			// every pre-first-chunk disconnect regardless of transport,
			// but only the WS-tunneled streaming case actually invokes
			// failoverCandidate — HTTP-streaming pre-chunk disconnect
			// goes through normal shouldRetry+advance (which bumps
			// retried; pinned by forward_loop_test TestM92_RowSequence_*).
			// Clear the flag here so the core's failover branch fires
			// only for the WS-tunneled streaming case, matching pre-1e.
			if !wsTunneled {
				tr.failoverEligible = false
			}
			return dispatchedAttempt{
				tr:           tr,
				nativeResult: nativeResult,
				success:      nativeResult == wsForwardComplete,
			}, true
		},
		renderCommitted: func(_ http.ResponseWriter, _ *http.Request, dispatched dispatchedAttempt, state *forwardState) bool {
			tr := dispatched.tr
			if tr.cancelled {
				if shouldLogAttempt(tr.attempt) {
					receiptState, hasReceiptState, err := logAttemptWithReceiptState(state.provider, http.StatusOK, tr.attempt, state.explicitRetries)
					if err != nil {
						s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("committed streaming attempt log failed")
						setSettlementRecordFailedFinality(w.Header(), rec)
					} else if hasReceiptState {
						setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
					}
				}
			} else {
				receiptState, hasReceiptState, err := logAttemptWithReceiptState(state.provider, http.StatusOK, tr.attempt, state.explicitRetries)
				if err != nil {
					s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("committed streaming attempt log failed")
					setSettlementRecordFailedFinality(w.Header(), rec)
				} else if hasReceiptState {
					setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
				}
				if state.provider.IsWSTunneled() && dispatched.nativeResult == wsForwardProviderDisconnectedCommitted {
					s.logWSDeadMidRequest(originalRequestID, requestID, externalRequestID, state.provider, "stream_terminal", "")
				}
			}
			return true
		},
		renderSuccess: func(_ http.ResponseWriter, r *http.Request, req chatRequest, dispatched dispatchedAttempt, state *forwardState) {
			receiptState, hasReceiptState, err := logAttemptWithReceiptState(state.provider, http.StatusOK, dispatched.tr.attempt, state.explicitRetries)
			if err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("streaming success attempt log failed")
				setSettlementRecordFailedFinality(w.Header(), rec)
				return
			}
			if hasReceiptState {
				setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
			}
			if state.provider.IsWSTunneled() {
				s.stickyStore(r.Header, state.provider, req.Model)
			}
		},
		onFailoverHit: func(_, _ string, _ dispatchedAttempt, state *forwardState, next pool.Provider) {
			// Streaming gates failoverEligible on wsTunneled at the
			// dispatch callback (see the `if !wsTunneled {
			// tr.failoverEligible = false }` clear in this file's
			// streaming dispatch). The classifier itself sets
			// failoverEligible=true for every pre-first-chunk
			// disconnect regardless of transport (classifyStreamResult
			// at transport_result.go:154); the streaming dispatch
			// callback clears it for non-WS so the core's failover
			// branch — and therefore this hit hook — only fires for
			// WS-tunneled streaming, matching pre-refactor
			// `if tr.failoverEligible && wsTunneled` at server.go:1337.
			s.logWSDeadMidRequest(originalRequestID, requestID, externalRequestID, state.provider, "failover", next.ProviderID)
		},
		onFailoverMiss: func(_ http.ResponseWriter, _ *http.Request, _ dispatchedAttempt, state *forwardState) bool {
			// Streaming intentional divergence: failoverEligible carries
			// retryable=true. A miss must fall THROUGH to shouldRetry —
			// return handled=false to let the core's retry-budget gate
			// evaluate. The fast_fail event is still logged here so the
			// downstream observability tracks the same shape as
			// pre-refactor server.go:1347.
			s.logWSDeadMidRequest(originalRequestID, requestID, externalRequestID, state.provider, "fast_fail", "")
			return false
		},
		skipRetryBudgetCheck: func(dispatched dispatchedAttempt) bool {
			return dispatched.nativeResult == wsForwardQueueFull || dispatched.nativeResult == wsForwardEntryNotLoaded
		},
		renderRetryExhausted: func(w http.ResponseWriter, dispatched dispatchedAttempt, state *forwardState) {
			// Curated attempt.Error: classifyStreamResult populated
			// dispatched.tr.attempt with the curated error string;
			// logAttempt reads from tr.attempt — never from a raw err
			// mirror. Carry-forward from PR #61 security audit.
			receiptState, hasReceiptState, err := logAttemptWithReceiptState(state.provider, dispatched.tr.status, dispatched.tr.attempt, state.explicitRetries)
			if err != nil {
				writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
				return
			}
			if hasReceiptState {
				setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
			}
			if state.capacityRefused && (dispatched.nativeResult == wsForwardQueueFull || dispatched.nativeResult == wsForwardUnavailable) {
				writeRouteError(w, buyerRouteError(capacityShedRouteErrorWithLegacy(state.requestedModel, "Selected provider is not reachable"), state))
				return
			}
			if dispatched.tr.attempt.ErrorCode == "tool_selection_validation_failed" {
				writeToolSelectionError(w)
				return
			}
			writeStreamForwardError(w, dispatched.nativeResult, dispatched.tr.attempt.Error)
		},
		logRetryAttempt: func(dispatched dispatchedAttempt, state *forwardState) {
			receiptState, hasReceiptState, err := logAttemptWithReceiptState(state.provider, dispatched.tr.status, dispatched.tr.attempt, state.explicitRetries)
			if err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("streaming retry attempt log failed")
			} else if hasReceiptState {
				setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
			}
		},
		afterAdvance: func(state *forwardState, nextRouteID string) bool {
			s.logRoutingDecisionRetry(
				nextRouteID,
				[]pool.Provider{state.provider},
				"retry",
				state.provider.ProviderID,
				"retry_"+itoa(state.explicitRetries),
				retryDecisionAttrs{
					AttemptIndex:    state.explicitRetries + 1,
					RetryCount:      state.explicitRetries,
					Retried:         state.explicitRetries,
					RetryReason:     "streaming_advance",
					PreflightResult: s.preflightLabel(state.routingEstimatedTokens),
				},
			)
			return false
		},
	}
	s.forwardWithFailover(w, r, req, requestID, originalRequestID, startedAt, state, excluded, rec, cbs)
}

// forwardWSNonStreamSequence is the unified loop body for non-streaming
// WS-tunneled requests — collapses server.go:1172-1257 pre-refactor.
// Returns shouldFallThroughToHTTP=true when the loop's "advance picked
// a non-WS provider" break-condition fires, signalling the caller to
// run the HTTP non-streaming loop on state.provider.
//
// Audit-flagged invariants preserved:
//   - WS-non-streaming failoverEligible carries retryable=false in the
//     classifier; the loop branches on the flag pair to fast-fail with
//     502 when failover misses, NOT falling through to shouldRetry.
//     This is the audit-cited intentional divergence vs streaming.
//   - Cancelled / Failed / Unavailable short-circuit return without
//     advance, matching pre-refactor behaviour at server.go:1208-1213.
func (s *Server) forwardWSNonStreamSequence(
	w http.ResponseWriter,
	r *http.Request,
	req chatRequest,
	requestID, originalRequestID, externalRequestID string,
	startedAt time.Time,
	state *forwardState,
	excluded map[string]struct{},
	rec *billingRecorder,
	logAttempt func(pool.Provider, int, requestLogAttempt, int) error,
	logAttemptWithReceiptState func(pool.Provider, int, requestLogAttempt, int) (billing.SettlementReceiptState, bool, error),
	shouldLogAttempt func(requestLogAttempt) bool,
) (shouldFallThroughToHTTP bool) {
	// M2-1e (issue #94): now a thin wrapper that builds per-transport
	// callbacks and delegates the decision tree to forwardWithFailover.
	// Audit-flagged INTENTIONAL invariants preserved inside the
	// callbacks:
	//   - failoverEligible carries retryable=false (per classifyWSResult);
	//     onFailoverMiss returns handled=true to fast-fail with 502 rather
	//     than fall through to shouldRetry — the audit-cited intentional
	//     divergence vs streaming.
	//   - Cancelled / Failed / Unavailable short-circuit via
	//     handleNonRetryableTerminal — no advance, no failover.
	//   - Queue-full (wsForwardQueueFull): markBusy fires in the shared
	//     core; the retry-budget gate is bypassed via skipRetryBudgetCheck
	//     to preserve the M2-1d "always advance on queue-full" behaviour
	//     pinned by forward_loop_test scenario
	//     TestM2_1D_RowSequence_WSNonStreamingQueueFullThroughAdvance.
	//   - afterAdvance / afterFailoverHit return true when the new
	//     provider is not WS so the caller falls through to the HTTP loop
	//     on state.provider.
	cbs := transportCallbacks{
		dispatch: func(w http.ResponseWriter, r *http.Request, req chatRequest, requestID, _ string, _ time.Time, state *forwardState, rec *billingRecorder) (dispatchedAttempt, bool) {
			dispatchBody, err := s.dispatchBodyForProviderChecked(req, state.provider)
			if err != nil {
				if errors.Is(err, errVisionCapacityUnavailable) {
					rec.logRow(state.provider.AssignedID, http.StatusServiceUnavailable, nil, nil, "No qualified provider currently serves image input for the requested model", "", state.explicitRetries)
					writeError(w, http.StatusServiceUnavailable, "vision_capacity_unavailable", "No qualified provider currently serves image input for the requested model")
					return dispatchedAttempt{}, false
				}
				rec.logRow(state.provider.AssignedID, http.StatusBadGateway, nil, nil, "Selected provider failed; buyer should retry", "", state.explicitRetries)
				writeError(w, http.StatusBadGateway, "provider_failed", "Selected provider failed; buyer should retry")
				return dispatchedAttempt{}, false
			}
			settlementMetadata, err := rec.recordRouteSnapshot(dispatchBody, state.provider)
			if err != nil {
				writeRouteSnapshotError(w, rec, err)
				return dispatchedAttempt{}, false
			}
			logSuccess := func(attempt requestLogAttempt) error {
				receiptState, hasReceiptState, err := logAttemptWithReceiptState(state.provider, http.StatusOK, attempt, state.explicitRetries)
				if err != nil {
					// After delivery (negotiated trailers) the buyer already
					// has the body: send the signed failure tuple (refund
					// in enforce, legacy otherwise). A no-op in the
					// record-before-write order, which answers 500 instead.
					setSettlementRecordFailedFinality(w.Header(), rec)
					return err
				}
				setNonStreamingSettlementFinality(w.Header(), rec, receiptState, hasReceiptState)
				return nil
			}
			endPoolDelivery, ok := s.beginPoolDelivery(state)
			if !ok {
				s.releaseQueuedSlotReservation(state)
				rec.logRow("", http.StatusConflict, nil, nil, "pool membership changed during routing", "pool_state_stale", state.explicitRetries)
				if !rec.providerCredited {
					w.Header().Set(settlementNoPriorDispatchHeader, "1")
				}
				writeError(w, http.StatusConflict, "pool_state_stale", "Pool membership changed during routing; please retry")
				return dispatchedAttempt{}, false
			}
			defer endPoolDelivery()
			// Settlement pre-dispatch guard passed; we are now dispatching to the
			// provider. Any non-503 terminal from here bills (item 18).
			rec.markProviderDispatched()
			// nil keeps the pre-#1690 record-before-write order for a
			// gateway that did not advertise trailer finality.
			var declareTrailers func(http.Header)
			if rec.settlementTrailersNegotiated {
				declareTrailers = func(h http.Header) {
					declareNonStreamingSettlementTrailers(h, rec)
				}
			}
			result, attempt := s.forwardWS(w, r, requestID, dispatchBody, state.provider, false, s.attemptTimeout(r), logSuccess, declareTrailers, settlementMetadata, state, rec.attemptN)
			tr := classifyWSResult(result, attempt)
			return dispatchedAttempt{
				tr:           tr,
				nativeResult: result,
				success:      result == wsForwardComplete,
			}, true
		},
		handleNonRetryableTerminal: func(_ http.ResponseWriter, dispatched dispatchedAttempt, state *forwardState) bool {
			result := dispatched.nativeResult
			if result == wsForwardFailed || result == wsForwardUnavailable || result == wsForwardCancelled || result == wsForwardRequestTooLarge {
				if result != wsForwardCancelled || shouldLogAttempt(dispatched.tr.attempt) {
					if err := logAttempt(state.provider, statusForForwardResult(result), dispatched.tr.attempt, state.explicitRetries); err != nil {
						s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("ws terminal attempt log failed")
					}
				}
				return true
			}
			return false
		},
		renderSuccess: func(_ http.ResponseWriter, r *http.Request, req chatRequest, dispatched dispatchedAttempt, state *forwardState) {
			if err := logAttempt(state.provider, http.StatusOK, dispatched.tr.attempt, state.explicitRetries); err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("ws success attempt log failed")
				return
			}
			s.stickyStore(r.Header, state.provider, req.Model)
		},
		onFailoverHit: func(_, _ string, dispatched dispatchedAttempt, state *forwardState, next pool.Provider) {
			s.logWSDeadMidRequest(originalRequestID, requestID, externalRequestID, state.provider, "failover", next.ProviderID)
			if err := logAttempt(state.provider, http.StatusBadGateway, dispatched.tr.attempt, state.explicitRetries); err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("ws failover attempt log failed")
			}
		},
		afterFailoverHit: func(state *forwardState) bool {
			return !state.provider.IsWSTunneled()
		},
		onFailoverMiss: func(w http.ResponseWriter, _ *http.Request, dispatched dispatchedAttempt, state *forwardState) bool {
			// Intentional divergence vs streaming: WS-non-streaming
			// failoverEligible carries retryable=false, so a miss MUST
			// fast-fail with 502 — NOT fall through to shouldRetry.
			s.logWSDeadMidRequest(originalRequestID, requestID, externalRequestID, state.provider, "fast_fail", "")
			receiptState, hasReceiptState, err := logAttemptWithReceiptState(state.provider, http.StatusBadGateway, dispatched.tr.attempt, state.explicitRetries)
			if err != nil {
				writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
				return true
			}
			if hasReceiptState {
				setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
			}
			writeError(w, http.StatusBadGateway, "provider_disconnected", "Selected provider disconnected; buyer should retry")
			return true
		},
		skipRetryBudgetCheck: func(dispatched dispatchedAttempt) bool {
			// Queue-full bypasses the retry-budget gate (always advances
			// when a candidate exists). M2-1d-preserved behaviour pinned
			// by forward_loop_test scenario
			// TestM2_1D_RowSequence_WSNonStreamingQueueFullThroughAdvance.
			return dispatched.nativeResult == wsForwardQueueFull || dispatched.nativeResult == wsForwardEntryNotLoaded
		},
		renderRetryExhausted: func(w http.ResponseWriter, dispatched dispatchedAttempt, state *forwardState) {
			// Only the timeout branch reaches this in WS-non-streaming
			// today: failoverEligible's miss path renders + returns
			// inside onFailoverMiss; queue-full skips the gate above;
			// cancelled/failed/unavailable short-circuit before fault
			// mutation. The 504/provider_timeout envelope mirrors the
			// pre-refactor inline branch at server.go:1423-1424.
			receiptState, hasReceiptState, err := logAttemptWithReceiptState(state.provider, http.StatusGatewayTimeout, dispatched.tr.attempt, state.explicitRetries)
			if err != nil {
				writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
				return
			}
			if hasReceiptState {
				setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
			}
			writeError(w, http.StatusGatewayTimeout, "provider_timeout", "Selected provider timed out; buyer should retry")
		},
		logRetryAttempt: func(dispatched dispatchedAttempt, state *forwardState) {
			// Timeout: classifier-mapped status (504). Queue-full: 503.
			// Matches pre-refactor pattern (timeout at server.go:1427,
			// queue-full at :1487).
			status := http.StatusGatewayTimeout
			if dispatched.nativeResult == wsForwardQueueFull || dispatched.nativeResult == wsForwardEntryNotLoaded {
				status = http.StatusServiceUnavailable
			}
			if err := logAttempt(state.provider, status, dispatched.tr.attempt, state.explicitRetries); err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("ws retry attempt log failed")
			}
		},
		afterAdvance: func(state *forwardState, nextRouteID string) bool {
			// WS-non-streaming-only signal: if advance landed on a non-WS
			// provider, the caller (handleChatCompletions) drives the
			// HTTP loop on state.provider. WS targets continue the loop.
			//
			// Issue #266 T1: WS-non-streaming previously skipped the
			// per-retry routing-decision log emitted by the streaming /
			// HTTP afterAdvance callbacks; emit it here too for parity
			// (FR-SR-17 audit-explainability surface is per-attempt,
			// not per-transport).
			s.logRoutingDecisionRetry(
				nextRouteID,
				[]pool.Provider{state.provider},
				"retry",
				state.provider.ProviderID,
				"retry_"+itoa(state.explicitRetries),
				retryDecisionAttrs{
					AttemptIndex:    state.explicitRetries + 1,
					RetryCount:      state.explicitRetries,
					Retried:         state.explicitRetries,
					RetryReason:     "ws_advance",
					PreflightResult: s.preflightLabel(state.routingEstimatedTokens),
				},
			)
			return !state.provider.IsWSTunneled()
		},
	}
	return s.forwardWithFailover(w, r, req, requestID, originalRequestID, startedAt, state, excluded, rec, cbs)
}

// forwardHTTPSequence is the unified loop body for HTTP non-streaming
// requests — collapses server.go:1264-1356 pre-refactor.
//
// Audit-flagged invariants preserved:
//   - HTTP per-attempt context timeout stays HTTP-only — set up
//     inside this function via context.WithTimeout(r.Context(), ...)
//     when retryRequested && retryPerAttemptTimeout > 0; the timeout
//     is never visible at the unified-loop level for other transports.
//   - handleProviderFailure called on non-200 status (HTTP-only fault
//     tracking — WS path has its own MarkState semantics via classifier
//     markBusy flag).
//
// httpDispatchExtra carries the HTTP dispatch's post-classification
// scratch state forward to the renderRetryExhausted / logRetryAttempt
// callbacks (status code, raw err, ErrorCode, retryRequested flag).
// The dispatch callback itself owns ALL the lifecycle plumbing
// (per-attempt context.WithTimeout setup, cancelAttempt cleanup on
// every exit path, 200-success render, receipt-bearing null-usage
// early-return); this struct only carries the post-dispatch
// observables the failure-render callbacks need.
type httpDispatchExtra struct {
	status         int
	err            error
	errorCode      string
	retryRequested bool
}

func (s *Server) forwardHTTPSequence(
	w http.ResponseWriter,
	r *http.Request,
	req chatRequest,
	requestID, originalRequestID string,
	startedAt time.Time,
	state *forwardState,
	excluded map[string]struct{},
	rec *billingRecorder,
) {
	// M2-1e (issue #94): thin wrapper that builds HTTP-transport
	// callbacks and delegates the decision tree to forwardWithFailover.
	// Audit-flagged INTENTIONAL invariants preserved inside the
	// callbacks:
	//   - HTTP per-attempt context.WithTimeout(...) — set up inside
	//     the dispatch callback when retryRequested && retryPerAttempt-
	//     Timeout > 0; cancelAttempt fires on EVERY exit path
	//     (200-success render, receipt-bearing early-return,
	//     fall-through-to-failure-classify). Never visible at the core
	//     level for other transports.
	//   - handleProviderFailure called on non-200 status — HTTP-only
	//     fault tracking, mirrored from pre-refactor server.go:1620;
	//     WS markBusy semantics live in their own classifier flag.
	//   - Receipt-bearing null-usage early-return (Round-1 audit H1):
	//     when shouldRetry would say stop AND the response has a
	//     null-usage error code AND the provider is receipt-eligible,
	//     render the response body + receipt headers verbatim before
	//     returning. Otherwise fall through to the normal failure
	//     path. Lives inside the dispatch callback so cancelAttempt
	//     lifetime stays correct.
	//   - Custom terminal disambiguation: shouldRetry-miss renders
	//     "provider_timeout" (504) vs "provider_error" (502) based on
	//     status+retryRequested. The renderRetryExhausted callback
	//     reads status/retryRequested from httpDispatchExtra.
	cbs := transportCallbacks{
		dispatch: func(w http.ResponseWriter, r *http.Request, req chatRequest, _, originalRequestID string, startedAt time.Time, state *forwardState, rec *billingRecorder) (dispatchedAttempt, bool) {
			dispatchBody, err := s.dispatchBodyForProviderChecked(req, state.provider)
			if err != nil {
				if errors.Is(err, errVisionCapacityUnavailable) {
					rec.logProviderRow(state.provider, http.StatusServiceUnavailable, nil, nil, "No qualified provider currently serves image input for the requested model", "", state.explicitRetries)
					writeError(w, http.StatusServiceUnavailable, "vision_capacity_unavailable", "No qualified provider currently serves image input for the requested model")
					return dispatchedAttempt{}, false
				}
				rec.logProviderRow(state.provider, http.StatusBadGateway, nil, nil, "Selected provider failed; buyer should retry", "", state.explicitRetries)
				writeError(w, http.StatusBadGateway, "provider_failed", "Selected provider failed; buyer should retry")
				return dispatchedAttempt{}, false
			}
			settlementMetadata, err := rec.recordRouteSnapshot(dispatchBody, state.provider)
			if err != nil {
				writeRouteSnapshotError(w, rec, err)
				return dispatchedAttempt{}, false
			}
			endPoolDelivery, ok := s.beginPoolDelivery(state)
			if !ok {
				s.releaseQueuedSlotReservation(state)
				rec.logRow("", http.StatusConflict, nil, nil, "pool membership changed during routing", "pool_state_stale", state.explicitRetries)
				if !rec.providerCredited {
					w.Header().Set(settlementNoPriorDispatchHeader, "1")
				}
				writeError(w, http.StatusConflict, "pool_state_stale", "Pool membership changed during routing; please retry")
				return dispatchedAttempt{}, false
			}
			defer endPoolDelivery()
			// Settlement pre-dispatch guard passed; dispatching to the provider
			// now (item 18 no-charge marker: any non-503 terminal from here bills).
			rec.markProviderDispatched()
			upstreamURL := state.provider.EndpointURL + "/v1/chat/completions"
			attemptCtx := r.Context()
			cancelAttempt := func() {}
			retryRequested := s.maxRetries > 0 && routing.RetryHeaderLimit(r.Header.Get("X-MacProvider-Retry")) > 0
			if retryRequested && s.retryPerAttemptTimeout > 0 {
				attemptCtx, cancelAttempt = context.WithTimeout(r.Context(), s.retryPerAttemptTimeout)
			}
			upReq, err := http.NewRequestWithContext(attemptCtx, http.MethodPost, upstreamURL, bytes.NewReader(dispatchBody))
			if err != nil {
				cancelAttempt()
				rec.logProviderRow(state.provider, http.StatusBadGateway, nil, nil, "Selected provider failed; buyer should retry", "", state.explicitRetries)
				writeError(w, http.StatusBadGateway, "provider_failed", "Selected provider failed; buyer should retry")
				return dispatchedAttempt{}, false
			}
			upReq.Header.Set("Content-Type", "application/json")
			upReq.Header.Set("X-Request-ID", originalRequestID)
			setProviderMaxOutputTokensHeader(upReq.Header, r.Header)
			setSettlementMetadataHeader(upReq.Header, settlementMetadata)
			providerhttp.SetCoordinatorOrigin(upReq.Header)
			setServedModelHeader(upReq.Header, state.provider)
			state.phaseTiming.markProviderDispatchStart(phaseTimingNow(s), state.provider)
			resp, doErr := providerhttp.Client.Do(upReq)
			if doErr == nil && resp != nil {
				s.noteProviderAcceptedRequest(state)
			}
			dispatchDone := phaseTimingNow(s)
			state.phaseTiming.markProviderDispatchDone(dispatchDone)
			if doErr != nil || resp == nil {
				state.phaseTiming.markProviderDone(dispatchDone)
			}
			// 200 success path: render body + receipt headers, log row,
			// cancelAttempt on every exit.
			if doErr == nil && resp != nil && resp.StatusCode == http.StatusOK {
				body := &firstByteTimingReader{
					r: resp.Body,
					mark: func() {
						state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
					},
				}
				respBody, readErr := readLimitedBody(body, maxUpstreamResponseBodyBytes)
				_ = resp.Body.Close()
				state.phaseTiming.markProviderDone(phaseTimingNow(s))
				if readErr != nil {
					cancelAttempt()
					if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
						return cancelled, true
					}
					rec.logProviderRow(state.provider, http.StatusBadGateway, nil, nil, "Selected provider failed; buyer should retry", "", state.explicitRetries)
					writeError(w, http.StatusBadGateway, "provider_failed", "Selected provider failed; buyer should retry")
					return dispatchedAttempt{}, false
				}
				if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
					cancelAttempt()
					return cancelled, true
				}
				guard := tier2.NewPillarDGuard(s.tier2Config(), requestID, state.provider, s.log)
				checkedBody, blockReason, guardErr := applyTier2OutputGuard(guard, respBody)
				if guardErr != nil {
					cancelAttempt()
					if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
						return cancelled, true
					}
					s.handleProviderFailure(state.provider, http.StatusBadGateway)
					output := settlementOutputUnavailableFor(billing.TerminalStateProviderError)
					if err := rec.recordRow(state.provider.AssignedID, state.provider.ProviderID, state.provider.RuntimeSource, http.StatusBadGateway, nil, nil, nil, "Provider returned invalid Tier2 output encoding", blockReason, state.explicitRetries, nil, billing.FaultBreakerQualifying, output); err != nil {
						writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
						return dispatchedAttempt{}, false
					}
					writeError(w, http.StatusBadGateway, blockReason, "Provider returned invalid Tier2 output encoding")
					return dispatchedAttempt{}, false
				}
				if validateToolSelectionOutput(state.toolSelection, respBody, false) != nil || validateToolSelectionOutput(state.toolSelection, checkedBody, false) != nil {
					cancelAttempt()
					attempt := toolSelectionFailureAttempt()
					if err := rec.recordRow(state.provider.AssignedID, state.provider.ProviderID, state.provider.RuntimeSource, attempt.Status, nil, nil, nil, attempt.Error, attempt.ErrorCode, state.explicitRetries, nil, attempt.FaultFlag, attempt.SettlementOutput); err != nil {
						writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
						return dispatchedAttempt{}, false
					}
					writeToolSelectionError(w)
					return dispatchedAttempt{}, false
				}
				bodyMutatedByGuard := !bytes.Equal(checkedBody, respBody)
				respBody = checkedBody
				estimatedCompletion := s.observedCompletionTokensFromBytes(len(respBody))
				promptTok, cachedPromptTok, completionTok := tokenPointersFromChatResponse(respBody)
				completionCeiling := nonStreamLedgerCompletionEstimate(r, completionTok, estimatedCompletion, respBody)
				billedCached, observedCached := buyerCachedPair(cachedPromptTok, promptTok, state, rec.attemptN)
				respBody = chatResponseWithReportedTokenCounts(respBody, promptTok, completionTok)
				if chatResponseHasIncompleteUsage(respBody) {
					estimatedPrompt := int64(state.estimatedTokens)
					completionEstimate := int64(0)
					if estimatedCompletion != nil {
						completionEstimate = *estimatedCompletion
					}
					respBody = chatResponseWithCompleteUsage(respBody, estimatedPrompt, billedCached, observedCached, completionEstimate)
				} else {
					respBody = chatResponseWithCachedPromptTokens(respBody, billedCached, observedCached)
				}
				receiptValue := normalizeReceiptHeaderValue(resp.Header.Get("X-MacProvider-Receipt"))
				if bodyMutatedByGuard {
					receiptValue = ""
				}
				if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
					cancelAttempt()
					return cancelled, true
				}
				terminalTS := time.Now().UTC().UnixMilli()
				if providerTS, ok := trustedProviderTerminalStateTS(resp.Header.Get(receiptTerminalStateTSHeaderName), startedAt, time.Now().UTC()); ok {
					terminalTS = providerTS
				}
				output, outputOK := settlementOutputFromChatResponseAt(respBody, billing.TerminalStateNormalDone, terminalTS)
				if !outputOK {
					output = settlementOutputUnavailable()
				}
				if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
					cancelAttempt()
					return cancelled, true
				}
				if !rec.settlementTrailersNegotiated {
					// A gateway that did not advertise trailer finality
					// reads it from headers only: keep the pre-#1690 order,
					// record before the write (settlement_trailers.go).
					// Its routing observation waits for the write.
					holdPerformance(state)
					if err := rec.withPendingReceipt(state.provider, receiptValue, func() error {
						return rec.logProviderRowWithCacheEstimateAndOutput(state.provider, http.StatusOK, promptTok, cachedPromptTok, completionTok, "", "", state.explicitRetries, completionCeiling, output)
					}); err != nil {
						cancelAttempt()
						writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
						return dispatchedAttempt{}, false
					}
					receiptState, hasReceiptState, err := rec.ingestSettlementReceipt(state.provider, receiptValue)
					if err != nil {
						cancelAttempt()
						writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log settlement receipt")
						return dispatchedAttempt{}, false
					}
					if hasReceiptState {
						setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
					}
				}
				setReceiptHeaderForProvider(w.Header(), receiptValue, state.provider)
				w.Header().Set("Content-Type", resp.Header.Get("Content-Type"))
				if w.Header().Get("Content-Type") == "" {
					w.Header().Set("Content-Type", "application/json")
				}
				w.Header().Set("X-MacProvider-Provider", state.provider.ProviderID)
				w.Header().Set(engineResponseHeader, providerEngineClass(state.provider))
				w.Header().Set("X-MacProvider-Route", state.provider.AssignedID)
				if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
					cancelAttempt()
					return cancelled, true
				}
				s.reconcileForwardedSlotAvailable(state)
				if !rec.settlementTrailersNegotiated {
					w.WriteHeader(http.StatusOK)
					s.stickyStore(r.Header, state.provider, req.Model)
					s.releasePerformance(state, writeDelivered(w, respBody))
					cancelAttempt()
					return dispatchedAttempt{}, false
				}
				// Delivered-only (SPEC-022 R-5.6): the attempt is recorded
				// only once the body reached the buyer, so its settlement
				// outcome travels as MAC'd trailers, declared on every
				// negotiated 200 (settlement_trailers.go).
				declareNonStreamingSettlementTrailers(w.Header(), rec)
				w.WriteHeader(http.StatusOK)
				if !writeDelivered(w, respBody) {
					cancelAttempt()
					// A non-streaming body is usable only whole: the buyer
					// received nothing and nothing bills.
					buyerCancel := settlementOutputForContent("", nil, nil, billing.TerminalStateBuyerCancel)
					if err := rec.logProviderRowWithCacheEstimateAndOutput(state.provider, http.StatusOK, nil, nil, nil, "Buyer disconnected during request", "", state.explicitRetries, nil, buyerCancel); err != nil {
						s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("non-streaming buyer disconnect log failed")
					}
					return dispatchedAttempt{}, false
				}
				s.stickyStore(r.Header, state.provider, req.Model)
				if err := rec.withPendingReceipt(state.provider, receiptValue, func() error {
					return rec.logProviderRowWithCacheEstimateAndOutput(state.provider, http.StatusOK, promptTok, cachedPromptTok, completionTok, "", "", state.explicitRetries, completionCeiling, output)
				}); err != nil {
					cancelAttempt()
					s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("non-streaming success log failed after delivery")
					setSettlementRecordFailedFinality(w.Header(), rec)
					return dispatchedAttempt{}, false
				}
				receiptState, hasReceiptState, err := rec.ingestSettlementReceipt(state.provider, receiptValue)
				if err != nil {
					s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("non-streaming settlement receipt log failed after delivery")
					setSettlementRecordFailedFinality(w.Header(), rec)
				} else {
					setNonStreamingSettlementFinality(w.Header(), rec, receiptState, hasReceiptState)
				}
				cancelAttempt()
				// Signal to the core: this attempt was handled in
				// dispatch (we rendered the 200 + logged). Return
				// ok=false so the core just returns.
				return dispatchedAttempt{}, false
			}
			// Non-200 path.
			status := 0
			localPreempted := false
			entryNotLoaded := false
			attempt := requestLogAttempt{}
			var respBody []byte
			if resp != nil {
				status = resp.StatusCode
				body := &firstByteTimingReader{
					r: resp.Body,
					mark: func() {
						state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
					},
				}
				respBody, _ = readLimitedBody(body, maxUpstreamResponseBodyBytes)
				_ = resp.Body.Close()
				state.phaseTiming.markProviderDone(phaseTimingNow(s))
				attempt.ErrorCode = nullUsageProviderErrorCode(respBody)
				if code := httpProviderContextExceededCode(status, respBody); code != "" {
					attempt.ErrorCode = code
				}
				if httpProviderLocalPreempted(status, respBody) {
					localPreempted = true
					status = http.StatusBadGateway
					attempt.ErrorCode = providerLocalPreemptedCode
				}
				if status == http.StatusServiceUnavailable && s.entryModelNotLoaded(state.provider, httpProviderErrorCode(respBody), requestID) {
					entryNotLoaded = true
					attempt.ErrorCode = entryNotLoadedErrorCode
				}
				receiptValue := normalizeReceiptHeaderValue(resp.Header.Get("X-MacProvider-Receipt"))
				terminalState := terminalStateFromAttempt(status, http.StatusText(status), attempt.ErrorCode)
				terminalTS := time.Now().UTC().UnixMilli()
				if providerTS, ok := trustedProviderTerminalStateTS(resp.Header.Get(receiptTerminalStateTSHeaderName), startedAt, time.Now().UTC()); ok {
					terminalTS = providerTS
				}
				attempt.SettlementOutput = settlementOutputForContentAt("", nil, nil, terminalState, terminalTS)
				if attempt.ErrorCode == "context_length_exceeded" {
					if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
						cancelAttempt()
						return cancelled, true
					}
					if err := rec.withPendingReceipt(state.provider, receiptValue, func() error {
						return rec.recordRow(state.provider.AssignedID, state.provider.ProviderID, state.provider.RuntimeSource, status, nil, nil, nil, "Request exceeds provider context capacity", attempt.ErrorCode, state.explicitRetries, nil, billing.FaultNone, attempt.SettlementOutput)
					}); err != nil {
						cancelAttempt()
						writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
						return dispatchedAttempt{}, false
					}
					receiptState, hasReceiptState, err := rec.ingestSettlementReceipt(state.provider, receiptValue)
					if err != nil {
						cancelAttempt()
						writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log settlement receipt")
						return dispatchedAttempt{}, false
					}
					if hasReceiptState {
						setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
					}
					setReceiptHeaderForProvider(w.Header(), receiptValue, state.provider)
					w.Header().Set("X-MacProvider-Provider", state.provider.ProviderID)
					w.Header().Set(engineResponseHeader, providerEngineClass(state.provider))
					w.Header().Set("X-MacProvider-Route", state.provider.AssignedID)
					writeError(w, http.StatusRequestEntityTooLarge, "context_exceeds_capacity", httpContextOverflowMessage(respBody))
					cancelAttempt()
					return dispatchedAttempt{}, false
				}
				if isSpec019ProviderDetailCode(attempt.ErrorCode) {
					attempt.SettlementOutput = settlementOutputForContentAt("", nil, nil, terminalState, terminalTS)
					if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
						cancelAttempt()
						return cancelled, true
					}
					if err := rec.recordRow(state.provider.AssignedID, state.provider.ProviderID, state.provider.RuntimeSource, status, nil, nil, nil, http.StatusText(status), attempt.ErrorCode, state.explicitRetries, nil, billing.FaultBreakerQualifying, attempt.SettlementOutput); err != nil {
						cancelAttempt()
						writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
						return dispatchedAttempt{}, false
					}
					receiptState, hasReceiptState, err := rec.ingestSettlementReceipt(state.provider, receiptValue)
					if err != nil {
						cancelAttempt()
						writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log settlement receipt")
						return dispatchedAttempt{}, false
					}
					if hasReceiptState {
						setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
					}
					copyReceiptHeaderForProvider(w.Header(), resp.Header, state.provider)
					w.Header().Set("Content-Type", resp.Header.Get("Content-Type"))
					if w.Header().Get("Content-Type") == "" {
						w.Header().Set("Content-Type", "application/json")
					}
					w.Header().Set("X-MacProvider-Provider", state.provider.ProviderID)
					w.Header().Set(engineResponseHeader, providerEngineClass(state.provider))
					w.Header().Set("X-MacProvider-Route", state.provider.AssignedID)
					if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
						cancelAttempt()
						return cancelled, true
					}
					w.WriteHeader(status)
					_, _ = w.Write(respBody)
					cancelAttempt()
					return dispatchedAttempt{}, false
				}
				// Receipt-bearing null-usage early-return (Round-1
				// audit H1). Only short-circuit when the retry budget
				// is genuinely exhausted; otherwise fall through so
				// the buyer's explicit retry budget is honored.
				if attempt.ErrorCode != "" && !localPreempted && !entryNotLoaded && providerReceiptEligible(state.provider) {
					if !s.shouldRetry(r, startedAt, state.explicitRetries, state.faultedProviders, status, nil) {
						attempt.SettlementOutput = settlementOutputForContentAt("", nil, nil, terminalState, terminalTS)
						if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
							cancelAttempt()
							return cancelled, true
						}
						if err := rec.recordRow(state.provider.AssignedID, state.provider.ProviderID, state.provider.RuntimeSource, status, nil, nil, nil, http.StatusText(status), attempt.ErrorCode, state.explicitRetries, nil, billing.FaultNone, attempt.SettlementOutput); err != nil {
							cancelAttempt()
							writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
							return dispatchedAttempt{}, false
						}
						receiptState, hasReceiptState, err := rec.ingestSettlementReceipt(state.provider, receiptValue)
						if err != nil {
							cancelAttempt()
							writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log settlement receipt")
							return dispatchedAttempt{}, false
						}
						if hasReceiptState {
							setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
						}
						copyReceiptHeaderForProvider(w.Header(), resp.Header, state.provider)
						w.Header().Set("Content-Type", resp.Header.Get("Content-Type"))
						if w.Header().Get("Content-Type") == "" {
							w.Header().Set("Content-Type", "application/json")
						}
						w.Header().Set("X-MacProvider-Provider", state.provider.ProviderID)
						w.Header().Set(engineResponseHeader, providerEngineClass(state.provider))
						w.Header().Set("X-MacProvider-Route", state.provider.AssignedID)
						if cancelled, ok := s.poolAttemptCancelledDuringDispatch(r, state); ok {
							cancelAttempt()
							return cancelled, true
						}
						w.WriteHeader(status)
						_, _ = w.Write(respBody)
						cancelAttempt()
						return dispatchedAttempt{}, false
					}
				}
			}
			cancelAttempt()
			if attempt.SettlementOutput == nil {
				attempt.SettlementOutput = settlementOutputForContent("", nil, nil, terminalStateFromAttempt(status, "Selected provider failed; buyer should retry", attempt.ErrorCode))
			}
			tr := classifyHTTPResult(resp, doErr, attempt)
			s.log.Warn().Err(doErr).Int("status", status).Str("error_code", attempt.ErrorCode).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("provider request failed")
			nativeResult := wsForwardResult("")
			switch {
			case entryNotLoaded:
				nativeResult = wsForwardEntryNotLoaded
			case localPreempted:
				tr.status = status
			case status != 0:
				s.handleProviderFailure(state.provider, status)
			}
			return dispatchedAttempt{
				tr:           tr,
				nativeResult: nativeResult,
				success:      false,
				extra: httpDispatchExtra{
					status:         status,
					err:            doErr,
					errorCode:      attempt.ErrorCode,
					retryRequested: retryRequested,
				},
			}, true
		},
		// HTTP never reaches the success branch via the core — the
		// dispatch callback handles 200 inline (writes body + returns
		// ok=false). The core's success branch is unused for HTTP, but
		// the callback is required by the struct shape, so we provide
		// a no-op (never invoked because dispatch returns success=false
		// for the non-200 path it falls through with).
		renderSuccess: func(http.ResponseWriter, *http.Request, chatRequest, dispatchedAttempt, *forwardState) {},
		// A warm-set entry's model_not_loaded fails over like a WS
		// queue-full refusal, outside the buyer retry budget.
		skipRetryBudgetCheck: func(dispatched dispatchedAttempt) bool {
			return dispatched.nativeResult == wsForwardEntryNotLoaded
		},
		renderRetryExhausted: func(w http.ResponseWriter, dispatched dispatchedAttempt, state *forwardState) {
			extra := dispatched.extra.(httpDispatchExtra)
			// HTTP-specific terminal disambiguation: provider_timeout
			// (504) when retryRequested and the upstream actually
			// returned 504, otherwise provider_error (502). Mirrors
			// pre-refactor server.go:1645-1652.
			if extra.retryRequested && extra.status == http.StatusGatewayTimeout {
				if err := rec.logProviderRow(state.provider, http.StatusGatewayTimeout, nil, nil, "Selected provider timed out; buyer should retry", extra.errorCode, state.explicitRetries); err != nil {
					writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
					return
				}
				receiptState, hasReceiptState, err := rec.ingestSettlementReceipt(state.provider, "")
				if err != nil {
					writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log settlement receipt")
					return
				}
				if hasReceiptState {
					setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
				}
				writeError(w, http.StatusGatewayTimeout, "provider_timeout", "Selected provider timed out; buyer should retry")
				return
			}
			if err := rec.logProviderRow(state.provider, http.StatusBadGateway, nil, nil, "Selected provider failed; buyer should retry", extra.errorCode, state.explicitRetries); err != nil {
				writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
				return
			}
			receiptState, hasReceiptState, err := rec.ingestSettlementReceipt(state.provider, "")
			if err != nil {
				writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log settlement receipt")
				return
			}
			if hasReceiptState {
				setInternalSettlementOutcomeHeaders(w.Header(), rec, receiptState)
			}
			writeError(w, http.StatusBadGateway, "provider_error", "Selected provider failed; buyer should retry")
		},
		logRetryAttempt: func(dispatched dispatchedAttempt, state *forwardState) {
			extra := dispatched.extra.(httpDispatchExtra)
			// failStatus = tr.status (already encodes the nil-response
			// → 502 normalisation per classifyHTTPResult). Mirrors
			// pre-refactor server.go:1659.
			errMsg := "Selected provider failed; buyer should retry"
			if extra.err != nil {
				errMsg = extra.err.Error()
			}
			if err := rec.logProviderRow(state.provider, dispatched.tr.status, nil, nil, errMsg, extra.errorCode, state.explicitRetries); err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("retry attempt request log failed")
				return
			}
			_, _, err := rec.ingestSettlementReceipt(state.provider, "")
			if err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", state.provider.ProviderID).Msg("retry attempt missing settlement receipt recording failed")
			}
		},
		afterAdvance: func(state *forwardState, nextRouteID string) bool {
			s.logRoutingDecisionRetry(
				nextRouteID,
				[]pool.Provider{state.provider},
				"retry",
				state.provider.ProviderID,
				"retry_"+itoa(state.explicitRetries),
				retryDecisionAttrs{
					AttemptIndex:    state.explicitRetries + 1,
					RetryCount:      state.explicitRetries,
					Retried:         state.explicitRetries,
					RetryReason:     "http_advance",
					PreflightResult: s.preflightLabel(state.routingEstimatedTokens),
				},
			)
			return false
		},
	}
	s.forwardWithFailover(w, r, req, requestID, originalRequestID, startedAt, state, excluded, rec, cbs)
}

// advanceToNextProvider performs the per-retry "pick a fresh provider,
// dispatch the route-error response on no-candidate, bump explicitRetries
// and faultedProviders" tail that the 2026-06-10 audit (ARCH-1 / CODE-1)
// flagged as a 5×-duplicated block inside handleChatCompletions. This
// sub-PR (M2-1a) is a pure mechanical extraction with zero behaviour
// diff — the caller is still responsible for the per-site suffix
// (updating excluded, emitting logRoutingDecisionWithCache, and any loop-control
// continue/break) because those vary across callsites. Sub-PRs 1b and 1c
// unify the three transport loops into a single failover skeleton.
//
// M3-10 (ARCH-6 close-out): the route-error logRow that this helper
// emits on no-candidate now routes through *billingRecorder, matching
// the rest of the request-log/billing orchestration that the audit
// hoisted out of inline closures.
//
// Returns (next provider, nextRouteID used for routing-decision logging,
// ok). ok=false means a route error has already been written to w and
// the caller MUST return from handleChatCompletions immediately.
func (s *Server) advanceToNextProvider(
	w http.ResponseWriter,
	r *http.Request,
	req chatRequest,
	state *forwardState,
	excluded map[string]struct{},
	rec *billingRecorder,
) (nextRouteID string, ok bool) {
	nextRouteID = uuid.NewString()
	s.restoreConsumedForwardedSlot(state)
	s.releaseQueuedSlotReservation(state)
	state.queueWait = 0
	picked, routeErr := s.selectProviderExcluding(r.Context(), nextRouteID, req, r.Header, excluded, state.dailyKey, state)
	if routeErr != nil {
		state.routingDone = s.now()
		state.phaseTiming.markCoordRoutingDone(state.routingDone)
		routeErr = buyerRouteError(routeErr, state)
		rec.logRow("", routeErr.status, nil, nil, routeErr.message, "", state.explicitRetries)
		writeRouteError(w, routeErr)
		return "", false
	}
	state.routingDone = s.now()
	state.phaseTiming.markCoordRoutingDone(state.routingDone)
	state.explicitRetries++
	state.faultedProviders++
	state.provider = picked
	return nextRouteID, true
}

func (s *Server) attemptTimeout(r *http.Request) time.Duration {
	if s.maxRetries > 0 && routing.RetryHeaderLimit(r.Header.Get("X-MacProvider-Retry")) > 0 && s.retryPerAttemptTimeout > 0 {
		return s.retryPerAttemptTimeout
	}
	return s.requestTimeout
}

func (s *Server) forwardWS(w http.ResponseWriter, r *http.Request, requestID string, body []byte, provider pool.Provider, stream bool, timeout time.Duration, logNonStreamingSuccess func(requestLogAttempt) error, declareNonStreamingTrailers func(http.Header), settlementMetadata *providerws.SettlementReceiptMetadata, state *forwardState, billingAttemptN int) (wsForwardResult, requestLogAttempt) {
	if s.relay == nil {
		if !stream {
			writeError(w, http.StatusServiceUnavailable, "no_provider_available", "Selected provider is not reachable")
		}
		return wsForwardUnavailable, requestLogAttempt{Status: http.StatusServiceUnavailable, Error: "Selected provider is not reachable"}
	}
	reserved := false
	if s.admission != nil {
		if !s.admission.TryReserveRequest(provider) {
			if !stream {
				writeError(w, http.StatusTooManyRequests, "provisional_quota_exceeded", "Selected provider is over request quota")
			}
			return wsForwardFailed, requestLogAttempt{Status: http.StatusTooManyRequests, Error: "Selected provider is over request quota"}
		}
		reserved = s.admission.RequestQuotaMetered(provider)
	}
	if timeout <= 0 {
		timeout = s.requestTimeout
	}
	ctx, cancel := context.WithTimeout(r.Context(), timeout)
	defer cancel()
	// Forward conversation_key on every sticky-eligible request (miss AND hit),
	// not just on sticky_hit. Turn 1 must store the KV cache under this key for
	// turn 2's sticky_hit lookup to find anything. The original hit-only gate
	// (PR #332) made the cache architecturally incapable of ever populating —
	// zero cached_prompt_tokens in production for any conversation. Security
	// posture is unchanged: the key stays inside the AEAD-authenticated
	// inference_request envelope (PR #332 relay/messages.go); gateway gates the
	// conversation key headers on authenticated non-demo requests
	// (phase5-gateway chat_proxy.go chatConversationKey).
	//
	// Two headers carry conversation keys, with different sticky semantics:
	//   X-MacProvider-Internal-Conv: sticky-path key (buyer sent
	//     X-MacProvider-Conversation, routing.sticky_enabled=true, coordinator
	//     sticky metadata agrees). applySticky / stickyStore read this header.
	//   X-MacProvider-Internal-Conv-Cache: SPEC-006-R012 auto-prefix key
	//     (derived from messages prefix through first user turn). Provides
	//     provider ConversationCache keying WITHOUT activating SPEC-004 sticky
	//     affinity. applySticky / stickyStore MUST NOT read this header.
	// Demo traffic never receives either key (unauthenticated IPs cannot poison
	// a bucket). Providers whose binary cannot serve a keyed request get no key
	// (FR-SR-2 forwarding is a MAY; see providerAcceptsConversationKey).
	privacyExecution := strings.TrimSpace(r.Header.Get(relayBlindExecutionAuthorizationHeader)) != ""
	if present, _ := privacyRequested(r); present {
		privacyExecution = true
	}
	acceptsKey := !privacyExecution && (state == nil || !state.hasVision) && providerAcceptsConversationKey(provider.BinaryVersion)
	if state != nil {
		state.conversationKeyWithheld = !acceptsKey && hasForwardableConversationKey(r.Header)
	}
	stickyKey := strings.TrimSpace(r.Header.Get("X-MacProvider-Internal-Conv"))
	cacheOnlyKey := strings.TrimSpace(r.Header.Get("X-MacProvider-Internal-Conv-Cache"))
	key, cacheOnly := stickyKey, false
	if key == "" {
		key, cacheOnly = cacheOnlyKey, true
	}
	if acceptsKey && strings.HasPrefix(key, "conv:") && provider.FleetCacheProtocol >= 1 {
		account, authenticated := authenticatedAccountFromContext(r.Context())
		if authenticated && s.fleetCache != nil {
			grant, err := s.fleetCache.Grant(r.Context(), account.ID(), key, provider.ProviderID)
			if err == nil {
				ctx = providerws.ContextWithFleetCache(ctx, providerws.FleetCacheGrant{ConversationKey: grant.ConversationKey, Generation: grant.Generation}, cacheOnly)
			} else {
				s.log.Warn().Err(err).Str("provider_id", provider.ProviderID).Msg("fleet cache grant withheld")
				if state != nil {
					state.conversationKeyWithheld = true
				}
			}
		} else if state != nil {
			state.conversationKeyWithheld = true
		}
	} else if strings.HasPrefix(stickyKey, "conv:") && acceptsKey {
		// Legacy providers retain their existing hot-cache behavior but never
		// receive durable fleet eligibility without the purge ACK protocol.
		ctx = providerws.ContextWithConversationKey(ctx, stickyKey)
	} else if strings.HasPrefix(cacheOnlyKey, "conv:") && acceptsKey {
		// Auto-prefix cache key: set provider context but do NOT activate sticky.
		// applySticky / stickyStore only read X-MacProvider-Internal-Conv; this
		// header is intentionally invisible to them (SPEC-006-R012, SPEC-004).
		// The provider learns it is cache-only (SPEC-048-R009).
		ctx = providerws.ContextWithConversationCacheOnlyKey(ctx, cacheOnlyKey)
	}
	if state != nil {
		state.conversationKeyed = providerws.ConversationKeyFromContext(ctx) != ""
	}
	if limit, ok, _ := effectiveMaxOutputTokens(r.Header); ok {
		ctx = providerws.ContextWithMaxOutputTokens(ctx, limit)
	}
	var relay *providerws.RelayStream
	var err error
	if state != nil {
		state.phaseTiming.markProviderDispatchStart(phaseTimingNow(s), provider)
	}
	if stream {
		// forwardWSStreaming registers the delivered-output measure; a
		// buyer_disconnected cancel that wins the race with that
		// registration still carries the (empty) boundary (#1690 BUG-2).
		ctx = providerws.WithDeliveredOutputTracking(ctx)
	}
	if settlementMetadata != nil && s.settlementRelay != nil {
		relay, err = s.settlementRelay(ctx, provider, requestID, body, stream, settlementMetadata)
	} else {
		relay, err = s.relay(ctx, provider, requestID, body, stream)
	}
	dispatchDone := phaseTimingNow(s)
	if state != nil {
		state.phaseTiming.markProviderDispatchDone(dispatchDone)
	}
	if err != nil {
		if state != nil {
			state.phaseTiming.markProviderDone(dispatchDone)
		}
		if reserved {
			s.admission.RefundRequest(provider)
		}
		if errors.Is(err, providerws.ErrRelayClosed) {
			return wsForwardProviderDisconnected, requestLogAttempt{Status: http.StatusBadGateway, Error: "Selected provider disconnected; buyer should retry"}
		}
		if errors.Is(err, providerws.ErrRelayBackpressure) {
			// The attempt row stays 503 (unbilled); only the buyer
			// terminal is the SPEC-006 §7.8 capacity shed.
			if state != nil {
				state.capacityRefused = true
			}
			if stream {
				return wsForwardUnavailable, requestLogAttempt{Status: http.StatusServiceUnavailable, Error: "Selected provider is at capacity"}
			}
			model := provider.ModelID
			if state != nil && state.requestedModel != "" {
				model = state.requestedModel
			}
			writeRouteError(w, buyerRouteError(capacityShedRouteErrorWithLegacy(model, "Selected provider is not reachable"), state))
			return wsForwardUnavailable, requestLogAttempt{Status: http.StatusServiceUnavailable, Error: "Selected provider is at capacity"}
		}
		if errors.Is(err, providerws.ErrRelayNAKFallback) {
			if stream {
				return wsForwardUnavailable, requestLogAttempt{Status: http.StatusServiceUnavailable, Error: "Selected provider is not reachable"}
			}
			writeError(w, http.StatusServiceUnavailable, "no_provider_available", "Selected provider is not reachable")
			return wsForwardUnavailable, requestLogAttempt{Status: http.StatusServiceUnavailable, Error: "Selected provider is not reachable"}
		}
		if errors.Is(err, providerws.ErrProviderFrameTooLarge) {
			attempt := requestLogAttempt{Status: http.StatusRequestEntityTooLarge, Error: providerFrameTooLargeMessage, ErrorCode: "request_too_large"}
			if !stream {
				writeError(w, http.StatusRequestEntityTooLarge, "request_too_large", providerFrameTooLargeMessage)
			}
			return wsForwardRequestTooLarge, attempt
		}
		if errors.Is(err, providerws.ErrRelayAEADFailed) {
			if stream {
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider encrypted response failed authentication"}
			}
			writeError(w, http.StatusBadGateway, "tier2_aead_decrypt_failed", "Provider encrypted response failed authentication")
			return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider encrypted response failed authentication"}
		}
		if stream {
			return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Selected provider failed; buyer should retry"}
		}
		writeError(w, http.StatusBadGateway, "provider_failed", "Selected provider failed; buyer should retry")
		return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Selected provider failed; buyer should retry"}
	}
	s.noteProviderAcceptedRequest(state)
	if stream {
		result, attempt := s.forwardWSStreaming(w, r, requestID, provider, relay, state, billingAttemptN)
		if reserved && (result == wsForwardQueueFull || result == wsForwardEntryNotLoaded || result == wsForwardProviderDisconnected) {
			s.admission.RefundRequest(provider)
		}
		return result, attempt
	}
	result, attempt := s.forwardWSNonStreaming(w, r, requestID, provider, relay, logNonStreamingSuccess, declareNonStreamingTrailers, state, billingAttemptN)
	if reserved && (result == wsForwardQueueFull || result == wsForwardEntryNotLoaded || result == wsForwardProviderDisconnected) {
		s.admission.RefundRequest(provider)
	}
	return result, attempt
}

func (s *Server) forwardWSNonStreaming(w http.ResponseWriter, r *http.Request, requestID string, provider pool.Provider, relay *providerws.RelayStream, logSuccess func(requestLogAttempt) error, declareOutcomeTrailers func(http.Header), state *forwardState, billingAttemptN int) (wsForwardResult, requestLogAttempt) {
	var body bytes.Buffer
	guard := tier2.NewPillarDGuard(s.tier2Config(), requestID, provider, s.log)
	started := time.Now()
	ttftLogged := false
	faultFlag := billing.FaultNone
	markProviderDone := func() {
		if state != nil {
			now := phaseTimingNow(s)
			state.phaseTiming.markProviderDone(now)
			writePhaseTimingHeaders(w.Header(), state, now)
		}
	}
	estimatedCompletion := func() *int64 {
		return s.estimatedCompletionTokensFromBytes(body.Len())
	}
	observeTTFT := func(data string) {
		if data == "" {
			return
		}
		if ttftLogged {
			return
		}
		ttftLogged = true
		if state != nil {
			state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
		}
		guard.LogTTFT(time.Since(started))
	}
	chunks := relay.Chunks
	for {
		select {
		case chunk, ok := <-chunks:
			if ok {
				observeTTFT(chunk.Data)
				if body.Len() > int(maxUpstreamResponseBodyBytes)-len(chunk.Data) {
					relay.Cancel("response_body_too_large")
					markProviderDone()
					writeError(w, http.StatusBadGateway, "provider_response_too_large", "Provider response exceeded coordinator limit")
					return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider response exceeded coordinator limit"}
				}
				body.WriteString(chunk.Data)
			} else {
				chunks = nil
			}
		case end := <-relay.Done:
			end = toolCallsDroppedEndForRequest(end, state)
			servedPath := s.servedPathFor(r, provider, end)
			for chunks != nil {
				select {
				case chunk, ok := <-chunks:
					if !ok {
						chunks = nil
						continue
					}
					observeTTFT(chunk.Data)
					if body.Len() > int(maxUpstreamResponseBodyBytes)-len(chunk.Data) {
						relay.Cancel("response_body_too_large")
						markProviderDone()
						writeError(w, http.StatusBadGateway, "provider_response_too_large", "Provider response exceeded coordinator limit")
						return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider response exceeded coordinator limit"}
					}
					body.WriteString(chunk.Data)
				default:
					chunks = nil
				}
			}
			if shardGroupFailedBeforeFirstToken(provider, end, body.Len() == 0) {
				markProviderDone()
				return wsForwardProviderDisconnected, shardGroupFailedAttempt()
			}
			if end.Status != "complete" {
				status := wsEndHTTPStatus(end.Status)
				if end.Status == "error_queue_full" {
					markProviderDone()
					return wsForwardQueueFull, requestLogAttempt{Status: status, Error: requestLogEndErrorMessage(end), ErrorCode: end.Status}
				}
				if body.Len() == 0 && s.entryModelNotLoaded(provider, end.Status, requestID) {
					markProviderDone()
					return wsForwardEntryNotLoaded, requestLogAttempt{Status: status, Error: requestLogEndErrorMessage(end), ErrorCode: end.Status}
				}
				markProviderDone()
				if providerCancelledWhileConnected(r, end) {
					writeError(w, http.StatusBadGateway, "provider_error", "Selected provider failed; buyer should retry")
					return wsForwardFailed, s.providerCancelAttempt(provider, requestID, status, nil, settlementOutputUnavailableFor(billing.TerminalStateProviderError))
				}
				if end.Status == toolCallsDroppedCode {
					return s.forwardToolCallsDroppedNonStreaming(w, r, requestID, provider, end, logSuccess, declareOutcomeTrailers, state, billingAttemptN, started)
				}
				writeWSEndError(w, end)
				attempt := requestLogAttempt{Status: status, Error: requestLogEndErrorMessage(end), ErrorCode: spec001EndStatus(end.Status)}
				if isSpec019ProviderDetailCode(attempt.ErrorCode) {
					attempt.FaultFlag = billing.FaultBreakerQualifying
				}
				if end.Status == "cancelled" {
					// The buyer had already left; nothing reached it.
					attempt = withProviderCancelTerminal(attempt, end, newSettlementStreamOutputTracker(), started, providerws.IsBYOMLoopbackRuntimeSource(provider.RuntimeSource), nil)
				}
				return wsForwardFailed, attempt
			}
			markProviderDone()
			if s.zeroTokenFault(end, finishReasonFromChatResponse(body.Bytes())) {
				s.recordBreakerFault(provider, breakerFaultZeroTokenCompletion, requestID)
				faultFlag = billing.FaultBreakerQualifying
			}
			originalBody := body.Bytes()
			checkedBody, blockReason, err := applyTier2OutputGuard(guard, originalBody)
			if err != nil {
				s.handleProviderFailure(provider, http.StatusBadGateway)
				writeError(w, http.StatusBadGateway, blockReason, "Provider returned invalid Tier2 output encoding")
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider returned invalid Tier2 output encoding", ErrorCode: blockReason, FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
			}
			if state != nil && (validateToolSelectionOutput(state.toolSelection, originalBody, false) != nil || validateToolSelectionOutput(state.toolSelection, checkedBody, false) != nil) {
				attempt := toolSelectionFailureAttempt()
				writeToolSelectionError(w)
				return wsForwardFailed, attempt
			}
			// Round-2 audit HIGH: PillarD enforceOutputCap may truncate the
			// completion. The provider signed end.Receipt over the original
			// bytes; if we forward the truncated body alongside the receipt,
			// the buyer-side verifier will recompute a different output_hash
			// and reject. Drop the receipt header in that case — the buyer
			// still gets the truncated 200 OK body, just without an
			// integrity attestation that no longer applies.
			receiptValue := end.Receipt
			if !bytes.Equal(checkedBody, originalBody) {
				receiptValue = ""
			}
			promptTok, cachedPromptTok, completionTok := tokenPointersFromUsageObject(end.Usage)
			if promptTok == nil && completionTok == nil {
				promptTok, cachedPromptTok, completionTok = tokenPointersFromChatResponse(checkedBody)
			}
			effectiveCached, observedCached := buyerCachedPair(cachedPromptTok, promptTok, state, billingAttemptN)
			estimatedCompletion := s.observedCompletionTokensFromBytes(body.Len())
			recordedPrompt := promptTok
			if recordedPrompt == nil && state != nil {
				// The attempt is recorded with this estimate.
				estimate := int64(state.estimatedTokens)
				recordedPrompt = &estimate
			}
			checkedBody = chatResponseWithReportedTokenCounts(checkedBody, recordedPrompt, completionTok)
			if chatResponseHasIncompleteUsage(checkedBody) {
				estimatedPrompt := int64(state.estimatedTokens)
				completionEstimate := int64(0)
				if estimatedCompletion != nil {
					completionEstimate = *estimatedCompletion
				}
				checkedBody = chatResponseWithCompleteUsage(checkedBody, estimatedPrompt, effectiveCached, observedCached, completionEstimate)
			} else {
				checkedBody = chatResponseWithCachedPromptTokens(checkedBody, effectiveCached, observedCached)
			}
			terminalTS := time.Now().UTC().UnixMilli()
			if providerTS, ok := trustedProviderTerminalStateTSInt(end.TerminalStateTSUnixMS, started, time.Now().UTC()); ok {
				terminalTS = providerTS
			}
			output, outputOK := settlementOutputFromChatResponseAt(checkedBody, billing.TerminalStateNormalDone, terminalTS)
			if !outputOK {
				output = settlementOutputUnavailable()
			}
			attempt := requestLogAttempt{Status: http.StatusOK, PromptTokens: promptTok, CachedPromptTokens: cachedPromptTok, CompletionTokens: completionTok, EstimatedCompTokens: nonStreamLedgerCompletionEstimate(r, completionTok, estimatedCompletion, body.Bytes()), FaultFlag: faultFlag, SettlementOutput: output, SettlementReceipt: receiptValue}
			if s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
				markProviderDone()
				return wsForwardCancelled, requestLogAttempt{}
			}
			// A nil declareOutcomeTrailers is a caller that did not
			// negotiate trailer finality: the pre-#1690 order, record
			// before the write with finality in headers.
			recordBeforeWrite := declareOutcomeTrailers == nil
			if recordBeforeWrite && logSuccess != nil {
				// Its routing observation waits for the write.
				holdPerformance(state)
				if err := logSuccess(attempt); err != nil {
					writeError(w, http.StatusInternalServerError, "request_log_failed", "Could not durably log request")
					return wsForwardFailed, requestLogAttempt{Logged: true}
				}
				attempt.Logged = true
			}
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
			w.Header().Set(engineResponseHeader, providerEngineClass(provider))
			w.Header().Set("X-MacProvider-Route", provider.AssignedID)
			setReceiptHeaderForProvider(w.Header(), receiptValue, provider)
			markProviderDone()
			if s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
				return wsForwardCancelled, requestLogAttempt{}
			}
			acceptServedPath(w.Header(), servedPath, false)
			if recordBeforeWrite {
				w.WriteHeader(http.StatusOK)
				if state == nil || state.toolSelection == nil {
					checkedBody = maybeRecoverQwenXMLToolCalls(checkedBody, state)
				}
				delivered := writeDelivered(w, checkedBody)
				s.releasePerformance(state, delivered)
				if !delivered {
					// A caller that logs this attempt after return must not
					// observe an undelivered body.
					holdPerformance(state)
				}
				return wsForwardComplete, attempt
			}
			// Delivered-only (SPEC-022 R-5.6): success is recorded only
			// once the body reached the buyer, so its settlement outcome
			// travels as MAC'd trailers.
			declareOutcomeTrailers(w.Header())
			w.WriteHeader(http.StatusOK)
			if state == nil || state.toolSelection == nil {
				checkedBody = maybeRecoverQwenXMLToolCalls(checkedBody, state)
			}
			if !writeDelivered(w, checkedBody) {
				// A non-streaming body is usable only whole: the buyer
				// received nothing and nothing bills.
				return wsForwardCancelled, requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during request", SettlementOutput: settlementOutputForContent("", nil, nil, billing.TerminalStateBuyerCancel)}
			}
			if logSuccess != nil {
				if err := logSuccess(attempt); err != nil {
					// logSuccess sent the signed failure trailers. The one
					// durable write for this attempt was made and failed;
					// Logged stops the terminal handler writing a second,
					// provider-fault row for a delivered body.
					s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("ws non-streaming success log failed after delivery")
					return wsForwardFailed, requestLogAttempt{Logged: true}
				}
				attempt.Logged = true
			}
			return wsForwardComplete, attempt
		case err := <-relay.Errors:
			markProviderDone()
			s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("ws relay failed")
			if errors.Is(err, providerws.ErrRelayTimeout) {
				if r.Context().Err() != nil {
					return wsForwardCancelled, requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during request", EstimatedCompTokens: estimatedCompletion()}
				}
				s.recordBreakerFault(provider, breakerFaultRelayTimeout, requestID)
				return wsForwardTimedOut, requestLogAttempt{Status: http.StatusGatewayTimeout, Error: "Selected provider timed out; buyer should retry", EstimatedCompTokens: estimatedCompletion(), FaultFlag: billing.FaultBreakerQualifying}
			} else if errors.Is(err, providerws.ErrRelayClosed) {
				if r.Context().Err() != nil {
					// A non-streaming response is written only on completion,
					// so the buyer received nothing: no byte estimate either.
					attempt := requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during request"}
					return wsForwardCancelled, awaitBuyerCancelTerminal(attempt, relay, newSettlementStreamOutputTracker(), started, providerws.IsBYOMLoopbackRuntimeSource(provider.RuntimeSource))
				}
				s.recordBreakerFault(provider, breakerFaultDeadWS, requestID)
				return wsForwardProviderDisconnected, requestLogAttempt{Status: http.StatusBadGateway, Error: "Selected provider disconnected; buyer should retry", EstimatedCompTokens: estimatedCompletion(), FaultFlag: billing.FaultBreakerQualifying}
			} else if errors.Is(err, providerws.ErrRelayAEADFailed) {
				markProviderDone()
				writeError(w, http.StatusBadGateway, "tier2_aead_decrypt_failed", "Provider encrypted response failed authentication")
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider encrypted response failed authentication"}
			} else if errors.Is(err, providerws.ErrRelayNAKFallback) {
				markProviderDone()
				writeError(w, http.StatusServiceUnavailable, "no_provider_available", "Selected provider is not reachable")
				return wsForwardFailed, requestLogAttempt{Status: http.StatusServiceUnavailable, Error: "Selected provider is not reachable"}
			} else {
				markProviderDone()
				writeError(w, http.StatusBadGateway, "provider_failed", "Selected provider failed; buyer should retry")
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Selected provider failed; buyer should retry"}
			}
		}
	}
}

// writeDelivered writes a whole response body and flushes it, reporting
// whether the buyer connection accepted all of it (SPEC-022 R-5.6
// delivered-only).
func writeDelivered(w http.ResponseWriter, body []byte) bool {
	if _, err := w.Write(body); err != nil {
		return false
	}
	if err := http.NewResponseController(w).Flush(); err != nil && !errors.Is(err, http.ErrNotSupported) {
		return false
	}
	return true
}

func (s *Server) forwardWSStreaming(w http.ResponseWriter, r *http.Request, requestID string, provider pool.Provider, relay *providerws.RelayStream, state *forwardState, billingAttemptN int) (wsForwardResult, requestLogAttempt) {
	flusher, _ := w.(http.Flusher)
	guard := tier2.NewPillarDGuard(s.tier2Config(), requestID, provider, s.log)
	started := time.Now()
	ttftLogged := false
	chunks := relay.Chunks
	committed := false
	finishReason := ""
	toolFinal := newStreamToolCallFinalValidator()
	// acct is the attempt's single source of delivered bytes, usage, and
	// settlement evidence (deliveredSSEAccounting).
	acct := newDeliveredSSEAccounting()
	s.markFirstTokenOnContent(acct, state)
	streamingMode := s.streamingMode(r, provider)
	streamingBuyer := s.streamingBuyerKey(r)
	progressAttempt := func(message string, faultFlag string) requestLogAttempt {
		attempt := requestLogAttempt{Status: http.StatusOK, Error: message, FaultFlag: faultFlag, SettlementOutput: acct.output(terminalStateFromAttempt(http.StatusOK, message, ""))}
		acct.applyUsage(s, r, state, &attempt, acct.billableUsage())
		return attempt
	}
	progressUnavailableAttempt := func(message string, code string, faultFlag string) requestLogAttempt {
		attempt := requestLogAttempt{Status: http.StatusOK, Error: message, ErrorCode: code, FaultFlag: faultFlag, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
		acct.applyUsage(s, r, state, &attempt, acct.billableUsage())
		return attempt
	}
	// buyerCancelledAttempt records a buyer cancel after relay.Cancel and binds
	// it to the provider's buyer_cancel terminal frame when one arrives.
	// buyerReceivedDone records that the buyer was written the stream's final
	// "data: [DONE]": it has the whole response (#2084 VM acceptance V-3).
	buyerReceivedDone := false
	buyerCancelledAttempt := func() requestLogAttempt {
		attempt := progressAttempt("Buyer disconnected during streaming", billing.FaultNone)
		end, ok := relay.AwaitCancelTerminal(providerws.CancelTerminalWait)
		if !ok {
			return attempt
		}
		if end.Status == "complete" && buyerReceivedDone {
			// The provider finished before the cancel reached it and the
			// buyer received the whole stream: settle it as completed.
			terminalTS := int64(0)
			if providerTS, ok := trustedProviderTerminalStateTSInt(end.TerminalStateTSUnixMS, started, time.Now().UTC()); ok {
				terminalTS = providerTS
			}
			completed := requestLogAttempt{Status: http.StatusOK, EstimatedCompTokens: s.observedCompletionTokensFromBytes(acct.deliveredBytes()),
				SettlementOutput: acct.outputAt(billing.TerminalStateNormalDone, terminalTS), SettlementReceipt: normalizeReceiptHeaderValue(end.Receipt)}
			usage := acct.completionUsage(end.Usage)
			completed.PromptTokens, completed.CachedPromptTokens, completed.CompletionTokens = usage.prompt, usage.cached, usage.completion
			completed.EstimatedCompTokens = acct.completionEstimate(s, r, state, usage.completion)
			return completed
		}
		return withProviderCancelTerminal(attempt, end, acct.tracker, started, providerws.IsBYOMLoopbackRuntimeSource(provider.RuntimeSource), acct.deliveredCompletionCeiling(r))
	}
	streamFailureAttempt := requestLogAttempt{}
	hasStreamFailureAttempt := false
	markProviderDone := func() {
		if state != nil {
			now := phaseTimingNow(s)
			state.phaseTiming.markProviderDone(now)
			if committed {
				writePhaseTimingTrailers(w.Header(), state, now)
			} else {
				writePhaseTimingHeaders(w.Header(), state, now)
			}
		}
	}
	setStreamFailureAttempt := func(status int, message string, code string) {
		streamFailureAttempt = requestLogAttempt{Status: status, Error: message, ErrorCode: code, EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes()), FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
		hasStreamFailureAttempt = true
	}
	if state != nil && state.toolSelection != nil {
		streamingMode = streamingModeToolSelectionHoldback
	}
	if streamingMode != streamingModeIncremental {
		return s.forwardWSStreamingBuffered(w, r, requestID, provider, relay, streamingMode, streamingBuyer, state, billingAttemptN)
	}
	// A buyer_disconnected cancel tells the provider the delivered prefix
	// this tracker binds (#1690 BUG-2).
	relay.TrackDeliveredOutput(acct.deliveredOutputBytes)
	coalescer := newConcatSafeToolStream()
	commit := func() {
		if committed {
			return
		}
		w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
		w.Header().Set("X-Accel-Buffering", "no")
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
		w.Header().Set(engineResponseHeader, providerEngineClass(provider))
		w.Header().Set("X-MacProvider-Route", provider.AssignedID)
		w.Header().Set(streamingModeHeader, streamingMode)
		w.WriteHeader(http.StatusOK)
		committed = true
	}
	writeBuyerSSE := func(data string) (bool, wsForwardResult) {
		checked, stop, err := guard.CheckStreamingChunk(data)
		if err != nil {
			relay.Cancel("tier2_encoding_invalid")
			markProviderDone()
			if !committed {
				setStreamFailureAttempt(http.StatusBadGateway, "Provider returned invalid Tier2 output encoding", "tier2_output_encoding_invalid")
				writeError(w, http.StatusBadGateway, "tier2_output_encoding_invalid", "Provider returned invalid Tier2 output encoding")
				return true, wsForwardFailed
			}
			setStreamFailureAttempt(http.StatusOK, "Provider returned invalid Tier2 output encoding", "tier2_output_encoding_invalid")
			writeSSEError(w, "Provider returned invalid Tier2 output encoding", "tier2_output_encoding_invalid")
			if flusher != nil {
				flusher.Flush()
			}
			return true, wsForwardFailed
		}
		if reason := finishReasonFromSSE(checked); reason != "" {
			finishReason = reason
		}
		if sanitized, p, cached, c := sseBlockWithCachedPromptTokens([]byte(checked), state, billingAttemptN); p != nil || cached != nil || c != nil {
			checked = string(sanitized)
		}
		rewritten, err := toolFinal.rewriteAndObserve(checked)
		if err != nil {
			relay.Cancel("malformed_tool_call_stream")
			if s.streamingDowngrade != nil {
				s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
			}
			commit()
			markProviderDone()
			setStreamFailureAttempt(http.StatusOK, "Provider emitted malformed tool-call stream", "malformed_tool_call")
			writeSSEError(w, "Provider emitted malformed tool-call stream", "malformed_tool_call")
			if flusher != nil {
				flusher.Flush()
			}
			return true, wsForwardFailed
		}
		// Validate now; the tracker records the block only once the buyer
		// write accepted it (SPEC-015 delivered-prefix rule).
		if err := acct.validate([]byte(rewritten)); err != nil {
			relay.Cancel("malformed_settlement_stream")
			if s.streamingDowngrade != nil {
				s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
			}
			commit()
			markProviderDone()
			setStreamFailureAttempt(http.StatusOK, "Provider emitted malformed settlement stream", "malformed_settlement_stream")
			writeSSEError(w, "Provider emitted malformed settlement stream", "malformed_settlement_stream")
			if flusher != nil {
				flusher.Flush()
			}
			return true, wsForwardFailed
		}
		if !committed && s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
			relay.Cancel("buyer_disconnected")
			markProviderDone()
			return true, wsForwardCancelled
		}
		commit()
		acct.render([]byte(rewritten))
		// The write and the record of the bytes it accepted are one step
		// against the cancel boundary (RecordDelivered). Only the complete
		// SSE events the writer accepted reached the buyer; a torn event
		// does not count.
		var writeErr error
		if !relay.RecordDelivered(func() {
			var n int
			n, writeErr = w.Write([]byte(rewritten))
			acct.written([]byte(rewritten)[:n])
		}) {
			// A buyer_disconnected cancel already told the provider the
			// delivered prefix; these bytes are past it and were not written.
			markProviderDone()
			return true, wsForwardCancelled
		}
		if writeErr != nil {
			if buyerReceivedDone {
				// The buyer has the whole stream and went away: a write after
				// [DONE] failing does not cancel the attempt, whose terminal
				// frame still settles it (#2084 VM acceptance V-3).
				return false, ""
			}
			relay.Cancel("buyer_disconnected")
			s.log.Warn().Err(writeErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("buyer ws stream write failed")
			markProviderDone()
			return true, wsForwardCancelled
		}
		if strings.Contains(rewritten, "data: [DONE]") {
			buyerReceivedDone = true
		}
		if flusher != nil {
			flusher.Flush()
		}
		if stop {
			relay.Cancel("tier2_output_truncated")
			markProviderDone()
			return true, wsForwardComplete
		}
		return false, ""
	}
	failMalformedToolCall := func() (bool, wsForwardResult) {
		relay.Cancel("malformed_tool_call_stream")
		if s.streamingDowngrade != nil {
			s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
		}
		commit()
		markProviderDone()
		setStreamFailureAttempt(http.StatusOK, "Provider emitted malformed tool-call stream", "malformed_tool_call")
		writeSSEError(w, "Provider emitted malformed tool-call stream", "malformed_tool_call")
		if flusher != nil {
			flusher.Flush()
		}
		return true, wsForwardFailed
	}
	writeChunk := func(data string) (bool, wsForwardResult) {
		if sse, ok := buyerSSEFromProviderJSONCompletion([]byte(data), state); ok {
			data = string(sse)
			// A whole JSON response arrives at once: it has no first-token
			// time (SPEC-002-R005).
			acct.onFirstContent = nil
		}
		acct.provider([]byte(data))
		data = string(sanitizeQwenLeakedToolMarkupBlock([]byte(data), state))
		if data != "" && !ttftLogged {
			ttftLogged = true
			if state != nil {
				state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
			}
			guard.LogTTFT(time.Since(started))
		}
		coalesced, err := coalescer.observeBlock([]byte(data))
		if err != nil {
			return failMalformedToolCall()
		}
		if len(coalesced) == 0 {
			return false, ""
		}
		return writeBuyerSSE(string(coalesced))
	}
	flushCoalesced := func() (bool, wsForwardResult) {
		flushed, err := coalescer.flush()
		if err != nil {
			return failMalformedToolCall()
		}
		if len(flushed) == 0 {
			return false, ""
		}
		return writeBuyerSSE(string(flushed))
	}
	// A buyer that read the stream's final "data: [DONE]" and closed has the
	// whole response; the provider's terminal frame (with its receipt) follows
	// the last chunk. Its disconnect then waits up to CancelTerminalWait for
	// that frame instead of cancelling an attempt whose output was delivered
	// (#2084 VM acceptance V-3).
	buyerGone := r.Context().Done()
	var afterDone <-chan time.Time
	// SPEC-001-R015: one comment line between whole events, outside the
	// delivered-output accounting. The gateway consumes it and never
	// forwards it, so buyer bytes are unchanged.
	var progress <-chan struct{}
	if strings.TrimSpace(r.Header.Get(decodeProgressCapabilityHeader)) == "1" {
		progress = relay.Progress
	}
	var lastProgressAt time.Time
	writeDecodeProgress := func() {
		now := time.Now()
		if !committed || buyerReceivedDone || (!lastProgressAt.IsZero() && now.Sub(lastProgressAt) < decodeProgressMinInterval) {
			return
		}
		if _, err := io.WriteString(w, decodeProgressSSEComment); err != nil {
			return
		}
		lastProgressAt = now
		if flusher != nil {
			flusher.Flush()
		}
	}
	for {
		select {
		case <-progress:
			writeDecodeProgress()
		case <-buyerGone:
			if buyerReceivedDone && afterDone == nil {
				buyerGone = nil
				timer := time.NewTimer(providerws.CancelTerminalWait)
				defer timer.Stop()
				afterDone = timer.C
				continue
			}
			relay.Cancel("buyer_disconnected")
			markProviderDone()
			return wsForwardCancelled, buyerCancelledAttempt()
		case <-afterDone:
			relay.Cancel("buyer_disconnected")
			markProviderDone()
			return wsForwardCancelled, buyerCancelledAttempt()
		case chunk, ok := <-chunks:
			if !ok {
				chunks = nil
				continue
			}
			if done, result := writeChunk(chunk.Data); done {
				faultFlag := billing.FaultNone
				if result == wsForwardFailed {
					if hasStreamFailureAttempt {
						return result, streamFailureAttempt
					}
					faultFlag = billing.FaultBreakerQualifying
					return result, progressUnavailableAttempt("Provider emitted malformed settlement stream", "malformed_settlement_stream", faultFlag)
				}
				if result == wsForwardCancelled {
					// The buyer went away (or the pool revoked the attempt)
					// and relay.Cancel sent the provider a cancel_request.
					return result, buyerCancelledAttempt()
				}
				return result, progressAttempt("", faultFlag)
			}
		case end := <-relay.Done:
			end = toolCallsDroppedEndForRequest(end, state)
			servedPath := s.servedPathFor(r, provider, end)
			for chunks != nil {
				select {
				case chunk, ok := <-chunks:
					if !ok {
						chunks = nil
						continue
					}
					if done, result := writeChunk(chunk.Data); done {
						faultFlag := billing.FaultNone
						if result == wsForwardFailed {
							if hasStreamFailureAttempt {
								return result, streamFailureAttempt
							}
							faultFlag = billing.FaultBreakerQualifying
						}
						return result, progressAttempt("", faultFlag)
					}
				default:
					chunks = nil
				}
			}
			if end.Status == "complete" {
				if done, result := flushCoalesced(); done {
					faultFlag := billing.FaultNone
					if result == wsForwardFailed {
						if hasStreamFailureAttempt {
							return result, streamFailureAttempt
						}
						faultFlag = billing.FaultBreakerQualifying
					}
					return result, progressAttempt("", faultFlag)
				}
			}
			if !committed && shardGroupFailedBeforeFirstToken(provider, end, true) {
				markProviderDone()
				return wsForwardProviderDisconnected, shardGroupFailedAttempt()
			}
			// Read once: the pre- and post-commit branches must agree.
			providerCancel := providerCancelledWhileConnected(r, end)
			// tool_calls_dropped is a completed turn: it commits and settles
			// below, never fails over (SPEC-018 §3.1.1).
			if !committed && end.Status != "complete" && end.Status != toolCallsDroppedCode && (end.Status != "cancelled" || providerCancel) {
				status := wsEndHTTPStatus(end.Status)
				if providerCancel {
					// Nothing reached the buyer: fail over like any other
					// pre-commit provider failure.
					markProviderDone()
					return wsForwardFailed, s.providerCancelAttempt(provider, requestID, status, nil, acct.output(billing.TerminalStateProviderError))
				}
				if end.Status == "error_queue_full" {
					markProviderDone()
					return wsForwardQueueFull, requestLogAttempt{Status: status, Error: requestLogEndErrorMessage(end), ErrorCode: end.Status}
				}
				if end.Status == "error_context_exceeded" {
					markProviderDone()
					return wsForwardContextExceeded, requestLogAttempt{Status: status, Error: requestLogEndErrorMessage(end), ErrorCode: end.Status}
				}
				if s.entryModelNotLoaded(provider, end.Status, requestID) {
					markProviderDone()
					return wsForwardEntryNotLoaded, requestLogAttempt{Status: status, Error: requestLogEndErrorMessage(end), ErrorCode: end.Status}
				}
				markProviderDone()
				return wsForwardFailed, requestLogAttempt{Status: status, Error: requestLogEndErrorMessage(end), ErrorCode: spec001EndStatus(end.Status)}
			}
			markProviderDone()
			if !committed && s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
				return wsForwardCancelled, requestLogAttempt{}
			}
			if end.Status == "complete" && toolFinal.finalCloseOK() {
				acceptServedPath(w.Header(), servedPath, committed)
			}
			commit()
			if end.Status == "complete" && s.zeroTokenFault(end, finishReason) {
				s.recordBreakerFault(provider, breakerFaultZeroTokenCompletion, requestID)
			}
			receiptValue := normalizeReceiptHeaderValue(end.Receipt)
			terminalTS := int64(0)
			if providerTS, ok := trustedProviderTerminalStateTSInt(end.TerminalStateTSUnixMS, started, time.Now().UTC()); ok {
				terminalTS = providerTS
			}
			settlementOutput := acct.outputAt(billing.TerminalStateNormalDone, terminalTS)
			attempt := requestLogAttempt{Status: http.StatusOK, EstimatedCompTokens: s.observedCompletionTokensFromBytes(acct.deliveredBytes()), SettlementOutput: settlementOutput, SettlementReceipt: receiptValue}
			if providerCancel {
				// A provider-sent cancel after the stream started.
				writeSSEProviderFailure(w, "provider_cancelled", requestID)
				if toolFinal.toolOpened && s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				estimate := s.estimatedCompletionTokensFromBytes(acct.deliveredBytes())
				if !toolFinal.finalCloseOK() {
					// An unfinalized tool call is unusable output.
					zero := int64(0)
					estimate = &zero
				}
				attempt = s.providerCancelAttempt(provider, requestID, http.StatusOK, estimate, acct.outputAt(billing.TerminalStateProviderError, terminalTS))
			} else if end.Status == "cancelled" {
				// The buyer had already left: a buyer_cancel over the
				// delivered prefix.
				attempt = withProviderCancelTerminal(progressAttempt("", billing.FaultNone), end, acct.tracker, started, providerws.IsBYOMLoopbackRuntimeSource(provider.RuntimeSource), nil)
			} else {
				usage := acct.completionUsage(end.Usage)
				attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens = usage.prompt, usage.cached, usage.completion
				attempt.EstimatedCompTokens = acct.completionEstimate(s, r, state, usage.completion)
			}
			if end.Status == "complete" && s.zeroTokenFault(end, finishReason) {
				attempt.FaultFlag = billing.FaultBreakerQualifying
			}
			// A dropped-call turn that relayed a tool-call delta sent the
			// buyer an unusable call (SPEC-018 §3.1.1). An honest Qwen turn
			// does this, so it is no provider fault: the buyer gets the
			// tool-final error and pays nothing, whatever the provider signed.
			droppedAfterCall := end.Status == toolCallsDroppedCode && !providerCancel && toolFinal.toolOpened
			if droppedAfterCall {
				writeSSEError(w, "Provider closed before tool-call stream completed", "tool_call_final_close_failed")
				attempt = droppedAfterToolCallAttempt(http.StatusOK, acct.outputAt(terminalStateFromAttempt(http.StatusOK, "Provider closed before tool-call stream completed", "tool_call_final_close_failed"), terminalTS))
			}
			toolCloseFailed := end.Status == "complete" && !toolFinal.finalCloseOK()
			if toolCloseFailed {
				writeSSEError(w, "Provider closed before tool-call stream completed", "tool_call_final_close_failed")
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				attempt.Error = "Provider closed before tool-call stream completed"
				attempt.ErrorCode = "tool_call_final_close_failed"
				attempt.FaultFlag = billing.FaultBreakerQualifying
				attempt.SettlementOutput = acct.outputAt(terminalStateFromAttempt(http.StatusOK, attempt.Error, attempt.ErrorCode), terminalTS)
				if attempt.CompletionTokens == nil {
					attempt.EstimatedCompTokens = s.estimatedCompletionTokensFromBytes(acct.deliveredBytes())
				}
			}
			if end.Status == toolCallsDroppedCode && !providerCancel && !droppedAfterCall {
				// SPEC-018 §3.1.1: billed like a completed reply (FaultNone,
				// the adopted usage, the normal_done output above); the
				// buyer gets the provider's message naming the dropped calls.
				attempt.Error = requestLogEndErrorMessage(end)
				attempt.ErrorCode = toolCallsDroppedCode
				message := toolCallsDroppedMessage(end.Error)
				if attempt.CompletionTokens != nil && acct.deliveredBytes() == 0 {
					// Nothing generated was streamed: bound the completion
					// by the delivered message, as the non-streaming reply is.
					attempt.EstimatedCompTokens = toolCallsDroppedCompletionCeiling(r, message)
				}
				prompt, billedCached, observedCached, completion := toolCallsDroppedBilledUsage(&attempt, state, billingAttemptN)
				_ = writeSSEToolCallsDropped(w, message, requestID, prompt, billedCached, observedCached, completion)
			} else if end.Status != "complete" && end.Status != "cancelled" && !droppedAfterCall {
				if isSpec019ProviderDetailCode(end.Status) {
					// SPEC-019 §8: honor the provider-supplied end.Retryable
					// override on the synthesized SSE error, mirroring the
					// non-streaming writeWSEndError path — but ONLY for the two
					// codes that path actually routes through
					// writeProviderStructuredOutputError (which reads
					// end.Retryable): malformed_json_response and
					// json_schema_validation_failed. For response_byte_cap_exceeded
					// and provider_timeout the provider override is IGNORED on
					// BOTH transports, so a provider cannot flip a non-retryable
					// byte-cap failure to retryable and invite repeated large
					// re-sends. (The base code/retryable each transport emits for
					// those two still differs — streaming keeps the literal code
					// with its static default, non-streaming writeWSEndError falls
					// through to provider_error — but that divergence is
					// pre-existing and out of scope here.)
					// isSpec019RetryableOverrideCode is that override scope.
					override := end.Retryable
					if !isSpec019RetryableOverrideCode(end.Status) {
						override = nil
					}
					writeSSEErrorWithRetryable(w, endErrorMessage(end), end.Status, override, requestID)
				} else if end.Status == "error_context_exceeded" {
					writeSSEContextOverflow(w, end.Error)
				} else {
					writeSSEProviderFailure(w, providerFailureReason(end.Status), requestID)
				}
				if toolFinal.toolOpened && s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				attempt.Error = requestLogEndErrorMessage(end)
				attempt.ErrorCode = spec001EndStatus(end.Status)
				attempt.FaultFlag = billing.FaultBreakerQualifying
				attempt.SettlementOutput = acct.outputAt(terminalStateFromAttempt(http.StatusOK, attempt.Error, attempt.ErrorCode), terminalTS)
				if attempt.CompletionTokens == nil {
					attempt.EstimatedCompTokens = s.estimatedCompletionTokensFromBytes(acct.deliveredBytes())
				}
			}
			if flusher != nil {
				flusher.Flush()
			}
			if end.Status == "complete" && attempt.FaultFlag == "" && s.streamingDowngrade != nil {
				s.streamingDowngrade.recordClean(streamingBuyer, provider.ProviderID, s.now())
			}
			return wsForwardComplete, attempt
		case err := <-relay.Errors:
			markProviderDone()
			s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("ws streaming relay failed")
			if errors.Is(err, providerws.ErrRelayClosed) {
				if r.Context().Err() != nil {
					return wsForwardCancelled, buyerCancelledAttempt()
				}
				s.recordBreakerFault(provider, breakerFaultDeadWS, requestID)
				if !committed {
					return wsForwardProviderDisconnected, requestLogAttempt{Status: http.StatusBadGateway, Error: "Selected provider disconnected; buyer should retry", EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes()), FaultFlag: billing.FaultBreakerQualifying}
				}
				writeSSEError(w, "Provider disconnected during streaming", "provider_disconnected")
				if flusher != nil {
					flusher.Flush()
				}
				return wsForwardProviderDisconnectedCommitted, requestLogAttempt{Status: http.StatusOK, Error: "Provider disconnected during streaming", EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes()), FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: acct.output(billing.TerminalStateUpstreamTransportDisconnect)}
			}
			if errors.Is(err, providerws.ErrRelayTimeout) {
				if r.Context().Err() != nil {
					return wsForwardCancelled, progressAttempt("Buyer disconnected during streaming", billing.FaultNone)
				}
				s.recordBreakerFault(provider, breakerFaultRelayTimeout, requestID)
				if !committed {
					return wsForwardTimedOut, requestLogAttempt{Status: http.StatusGatewayTimeout, Error: "Selected provider timed out; buyer should retry", EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes()), FaultFlag: billing.FaultBreakerQualifying}
				}
				commit()
				writeSSEError(w, "Provider timed out during streaming", "provider_timeout", requestID)
				if flusher != nil {
					flusher.Flush()
				}
				return wsForwardProviderDisconnectedCommitted, requestLogAttempt{Status: http.StatusOK, Error: "Provider timed out during streaming", EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes()), FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: acct.output(billing.TerminalStateGatewayTimeout)}
			}
			if errors.Is(err, providerws.ErrRelayAEADFailed) {
				if !committed {
					return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider encrypted response failed authentication"}
				}
				writeSSEError(w, "Provider encrypted response failed authentication", "tier2_aead_decrypt_failed")
				if flusher != nil {
					flusher.Flush()
				}
				return wsForwardFailed, requestLogAttempt{Status: http.StatusOK, Error: "Provider encrypted response failed authentication", EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes()), FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: acct.output(billing.TerminalStateProviderError)}
			}
			if !committed {
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Selected provider failed; buyer should retry", EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes()), FaultFlag: billing.FaultBreakerQualifying}
			}
			commit()
			writeSSEProviderFailure(w, "provider_disconnected", requestID)
			if flusher != nil {
				flusher.Flush()
			}
			return wsForwardFailed, requestLogAttempt{Status: http.StatusOK, Error: "Provider failed during streaming", EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes()), FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: acct.output(billing.TerminalStateProviderError)}
		}
	}
}

func (s *Server) forwardWSStreamingBuffered(w http.ResponseWriter, r *http.Request, requestID string, provider pool.Provider, relay *providerws.RelayStream, streamingMode, streamingBuyer string, state *forwardState, billingAttemptN int) (wsForwardResult, requestLogAttempt) {
	guard := tier2.NewPillarDGuard(s.tier2Config(), requestID, provider, s.log)
	started := time.Now()
	var raw bytes.Buffer
	// acct is the attempt's single source of delivered bytes, usage, and
	// settlement evidence (deliveredSSEAccounting).
	acct := newDeliveredSSEAccounting()
	toolFinal := newStreamToolCallFinalValidator()
	markProviderDone := func() {
		if state != nil {
			now := phaseTimingNow(s)
			state.phaseTiming.markProviderDone(now)
			writePhaseTimingTrailers(w.Header(), state, now)
		}
	}
	// A buffered stream delivers nothing before it completes, so a buyer
	// cancel binds the empty prefix to the provider's buyer_cancel terminal.
	bufferedBuyerCancelledAttempt := func() requestLogAttempt {
		attempt := requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during buffered streaming", FaultFlag: billing.FaultNone, SettlementOutput: acct.output(billing.TerminalStateBuyerCancel)}
		return awaitBuyerCancelTerminal(attempt, relay, acct.tracker, started, providerws.IsBYOMLoopbackRuntimeSource(provider.RuntimeSource))
	}
	relay.TrackDeliveredOutput(acct.deliveredOutputBytes)
	for {
		select {
		case <-r.Context().Done():
			relay.Cancel("buyer_disconnected")
			markProviderDone()
			return wsForwardCancelled, bufferedBuyerCancelledAttempt()
		case chunk, ok := <-relay.Chunks:
			if !ok {
				continue
			}
			if chunk.Data != "" && state != nil {
				state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
			}
			acct.provider([]byte(chunk.Data))
			checked, stop, err := guard.CheckStreamingChunk(chunk.Data)
			if err != nil {
				relay.Cancel("tier2_encoding_invalid")
				markProviderDone()
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider returned invalid Tier2 output encoding", ErrorCode: "tier2_output_encoding_invalid", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
			}
			if state != nil && state.toolSelection != nil && checked != chunk.Data {
				relay.Cancel("tool_selection_output_transformed")
				markProviderDone()
				return wsForwardFailed, toolSelectionFailureAttempt()
			}
			if raw.Len() > int(maxUpstreamResponseBodyBytes)-len(checked) || (state != nil && state.toolSelection != nil && raw.Len() > int(maxUpstreamResponseBodyBytes)-len(chunk.Data)) {
				relay.Cancel("buffered_stream_too_large")
				markProviderDone()
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider buffered stream exceeded cap", ErrorCode: "provider_stream_too_large", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
			}
			if state == nil || state.toolSelection == nil {
				if sanitized, p, cached, c := sseBlockWithCachedPromptTokens([]byte(checked), state, billingAttemptN); p != nil || cached != nil || c != nil {
					checked = string(sanitized)
				}
			}
			rewritten := checked
			if state == nil || state.toolSelection == nil {
				rewritten, err = toolFinal.rewriteAndObserve(checked)
			}
			if err != nil {
				relay.Cancel("malformed_tool_call_stream")
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				markProviderDone()
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed buffered tool-call stream", ErrorCode: "provider_stream_downgraded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
			}
			if state != nil && state.toolSelection != nil {
				raw.WriteString(chunk.Data)
			} else {
				raw.WriteString(rewritten)
			}
			if stop {
				relay.Cancel("tier2_output_truncated")
				markProviderDone()
				// Nothing of the truncated buffered stream was written.
				if state != nil && state.toolSelection != nil {
					return wsForwardFailed, toolSelectionFailureAttempt()
				}
				return wsForwardComplete, requestLogAttempt{Status: http.StatusOK, EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes())}
			}
		case end := <-relay.Done:
			end = toolCallsDroppedEndForRequest(end, state)
			servedPath := s.servedPathFor(r, provider, end)
			// The relay can queue its end while response chunks are still buffered.
			// Drain the already-published tail before deciding a guaranteed outcome.
			if state != nil && state.toolSelection != nil {
			drainGuaranteedTail:
				for {
					select {
					case tail, ok := <-relay.Chunks:
						if !ok {
							break drainGuaranteedTail
						}
						acct.provider([]byte(tail.Data))
						checked, stop, err := guard.CheckStreamingChunk(tail.Data)
						if err != nil || stop || checked != tail.Data || raw.Len() > int(maxUpstreamResponseBodyBytes)-len(checked) || raw.Len() > int(maxUpstreamResponseBodyBytes)-len(tail.Data) {
							markProviderDone()
							return wsForwardFailed, toolSelectionFailureAttempt()
						}
						raw.WriteString(tail.Data)
					default:
						break drainGuaranteedTail
					}
				}
			}
			if shardGroupFailedBeforeFirstToken(provider, end, raw.Len() == 0) {
				// Nothing of a buffered stream reached the buyer.
				markProviderDone()
				return wsForwardProviderDisconnected, shardGroupFailedAttempt()
			}
			if end.Status == "error_context_exceeded" {
				// Nothing of a buffered stream reached the buyer; the
				// request exceeded the provider's context.
				markProviderDone()
				return wsForwardContextExceeded, requestLogAttempt{Status: wsEndHTTPStatus(end.Status), Error: requestLogEndErrorMessage(end), ErrorCode: end.Status}
			}
			if end.Status == toolCallsDroppedCode {
				// The buffered stream is delivered below: drain the
				// already-published tail into it first.
			drainDroppedTail:
				for {
					select {
					case tail, ok := <-relay.Chunks:
						if !ok {
							break drainDroppedTail
						}
						acct.provider([]byte(tail.Data))
						checked, stop, err := guard.CheckStreamingChunk(tail.Data)
						if err != nil {
							markProviderDone()
							return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider returned invalid Tier2 output encoding", ErrorCode: "tier2_output_encoding_invalid", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
						}
						if stop {
							markProviderDone()
							return wsForwardComplete, requestLogAttempt{Status: http.StatusOK, EstimatedCompTokens: s.estimatedCompletionTokensFromBytes(acct.deliveredBytes())}
						}
						if sanitized, p, cached, c := sseBlockWithCachedPromptTokens([]byte(checked), state, billingAttemptN); p != nil || cached != nil || c != nil {
							checked = string(sanitized)
						}
						rewritten, err := toolFinal.rewriteAndObserve(checked)
						if err != nil || raw.Len() > int(maxUpstreamResponseBodyBytes)-len(rewritten) {
							if s.streamingDowngrade != nil {
								s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
							}
							markProviderDone()
							return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed buffered tool-call stream", ErrorCode: "provider_stream_downgraded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
						}
						raw.WriteString(rewritten)
					default:
						break drainDroppedTail
					}
				}
			}
			if end.Status == toolCallsDroppedCode && toolFinal.toolOpened {
				// A dropped-call turn that opened a tool call (SPEC-018
				// §3.1.1, an honest Qwen shape): nothing of the buffered
				// stream is sent, no provider fault, and the buyer pays
				// nothing.
				markProviderDone()
				return wsForwardFailed, droppedAfterToolCallAttempt(http.StatusBadGateway, settlementOutputUnavailableFor(billing.TerminalStateProviderError))
			}
			if end.Status == toolCallsDroppedCode {
				// SPEC-018 §3.1.1: deliver the buffered stream (reasoning and
				// any whitespace content) as the incremental path does, then
				// the provider's message naming the dropped calls. The turn
				// bills like a completed reply over what was delivered, the
				// output the provider's normal_done receipt binds.
				out, err := consolidatedToolCallSSEForSelection(raw.Bytes(), false)
				if err == nil {
					err = acct.validate(out)
				}
				if err != nil {
					if s.streamingDowngrade != nil {
						s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
					}
					markProviderDone()
					return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed settlement stream", ErrorCode: "provider_stream_downgraded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
				}
				markProviderDone()
				terminalTS := int64(0)
				if providerTS, ok := trustedProviderTerminalStateTSInt(end.TerminalStateTSUnixMS, started, time.Now().UTC()); ok {
					terminalTS = providerTS
				}
				w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
				w.Header().Set("X-Accel-Buffering", "no")
				w.Header().Set("Cache-Control", "no-cache")
				w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
				w.Header().Set(engineResponseHeader, providerEngineClass(provider))
				w.Header().Set("X-MacProvider-Route", provider.AssignedID)
				w.Header().Set(streamingModeHeader, streamingMode)
				if r.Context().Err() != nil || s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
					return wsForwardCancelled, requestLogAttempt{}
				}
				w.WriteHeader(http.StatusOK)
				acct.render(out)
				var writeErr error
				recorded := relay.RecordDelivered(func() {
					var n int
					n, writeErr = w.Write(out)
					acct.written(out[:n])
				})
				attempt := requestLogAttempt{Status: http.StatusOK, Error: requestLogEndErrorMessage(end), ErrorCode: toolCallsDroppedCode, FaultFlag: billing.FaultNone, SettlementOutput: acct.outputAt(billing.TerminalStateNormalDone, terminalTS), SettlementReceipt: normalizeReceiptHeaderValue(end.Receipt)}
				usage := acct.completionUsage(end.Usage)
				attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens = usage.prompt, usage.cached, usage.completion
				attempt.EstimatedCompTokens = acct.completionEstimate(s, r, state, usage.completion)
				message := toolCallsDroppedMessage(end.Error)
				if attempt.CompletionTokens != nil && acct.deliveredBytes() == 0 {
					// Nothing generated was buffered: bound the completion
					// by the delivered message, as the non-streaming reply is.
					attempt.EstimatedCompTokens = toolCallsDroppedCompletionCeiling(r, message)
				}
				prompt, billedCached, observedCached, completion := toolCallsDroppedBilledUsage(&attempt, state, billingAttemptN)
				if !recorded || writeErr != nil || !writeSSEToolCallsDropped(w, message, requestID, prompt, billedCached, observedCached, completion) {
					// As for a buffered completed reply: the buyer did not
					// receive the whole reply, so this is a buyer_cancel over
					// the delivered prefix, never the provider's normal_done.
					relay.Cancel("buyer_disconnected")
					cancelled := requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during buffered streaming", FaultFlag: billing.FaultNone, SettlementOutput: acct.output(billing.TerminalStateBuyerCancel)}
					acct.applyUsage(s, r, state, &cancelled, acct.billableUsage())
					return wsForwardCancelled, cancelled
				}
				return wsForwardComplete, attempt
			}
			if end.Status != "complete" {
				if toolFinal.toolOpened && s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				markProviderDone()
				if providerCancelledWhileConnected(r, end) {
					// Nothing of a buffered stream reached the buyer: fail
					// over like any other pre-commit provider failure.
					return wsForwardFailed, s.providerCancelAttempt(provider, requestID, wsEndHTTPStatus(end.Status), nil, settlementOutputUnavailableFor(billing.TerminalStateProviderError))
				}
				attempt := requestLogAttempt{Status: wsEndHTTPStatus(end.Status), Error: requestLogEndErrorMessage(end), ErrorCode: spec001EndStatus(end.Status), FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
				if end.Status == "cancelled" {
					// The buyer had already left; nothing of a buffered
					// stream reached it.
					attempt = withProviderCancelTerminal(attempt, end, acct.tracker, started, providerws.IsBYOMLoopbackRuntimeSource(provider.RuntimeSource), nil)
				}
				return wsForwardFailed, attempt
			}
			if (state == nil || state.toolSelection == nil) && !toolFinal.finalCloseOK() {
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				markProviderDone()
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider closed before tool-call stream completed", ErrorCode: "tool_call_final_close_failed", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
			}
			if state != nil && validateToolSelectionOutput(state.toolSelection, raw.Bytes(), true) != nil {
				markProviderDone()
				return wsForwardFailed, toolSelectionFailureAttempt()
			}
			out, err := consolidatedToolCallSSEForSelection(raw.Bytes(), state != nil && state.toolSelection != nil)
			if err != nil {
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				markProviderDone()
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed buffered tool-call stream", ErrorCode: "provider_stream_downgraded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
			}
			if state != nil && state.toolSelection != nil {
				if sanitized, p, cached, c := sseBlockWithCachedPromptTokens(out, state, billingAttemptN); p != nil || cached != nil || c != nil {
					out = sanitized
				}
			}
			if err := acct.validate(out); err != nil {
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				markProviderDone()
				return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed settlement stream", ErrorCode: "provider_stream_downgraded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
			}
			markProviderDone()
			receiptValue := normalizeReceiptHeaderValue(end.Receipt)
			terminalTS := int64(0)
			if providerTS, ok := trustedProviderTerminalStateTSInt(end.TerminalStateTSUnixMS, started, time.Now().UTC()); ok {
				terminalTS = providerTS
			}
			w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
			w.Header().Set("X-Accel-Buffering", "no")
			w.Header().Set("Cache-Control", "no-cache")
			w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
			w.Header().Set(engineResponseHeader, providerEngineClass(provider))
			w.Header().Set("X-MacProvider-Route", provider.AssignedID)
			w.Header().Set(streamingModeHeader, streamingMode)
			if r.Context().Err() != nil || s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
				return wsForwardCancelled, requestLogAttempt{}
			}
			acceptServedPath(w.Header(), servedPath, true)
			w.WriteHeader(http.StatusOK)
			acct.render(out)
			// The write and the record of the bytes it accepted are one step
			// against the cancel boundary, and both precede relay.Cancel, so
			// a sealed boundary equals the recorded delivered bytes.
			var writeErr error
			recorded := relay.RecordDelivered(func() {
				var n int
				n, writeErr = w.Write(out)
				acct.written(out[:n])
			})
			if !recorded || writeErr != nil {
				relay.Cancel("buyer_disconnected")
				// The provider completed, but only the complete events the
				// writer accepted reached the buyer: a buyer_cancel over that
				// prefix, never the provider's normal_done receipt.
				cancelled := requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during buffered streaming", FaultFlag: billing.FaultNone, SettlementOutput: acct.output(billing.TerminalStateBuyerCancel)}
				acct.applyUsage(s, r, state, &cancelled, acct.billableUsage())
				return wsForwardCancelled, cancelled
			}
			attempt := requestLogAttempt{Status: http.StatusOK, EstimatedCompTokens: s.observedCompletionTokensFromBytes(acct.deliveredBytes()), SettlementOutput: acct.outputAt(billing.TerminalStateNormalDone, terminalTS), SettlementReceipt: receiptValue}
			usage := acct.completionUsage(end.Usage)
			attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens = usage.prompt, usage.cached, usage.completion
			attempt.EstimatedCompTokens = acct.completionEstimate(s, r, state, usage.completion)
			if flusher, ok := w.(http.Flusher); ok {
				flusher.Flush()
			}
			if s.streamingDowngrade != nil {
				s.streamingDowngrade.recordClean(streamingBuyer, provider.ProviderID, s.now())
			}
			return wsForwardComplete, attempt
		case err := <-relay.Errors:
			markProviderDone()
			s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("ws buffered streaming relay failed")
			if r.Context().Err() != nil {
				if errors.Is(err, providerws.ErrRelayClosed) {
					return wsForwardCancelled, bufferedBuyerCancelledAttempt()
				}
				return wsForwardCancelled, requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during buffered streaming", FaultFlag: billing.FaultNone}
			}
			if toolFinal.toolOpened && s.streamingDowngrade != nil {
				s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
			}
			return wsForwardFailed, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider failed during buffered streaming", FaultFlag: billing.FaultBreakerQualifying}
		}
	}
}

// forwardStreamingJSONAsBuyerSSE renders a provider's JSON chat completion
// for a streaming tool-call request as buyer SSE. It bills like every other
// SSE path, through deliveredSSEAccounting: nothing before the write, and on
// a failed write only the complete events the buyer accepted.
func (s *Server) forwardStreamingJSONAsBuyerSSE(
	w http.ResponseWriter,
	r *http.Request,
	resp *http.Response,
	provider pool.Provider,
	state *forwardState,
	billingAttemptN int,
	started time.Time,
	markProviderDone func(),
) (wsForwardResult, int, requestLogAttempt) {
	body := io.Reader(resp.Body)
	if state != nil {
		body = &firstByteTimingReader{
			r: resp.Body,
			mark: func() {
				state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
			},
		}
	}
	raw, err := readLimitedBody(body, maxUpstreamResponseBodyBytes)
	if err != nil {
		markProviderDone()
		return wsForwardFailed, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider response exceeded coordinator limit"}
	}
	if state != nil && validateToolSelectionOutput(state.toolSelection, raw, false) != nil {
		markProviderDone()
		return wsForwardFailed, http.StatusBadGateway, toolSelectionFailureAttempt()
	}
	providerRaw := raw
	if state == nil || state.toolSelection == nil {
		raw = maybeRecoverQwenXMLToolCalls(raw, state)
	}
	// The rendered SSE is both the provider side of the accounting (the
	// provider's JSON, event by event) and the buyer-facing bytes.
	acct := newDeliveredSSEAccounting()
	sse, err := chatCompletionJSONToSSE(raw)
	if err == nil {
		err = acct.validate(sse)
	}
	if err != nil {
		markProviderDone()
		return wsForwardFailed, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider returned invalid tool-call completion", ErrorCode: "provider_failed", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
	}
	acct.provider(sse)
	// The provider signed its own body; a recovered body no longer matches.
	receiptValue := ""
	if bytes.Equal(providerRaw, raw) {
		receiptValue = normalizeReceiptHeaderValue(resp.Header.Get("X-MacProvider-Receipt"))
	}
	terminalTS := int64(0)
	if providerTS, ok := trustedProviderTerminalStateTS(resp.Header.Get(receiptTerminalStateTSHeaderName), started, time.Now().UTC()); ok {
		terminalTS = providerTS
	}
	_ = billingAttemptN
	markProviderDone()
	if r.Context().Err() != nil || s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
		return wsForwardCancelled, 0, requestLogAttempt{}
	}
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("X-Accel-Buffering", "no")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
	w.Header().Set(engineResponseHeader, providerEngineClass(provider))
	w.Header().Set("X-MacProvider-Route", provider.AssignedID)
	w.Header().Set(streamingModeHeader, streamingModeIncremental)
	w.WriteHeader(http.StatusOK)
	acct.render(sse)
	if n, err := w.Write(sse); err != nil {
		acct.written(sse[:n])
		cancelled := requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during streaming", FaultFlag: billing.FaultNone, SettlementOutput: acct.output(billing.TerminalStateBuyerCancel)}
		acct.applyUsage(s, r, state, &cancelled, acct.billableUsage())
		return wsForwardCancelled, http.StatusOK, cancelled
	}
	acct.written(sse)
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	attempt := requestLogAttempt{Status: http.StatusOK, SettlementOutput: acct.outputAt(billing.TerminalStateNormalDone, terminalTS), SettlementReceipt: receiptValue}
	if hasDuplicateJSONKeys(raw) {
		attempt.SettlementOutput = settlementOutputUnavailable()
	}
	usage := acct.completionUsage(nil)
	attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens = usage.prompt, usage.cached, usage.completion
	// The provider answered with one JSON body, so a reported completion is
	// bounded by that body's text (SPEC-005 §6.8), not by the rendered SSE.
	attempt.EstimatedCompTokens = nonStreamLedgerCompletionEstimate(r, usage.completion, s.observedCompletionTokensFromBytes(acct.deliveredBytes()), providerRaw)
	return wsForwardComplete, http.StatusOK, attempt
}

func (s *Server) forwardStreaming(w http.ResponseWriter, r *http.Request, requestID string, body []byte, provider pool.Provider, modelScope string, timeout time.Duration, settlementMetadata *providerws.SettlementReceiptMetadata, state *forwardState, billingAttemptN int) (wsForwardResult, int, requestLogAttempt) {
	upstreamURL := provider.EndpointURL + "/v1/chat/completions"
	started := time.Now()
	attemptCtx := r.Context()
	cancelAttempt := func() {}
	if timeout > 0 {
		attemptCtx, cancelAttempt = context.WithTimeout(r.Context(), timeout)
	}
	defer cancelAttempt()
	upReq, err := http.NewRequestWithContext(attemptCtx, http.MethodPost, upstreamURL, bytes.NewReader(body))
	if err != nil {
		return wsForwardFailed, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Selected provider failed; buyer should retry"}
	}
	upReq.Header.Set("Content-Type", "application/json")
	upReq.Header.Set("X-Request-ID", requestID)
	setProviderMaxOutputTokensHeader(upReq.Header, r.Header)
	setSettlementMetadataHeader(upReq.Header, settlementMetadata)
	providerhttp.SetCoordinatorOrigin(upReq.Header)
	setServedModelHeader(upReq.Header, provider)
	markProviderDone := func() {
		if state != nil {
			now := phaseTimingNow(s)
			state.phaseTiming.markProviderDone(now)
			writePhaseTimingTrailers(w.Header(), state, now)
		}
	}
	if state != nil {
		state.phaseTiming.markProviderDispatchStart(phaseTimingNow(s), provider)
	}
	resp, err := providerhttp.Client.Do(upReq)
	if err == nil && resp != nil {
		s.noteProviderAcceptedRequest(state)
	}
	dispatchDone := phaseTimingNow(s)
	if state != nil {
		state.phaseTiming.markProviderDispatchDone(dispatchDone)
	}
	if err != nil {
		if state != nil {
			state.phaseTiming.markProviderDone(dispatchDone)
		}
		s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider request failed")
		if s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
			return wsForwardCancelled, 0, requestLogAttempt{}
		}
		// Issue #92 r2 fix: when providerhttp.Client.Timeout fires before
		// response headers arrive, classify as wsForwardTimedOut (504) so
		// the unified loop's TimedOut accounting fires and the breaker
		// counts a timeout (not a generic failure).
		if isStreamingTimeoutErr(err, attemptCtx) {
			s.handleProviderFailure(provider, http.StatusGatewayTimeout)
			return wsForwardTimedOut, http.StatusGatewayTimeout, requestLogAttempt{Status: http.StatusGatewayTimeout, Error: "Provider timed out before response headers", FaultFlag: billing.FaultBreakerQualifying}
		}
		return wsForwardFailed, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: err.Error()}
	}
	defer resp.Body.Close()
	streamingMode := s.streamingMode(r, provider)
	streamingBuyer := s.streamingBuyerKey(r)
	if resp.StatusCode != http.StatusOK {
		body := io.Reader(resp.Body)
		if state != nil {
			body = &firstByteTimingReader{
				r: resp.Body,
				mark: func() {
					state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
				},
			}
		}
		respBody, _ := readLimitedBody(body, maxUpstreamResponseBodyBytes)
		markProviderDone()
		attempt := requestLogAttempt{Status: resp.StatusCode, Error: http.StatusText(resp.StatusCode), ErrorCode: spec001StatusFromBody(respBody)}
		if code := httpProviderContextExceededCode(resp.StatusCode, respBody); code != "" {
			terminalTS := time.Now().UTC().UnixMilli()
			if providerTS, ok := trustedProviderTerminalStateTS(resp.Header.Get(receiptTerminalStateTSHeaderName), started, time.Now().UTC()); ok {
				terminalTS = providerTS
			}
			attempt.Error = httpContextOverflowMessage(respBody)
			attempt.ErrorCode = code
			attempt.SettlementReceipt = normalizeReceiptHeaderValue(resp.Header.Get("X-MacProvider-Receipt"))
			attempt.SettlementOutput = settlementOutputForContentAt("", nil, nil, billing.TerminalStateProviderError, terminalTS)
			setReceiptHeaderForProvider(w.Header(), attempt.SettlementReceipt, provider)
			w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
			w.Header().Set(engineResponseHeader, providerEngineClass(provider))
			w.Header().Set("X-MacProvider-Route", provider.AssignedID)
			return wsForwardContextExceeded, resp.StatusCode, attempt
		}
		if httpProviderLocalPreempted(resp.StatusCode, respBody) {
			s.log.Warn().Int("status", resp.StatusCode).Str("error_code", providerLocalPreemptedCode).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider preempted coordinator request as local work")
			attempt.Status = http.StatusBadGateway
			attempt.ErrorCode = providerLocalPreemptedCode
			return wsForwardFailed, http.StatusBadGateway, attempt
		}
		if resp.StatusCode == http.StatusServiceUnavailable && s.entryModelNotLoaded(provider, httpProviderErrorCode(respBody), requestID) {
			attempt.ErrorCode = entryNotLoadedErrorCode
			return wsForwardEntryNotLoaded, resp.StatusCode, attempt
		}
		s.log.Warn().Int("status", resp.StatusCode).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider returned non-200")
		s.handleProviderFailure(provider, resp.StatusCode)
		if resp.StatusCode == http.StatusGatewayTimeout {
			return wsForwardTimedOut, resp.StatusCode, attempt
		}
		return wsForwardFailed, resp.StatusCode, attempt
	}
	ct := strings.ToLower(resp.Header.Get("Content-Type"))
	if chatRequestDeclaresTools(body) && !strings.Contains(ct, "text/event-stream") {
		return s.forwardStreamingJSONAsBuyerSSE(w, r, resp, provider, state, billingAttemptN, started, markProviderDone)
	}
	if state != nil && state.toolSelection != nil {
		streamingMode = streamingModeToolSelectionHoldback
	}
	if streamingMode != streamingModeIncremental {
		return s.forwardStreamingBuffered(w, r, requestID, resp, provider, modelScope, streamingMode, streamingBuyer, state, billingAttemptN)
	}

	// Issue #92: do NOT WriteHeader until the provider has streamed at
	// least one COMPLETE valid SSE event — a `data:` line carrying a
	// non-empty, non-`[DONE]`, JSON-parseable OpenAI-shaped chunk,
	// terminated by a blank line. The codex audit found that a weaker
	// threshold (1 byte, then "any non-blank line + blank line") still
	// let an adversarial provider commit 200 OK + sticky storage by
	// sending a few bytes of SSE-shaped garbage (`x\n\n`, `:\n\n`,
	// `data: [DONE]\n\n`) and EOFing. The protocol-aware threshold
	// raises the bar to "produced one well-formed chat-completion chunk".
	//
	// Memory bound: pre-commit reads byte-by-byte and aborts as soon as
	// cumulative pre-commit bytes exceed maxPreCommitStreamingBytes. A
	// malicious provider streaming a giant unterminated line cannot
	// force unbounded buffering into bufio.Reader.
	//
	// The audit-flagged INTENTIONAL semantic of "first valid chunk
	// received then disconnected = committed" is preserved: this guard
	// only fires before the first commit-worthy event arrives. Once
	// committed, EOF/error are committed-terminal exactly as before.
	reader := bufio.NewReader(resp.Body)
	toolFinal := newStreamToolCallFinalValidator()
	// acct is the attempt's single source of delivered bytes, usage, and
	// settlement evidence (deliveredSSEAccounting). streamProbe sees every
	// block first, only to validate it.
	acct := newDeliveredSSEAccounting()
	s.markFirstTokenOnContent(acct, state)
	streamProbe := newSettlementStreamOutputTracker()
	coalescer := newConcatSafeToolStream()
	var preCommit bytes.Buffer
	var lineBuf bytes.Buffer
	sawCommitWorthyDataLine := false
	flusher, _ := w.(http.Flusher)
	// promptTok and cachedPromptTok drive only the buyer-facing cached-token
	// rewrite; billing reads acct.
	var promptTok, cachedPromptTok, completionTok *int64
	contentEmittedBytes := int64(0)
	outputByteCeiling := streamingRequestOutputHardByteCeiling(body, r.Header)
	terminalSSEErrorCode := ""
	outputExceededAttempt := func() requestLogAttempt {
		zero := int64(0)
		return requestLogAttempt{
			Status:              http.StatusOK,
			EstimatedCompTokens: &zero,
			Error:               "Provider stream exceeded requested max_tokens",
			ErrorCode:           "stream_output_exceeded",
			FaultFlag:           billing.FaultBreakerQualifying,
			SettlementOutput:    acct.output(billing.TerminalStateProviderError),
		}
	}
	progressAttemptWithTerminal := func(message string, faultFlag string, terminalState string) requestLogAttempt {
		attempt := requestLogAttempt{Status: http.StatusOK, Error: message, FaultFlag: faultFlag, SettlementOutput: acct.output(terminalState)}
		acct.applyUsage(s, r, state, &attempt, acct.billableUsage())
		return attempt
	}
	progressAttempt := func(message string, faultFlag string) requestLogAttempt {
		return progressAttemptWithTerminal(message, faultFlag, terminalStateFromAttempt(http.StatusOK, message, ""))
	}
	progressUnavailableAttempt := func(message string, code string, faultFlag string) requestLogAttempt {
		attempt := requestLogAttempt{Status: http.StatusOK, Error: message, ErrorCode: code, FaultFlag: faultFlag, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
		acct.applyUsage(s, r, state, &attempt, acct.billableUsage())
		return attempt
	}
	writeBuyerHeaders := func() {
		w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
		w.Header().Set("X-Accel-Buffering", "no")
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
		w.Header().Set(engineResponseHeader, providerEngineClass(provider))
		w.Header().Set("X-MacProvider-Route", provider.AssignedID)
		w.Header().Set(streamingModeHeader, streamingMode)
		w.WriteHeader(http.StatusOK)
	}
	// NOTE: HTTP-streaming sticky write is deferred to after io.EOF (clean
	// stream completion), per the SPEC-004 v0.2 audit. Storing affinity
	// upfront would pin the conversation to a provider that may disconnect
	// mid-stream, leaving the sticky entry pointing at a degraded route.
	// The store call now lives in the io.EOF branch below; the
	// wsForwardProviderDisconnectedCommitted branch intentionally does NOT
	// write sticky (the provider failed mid-flight).

	// Pre-commit phase: byte-by-byte read so the cap is honored even
	// against a single unterminated line larger than the cap. On every
	// '\n' the accumulated line is processed: tokens extracted, appended
	// to preCommit, and the commit predicate (a commit-worthy data line
	// followed by a blank-line terminator) is evaluated.
	var providerToolCallOpen time.Time
	preCommitErr := func() error {
		for {
			b, err := reader.ReadByte()
			if err != nil {
				return err
			}
			if state != nil {
				state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
			}
			if preCommit.Len()+lineBuf.Len()+coalescer.heldBytes() >= maxPreCommitStreamingBytes {
				s.log.Warn().Int("bytes", preCommit.Len()+lineBuf.Len()+coalescer.heldBytes()).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider exceeded pre-commit buffer cap")
				return errPreCommitCapExceeded
			}
			lineBuf.WriteByte(b)
			if b != '\n' {
				continue
			}
			line := lineBuf.Bytes()
			acct.provider(line)
			if p, cached, c := tokenPointersFromSSE(line); p != nil || cached != nil || c != nil {
				promptTok, cachedPromptTok, completionTok = mergeStreamUsagePointers(promptTok, cachedPromptTok, completionTok, p, cached, c)
				billed, observed := buyerCachedPair(cachedPromptTok, promptTok, state, billingAttemptN)
				line = sseLineWithCachedPromptTokens(line, billed, observed)
				if line == nil {
					lineBuf.Reset()
					continue
				}
			}
			if providerToolCallOpen.IsZero() {
				if openedAt, ok := toolCallOpenFromSSELine(line); ok {
					providerToolCallOpen = openedAt
				}
			}
			if code := terminalSSEErrorCodeFromLine(line); isSpec019TerminalSSEErrorCode(code) {
				terminalSSEErrorCode = code
				sawCommitWorthyDataLine = true
			}
			coalesced, coalesceErr := coalescer.observeLine(line)
			if coalesceErr != nil {
				s.log.Warn().Err(coalesceErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider emitted invalid pre-commit tool_calls stream")
				return errPreCommitMalformedToolCalls
			}
			if len(coalesced) == 0 {
				lineBuf.Reset()
				continue
			}
			line = coalesced
			if outputByteCeiling > 0 {
				if deltaBytes := streamingOutputDeltaBytesFromSSEBlock(line); deltaBytes > 0 {
					projected := contentEmittedBytes + deltaBytes
					if projected > outputByteCeiling {
						s.log.Warn().Int64("projected_content_bytes", projected).Int64("hard_byte_ceiling", outputByteCeiling).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider exceeded requested max_tokens before commit")
						return errPreCommitOutputCapExceeded
					}
					contentEmittedBytes = projected
				}
			}
			rewritten, err := toolFinal.rewriteAndObserve(string(line))
			if err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider emitted invalid pre-commit tool_calls stream")
				return errPreCommitMalformedToolCalls
			}
			line = []byte(rewritten)
			if err := streamProbe.observeBlock(line); err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider emitted malformed settlement data before commit")
				return errPreCommitMalformedToolCalls
			}
			commitNow := false
			for _, outLine := range bytes.SplitAfter(line, []byte("\n")) {
				if len(outLine) == 0 {
					continue
				}
				status := inspectCommitWorthyDataLine(outLine)
				if status == commitLineMalformedToolCalls {
					s.log.Warn().Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider emitted malformed pre-commit tool_calls delta")
					return errPreCommitMalformedToolCalls
				}
				if status == commitLineWorthy {
					sawCommitWorthyDataLine = true
				}
				preCommit.Write(outLine)
				acct.render(outLine)
				if isSSEBlankLine(outLine) && sawCommitWorthyDataLine {
					commitNow = true
				}
			}
			lineBuf.Reset()
			if commitNow {
				return nil // commit
			}
		}
	}()
	if preCommitErr != nil {
		markProviderDone()
		if errors.Is(preCommitErr, errPreCommitCapExceeded) {
			s.handleProviderFailure(provider, http.StatusBadGateway)
			return wsForwardProviderDisconnected, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider exceeded pre-commit buffer without commit-worthy event", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
		}
		if errors.Is(preCommitErr, errPreCommitMalformedToolCalls) {
			s.handleProviderFailure(provider, http.StatusBadGateway)
			return wsForwardProviderDisconnected, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed pre-commit tool_calls delta", ErrorCode: "malformed_tool_call", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
		}
		if errors.Is(preCommitErr, errPreCommitOutputCapExceeded) {
			s.handleProviderFailure(provider, http.StatusBadGateway)
			return wsForwardProviderDisconnected, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider exceeded requested max_tokens before stream commit", ErrorCode: "stream_output_exceeded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
		}
		if r.Context().Err() != nil {
			return wsForwardCancelled, 0, requestLogAttempt{}
		}
		if isStreamingTimeoutErr(preCommitErr, attemptCtx) {
			s.log.Warn().Err(preCommitErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider timed out before first commit-worthy event")
			s.handleProviderFailure(provider, http.StatusGatewayTimeout)
			return wsForwardTimedOut, http.StatusGatewayTimeout, requestLogAttempt{Status: http.StatusGatewayTimeout, Error: "Provider timed out before first commit-worthy event", FaultFlag: billing.FaultBreakerQualifying}
		}
		if preCommitErr == io.EOF {
			s.log.Warn().Int("pre_commit_bytes", preCommit.Len()).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider closed before first commit-worthy event")
		} else {
			s.log.Warn().Err(preCommitErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider disconnected before first commit-worthy event")
		}
		s.handleProviderFailure(provider, http.StatusBadGateway)
		return wsForwardProviderDisconnected, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider disconnected before first commit-worthy event", FaultFlag: billing.FaultBreakerQualifying}
	}

	// Commit transition: write SSE headers, flush the buffered first
	// event(s) to the buyer in one shot, then drop into the original
	// line-by-line forwarding loop for the remainder of the stream.
	// From this point on, errors are committed-terminal — wsForwardCancelled
	// / wsForwardProviderDisconnectedCommitted / wsForwardComplete only.
	if s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
		markProviderDone()
		return wsForwardCancelled, 0, requestLogAttempt{}
	}
	writeBuyerHeaders()
	firstForwardedAt := s.now()
	if n, writeErr := w.Write(preCommit.Bytes()); writeErr != nil {
		acct.written(preCommit.Bytes()[:n])
		s.log.Warn().Err(writeErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("buyer pre-commit write failed")
		markProviderDone()
		return wsForwardCancelled, 0, progressAttempt("Buyer disconnected during streaming", billing.FaultNone)
	}
	acct.written(preCommit.Bytes())
	if s.streamingTiming != nil {
		timingHeaders := resp.Header.Clone()
		timingHeaders.Set(streamingTimingCoordinatorHeader, strconv.FormatInt(firstForwardedAt.UnixMilli(), 10))
		copyTimingHeader(timingHeaders, r.Header, streamingTimingGatewayByteHeader)
		copyTimingHeader(timingHeaders, r.Header, streamingTimingSkewHeader)
		s.streamingTiming.observeFromHeadersAndProviderOpen(requestID, provider.ProviderID, streamingMode, timingHeaders, firstForwardedAt, providerToolCallOpen)
	}
	preCommit.Reset()
	if flusher != nil {
		flusher.Flush()
	}
	for {
		line, err := reader.ReadBytes('\n')
		if err != nil && err != io.EOF && !bytes.HasSuffix(line, []byte("\n")) {
			// A line torn by a transport error or a buyer cancel is neither
			// forwarded nor accounted.
			line = nil
		}
		if len(line) > 0 {
			acct.provider(line)
			if p, cached, c := tokenPointersFromSSE(line); p != nil || cached != nil || c != nil {
				promptTok, cachedPromptTok, completionTok = mergeStreamUsagePointers(promptTok, cachedPromptTok, completionTok, p, cached, c)
				billed, observed := buyerCachedPair(cachedPromptTok, promptTok, state, billingAttemptN)
				line = sseLineWithCachedPromptTokens(line, billed, observed)
				if line == nil {
					continue
				}
			}
			if code := terminalSSEErrorCodeFromLine(line); isSpec019TerminalSSEErrorCode(code) {
				terminalSSEErrorCode = code
			}
			coalesced, coalesceErr := coalescer.observeLine(line)
			if coalesceErr != nil {
				s.log.Warn().Err(coalesceErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider failed tool-call final-close validation")
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				writeSSEError(w, "Provider emitted malformed tool-call stream", "malformed_tool_call")
				if flusher != nil {
					flusher.Flush()
				}
				markProviderDone()
				return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressUnavailableAttempt("Provider emitted malformed tool-call stream", "malformed_tool_call", billing.FaultBreakerQualifying)
			}
			if len(coalesced) == 0 {
				continue
			}
			line = coalesced
			rewritten, observeErr := toolFinal.rewriteAndObserve(string(line))
			if observeErr != nil {
				s.log.Warn().Err(observeErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider failed tool-call final-close validation")
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				writeSSEError(w, "Provider emitted malformed tool-call stream", "malformed_tool_call")
				if flusher != nil {
					flusher.Flush()
				}
				markProviderDone()
				return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressUnavailableAttempt("Provider emitted malformed tool-call stream", "malformed_tool_call", billing.FaultBreakerQualifying)
			}
			line = []byte(rewritten)
			if outputByteCeiling > 0 {
				if deltaBytes := streamingOutputDeltaBytesFromSSEBlock(line); deltaBytes > 0 {
					projected := contentEmittedBytes + deltaBytes
					if projected > outputByteCeiling {
						s.log.Warn().Int64("projected_content_bytes", projected).Int64("hard_byte_ceiling", outputByteCeiling).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider exceeded requested max_tokens after commit")
						writeSSEError(w, "Provider stream exceeded requested max_tokens", "stream_output_exceeded", requestID)
						if flusher != nil {
							flusher.Flush()
						}
						markProviderDone()
						cancelAttempt()
						return wsForwardProviderDisconnectedCommitted, http.StatusOK, outputExceededAttempt()
					}
					contentEmittedBytes = projected
				}
			}
			if err := streamProbe.observeBlock(line); err != nil {
				s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider emitted malformed settlement data")
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				writeSSEError(w, "Provider emitted malformed settlement stream", "malformed_settlement_stream")
				if flusher != nil {
					flusher.Flush()
				}
				markProviderDone()
				return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressUnavailableAttempt("Provider emitted malformed settlement stream", "malformed_settlement_stream", billing.FaultBreakerQualifying)
			}
			acct.render(line)
			if n, writeErr := w.Write(line); writeErr != nil {
				acct.written(line[:n])
				s.log.Warn().Err(writeErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("buyer streaming write failed")
				markProviderDone()
				return wsForwardCancelled, 0, progressAttempt("Buyer disconnected during streaming", billing.FaultNone)
			}
			acct.written(line)
			if flusher != nil {
				flusher.Flush()
			}
		}
		if err == nil {
			continue
		}
		if err == io.EOF {
			flushed, flushErr := coalescer.flush()
			if flushErr != nil {
				s.log.Warn().Err(flushErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider failed tool-call argument flush")
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				writeSSEError(w, "Provider emitted malformed tool-call stream", "malformed_tool_call")
				if flusher != nil {
					flusher.Flush()
				}
				markProviderDone()
				return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressUnavailableAttempt("Provider emitted malformed tool-call stream", "malformed_tool_call", billing.FaultBreakerQualifying)
			}
			if len(flushed) > 0 {
				if outputByteCeiling > 0 {
					if deltaBytes := streamingOutputDeltaBytesFromSSEBlock(flushed); deltaBytes > 0 {
						projected := contentEmittedBytes + deltaBytes
						if projected > outputByteCeiling {
							s.log.Warn().Int64("projected_content_bytes", projected).Int64("hard_byte_ceiling", outputByteCeiling).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider exceeded requested max_tokens after commit")
							writeSSEError(w, "Provider stream exceeded requested max_tokens", "stream_output_exceeded", requestID)
							if flusher != nil {
								flusher.Flush()
							}
							markProviderDone()
							cancelAttempt()
							return wsForwardProviderDisconnectedCommitted, http.StatusOK, outputExceededAttempt()
						}
						contentEmittedBytes = projected
					}
				}
				rewritten, observeErr := toolFinal.rewriteAndObserve(string(flushed))
				if observeErr != nil {
					s.log.Warn().Err(observeErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider failed tool-call final-close validation")
					if s.streamingDowngrade != nil {
						s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
					}
					writeSSEError(w, "Provider emitted malformed tool-call stream", "malformed_tool_call")
					if flusher != nil {
						flusher.Flush()
					}
					markProviderDone()
					return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressUnavailableAttempt("Provider emitted malformed tool-call stream", "malformed_tool_call", billing.FaultBreakerQualifying)
				}
				flushed = []byte(rewritten)
				if settleErr := streamProbe.observeBlock(flushed); settleErr != nil {
					s.log.Warn().Err(settleErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider emitted malformed settlement data")
					if s.streamingDowngrade != nil {
						s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
					}
					writeSSEError(w, "Provider emitted malformed settlement stream", "malformed_settlement_stream")
					if flusher != nil {
						flusher.Flush()
					}
					markProviderDone()
					return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressUnavailableAttempt("Provider emitted malformed settlement stream", "malformed_settlement_stream", billing.FaultBreakerQualifying)
				}
				acct.render(flushed)
				if n, writeErr := w.Write(flushed); writeErr != nil {
					acct.written(flushed[:n])
					s.log.Warn().Err(writeErr).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("buyer streaming write failed")
					markProviderDone()
					return wsForwardCancelled, 0, progressAttempt("Buyer disconnected during streaming", billing.FaultNone)
				}
				acct.written(flushed)
				if flusher != nil {
					flusher.Flush()
				}
			}
			markProviderDone()
			// A final event without its blank-line terminator was never
			// delivered as an event, even on a clean EOF: acct neither settles
			// nor bills it. A well-formed stream ends with "data: [DONE]\n\n".
			receiptValue := normalizeReceiptHeaderValue(resp.Trailer.Get("X-MacProvider-Receipt"))
			if terminalSSEErrorCode != "" {
				attempt := progressAttempt("Provider emitted terminal structured-output streaming error", billing.FaultBreakerQualifying)
				attempt.ErrorCode = terminalSSEErrorCode
				return wsForwardComplete, http.StatusOK, attempt
			}
			if !toolFinal.finalCloseOK() {
				s.log.Warn().Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("streaming provider closed before tool-call final-close conditions")
				if s.streamingDowngrade != nil {
					s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
				}
				writeSSEError(w, "Provider closed before tool-call stream completed", "tool_call_final_close_failed")
				if flusher != nil {
					flusher.Flush()
				}
				return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressAttempt("Provider closed before tool-call stream completed", billing.FaultBreakerQualifying)
			}
			if s.streamingDowngrade != nil {
				s.streamingDowngrade.recordClean(streamingBuyer, provider.ProviderID, s.now())
			}
			s.stickyStore(r.Header, provider, modelScope)
			terminalTS := int64(0)
			if providerTS, ok := trustedProviderTerminalStateTS(resp.Trailer.Get(receiptTerminalStateTSHeaderName), started, time.Now().UTC()); ok {
				terminalTS = providerTS
			}
			settlementOutput := acct.outputAt(billing.TerminalStateNormalDone, terminalTS)
			usage := acct.completionUsage(nil)
			return wsForwardComplete, http.StatusOK, requestLogAttempt{Status: http.StatusOK, PromptTokens: usage.prompt, CachedPromptTokens: usage.cached, CompletionTokens: usage.completion, EstimatedCompTokens: acct.completionEstimate(s, r, state, usage.completion), SettlementOutput: settlementOutput, SettlementReceipt: receiptValue}
		}
		if r.Context().Err() != nil {
			markProviderDone()
			return wsForwardCancelled, 0, progressAttempt("Buyer disconnected during streaming", billing.FaultNone)
		}
		if isStreamingTimeoutErr(err, attemptCtx) {
			s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("provider timed out during streaming")
			s.recordBreakerFault(provider, breakerFaultHTTPStreamTimeout, requestID)
			writeSSEError(w, "Provider timed out during streaming", "provider_timeout")
			if flusher != nil {
				flusher.Flush()
			}
			markProviderDone()
			return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressAttemptWithTerminal("Provider timed out during streaming", billing.FaultBreakerQualifying, billing.TerminalStateGatewayTimeout)
		} else {
			s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("provider disconnected during streaming")
			s.recordBreakerFault(provider, breakerFaultHTTPStreamDead, requestID)
		}
		writeSSEError(w, "Provider disconnected during streaming", "provider_disconnected")
		if flusher != nil {
			flusher.Flush()
		}
		markProviderDone()
		return wsForwardProviderDisconnectedCommitted, http.StatusOK, progressAttemptWithTerminal("Provider disconnected during streaming", billing.FaultBreakerQualifying, billing.TerminalStateUpstreamTransportDisconnect)
	}
}

func (s *Server) forwardStreamingBuffered(w http.ResponseWriter, r *http.Request, requestID string, resp *http.Response, provider pool.Provider, modelScope, streamingMode, streamingBuyer string, state *forwardState, billingAttemptN int) (wsForwardResult, int, requestLogAttempt) {
	started := time.Now()
	markProviderDone := func() {
		if state != nil {
			now := phaseTimingNow(s)
			state.phaseTiming.markProviderDone(now)
			writePhaseTimingTrailers(w.Header(), state, now)
		}
	}
	bodyReader := io.Reader(resp.Body)
	if state != nil {
		bodyReader = &firstByteTimingReader{
			r: bodyReader,
			mark: func() {
				state.phaseTiming.markProviderFirstByte(phaseTimingNow(s))
			},
		}
	}
	raw, err := readLimitedBody(bodyReader, maxUpstreamResponseBodyBytes)
	if err != nil {
		markProviderDone()
		s.log.Warn().Err(err).Str("request_id", requestID).Str("provider_id", provider.ProviderID).Msg("buffered streaming provider body read failed")
		s.handleProviderFailure(provider, http.StatusBadGateway)
		return wsForwardProviderDisconnected, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider buffered stream failed", FaultFlag: billing.FaultBreakerQualifying}
	}
	markProviderDone()
	// acct is the attempt's single source of delivered bytes, usage, and
	// settlement evidence; it reads the provider's original stream.
	acct := newDeliveredSSEAccounting()
	acct.provider(raw)
	receiptValue := normalizeReceiptHeaderValue(resp.Trailer.Get("X-MacProvider-Receipt"))
	if state != nil && validateToolSelectionOutput(state.toolSelection, raw, true) != nil {
		return wsForwardFailed, http.StatusBadGateway, toolSelectionFailureAttempt()
	}
	validator := newStreamToolCallFinalValidator()
	rewrittenRaw := string(raw)
	if state == nil || state.toolSelection == nil {
		rewrittenRaw, err = validator.rewriteAndObserve(string(raw))
	}
	if err != nil || ((state == nil || state.toolSelection == nil) && !validator.finalCloseOK()) {
		if s.streamingDowngrade != nil {
			s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
		}
		return wsForwardProviderDisconnected, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed buffered tool-call stream", ErrorCode: "provider_stream_downgraded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
	}
	raw = []byte(rewrittenRaw)
	out, err := consolidatedToolCallSSEForSelection(raw, state != nil && state.toolSelection != nil)
	if err != nil {
		if s.streamingDowngrade != nil {
			s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
		}
		return wsForwardProviderDisconnected, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed buffered tool-call stream", ErrorCode: "provider_stream_downgraded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
	}
	if sanitized, p, cached, c := sseBlockWithCachedPromptTokens(out, state, billingAttemptN); p != nil || cached != nil || c != nil {
		out = sanitized
	}
	if err := acct.validate(out); err != nil {
		if s.streamingDowngrade != nil {
			s.streamingDowngrade.recordMalformed(streamingBuyer, provider.ProviderID, s.now())
		}
		return wsForwardProviderDisconnected, http.StatusBadGateway, requestLogAttempt{Status: http.StatusBadGateway, Error: "Provider emitted malformed settlement stream", ErrorCode: "provider_stream_downgraded", FaultFlag: billing.FaultBreakerQualifying, SettlementOutput: settlementOutputUnavailableFor(billing.TerminalStateProviderError)}
	}
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("X-Accel-Buffering", "no")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-MacProvider-Provider", provider.ProviderID)
	w.Header().Set(engineResponseHeader, providerEngineClass(provider))
	w.Header().Set("X-MacProvider-Route", provider.AssignedID)
	w.Header().Set(streamingModeHeader, streamingMode)
	if r.Context().Err() != nil || s.poolAttemptCancelledBeforeCommit(r, state, provider.ProviderID) {
		return wsForwardCancelled, 0, requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during buffered streaming", SettlementOutput: settlementOutputForContent("", nil, nil, billing.TerminalStateBuyerCancel)}
	}
	w.WriteHeader(http.StatusOK)
	acct.render(out)
	if n, err := w.Write(out); err != nil {
		acct.written(out[:n])
		cancelled := requestLogAttempt{Status: http.StatusOK, Error: "Buyer disconnected during buffered streaming", FaultFlag: billing.FaultNone, SettlementOutput: acct.output(billing.TerminalStateBuyerCancel)}
		acct.applyUsage(s, r, state, &cancelled, acct.billableUsage())
		return wsForwardCancelled, 0, cancelled
	}
	acct.written(out)
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	if s.streamingDowngrade != nil {
		s.streamingDowngrade.recordClean(streamingBuyer, provider.ProviderID, s.now())
	}
	s.stickyStore(r.Header, provider, modelScope)
	terminalTS := int64(0)
	if providerTS, ok := trustedProviderTerminalStateTS(resp.Trailer.Get(receiptTerminalStateTSHeaderName), started, time.Now().UTC()); ok {
		terminalTS = providerTS
	}
	settlementOutput := acct.outputAt(billing.TerminalStateNormalDone, terminalTS)
	usage := acct.completionUsage(nil)
	return wsForwardComplete, http.StatusOK, requestLogAttempt{Status: http.StatusOK, PromptTokens: usage.prompt, CachedPromptTokens: usage.cached, CompletionTokens: usage.completion, EstimatedCompTokens: acct.completionEstimate(s, r, state, usage.completion), SettlementOutput: settlementOutput, SettlementReceipt: receiptValue}
}

type bufferedToolCall struct {
	Index     int
	ID        string
	Type      string
	Name      string
	Arguments string
}

func consolidatedToolCallSSE(raw []byte) ([]byte, error) {
	return consolidatedToolCallSSEForSelection(raw, false)
}

func consolidatedToolCallSSEForSelection(raw []byte, guaranteed bool) ([]byte, error) {
	var calls []bufferedToolCall
	var err error
	if guaranteed {
		calls, err = strictToolSelectionCalls(raw)
	} else {
		calls, err = collectStreamingToolCalls(raw)
	}
	if err != nil {
		return nil, err
	}
	if len(calls) == 0 {
		return raw, nil
	}
	toolCalls := make([]map[string]any, 0, len(calls))
	for _, call := range calls {
		toolCalls = append(toolCalls, map[string]any{
			"index": call.Index,
			"id":    call.ID,
			"type":  call.Type,
			"function": map[string]any{
				"name":      call.Name,
				"arguments": call.Arguments,
			},
		})
	}
	chunk := map[string]any{"choices": []map[string]any{{
		"delta":         map[string]any{"tool_calls": toolCalls},
		"finish_reason": nil,
	}}}
	finish := map[string]any{"choices": []map[string]any{{
		"delta":         map[string]any{},
		"finish_reason": "tool_calls",
	}}}
	events := []map[string]any{chunk, finish}
	// The reasoning the provider sent before its calls reaches the buyer, in
	// one event ahead of them: the buyer receives what it pays for, and the
	// completion is bounded by delivered text (SPEC-005 §6.8).
	var reasoning strings.Builder
	for _, line := range bytes.SplitAfter(raw[:completeSSEEventsLen(raw)], []byte("\n")) {
		reasoning.WriteString(sseReasoningDelta(line))
	}
	if reasoning.Len() > 0 {
		events = append([]map[string]any{{"choices": []map[string]any{{
			"delta":         map[string]any{"reasoning_content": reasoning.String()},
			"finish_reason": nil,
		}}}}, events...)
	}
	// No HTML escaping: it would grow each <, > and & sixfold, and the
	// rendered stream must stay within the delivered-accounting buffer.
	var out bytes.Buffer
	for _, event := range events {
		var data bytes.Buffer
		enc := json.NewEncoder(&data)
		enc.SetEscapeHTML(false)
		if err := enc.Encode(event); err != nil {
			return nil, err
		}
		out.WriteString("data: ")
		out.Write(bytes.TrimRight(data.Bytes(), "\n"))
		out.WriteString("\n\n")
	}
	// One synthesized usage-only event carries the provider's terminated
	// usage (later fields win, as in the accounting). Re-emitting the
	// provider's usage-carrying lines would repeat their deltas: with
	// continuous usage, or a final chunk carrying finish_reason and usage,
	// every argument fragment and the finish event would arrive twice.
	usage := map[string]json.RawMessage{}
	complete := raw[:completeSSEEventsLen(raw)]
	for _, line := range bytes.SplitAfter(complete, []byte("\n")) {
		if p, cached, c := tokenPointersFromSSE(line); p == nil && cached == nil && c == nil {
			continue
		}
		data, _ := settlementSSEDataValue(strings.TrimRight(string(line), "\r\n"))
		var event struct {
			Usage map[string]json.RawMessage `json:"usage"`
		}
		if json.Unmarshal([]byte(data), &event) != nil {
			continue
		}
		for key, value := range event.Usage {
			usage[key] = value
		}
	}
	if len(usage) > 0 {
		data, err := json.Marshal(map[string]any{"choices": []any{}, "usage": usage})
		if err != nil {
			return nil, err
		}
		out.WriteString("data: ")
		out.Write(data)
		out.WriteString("\n\n")
	}
	out.WriteString("data: [DONE]\n\n")
	return out.Bytes(), nil
}

func chatCompletionJSONToSSE(raw []byte) ([]byte, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, errors.New("empty chat completion")
	}
	if bytes.HasPrefix(trimmed, []byte("data:")) {
		return nil, errors.New("expected chat.completion JSON, got SSE")
	}
	var resp struct {
		ID      string `json:"id"`
		Created any    `json:"created"`
		Model   string `json:"model"`
		Choices []struct {
			Index   int `json:"index"`
			Message struct {
				Content   json.RawMessage `json:"content"`
				ToolCalls []struct {
					ID       string `json:"id"`
					Type     string `json:"type"`
					Function struct {
						Name      string `json:"name"`
						Arguments string `json:"arguments"`
					} `json:"function"`
				} `json:"tool_calls"`
			} `json:"message"`
			FinishReason string `json:"finish_reason"`
		} `json:"choices"`
		Usage json.RawMessage `json:"usage"`
	}
	if err := json.Unmarshal(trimmed, &resp); err != nil {
		return nil, err
	}
	if len(resp.Choices) == 0 {
		return nil, errors.New("chat completion missing choices")
	}
	choice := resp.Choices[0]
	chunkMeta := func(delta map[string]any, finish any) map[string]any {
		event := map[string]any{
			"object": "chat.completion.chunk",
			"choices": []map[string]any{{
				"index":         choice.Index,
				"delta":         delta,
				"finish_reason": finish,
			}},
		}
		if resp.ID != "" {
			event["id"] = resp.ID
		}
		if resp.Model != "" {
			event["model"] = resp.Model
		}
		if resp.Created != nil {
			event["created"] = resp.Created
		}
		return event
	}
	events := []map[string]any{
		chunkMeta(map[string]any{"role": "assistant", "content": ""}, nil),
	}
	if len(choice.Message.ToolCalls) > 0 {
		toolCalls := make([]map[string]any, 0, len(choice.Message.ToolCalls))
		for i, call := range choice.Message.ToolCalls {
			typ := call.Type
			if typ == "" {
				typ = "function"
			}
			toolCalls = append(toolCalls, map[string]any{
				"index": i,
				"id":    call.ID,
				"type":  typ,
				"function": map[string]any{
					"name":      call.Function.Name,
					"arguments": call.Function.Arguments,
				},
			})
		}
		events = append(events, chunkMeta(map[string]any{"tool_calls": toolCalls}, nil))
	} else {
		content := ""
		if len(choice.Message.Content) > 0 && !bytes.Equal(bytes.TrimSpace(choice.Message.Content), []byte("null")) {
			if err := json.Unmarshal(choice.Message.Content, &content); err != nil {
				content = string(choice.Message.Content)
			}
		}
		if content != "" {
			events = append(events, chunkMeta(map[string]any{"content": content}, nil))
		}
	}
	finish := choice.FinishReason
	if finish == "" {
		if len(choice.Message.ToolCalls) > 0 {
			finish = "tool_calls"
		} else {
			finish = "stop"
		}
	}
	events = append(events, chunkMeta(map[string]any{}, finish))
	if len(bytes.TrimSpace(resp.Usage)) > 0 && !bytes.Equal(bytes.TrimSpace(resp.Usage), []byte("null")) {
		usageEvent := map[string]any{
			"object":  "chat.completion.chunk",
			"choices": []any{},
			"usage":   json.RawMessage(resp.Usage),
		}
		if resp.ID != "" {
			usageEvent["id"] = resp.ID
		}
		if resp.Model != "" {
			usageEvent["model"] = resp.Model
		}
		events = append(events, usageEvent)
	}
	var out bytes.Buffer
	for _, event := range events {
		data, err := json.Marshal(event)
		if err != nil {
			return nil, err
		}
		out.WriteString("data: ")
		out.Write(data)
		out.WriteString("\n\n")
	}
	out.WriteString("data: [DONE]\n\n")
	return out.Bytes(), nil
}

func collectStreamingToolCalls(raw []byte) ([]bufferedToolCall, error) {
	byIndex := map[int]*bufferedToolCall{}
	var order []int
	finished := false
	done := false
	for _, line := range bytes.Split(raw, []byte("\n")) {
		trimmed := bytes.TrimSpace(line)
		if !bytes.HasPrefix(trimmed, []byte("data:")) {
			continue
		}
		payload := bytes.TrimSpace(trimmed[len("data:"):])
		if len(payload) == 0 {
			continue
		}
		if bytes.Equal(payload, []byte("[DONE]")) {
			done = true
			continue
		}
		var event struct {
			Error   any `json:"error"`
			Choices []struct {
				Delta struct {
					ToolCalls []struct {
						Index    *int   `json:"index"`
						ID       string `json:"id"`
						Type     string `json:"type"`
						Function struct {
							Name      string  `json:"name"`
							Arguments *string `json:"arguments"`
						} `json:"function"`
					} `json:"tool_calls"`
				} `json:"delta"`
				FinishReason *string `json:"finish_reason"`
			} `json:"choices"`
		}
		if err := json.Unmarshal(payload, &event); err != nil {
			return nil, err
		}
		if event.Error != nil {
			return nil, errors.New("terminal error in provider stream")
		}
		for _, choice := range event.Choices {
			if choice.FinishReason != nil && *choice.FinishReason == "tool_calls" {
				finished = true
			}
			for _, delta := range choice.Delta.ToolCalls {
				if delta.Index == nil {
					return nil, errors.New("tool call delta missing index")
				}
				call := byIndex[*delta.Index]
				if call == nil {
					call = &bufferedToolCall{Index: *delta.Index}
					byIndex[*delta.Index] = call
					order = append(order, *delta.Index)
				}
				if delta.ID != "" {
					call.ID = delta.ID
				}
				if delta.Type != "" {
					call.Type = delta.Type
				}
				if delta.Function.Name != "" {
					call.Name = delta.Function.Name
				}
				if delta.Function.Arguments != nil {
					call.Arguments = coalesceToolArguments(call.Arguments, *delta.Function.Arguments)
				}
			}
		}
	}
	if len(order) == 0 {
		return nil, nil
	}
	if !finished || !done {
		return nil, errors.New("tool call stream missing final close")
	}
	sort.Ints(order)
	out := make([]bufferedToolCall, 0, len(order))
	for _, index := range order {
		call := byIndex[index]
		if call.ID == "" || call.Type != "function" || call.Name == "" || !validToolCallArgumentsObject(call.Arguments) {
			return nil, errors.New("malformed consolidated tool call")
		}
		out = append(out, *call)
	}
	return out, nil
}

// errPreCommitCapExceeded is the sentinel returned by forwardStreaming's
// pre-commit phase when cumulative bytes hit maxPreCommitStreamingBytes
// before a commit-worthy event arrives. Distinguished from io.EOF /
// timeout / network errors so the caller can log a specific reason.
var errPreCommitCapExceeded = errors.New("pre-commit buffer cap exceeded")

var errPreCommitOutputCapExceeded = errors.New("pre-commit output cap exceeded")

// errPreCommitMalformedToolCalls is returned when a provider emits a
// malformed tool_calls delta before the stream commits. Commit-worthy gates
// billing settlement; rejection must NOT settle provider-positive usage.
var errPreCommitMalformedToolCalls = errors.New("malformed pre-commit tool_calls delta")

type commitLineStatus int

const (
	commitLineNoSignal commitLineStatus = iota
	commitLineWorthy
	commitLineMalformedToolCalls
)

// isCommitWorthyDataLine reports whether the given SSE line counts as
// real provider work for the purposes of forwardStreaming's commit
// threshold. Codex r5 audit tightened the predicate from "field present"
// to "field value-typed and bounded":
//
//   - `choices` must be a non-empty JSON array where AT LEAST ONE
//     element (not necessarily the first) is an object carrying one of:
//
//   - `delta`: an object carrying at least one KNOWN OpenAI field
//     (content/role/refusal/reasoning non-empty string, tool_calls
//     non-empty array whose entries satisfy the SPEC-018 §8.4
//     minimal-shape validator, function_call non-empty object).
//     Arbitrary-key objects like `{"":0}` or `{"x":"y"}` reject.
//
//   - `message`: same allowlist as `delta` (matches non-streaming
//     message-shape variants)
//
//   - `finish_reason`: a STRING of length >= 1 (matches `"stop"`,
//     `"length"`, `"tool_calls"`, etc.; numeric or empty/null
//     finish_reason rejects)
//
//   - `usage` must decode to non-negative INTEGER `completion_tokens`
//     in [0, maxRequestLogUsageTokens] AND at least one of
//     `prompt_tokens` / `total_tokens` also non-negative integer within
//     the same range. Floats, negatives, overflow, and string-typed
//     token counts reject.
//
// A leading UTF-8 BOM (0xEF 0xBB 0xBF) on the line is tolerated for
// SSE-source compatibility; some HTTP libraries emit one on stream init.
func isCommitWorthyDataLine(line []byte) bool {
	return inspectCommitWorthyDataLine(line) == commitLineWorthy
}

func inspectCommitWorthyDataLine(line []byte) commitLineStatus {
	trimmed := bytes.TrimRight(line, "\r\n")
	trimmed = bytes.TrimPrefix(trimmed, []byte{0xEF, 0xBB, 0xBF})
	if !bytes.HasPrefix(trimmed, []byte("data:")) {
		return commitLineNoSignal
	}
	content := bytes.TrimSpace(trimmed[len("data:"):])
	if len(content) == 0 || bytes.Equal(content, []byte("[DONE]")) {
		return commitLineNoSignal
	}
	var parsed map[string]json.RawMessage
	if err := json.Unmarshal(content, &parsed); err != nil {
		return commitLineNoSignal
	}
	status := commitLineNoSignal
	if raw, ok := parsed["choices"]; ok {
		var arr []json.RawMessage
		if err := json.Unmarshal(raw, &arr); err == nil && len(arr) > 0 {
			for _, choice := range arr {
				var obj map[string]json.RawMessage
				if err := json.Unmarshal(choice, &obj); err != nil {
					continue
				}
				if raw, has := obj["delta"]; has {
					switch inspectOpenAIDeltaSignal(raw) {
					case deltaSignalMalformedToolCalls:
						return commitLineMalformedToolCalls
					case deltaSignalWorthy:
						status = commitLineWorthy
					}
				}
				if raw, has := obj["message"]; has {
					switch inspectOpenAIDeltaSignal(raw) {
					case deltaSignalMalformedToolCalls:
						return commitLineMalformedToolCalls
					case deltaSignalWorthy:
						status = commitLineWorthy
					}
				}
				if raw, has := obj["finish_reason"]; has && isNonEmptyJSONString(raw) {
					status = commitLineWorthy
				}
			}
		}
	}
	if status == commitLineWorthy {
		return status
	}
	if raw, ok := parsed["usage"]; ok {
		if isValidUsageObject(raw) {
			return commitLineWorthy
		}
	}
	return commitLineNoSignal
}

// isNonEmptyJSONObject reports whether raw decodes to a JSON object
// (map) with at least one key. Retained for general-purpose checks;
// the commit predicate uses hasOpenAIDeltaSignal instead since
// post-PR-167 security review showed `{"":0}` would otherwise pass.
func isNonEmptyJSONObject(raw json.RawMessage) bool {
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		return false
	}
	return len(obj) > 0
}

type deltaSignalStatus int

const (
	deltaSignalNoSignal deltaSignalStatus = iota
	deltaSignalWorthy
	deltaSignalMalformedToolCalls
)

// hasOpenAIDeltaSignal reports whether raw decodes to a JSON object
// carrying at least one KNOWN OpenAI delta/message field with a value
// that signals real provider work. The fresh security-review lane on
// PR #167 caught that `isNonEmptyJSONObject` accepted `{"":0}` /
// `{"x":"y"}` — a 37-byte payload that gamed the commit threshold
// while delivering nothing. This allowlist closes that gap.
//
// Accepted shapes:
//   - content: non-empty string (the streaming token delta)
//   - role: non-empty string (the role-assignment first chunk)
//   - refusal: non-empty string (safety-refusal stream)
//   - tool_calls: non-empty array whose entries satisfy the SPEC-018
//     §8.4 minimal-shape validator (function/tool calling)
//   - function_call: non-empty object (legacy function calling)
//   - reasoning / reasoning_content: non-empty string (reasoning trace)
func hasOpenAIDeltaSignal(raw json.RawMessage) bool {
	return inspectOpenAIDeltaSignal(raw) == deltaSignalWorthy
}

func inspectOpenAIDeltaSignal(raw json.RawMessage) deltaSignalStatus {
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		return deltaSignalNoSignal
	}
	if raw, has := obj["tool_calls"]; has {
		var arr []json.RawMessage
		if err := json.Unmarshal(raw, &arr); err != nil || len(arr) == 0 {
			return deltaSignalMalformedToolCalls
		}
		for _, call := range arr {
			if !isCommitWorthyToolCallDelta(call) {
				return deltaSignalMalformedToolCalls
			}
		}
		return deltaSignalWorthy
	}
	if raw, has := obj["content"]; has && isNonEmptyJSONString(raw) {
		return deltaSignalWorthy
	}
	if raw, has := obj["role"]; has && isNonEmptyJSONString(raw) {
		return deltaSignalWorthy
	}
	if raw, has := obj["refusal"]; has && isNonEmptyJSONString(raw) {
		return deltaSignalWorthy
	}
	if raw, has := obj["reasoning"]; has && isNonEmptyJSONString(raw) {
		return deltaSignalWorthy
	}
	// SPEC-018 §3.12: the provider streams split reasoning as
	// reasoning_content before the answer.
	if raw, has := obj["reasoning_content"]; has && isNonEmptyJSONString(raw) {
		return deltaSignalWorthy
	}
	if raw, has := obj["function_call"]; has && isNonEmptyJSONObject(raw) {
		return deltaSignalWorthy
	}
	return deltaSignalNoSignal
}

// isCommitWorthyToolCallDelta validates the minimum OpenAI tool-call
// delta shape before the stream can cross the commit threshold.
// Commit-worthy gates billing settlement; rejection must NOT settle
// provider-positive usage.
func isCommitWorthyToolCallDelta(raw json.RawMessage) bool {
	var call struct {
		Index    *int            `json:"index"`
		ID       string          `json:"id"`
		Type     string          `json:"type"`
		Function json.RawMessage `json:"function"`
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	// Unknown fields remain allowed for SPEC-018 §10c forward compatibility.
	if err := dec.Decode(&call); err != nil {
		return false
	}
	if call.Index == nil || *call.Index < 0 || call.ID == "" || call.Type != "function" || len(call.Function) == 0 || bytes.Equal(call.Function, []byte("null")) {
		return false
	}
	var fn struct {
		Name      string  `json:"name"`
		Arguments *string `json:"arguments"`
	}
	dec = json.NewDecoder(bytes.NewReader(call.Function))
	// Unknown fields remain allowed for SPEC-018 §10c forward compatibility.
	if err := dec.Decode(&fn); err != nil {
		return false
	}
	if fn.Name == "" || fn.Arguments == nil {
		return false
	}
	if len([]byte(*fn.Arguments)) > maxToolCallArgumentsBytes {
		return false
	}
	return true
}

func validToolCallArgumentsObject(arguments string) bool {
	if len(arguments) > maxToolCallArgumentsBytes {
		return false
	}
	dec := json.NewDecoder(strings.NewReader(arguments))
	if !jsonArgumentsDepthWithinLimit(dec, maxToolCallArgumentsDepth) {
		return false
	}
	var obj map[string]json.RawMessage
	dec = json.NewDecoder(strings.NewReader(arguments))
	if err := dec.Decode(&obj); err != nil {
		return false
	}
	var extra json.RawMessage
	if err := dec.Decode(&extra); err != io.EOF {
		return false
	}
	return obj != nil
}

type streamToolCallFinalValidator struct {
	opened       map[int]struct{}
	arguments    map[int]string
	totalBytes   int
	toolOpened   bool
	finishedTool bool
	done         bool
}

func newStreamToolCallFinalValidator() *streamToolCallFinalValidator {
	return &streamToolCallFinalValidator{
		opened:    map[int]struct{}{},
		arguments: map[int]string{},
	}
}

func (v *streamToolCallFinalValidator) observeLine(line []byte) error {
	trimmed := bytes.TrimRight(line, "\r\n")
	trimmed = bytes.TrimPrefix(trimmed, []byte{0xEF, 0xBB, 0xBF})
	if !bytes.HasPrefix(trimmed, []byte("data:")) {
		return nil
	}
	content := bytes.TrimSpace(trimmed[len("data:"):])
	if len(content) == 0 {
		return nil
	}
	if bytes.Equal(content, []byte("[DONE]")) {
		v.done = true
		return nil
	}
	var event struct {
		Choices []struct {
			Delta struct {
				Content   *string           `json:"content"`
				ToolCalls []json.RawMessage `json:"tool_calls"`
			} `json:"delta"`
			FinishReason *string `json:"finish_reason"`
		} `json:"choices"`
	}
	if err := json.Unmarshal(content, &event); err != nil {
		return nil
	}
	for _, choice := range event.Choices {
		if choice.FinishReason != nil && *choice.FinishReason == "tool_calls" {
			v.finishedTool = true
		}
		if v.toolOpened && choice.Delta.Content != nil && *choice.Delta.Content != "" {
			return errors.New("tool-call stream fell back to content")
		}
		for _, rawCall := range choice.Delta.ToolCalls {
			if err := v.observeToolCall(rawCall); err != nil {
				return err
			}
		}
	}
	return nil
}

func (v *streamToolCallFinalValidator) argsComplete() bool {
	if !v.toolOpened || len(v.opened) == 0 {
		return false
	}
	for index := range v.opened {
		if !validToolCallArgumentsObject(v.arguments[index]) {
			return false
		}
	}
	return true
}

func ignorablePostToolContent(s string) bool {
	t := strings.TrimSpace(s)
	if t == "" {
		return true
	}
	t = strings.ReplaceAll(t, "</tool_call>", "")
	t = strings.ReplaceAll(t, "<tool_call>", "")
	t = strings.ReplaceAll(t, "</function>", "")
	for {
		start := strings.Index(t, "<function=")
		if start < 0 {
			break
		}
		rest := t[start:]
		end := strings.Index(rest, ">")
		if end < 0 {
			return strings.TrimSpace(t[:start]) == ""
		}
		t = t[:start] + rest[end+1:]
	}
	return strings.TrimSpace(t) == ""
}

func (v *streamToolCallFinalValidator) rewriteAndObserve(block string) (string, error) {
	var out strings.Builder
	for _, line := range bytes.SplitAfter([]byte(block), []byte("\n")) {
		if len(line) == 0 {
			continue
		}
		rewritten, err := v.rewriteLine(line)
		if err != nil {
			return "", err
		}
		if err := v.observeLine(rewritten); err != nil {
			return "", err
		}
		out.Write(rewritten)
	}
	return out.String(), nil
}

func (v *streamToolCallFinalValidator) rewriteLine(line []byte) ([]byte, error) {
	trimmed := bytes.TrimRight(line, "\r\n")
	newline := line[len(trimmed):]
	payload := bytes.TrimPrefix(trimmed, []byte{0xEF, 0xBB, 0xBF})
	if !bytes.HasPrefix(payload, []byte("data:")) {
		return line, nil
	}
	content := bytes.TrimSpace(payload[len("data:"):])
	if len(content) == 0 || bytes.Equal(content, []byte("[DONE]")) {
		return line, nil
	}
	var event map[string]any
	if err := json.Unmarshal(content, &event); err != nil {
		return line, nil
	}
	choices, _ := event["choices"].([]any)
	if len(choices) == 0 {
		return line, nil
	}
	changed := false
	for _, rawChoice := range choices {
		choice, ok := rawChoice.(map[string]any)
		if !ok {
			continue
		}
		delta, _ := choice["delta"].(map[string]any)
		if delta == nil {
			continue
		}
		rawContent, hasContent := delta["content"]
		if !hasContent {
			continue
		}
		text, ok := rawContent.(string)
		if !ok || text == "" {
			continue
		}
		if !v.toolOpened {
			continue
		}
		if ignorablePostToolContent(text) || v.argsComplete() {
			delete(delta, "content")
			changed = true
			continue
		}
		return nil, errors.New("tool-call stream fell back to content")
	}
	if !changed {
		return line, nil
	}
	encoded, err := json.Marshal(event)
	if err != nil {
		return nil, err
	}
	headEnd := bytes.Index(trimmed, content)
	if headEnd < 0 {
		return line, nil
	}
	out := append(append([]byte{}, trimmed[:headEnd]...), encoded...)
	return append(out, newline...), nil
}

func (v *streamToolCallFinalValidator) observeToolCall(raw json.RawMessage) error {
	var call struct {
		Index    *int            `json:"index"`
		ID       string          `json:"id"`
		Type     string          `json:"type"`
		Function json.RawMessage `json:"function"`
	}
	if err := json.Unmarshal(raw, &call); err != nil {
		return errors.New("malformed tool_calls delta")
	}
	if call.Index == nil || *call.Index < 0 || len(call.Function) == 0 || bytes.Equal(call.Function, []byte("null")) {
		return errors.New("malformed tool_calls delta")
	}
	var fn struct {
		Name      string  `json:"name"`
		Arguments *string `json:"arguments"`
	}
	if err := json.Unmarshal(call.Function, &fn); err != nil {
		return errors.New("malformed tool_calls function delta")
	}
	index := *call.Index
	if _, ok := v.opened[index]; !ok {
		if call.ID == "" || call.Type != "function" || fn.Name == "" || fn.Arguments == nil {
			return errors.New("malformed tool-call opening delta")
		}
		v.opened[index] = struct{}{}
		v.toolOpened = true
	}
	if fn.Arguments == nil {
		return nil
	}
	next := coalesceToolArguments(v.arguments[index], *fn.Arguments)
	nextBytes := len([]byte(next))
	prevBytes := len([]byte(v.arguments[index]))
	if nextBytes > maxToolCallArgumentsBytes {
		return errors.New("byte_cap_exceeded")
	}
	if v.totalBytes-prevBytes+nextBytes > maxToolCallArgumentsResponseBytes {
		return errors.New("response_byte_cap_exceeded")
	}
	v.arguments[index] = next
	v.totalBytes = v.totalBytes - prevBytes + nextBytes
	return nil
}

func (v *streamToolCallFinalValidator) finalCloseOK() bool {
	if !v.toolOpened {
		return true
	}
	if !v.finishedTool || !v.done {
		return false
	}
	for index := range v.opened {
		arguments, ok := v.arguments[index]
		if !ok || !validToolCallArgumentsObject(arguments) {
			return false
		}
	}
	return true
}

func jsonArgumentsDepthWithinLimit(dec *json.Decoder, maxDepth int) bool {
	depth := 0
	sawToken := false
	for {
		tok, err := dec.Token()
		if err == io.EOF {
			return sawToken && depth == 0
		}
		if err != nil {
			return false
		}
		sawToken = true
		if delim, ok := tok.(json.Delim); ok {
			switch delim {
			case '{', '[':
				depth++
				if depth > maxDepth {
					return false
				}
			case '}', ']':
				depth--
				if depth < 0 {
					return false
				}
			}
		}
	}
}

// isNonEmptyJSONString reports whether raw decodes to a JSON string
// of length >= 1. Used by isCommitWorthyDataLine to require
// finish_reason to be a real string ("stop", "length", etc.) — null
// / numeric / empty-string finish_reason rejects.
func isNonEmptyJSONString(raw json.RawMessage) bool {
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return false
	}
	return len(s) > 0
}

// isValidUsageObject reports whether raw decodes to an OpenAI usage
// object with non-negative integer completion_tokens AND at least one
// other non-negative integer token field, all within
// maxRequestLogUsageTokens. Floats, negatives, overflow, and
// non-numeric token counts reject.
func isValidUsageObject(raw json.RawMessage) bool {
	var usage struct {
		PromptTokens     *json.Number `json:"prompt_tokens"`
		CompletionTokens *json.Number `json:"completion_tokens"`
		TotalTokens      *json.Number `json:"total_tokens"`
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(&usage); err != nil {
		return false
	}
	completion, ok := validatedTokenCount(usage.CompletionTokens)
	if !ok {
		return false
	}
	if _, ok := validatedTokenCount(usage.PromptTokens); ok {
		_ = completion
		return true
	}
	if _, ok := validatedTokenCount(usage.TotalTokens); ok {
		return true
	}
	return false
}

// validatedTokenCount checks that n is a non-negative integer in the
// range [0, maxRequestLogUsageTokens]. Returns (value, true) on
// success, (0, false) on failure or nil input.
func validatedTokenCount(n *json.Number) (int64, bool) {
	if n == nil {
		return 0, false
	}
	v, err := n.Int64()
	if err != nil {
		return 0, false
	}
	if v < 0 || v > maxRequestLogUsageTokens {
		return 0, false
	}
	return v, true
}

// maxPreCommitStreamingBytes caps how much pre-commit body forwardStreaming
// will buffer before declaring the provider malformed/adversarial. 16 KiB
// covers any reasonable first SSE event from current OpenAI-compatible
// providers (typical first chunk is < 1 KiB).
const maxPreCommitStreamingBytes = 16 * 1024

// isSSEBlankLine reports whether the given bufio.Reader.ReadBytes('\n')
// result is the blank-line event terminator used by SSE — either "\n"
// or "\r\n".
func isSSEBlankLine(line []byte) bool {
	if len(line) == 1 && line[0] == '\n' {
		return true
	}
	if len(line) == 2 && line[0] == '\r' && line[1] == '\n' {
		return true
	}
	return false
}

// isStreamingTimeoutErr reports whether a body-read error or context state
// should be classified as a provider timeout. Covers three timeout sources
// the forwardStreaming pre-commit path can hit:
//  1. attemptCtx deadline (the per-attempt timeout in forwardStreaming).
//  2. providerhttp.Client.Timeout, which surfaces as a wrapped
//     net.OpError carrying *url.Error / os.ErrDeadlineExceeded — these
//     do not match errors.Is(ctx.Err(), context.DeadlineExceeded) yet.
//  3. Direct context.DeadlineExceeded wrapped in the read error itself.
func isStreamingTimeoutErr(err error, attemptCtx context.Context) bool {
	if errors.Is(attemptCtx.Err(), context.DeadlineExceeded) {
		return true
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return true
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return true
	}
	return false
}

func statusForForwardResult(result wsForwardResult) int {
	switch result {
	case wsForwardTimedOut:
		return http.StatusGatewayTimeout
	case wsForwardQueueFull, wsForwardUnavailable, wsForwardEntryNotLoaded:
		return http.StatusServiceUnavailable
	case wsForwardContextExceeded, wsForwardRequestTooLarge:
		return http.StatusRequestEntityTooLarge
	default:
		return http.StatusBadGateway
	}
}

func writeStreamForwardError(w http.ResponseWriter, result wsForwardResult, contextDetail ...string) {
	switch result {
	case wsForwardTimedOut:
		writeError(w, http.StatusGatewayTimeout, "provider_timeout", "Selected provider timed out; buyer should retry")
	case wsForwardQueueFull, wsForwardUnavailable, wsForwardEntryNotLoaded:
		writeError(w, http.StatusServiceUnavailable, "no_provider_available", "Selected provider is not reachable")
	case wsForwardProviderDisconnected:
		writeError(w, http.StatusBadGateway, "provider_disconnected", "Selected provider disconnected; buyer should retry")
	case wsForwardContextExceeded:
		detail := ""
		if len(contextDetail) > 0 {
			detail = contextDetail[0]
		}
		writeError(w, http.StatusRequestEntityTooLarge, "context_exceeds_capacity", contextOverflowMessage(detail))
	case wsForwardRequestTooLarge:
		writeError(w, http.StatusRequestEntityTooLarge, "request_too_large", providerFrameTooLargeMessage)
	case wsForwardCancelled, wsForwardProviderDisconnectedCommitted:
		return
	default:
		writeError(w, http.StatusBadGateway, "provider_error", "Selected provider failed; buyer should retry")
	}
}

func validateChatRequest(body []byte) (chatRequest, int, string, string) {
	req, status, code, msg, _ := validateChatRequestDetailed(body)
	return req, status, code, msg
}

func validateChatRequestDetailed(body []byte) (chatRequest, int, string, string, string) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(body, &raw); err != nil {
		return chatRequest{}, http.StatusBadRequest, "invalid_json", "Invalid JSON in request body", ""
	}
	modelCount, nonCanonicalModel, err := countTopLevelField(body, "model")
	if err != nil {
		return chatRequest{}, http.StatusBadRequest, "invalid_json", "Invalid JSON in request body", ""
	}
	if nonCanonicalModel || modelCount > 1 {
		return chatRequest{}, http.StatusBadRequest, "invalid_request", "Duplicate model field", ""
	}
	var req chatRequest
	req.raw = append(req.raw, body...)
	modelRaw, ok := raw["model"]
	if !ok {
		return req, http.StatusBadRequest, "invalid_request", "Missing required field: model", ""
	}
	if err := json.Unmarshal(modelRaw, &req.Model); err != nil || req.Model == "" {
		return req, http.StatusBadRequest, "invalid_request", "Invalid model", ""
	}
	messagesRaw, ok := raw["messages"]
	if !ok {
		return req, http.StatusBadRequest, "invalid_request", "Missing required field: messages", ""
	}
	if err := json.Unmarshal(messagesRaw, &req.Messages); err != nil || len(req.Messages) == 0 {
		return req, http.StatusBadRequest, "invalid_request", "Invalid messages", ""
	}
	var rawMessages []map[string]json.RawMessage
	if err := json.Unmarshal(messagesRaw, &rawMessages); err != nil || len(rawMessages) != len(req.Messages) {
		return req, http.StatusBadRequest, "invalid_request", "Invalid messages", ""
	}
	if v, ok := raw["stream"]; ok {
		if err := json.Unmarshal(v, &req.Stream); err != nil {
			return req, http.StatusBadRequest, "invalid_request", "Invalid stream", ""
		}
	}
	policy, selectionErr := validateToolSelection(body, raw)
	if selectionErr != nil {
		return req, http.StatusBadRequest, selectionErr.code, selectionErr.message, "tool_choice"
	}
	// Tool-selection duplicates keep their established precise error above;
	// all other duplicate members are rejected before any content projection.
	if duplicateJSONMember(body) {
		return req, http.StatusBadRequest, "invalid_request", "Duplicate JSON fields are not supported", ""
	}
	req.toolSelection = policy
	if status, code, msg, param := validateOptionalFields(raw, req.Stream); status != 0 {
		return req, status, code, msg, param
	}
	if v, ok := raw["response_format"]; ok {
		legacy, status, code, msg := validateResponseFormatSchema(v, req.Stream)
		if status != 0 {
			return req, status, code, msg, ""
		}
		req.nonStrictSchemaLegacyRejection = legacy
		var rf struct {
			Type string `json:"type"`
		}
		_ = json.Unmarshal(v, &rf)
		req.structuredOutput = rf.Type == "json_object" || rf.Type == "json_schema"
	}
	if v, ok := raw["max_tokens"]; ok && !bytes.Equal(bytes.TrimSpace(v), []byte("null")) {
		_ = json.Unmarshal(v, &req.maxTokens)
	} else if v, ok := raw["max_completion_tokens"]; ok {
		_ = json.Unmarshal(v, &req.maxTokens)
	}
	// Validate media before text-array projection. A media request binds its
	// original ordered content to provider inference and receipt hashing.
	if hasVision, status, code, msg := validateVisionContent(req.Messages); status != 0 {
		return req, status, code, msg, "messages"
	} else {
		req.hasVision = hasVision
	}
	if req.hasVision && chatRequestDeclaresTools(req.raw) {
		return req, http.StatusBadRequest, "unsupported_media", "Image input does not support tool execution", "tools"
	}
	if normalized, status, code, msg := validateMessages(req.Messages, rawMessages, req.hasVision); status != 0 {
		return req, status, code, msg, ""
	} else if normalized {
		normalizedMessages, err := json.Marshal(rawMessages)
		if err != nil {
			return req, http.StatusBadRequest, "invalid_request", "Invalid messages", ""
		}
		raw["messages"] = normalizedMessages
		normalizedBody, err := json.Marshal(raw)
		if err != nil {
			return req, http.StatusBadRequest, "invalid_request", "Invalid request", ""
		}
		req.raw = normalizedBody
	}
	if status, code, msg := validateTools(raw, req.Messages); status != 0 {
		return req, status, code, msg, ""
	}
	return req, 0, "", "", ""
}

func countTopLevelField(body []byte, field string) (int, bool, error) {
	dec := json.NewDecoder(bytes.NewReader(body))
	token, err := dec.Token()
	if err != nil {
		return 0, false, err
	}
	if delim, ok := token.(json.Delim); !ok || delim != '{' {
		return 0, false, errors.New("request body is not a JSON object")
	}
	count := 0
	nonCanonical := false
	for dec.More() {
		keyToken, err := dec.Token()
		if err != nil {
			return 0, false, err
		}
		key, ok := keyToken.(string)
		if !ok {
			return 0, false, errors.New("request body contains a non-string object key")
		}
		var value json.RawMessage
		if err := dec.Decode(&value); err != nil {
			return 0, false, err
		}
		if key == field {
			count++
		} else if strings.EqualFold(key, field) {
			nonCanonical = true
		}
	}
	if _, err := dec.Token(); err != nil {
		return 0, false, err
	}
	return count, nonCanonical, nil
}

// Provider CLIs 1.8.238 through 1.8.240 embed mlx-swift-lm 3.32.3 but still
// hand a keyed serial request's KVCacheSimple to a TokenIterator whose
// parameters carry maxKVSize, which that library rejects with
// incompatibleCapacity before prefill (#1998). Any request carrying a
// conversation_key (sticky or SPEC-006-R012 auto-prefix) failed on them.
const (
	conversationKeyUnsafeFirstBinary = "1.8.238"
	conversationKeyUnsafeLastBinary  = "1.8.240"
)

// hasForwardableConversationKey reports whether forwardWS would forward a
// sticky or cache-only conversation_key for these headers.
func hasForwardableConversationKey(h http.Header) bool {
	return strings.HasPrefix(strings.TrimSpace(h.Get("X-MacProvider-Internal-Conv")), "conv:") ||
		strings.HasPrefix(strings.TrimSpace(h.Get("X-MacProvider-Internal-Conv-Cache")), "conv:")
}

// providerAcceptsConversationKey reports whether a provider binary can serve
// a request that carries a conversation_key. Unparseable versions keep the
// previous behavior (forward).
func providerAcceptsConversationKey(binaryVersion string) bool {
	afterFirst, ok := versionfloor.Compare(binaryVersion, conversationKeyUnsafeFirstBinary)
	if !ok {
		return true
	}
	beforeLast, _ := versionfloor.Compare(binaryVersion, conversationKeyUnsafeLastBinary)
	return afterFirst < 0 || beforeLast > 0
}

// The first provider CLI that implements SPEC-019 v0.3.0 §1a non-strict
// json_schema. Older CLIs reject the same body before inference.
const nonStrictJSONSchemaFirstBinary = "1.8.242"

// providerAcceptsNonStrictJSONSchema reports whether a provider binary can
// serve a SPEC-019 §1a non-strict json_schema request. Unparseable versions
// cannot.
func providerAcceptsNonStrictJSONSchema(binaryVersion string) bool {
	cmp, ok := versionfloor.Compare(binaryVersion, nonStrictJSONSchemaFirstBinary)
	return ok && cmp >= 0
}

// filterNonStrictJSONSchemaCandidates drops providers that cannot serve the
// request's non-strict json_schema. rejected is true when a provider serving
// the requested model was dropped and no capable one serves it. Any other
// request is returned unchanged.
func (s *Server) filterNonStrictJSONSchemaCandidates(req chatRequest, providers []pool.Provider, class *config.ModelClassConfig) (out []pool.Provider, rejected bool) {
	if req.nonStrictSchemaLegacyRejection == nil {
		return providers, false
	}
	out = make([]pool.Provider, 0, len(providers))
	droppedServes, capableServes := false, false
	for _, provider := range providers {
		serves := s.providerMatchesRequest(provider, req.Model, class)
		if providerAcceptsNonStrictJSONSchema(provider.BinaryVersion) {
			out = append(out, provider)
			capableServes = capableServes || serves
			continue
		}
		droppedServes = droppedServes || serves
	}
	return out, droppedServes && !capableServes
}

// nonStrictJSONSchemaRouteError is the pre-v0.3.0 400 for a non-strict
// json_schema request that no capable provider can serve.
func nonStrictJSONSchemaRouteError(req chatRequest) *routeError {
	legacy := req.nonStrictSchemaLegacyRejection
	return &routeError{status: legacy.status, code: legacy.code, message: legacy.message}
}

// dispatchBodyForProvider delegates to routing.RewriteModel. The
// pre-PR JSON-surgical model-field rewrite moved into the routing
// package as part of issue #266 T2; this wrapper preserves the
// chatRequest-typed call sites in forward*Sequence without leaking
// the buyer-internal chatRequest type past the package boundary.
func dispatchBodyForProvider(req chatRequest, provider pool.Provider) ([]byte, error) {
	body, err := routing.RewriteModel(req.raw, req.Model, provider.ModelID)
	if err != nil {
		return nil, err
	}
	if !providerSupportsToolSelection(provider, req.toolSelection) {
		return nil, errors.New("unsupported_tool_choice")
	}
	return body, nil
}

func (s *Server) dispatchBodyForProviderChecked(req chatRequest, provider pool.Provider) ([]byte, error) {
	if !req.hasVision {
		return dispatchBodyForProvider(req, provider)
	}
	live, ok := s.pool.ResolveEntry(provider.ProviderID, provider.AssignedID, provider.ServedModelID)
	if !ok {
		return nil, errors.New("provider_session_ended")
	}
	if req.hasVision && (!sameVisionProviderIdentity(provider, live) || !s.providerSupportsVision(live)) {
		return nil, errVisionCapacityUnavailable
	}
	return dispatchBodyForProvider(req, live)
}

func chatRequestDeclaresTools(raw json.RawMessage) bool {
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		return false
	}
	v, ok := obj["tools"]
	if !ok || len(bytes.TrimSpace(v)) == 0 || bytes.Equal(bytes.TrimSpace(v), []byte("null")) {
		return false
	}
	var tools []json.RawMessage
	if err := json.Unmarshal(v, &tools); err != nil {
		return false
	}
	return len(tools) > 0
}

func rewriteJSONBoolField(rawBody []byte, field string, value bool) ([]byte, error) {
	replacement, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	return rewriteJSONRawField(rawBody, field, replacement)
}

func rewriteJSONRawField(rawBody []byte, field string, replacement []byte) ([]byte, error) {
	dec := json.NewDecoder(bytes.NewReader(rawBody))
	token, err := dec.Token()
	if err != nil {
		return nil, err
	}
	if delim, ok := token.(json.Delim); !ok || delim != '{' {
		return nil, errors.New("chat request body is not a JSON object")
	}
	var start, end int
	found := false
	for dec.More() {
		keyToken, err := dec.Token()
		if err != nil {
			return nil, err
		}
		key, ok := keyToken.(string)
		if !ok {
			return nil, errors.New("chat request body contains a non-string object key")
		}
		keyEnd := int(dec.InputOffset())
		valueStart, err := jsonValueStartForRewrite(rawBody, keyEnd)
		if err != nil {
			return nil, err
		}
		var raw json.RawMessage
		if err := dec.Decode(&raw); err != nil {
			return nil, err
		}
		if key == field {
			if found {
				return nil, errors.New("chat request body contains duplicate " + field + " fields")
			}
			found = true
			start = valueStart
			end = int(dec.InputOffset())
		} else if strings.EqualFold(key, field) {
			return nil, errors.New("chat request body contains non-canonical " + field + " field")
		}
	}
	if _, err := dec.Token(); err != nil {
		return nil, err
	}
	if !found {
		return nil, errors.New("chat request body missing " + field + " field")
	}
	out := make([]byte, 0, len(rawBody)-(end-start)+len(replacement))
	out = append(out, rawBody[:start]...)
	out = append(out, replacement...)
	out = append(out, rawBody[end:]...)
	return out, nil
}

func jsonValueStartForRewrite(raw []byte, keyEnd int) (int, error) {
	i := keyEnd
	for i < len(raw) && (raw[i] == ' ' || raw[i] == '\n' || raw[i] == '\r' || raw[i] == '\t') {
		i++
	}
	if i >= len(raw) || raw[i] != ':' {
		return 0, errors.New("chat request body object key missing colon")
	}
	i++
	for i < len(raw) && (raw[i] == ' ' || raw[i] == '\n' || raw[i] == '\r' || raw[i] == '\t') {
		i++
	}
	if i >= len(raw) {
		return 0, errors.New("chat request body object key missing value")
	}
	return i, nil
}

func validateOptionalFields(raw map[string]json.RawMessage, stream bool) (int, string, string, string) {
	if v, ok := raw["max_tokens"]; ok {
		var n int
		if err := json.Unmarshal(v, &n); err != nil || n <= 0 {
			return http.StatusBadRequest, "invalid_request", "max_tokens must be > 0", ""
		}
	}
	for _, field := range []string{"temperature", "top_p", "presence_penalty", "frequency_penalty"} {
		if v, ok := raw[field]; ok {
			var f float64
			if err := json.Unmarshal(v, &f); err != nil {
				return http.StatusBadRequest, "invalid_request", "Invalid " + field, ""
			}
			if field == "temperature" && (f < 0 || f > 2) {
				return http.StatusBadRequest, "invalid_request", "temperature out of range", ""
			}
			if field == "top_p" && (f < 0 || f > 1) {
				return http.StatusBadRequest, "invalid_request", "top_p out of range", ""
			}
			if (field == "presence_penalty" || field == "frequency_penalty") && (f < -2 || f > 2) {
				return http.StatusBadRequest, "invalid_request", field + " out of range", ""
			}
			if (field == "presence_penalty" || field == "frequency_penalty") && f != 0 {
				return http.StatusBadRequest,
					"unsupported_sampling_penalty",
					field + " is not supported by the native MLX provider runtime; omit it or set it to 0",
					field
			}
		}
	}
	if v, ok := raw["n"]; ok {
		var n int
		if err := json.Unmarshal(v, &n); err != nil || n != 1 {
			return http.StatusBadRequest, "invalid_request", "n must be 1", ""
		}
	}
	return 0, "", "", ""
}

// validateResponseFormatSchema returns the request-validation verdict and, for
// a body that runs in SPEC-019 §1a non-strict mode, the 400 that the pre-v0.3.0
// coordinator returned for it (nil in strict mode).
func validateResponseFormatSchema(raw json.RawMessage, stream bool) (*schemaValidationError, int, string, string) {
	var rf struct {
		Type       string          `json:"type"`
		JSONSchema json.RawMessage `json:"json_schema"`
	}
	if err := json.Unmarshal(raw, &rf); err != nil {
		return nil, http.StatusBadRequest, "invalid_request", "Invalid response_format"
	}
	switch rf.Type {
	case "", "text":
		return nil, 0, "", ""
	case "json_object":
		return nil, 0, "", ""
	case "json_schema":
	default:
		return nil, http.StatusBadRequest, "invalid_request", "Invalid response_format"
	}
	var spec map[string]json.RawMessage
	if len(rf.JSONSchema) == 0 || json.Unmarshal(rf.JSONSchema, &spec) != nil {
		return nil, http.StatusBadRequest, "json_schema_missing_schema", "response_format.json_schema must be an object"
	}
	var name string
	if rawName, ok := spec["name"]; !ok || json.Unmarshal(rawName, &name) != nil {
		return nil, http.StatusBadRequest, "json_schema_missing_name", "response_format.json_schema.name is required"
	}
	if !validJSONSchemaName(name) {
		return nil, http.StatusBadRequest, "json_schema_invalid_name", "response_format.json_schema.name must match ^[A-Za-z0-9_-]{1,64}$"
	}
	// SPEC-019 v0.3.0 §1a: strict is tri-state. Explicit true enforces the
	// strict subset; explicit false is non-strict; absent is strict when the
	// schema fits the subset and non-strict otherwise.
	strictMode := 0 // 0 absent, 1 true, -1 false
	// An explicit null is absent, matching the provider parser.
	if rawStrict, ok := spec["strict"]; ok && !bytes.Equal(bytes.TrimSpace(rawStrict), []byte("null")) {
		var strict bool
		if err := json.Unmarshal(rawStrict, &strict); err != nil {
			return nil, http.StatusBadRequest, "invalid_request", "response_format.json_schema.strict must be boolean"
		}
		strictMode = -1
		if strict {
			strictMode = 1
		}
	}
	rawSchema, ok := spec["schema"]
	if !ok || len(bytes.TrimSpace(rawSchema)) == 0 || bytes.Equal(bytes.TrimSpace(rawSchema), []byte("null")) {
		return nil, http.StatusBadRequest, "json_schema_missing_schema", "response_format.json_schema.schema is required"
	}
	if len(rawSchema) > maxJSONSchemaBytes {
		return nil, http.StatusRequestEntityTooLarge, "json_schema_too_large", "response_format.json_schema.schema exceeds 16384 bytes"
	}
	legacy := &schemaValidationError{http.StatusBadRequest, "json_schema_non_strict_unsupported", "Non-strict structured output is unsupported in SPEC-019 v0.1.0"}
	if strictMode >= 0 {
		err := validateJSONSchemaRaw(rawSchema, "", 1)
		if err == nil {
			return nil, 0, "", ""
		}
		if strictMode == 1 {
			return nil, err.status, err.code, err.message
		}
		legacy = err
	}
	if err := validateNonStrictJSONSchemaRaw(rawSchema); err != nil {
		return nil, err.status, err.code, err.message
	}
	return legacy, 0, "", ""
}

// validateNonStrictJSONSchemaRaw is the SPEC-019 v0.3.0 §1a non-strict shape
// check: the schema is an object no deeper than 2*maxJSONSchemaDepth nested
// object/array values (each strict schema level is a schema object plus a
// properties object). Keywords are not restricted because non-strict output
// is never validated against the schema.
func validateNonStrictJSONSchemaRaw(raw json.RawMessage) *schemaValidationError {
	dec := json.NewDecoder(bytes.NewReader(raw))
	depth, maxDepth := 0, 0
	first := true
	for {
		tok, err := dec.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return &schemaValidationError{http.StatusBadRequest, "json_schema_missing_schema", "response_format.json_schema.schema must be a JSON object"}
		}
		delim, isDelim := tok.(json.Delim)
		if first {
			first = false
			if !isDelim || delim != '{' {
				return &schemaValidationError{http.StatusBadRequest, "json_schema_missing_schema", "response_format.json_schema.schema must be a JSON object"}
			}
		}
		if !isDelim {
			continue
		}
		switch delim {
		case '{', '[':
			depth++
			if depth > maxDepth {
				maxDepth = depth
			}
			if maxDepth > 2*maxJSONSchemaDepth {
				return &schemaValidationError{http.StatusBadRequest, "json_schema_too_deep", "response_format.json_schema.schema exceeds maximum depth"}
			}
		case '}', ']':
			depth--
		}
	}
	return nil
}

type schemaValidationError struct {
	status  int
	code    string
	message string
}

func validateJSONSchemaRaw(raw json.RawMessage, pointer string, depth int) *schemaValidationError {
	if depth > maxJSONSchemaDepth {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_too_deep", "response_format.json_schema.schema exceeds maximum depth"}
	}
	var node map[string]json.RawMessage
	if err := json.Unmarshal(raw, &node); err != nil {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "Schema node must be an object"}
	}
	allowed := map[string]bool{"type": true, "properties": true, "required": true, "items": true, "enum": true, "const": true, "additionalProperties": true, "title": true, "description": true, "minimum": true, "maximum": true, "multipleOf": true}
	for key := range node {
		if !allowed[key] && !(pointer == "" && key == "$schema") {
			return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "Unsupported JSON Schema keyword " + key}
		}
	}
	var typ string
	if rawType, ok := node["type"]; !ok || json.Unmarshal(rawType, &typ) != nil || !allowedJSONSchemaType(typ) {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "Schema node must declare an allowed type"}
	}
	if rawConst, ok := node["const"]; ok && !jsonSchemaScalarConforms(rawConst, typ) {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_invalid_const_or_enum_type", "const value does not conform to schema type"}
	}
	if rawEnum, ok := node["enum"]; ok {
		var values []json.RawMessage
		if err := json.Unmarshal(rawEnum, &values); err != nil {
			return &schemaValidationError{http.StatusBadRequest, "json_schema_invalid_const_or_enum_type", "enum must be an array"}
		}
		for _, value := range values {
			if !jsonSchemaScalarConforms(value, typ) {
				return &schemaValidationError{http.StatusBadRequest, "json_schema_invalid_const_or_enum_type", "enum value does not conform to schema type"}
			}
		}
	}
	if err := validateJSONSchemaNumericBounds(node, typ); err != nil {
		return err
	}
	switch typ {
	case "object":
		var addl bool
		if rawAddl, ok := node["additionalProperties"]; !ok || json.Unmarshal(rawAddl, &addl) != nil || addl {
			return &schemaValidationError{http.StatusBadRequest, "json_schema_strict_requires_additional_properties_false", "Strict object schemas require additionalProperties:false"}
		}
		if _, ok := node["items"]; ok {
			return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "items is only allowed on array schemas"}
		}
		properties := map[string]json.RawMessage{}
		if rawProps, ok := node["properties"]; ok {
			if err := json.Unmarshal(rawProps, &properties); err != nil {
				return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "properties must be an object"}
			}
		}
		requiredSet := map[string]bool{}
		if rawRequired, ok := node["required"]; ok {
			var required []string
			if err := json.Unmarshal(rawRequired, &required); err != nil {
				return &schemaValidationError{http.StatusBadRequest, "json_schema_strict_requires_all_properties_required", "required must be an array of strings"}
			}
			for _, key := range required {
				if _, ok := properties[key]; !ok || requiredSet[key] {
					return &schemaValidationError{http.StatusBadRequest, "json_schema_strict_requires_all_properties_required", "required entries must uniquely name properties"}
				}
				requiredSet[key] = true
			}
		}
		for key, child := range properties {
			if !requiredSet[key] {
				return &schemaValidationError{http.StatusBadRequest, "json_schema_strict_requires_all_properties_required", "Strict object schemas require every property to be listed in required"}
			}
			if err := validateJSONSchemaRaw(child, pointer+"/"+key, depth+1); err != nil {
				return err
			}
		}
	case "array":
		child, ok := node["items"]
		if !ok {
			return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "Array schemas require items schema"}
		}
		for _, keyword := range []string{"properties", "required", "additionalProperties"} {
			if _, ok := node[keyword]; ok {
				return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "Object-only schema keyword used on array schema"}
			}
		}
		if err := validateJSONSchemaRaw(child, pointer+"/items", depth+1); err != nil {
			return err
		}
	default:
		for _, keyword := range []string{"properties", "required", "items", "additionalProperties"} {
			if _, ok := node[keyword]; ok {
				return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", keyword + " is not allowed on scalar schemas"}
			}
		}
	}
	return nil
}

func validJSONSchemaName(name string) bool {
	if len(name) == 0 || len(name) > 64 {
		return false
	}
	for i := 0; i < len(name); i++ {
		b := name[i]
		if (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '_' || b == '-' {
			continue
		}
		return false
	}
	return true
}

func allowedJSONSchemaType(typ string) bool {
	switch typ {
	case "object", "array", "string", "number", "integer", "boolean", "null":
		return true
	default:
		return false
	}
}

func jsonSchemaScalarConforms(raw json.RawMessage, typ string) bool {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] == '{' || trimmed[0] == '[' {
		return false
	}
	var value any
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(&value); err != nil {
		return false
	}
	switch typ {
	case "string":
		_, ok := value.(string)
		return ok
	case "boolean":
		_, ok := value.(bool)
		return ok
	case "null":
		return value == nil
	case "number":
		_, ok := value.(json.Number)
		return ok
	case "integer":
		n, ok := value.(json.Number)
		if !ok {
			return false
		}
		_, err := strconv.ParseInt(n.String(), 10, 64)
		return err == nil && !strings.ContainsAny(n.String(), ".eE")
	case "object", "array":
		return false
	default:
		return false
	}
}

func validateJSONSchemaNumericBounds(node map[string]json.RawMessage, typ string) *schemaValidationError {
	// AC-V2-10a/10b (SPEC-019 v0.2.4): numeric-bound operands must be
	// finite and safely enforceable before provider inference.
	keywords := []string{"minimum", "maximum", "multipleOf"}
	var present []string
	for _, keyword := range keywords {
		if _, ok := node[keyword]; ok {
			present = append(present, keyword)
		}
	}
	if len(present) == 0 {
		return nil
	}
	if typ != "number" && typ != "integer" {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", present[0] + " is only allowed on number or integer schemas"}
	}
	minimum, hasMinimum, errKeyword := jsonSchemaNumberOperand(node, "minimum")
	if errKeyword != "" {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", errKeyword + " must be a JSON number"}
	}
	maximum, hasMaximum, errKeyword := jsonSchemaNumberOperand(node, "maximum")
	if errKeyword != "" {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", errKeyword + " must be a JSON number"}
	}
	multipleOf, hasMultipleOf, errKeyword := jsonSchemaNumberOperand(node, "multipleOf")
	if errKeyword != "" {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", errKeyword + " must be a JSON number"}
	}
	const leastNormalFloat64 = 2.2250738585072014e-308
	const minimumSupportedMultipleOf = 1e-300
	if hasMultipleOf && (multipleOf <= 0 || math.IsInf(multipleOf, 0) || math.IsNaN(multipleOf) || multipleOf <= minimumSupportedMultipleOf || multipleOf < leastNormalFloat64) {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "multipleOf must be a normal positive number"}
	}
	if hasMinimum && hasMaximum && minimum > maximum {
		return &schemaValidationError{http.StatusBadRequest, "json_schema_unsupported_keyword", "minimum must be less than or equal to maximum"}
	}
	return nil
}

func jsonSchemaNumberOperand(node map[string]json.RawMessage, keyword string) (float64, bool, string) {
	raw, ok := node[keyword]
	if !ok {
		return 0, false, ""
	}
	var value any
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(&value); err != nil {
		return 0, true, keyword
	}
	var extra json.RawMessage
	if err := dec.Decode(&extra); err != io.EOF {
		return 0, true, keyword
	}
	jsonNumber, ok := value.(json.Number)
	if !ok {
		return 0, true, keyword
	}
	number, err := jsonNumber.Float64()
	if err != nil || math.IsInf(number, 0) || math.IsNaN(number) {
		return 0, true, keyword
	}
	return number, true, ""
}

func validateMessages(messages []chatMessage, rawMessages []map[string]json.RawMessage, preserveContentArrays bool) (bool, int, string, string) {
	allIDs := map[string]int{}
	var parsedByMessage = make([][]requestToolCall, len(messages))
	totalToolCalls := 0
	totalArgumentBytes := 0
	duplicateAssistantID := false
	normalizedContent := false

	for i, m := range messages {
		switch m.Role {
		case "system", "user":
			normalized, changed, status, code, msg := normalizeSystemUserContent(m.Content, m.Role == "user")
			if status != 0 {
				return false, status, code, msg
			}
			if changed && !preserveContentArrays {
				messages[i].Content = normalized
				rawMessages[i]["content"] = normalized
				normalizedContent = true
			}
		case "assistant":
			hasContent := string(m.Content) != "" && string(m.Content) != "null"
			hasTools := len(m.ToolCalls) > 0 && string(m.ToolCalls) != "null"
			if hasContent && !rawString(m.Content) {
				return false, http.StatusBadRequest, "invalid_request", "Invalid assistant content"
			}
			if !hasContent && !hasTools {
				return false, http.StatusBadRequest, "invalid_request", "Assistant message requires content or tool_calls"
			}
			if hasTools {
				calls, status, code, msg := parseRequestToolCalls(m.ToolCalls, i)
				if status != 0 {
					return false, status, code, msg
				}
				totalToolCalls += len(calls)
				if totalToolCalls > maxAssistantToolCalls {
					return false, http.StatusBadRequest, "too_many_tool_calls", "assistant tool_calls may contain at most 128 entries"
				}
				for _, call := range calls {
					if !validRequestToolCallID(call.ID) {
						return false, http.StatusBadRequest, "invalid_tool_call_id", "Invalid tool_call id"
					}
					if _, exists := allIDs[call.ID]; exists {
						duplicateAssistantID = true
					} else {
						allIDs[call.ID] = i
					}
					totalArgumentBytes += len([]byte(call.Arguments))
					if totalArgumentBytes > maxToolCallArgumentsResponseBytes {
						return false, http.StatusRequestEntityTooLarge, "tool_call_arguments_aggregate_too_large", "assistant-history tool_call arguments exceed aggregate cap"
					}
				}
				parsedByMessage[i] = calls
			}
		case "tool":
			if m.ToolCallID == "" || !validRequestToolCallID(m.ToolCallID) {
				return false, http.StatusBadRequest, "invalid_tool_call_id", "Invalid tool_call_id"
			}
			if string(m.Content) == "null" || !rawString(m.Content) {
				return false, http.StatusBadRequest, "invalid_request", "Invalid tool message content"
			}
		default:
			return false, http.StatusBadRequest, "invalid_request", "Invalid message role"
		}
	}
	if duplicateAssistantID {
		return false, http.StatusBadRequest, "duplicate_tool_call_id", "Duplicate assistant tool_call id"
	}

	seenAssistantIDs := map[string]struct{}{}
	fulfilledToolIDs := map[string]struct{}{}
	totalToolResultBytes := 0
	for i, m := range messages {
		for _, call := range parsedByMessage[i] {
			seenAssistantIDs[call.ID] = struct{}{}
		}
		if m.Role != "tool" {
			continue
		}
		if _, ok := allIDs[m.ToolCallID]; !ok {
			return false, http.StatusBadRequest, "tool_call_id_not_found", "tool_call_id does not reference an earlier assistant tool_call"
		}
		if _, ok := seenAssistantIDs[m.ToolCallID]; !ok {
			return false, http.StatusBadRequest, "tool_call_result_out_of_order", "tool result appears before matching assistant tool_call"
		}
		if _, exists := fulfilledToolIDs[m.ToolCallID]; exists {
			return false, http.StatusBadRequest, "duplicate_tool_call_id", "Duplicate tool result for tool_call_id"
		}
		fulfilledToolIDs[m.ToolCallID] = struct{}{}
		var content string
		_ = json.Unmarshal(m.Content, &content)
		contentBytes := len([]byte(content))
		if contentBytes > maxToolResultBytes {
			return false, http.StatusRequestEntityTooLarge, "tool_result_too_large", "tool message content exceeds 256 KiB"
		}
		totalToolResultBytes += contentBytes
		if totalToolResultBytes > maxToolResultsAggregateBytes {
			return false, http.StatusRequestEntityTooLarge, "tool_results_aggregate_too_large", "tool message content exceeds aggregate cap"
		}
	}
	return normalizedContent, 0, "", ""
}

// unsupportedMultiTurnToolModel applies SPEC-018 §3.8 before dispatch: a
// multi-turn tool request (role:"tool" or non-empty assistant-history
// tool_calls[]) for a modelID with no family prompt profile MUST fail with
// HTTP 400 unsupported_modelID_for_multi_turn. The native provider already
// rejects it, but the WS relay collapses provider 4xx codes to error_internal,
// so buyers saw a 502 and the provider was marked degraded.
//
// Routing rewrites the buyer model to the provider's concrete id (catalog
// aliases via billing.ModelsEquivalent: "-free", OpenRouter slugs, case
// variants; SPEC-004 FR-SR-7 model-class aliases via class members), and the
// provider picks its family from that rewritten id. The gate therefore judges
// the family on the resolved ids:
//   - a concrete alias resolving to catalogued ids is rejected when none of
//     them has a profile;
//   - a model-class alias is rejected when no class member has a profile;
//     otherwise selection keeps only profiled members (multiTurnToolClass).
//
// It applies before dispatch only when the whole route can reach native
// providers exclusively: global routes (SPEC-042-R014 (b): global is
// native-only), an explicit native engine selection, and a Trusted Pool route
// with no active external runtime allowlist. Pool routes with an external
// allowlist are evaluated per candidate/attempt so unsupported native members
// are excluded while genuinely reachable external-runtime members remain
// selectable. Explicit non-native engine selections and models that resolve to
// no catalog id or class (BYOM) keep provider-side behavior.
func unsupportedMultiTurnToolModel(req chatRequest, catalogModelIDs func() []string, class *config.ModelClassConfig, poolRuntimeAllowlist []string) (int, string, string) {
	if !multiTurnToolGateApplies(req, poolRuntimeAllowlist) {
		return 0, "", ""
	}
	resolved := false
	if catalogModelIDs != nil {
		for _, id := range catalogModelIDs() {
			if !billing.ModelsEquivalent(req.Model, id) {
				continue
			}
			if spec018MultiTurnProfileModel(id) {
				return 0, "", ""
			}
			resolved = true
		}
	}
	if !resolved && (class == nil || len(modelClassMembers(multiTurnToolClass(class))) > 0) {
		return 0, "", ""
	}
	return http.StatusBadRequest, "unsupported_modelID_for_multi_turn", "Model does not support multi-turn tool history rendering"
}

func unsupportedMultiTurnNativeCandidate(req chatRequest, provider pool.Provider, catalogModelIDs func() []string, class *config.ModelClassConfig) bool {
	if !req.multiTurnToolHistory || providerEngineClass(provider) != engineClassNative {
		return false
	}
	if class != nil {
		for _, member := range modelClassMembers(class) {
			if modelIDEqual(provider.ModelID, member) {
				return !spec018MultiTurnProfileModel(member)
			}
		}
		return false
	}
	if catalogModelIDs == nil {
		return false
	}
	for _, id := range catalogModelIDs() {
		if !billing.ModelsEquivalent(req.Model, id) || !modelIDEqual(provider.ModelID, id) {
			continue
		}
		return !spec018MultiTurnProfileModel(id)
	}
	return false
}

func filterUnsupportedMultiTurnNativeCandidates(req chatRequest, providers []pool.Provider, catalogModelIDs func() []string, class *config.ModelClassConfig) ([]pool.Provider, int) {
	if !req.multiTurnToolHistory || len(providers) == 0 {
		return providers, 0
	}
	out := providers[:0]
	dropped := 0
	for _, provider := range providers {
		if unsupportedMultiTurnNativeCandidate(req, provider, catalogModelIDs, class) {
			dropped++
			continue
		}
		out = append(out, provider)
	}
	return out, dropped
}

func anyProviderModelCandidate(providers []pool.Provider, model string, class *config.ModelClassConfig) bool {
	if class == nil {
		for _, provider := range providers {
			if modelIDEqual(provider.ModelID, model) {
				return true
			}
		}
		return false
	}
	for _, provider := range providers {
		for _, member := range modelClassMembers(class) {
			if modelIDEqual(provider.ModelID, member) {
				return true
			}
		}
	}
	return false
}

// multiTurnToolGateApplies reports whether the request carries tool history
// and its route can only reach native providers. poolRuntimeAllowlist is the
// pool's effective runtime allowlist (nil on a global route).
func multiTurnToolGateApplies(req chatRequest, poolRuntimeAllowlist []string) bool {
	if !req.multiTurnToolHistory {
		return false
	}
	return nativeOnlyRoute(req, poolRuntimeAllowlist)
}

// multiTurnToolClass narrows a SPEC-004 model class to the members with a
// SPEC-018 §3.8 multi-turn profile. Models and Members are both set so the
// Models-then-Members fallback in modelClassMembers cannot widen it again.
func multiTurnToolClass(class *config.ModelClassConfig) *config.ModelClassConfig {
	if class == nil {
		return nil
	}
	eligible := []string{}
	for _, member := range modelClassMembers(class) {
		if spec018MultiTurnProfileModel(member) {
			eligible = append(eligible, member)
		}
	}
	return &config.ModelClassConfig{Objective: class.Objective, Models: eligible, Members: append([]string(nil), eligible...)}
}

// spec018MultiTurnProfileModel reports a model family whose chat template
// renders tool history natively (SPEC-018 §3.6/§3.8): every family with a
// tool grammar.
func spec018MultiTurnProfileModel(model string) bool {
	return toolGrammarFamily(model) != ""
}

// hasMultiTurnToolData runs after validateMessages, which already rejects an
// empty or malformed assistant tool_calls array as invalid_tools; only a
// non-empty array counts as tool history here.
func hasMultiTurnToolData(messages []chatMessage) bool {
	for _, m := range messages {
		if m.Role == "tool" {
			return true
		}
		if m.Role != "assistant" {
			continue
		}
		var calls []json.RawMessage
		if json.Unmarshal(m.ToolCalls, &calls) == nil && len(calls) > 0 {
			return true
		}
	}
	return false
}

func normalizeSystemUserContent(raw json.RawMessage, allowImages bool) (json.RawMessage, bool, int, string, string) {
	if rawStringNonEmpty(raw) {
		return raw, false, 0, "", ""
	}

	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, false, http.StatusBadRequest, "invalid_request", "content must be a non-empty string"
	}
	if trimmed[0] != '[' {
		return nil, false, http.StatusBadRequest, "unsupported_content_shape", "content must be a non-empty string or a text-only structured content array in v1"
	}

	var parts []chatContentPart
	if err := json.Unmarshal(raw, &parts); err != nil {
		return nil, false, http.StatusBadRequest, "unsupported_content_shape", "structured content arrays must contain text parts in v1"
	}
	if !validChatContentPartShapes(raw) {
		return nil, false, http.StatusBadRequest, "unsupported_content_shape", "structured content parts contain unsupported fields"
	}
	if len(parts) == 0 {
		return nil, false, http.StatusBadRequest, "invalid_request", "content must contain non-empty text"
	}

	var b strings.Builder
	hasImage := false
	for _, part := range parts {
		switch part.Type {
		case "text":
			var text string
			if err := json.Unmarshal(part.Text, &text); err != nil {
				return nil, false, http.StatusBadRequest, "unsupported_content_shape", "structured content text parts must contain string text"
			}
			b.WriteString(text)
		case "image_url":
			if !allowImages {
				return nil, false, http.StatusBadRequest, "unsupported_content_shape", "image input is supported only in user messages"
			}
			// The media validator runs after message-shape validation. Preserve
			// the ordered raw parts for dispatch and receipt binding instead of
			// projecting them into text.
			if len(bytes.TrimSpace(part.ImageURL)) == 0 || bytes.Equal(bytes.TrimSpace(part.ImageURL), []byte("null")) {
				return nil, false, http.StatusBadRequest, "invalid_image_input", "image_url must be an object"
			}
			hasImage = true
		default:
			return nil, false, http.StatusBadRequest, "unsupported_content_shape", "multimodal content arrays are not supported in v1; use text parts only"
		}
	}
	if hasImage {
		return raw, false, 0, "", ""
	}
	if b.Len() == 0 {
		return nil, false, http.StatusBadRequest, "invalid_request", "content must contain non-empty text"
	}
	normalized, err := json.Marshal(b.String())
	if err != nil {
		return nil, false, http.StatusBadRequest, "invalid_request", "Invalid message content"
	}
	return json.RawMessage(normalized), true, 0, "", ""
}

func validChatContentPartShapes(raw json.RawMessage) bool {
	var parts []map[string]json.RawMessage
	if json.Unmarshal(raw, &parts) != nil || len(parts) == 0 {
		return false
	}
	for _, part := range parts {
		var typ string
		if json.Unmarshal(part["type"], &typ) != nil {
			return false
		}
		switch typ {
		case "text":
			if len(part) != 2 || part["text"] == nil {
				return false
			}
			var text string
			if json.Unmarshal(part["text"], &text) != nil {
				return false
			}
		case "image_url":
			if len(part) != 2 || part["image_url"] == nil {
				return false
			}
			var imageURL map[string]json.RawMessage
			if json.Unmarshal(part["image_url"], &imageURL) != nil || imageURL["url"] == nil || len(imageURL) > 2 {
				return false
			}
			for key := range imageURL {
				if key != "url" && key != "detail" {
					return false
				}
			}
		default:
			return false
		}
	}
	return true
}

func validateTools(raw map[string]json.RawMessage, messages []chatMessage) (int, string, string) {
	if v, ok := raw["tools"]; ok && string(v) != "null" {
		var tools []struct {
			Type     string `json:"type"`
			Function struct {
				Name       string          `json:"name"`
				Parameters json.RawMessage `json:"parameters"`
			} `json:"function"`
		}
		if err := json.Unmarshal(v, &tools); err != nil {
			return http.StatusBadRequest, "invalid_tools", "Invalid tools"
		}
		for i, tool := range tools {
			if tool.Type != "function" || tool.Function.Name == "" || !json.Valid(tool.Function.Parameters) || string(tool.Function.Parameters) == "null" || len(tool.Function.Parameters) == 0 {
				return http.StatusBadRequest, "invalid_tools", "Invalid tools[" + itoa(i) + "]"
			}
		}
	}
	for _, msg := range messages {
		if len(msg.ToolCalls) == 0 || string(msg.ToolCalls) == "null" {
			continue
		}
		var calls []struct {
			ID       string `json:"id"`
			Type     string `json:"type"`
			Function struct {
				Name      string `json:"name"`
				Arguments string `json:"arguments"`
			} `json:"function"`
		}
		if err := json.Unmarshal(msg.ToolCalls, &calls); err != nil {
			return http.StatusBadRequest, "invalid_tools", "Invalid tool_calls"
		}
		for _, call := range calls {
			if call.ID == "" || call.Type != "function" || call.Function.Name == "" || !json.Valid([]byte(call.Function.Arguments)) {
				return http.StatusBadRequest, "invalid_tools", "Invalid tool_calls"
			}
		}
	}
	return 0, "", ""
}

func parseRequestToolCalls(raw json.RawMessage, messageIndex int) ([]requestToolCall, int, string, string) {
	var wire []struct {
		ID       string `json:"id"`
		Type     string `json:"type"`
		Function struct {
			Name      string `json:"name"`
			Arguments string `json:"arguments"`
		} `json:"function"`
	}
	if err := json.Unmarshal(raw, &wire); err != nil || len(wire) == 0 {
		return nil, http.StatusBadRequest, "invalid_tools", "Invalid tool_calls"
	}
	out := make([]requestToolCall, 0, len(wire))
	for _, call := range wire {
		if call.ID == "" || call.Type != "function" || call.Function.Name == "" {
			return nil, http.StatusBadRequest, "invalid_tools", "Invalid tool_calls"
		}
		if len([]byte(call.Function.Arguments)) > maxToolCallArgumentsBytes {
			return nil, http.StatusRequestEntityTooLarge, "tool_call_arguments_too_large", "tool_call arguments exceed 1 MiB"
		}
		if !validToolCallArgumentsObject(call.Function.Arguments) {
			return nil, http.StatusBadRequest, "invalid_tools", "Invalid tool_call arguments"
		}
		out = append(out, requestToolCall{ID: call.ID, Name: call.Function.Name, Arguments: call.Function.Arguments, MsgIndex: messageIndex})
	}
	return out, 0, "", ""
}

func validRequestToolCallID(value string) bool {
	if !strings.HasPrefix(value, "call_") {
		return false
	}
	suffix := value[5:]
	if len(suffix) < 16 || len(suffix) > 64 {
		return false
	}
	for i := 0; i < len(suffix); i++ {
		c := suffix[i]
		if (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') {
			continue
		}
		return false
	}
	return true
}

func rawString(raw json.RawMessage) bool {
	var s string
	return json.Unmarshal(raw, &s) == nil
}

func rawStringNonEmpty(raw json.RawMessage) bool {
	var s string
	return json.Unmarshal(raw, &s) == nil && s != ""
}

type routeError struct {
	status                int
	code                  string
	message               string
	typ                   string
	routeSnapshotPressure bool
	// providerBusy marks a reservation that failed because the provider's
	// live count had no free seat (full or safety hold) rather than because
	// coordinator reservations already claimed its free seats.
	providerBusy bool
	// legacy is the pre-#1906 503 a capacity shed answers with when the
	// caller did not send capacityShed429CapabilityHeader (buyerRouteError).
	legacy *routeError
	// ownershipLookupFailed marks a buyer-ownership refusal caused by a
	// lookup that could not answer, not by an owned provider.
	ownershipLookupFailed bool
	// entryNotLoaded marks a warm-set entry's preflight model_not_loaded
	// answer (SPEC-002-R011): the entry is closed and selection moves on.
	entryNotLoaded bool
}

func byomNonSettlementRouteError(model string) *routeError {
	return &routeError{
		status:  http.StatusServiceUnavailable,
		code:    "byom_non_settlement_unavailable",
		message: "No settlement-capable BYOM provider is available for model " + model,
		typ:     "server_error",
	}
}

func requestCanceledRouteError() *routeError {
	return &routeError{
		status:  statusClientClosedRequest,
		code:    "request_canceled",
		message: "Request canceled before provider dispatch",
	}
}

// capacityShedRouteError is the SPEC-006 §7.8 capacity shed: the model has
// serving-capable supply, but every such provider is full (bounded slot queue
// expired or full, coordinator reservations claim every free seat, or the
// provider refused with queue-full or relay backpressure and no alternate
// exists). It is a retryable 429 with Retry-After; 503 no_provider_available
// stays the answer when no serving-capable provider exists (#1906).
func capacityShedRouteError(model string) *routeError {
	return capacityShedRouteErrorWithLegacy(model, "No provider available for model "+model)
}

// capacityShedRouteErrorWithLegacy is capacityShedRouteError with the exact
// pre-#1906 503 message the same path wrote before.
func capacityShedRouteErrorWithLegacy(model, legacyMessage string) *routeError {
	message := "All providers are at capacity; retry shortly"
	if model != "" {
		message = "All providers for model " + model + " are at capacity; retry shortly"
	}
	return &routeError{
		status:  http.StatusTooManyRequests,
		code:    "no_provider_available",
		typ:     capacityShedErrorType,
		message: message,
		legacy:  &routeError{status: http.StatusServiceUnavailable, code: "no_provider_available", message: legacyMessage},
	}
}

// buyerRouteError is the route error the caller sees and the request log
// records: a capacity shed stays a 429 only for a caller that sent
// capacityShed429CapabilityHeader; any other caller (an older gateway, a
// direct buyer) gets the pre-#1906 503 no_provider_available.
func buyerRouteError(err *routeError, state *forwardState) *routeError {
	if err == nil || err.legacy == nil || (state != nil && state.capacityShed429Negotiated) {
		return err
	}
	return err.legacy
}

// isCapacityShedStatus reports the SPEC-006 §7.8 capacity-shed envelope.
func isCapacityShedStatus(status int, code string) bool {
	return status == http.StatusTooManyRequests && code == "no_provider_available"
}

func routeSnapshotPressureRouteError(message string) *routeError {
	return &routeError{
		status:                http.StatusServiceUnavailable,
		code:                  "no_provider_available",
		message:               message,
		routeSnapshotPressure: true,
	}
}

func (s *Server) selectProvider(ctx context.Context, requestID string, req chatRequest, headers http.Header, dailyKey string, state *forwardState) (pool.Provider, *routeError) {
	return s.selectProviderExcluding(ctx, requestID, req, headers, nil, dailyKey, state)
}

func (s *Server) failoverCandidate(ctx context.Context, requestID string, req chatRequest, headers http.Header, failed pool.Provider, excluded map[string]struct{}, dailyKey string, state *forwardState) (pool.Provider, bool) {
	if !s.failoverEnabled || hasPinnedRoute(headers) {
		return pool.Provider{}, false
	}
	if excluded == nil {
		excluded = map[string]struct{}{}
	}
	excluded[failed.SortKey()] = struct{}{}
	failoverHeaders := headers.Clone()
	failoverHeaders.Del("X-MacProvider-Provider")
	failoverHeaders.Del("X-MacProvider-Session")
	next, routeErr := s.selectProviderExcluding(ctx, requestID, req, failoverHeaders, excluded, dailyKey, state)
	if routeErr != nil {
		return pool.Provider{}, false
	}
	return next, true
}

func hasPinnedRoute(headers http.Header) bool {
	return headers.Get("X-MacProvider-Provider") != "" || headers.Get("X-MacProvider-Session") != ""
}

func hasWholesaleRoutingHeader(headers http.Header) bool {
	return strings.TrimSpace(headers.Get("X-MacProvider-Internal-Wholesale")) == "1"
}

func (s *Server) hasTrustedWholesaleRoutingHeader(headers http.Header) bool {
	return hasWholesaleRoutingHeader(headers) && s.internalBearerAuthorized(headers)
}

func (s *Server) logWSDeadMidRequest(originalRequestID, requestID, externalRequestID string, provider pool.Provider, action, targetProviderID string) {
	s.log.Warn().
		Str("event", "ws_dead_mid_request").
		Str("original_request_id", originalRequestID).
		Str("request_id", requestID).
		Str("external_request_id", externalRequestID).
		Str("provider_id", provider.ProviderID).
		Str("action", action).
		Str("target_provider_id", targetProviderID).
		Dur("failover_timeout", s.failoverTimeout).
		Msg("provider websocket died during in-flight request")
}

func (s *Server) recordBreakerFault(provider pool.Provider, fault breakerFault, requestID string) {
	result := s.pool.RecordBreakerFault(provider.ProviderID, provider.AssignedID, s.now(), s.breakerThreshold, s.breakerWindow)
	event := s.log.Warn().
		Str("event", "provider_breaker_fault").
		Str("provider_id", provider.ProviderID).
		Str("assigned_id", provider.AssignedID).
		Str("request_id", requestID).
		Str("fault", string(fault)).
		Int("count", result.Count).
		Int("threshold", result.Threshold)
	switch result.Tripped {
	case pool.BreakerTripDegraded:
		event.Str("reason", "breaker_tripped").Msg("provider circuit breaker tripped")
		s.startRecoveryProbe(provider)
	case pool.BreakerTripUnavailable:
		event.Str("reason", "breaker_retrip").Msg("provider marked unavailable after breaker re-trip")
	default:
		event.Msg("provider circuit breaker fault recorded")
	}
}

func (s *Server) selectProviderExcluding(ctx context.Context, requestID string, req chatRequest, headers http.Header, excluded map[string]struct{}, dailyKey string, state *forwardState) (pool.Provider, *routeError) {
	if req.hasVision {
		headers = headers.Clone()
		headers.Del("X-MacProvider-Internal-Conv")
		headers.Del("X-MacProvider-Internal-Conv-Cache")
		headers.Del(internalSwarmAffinityHeader)
	}
	owned, ownershipErr := s.buyerOwnedProviders(ctx)
	if ownershipErr != nil {
		return pool.Provider{}, ownershipErr
	}
	// SPEC-002-R011: a candidate is a (provider, model) entry. A provider
	// without a warm set is one entry, exactly its Snapshot value.
	providers := s.pool.EntrySnapshot()
	if pinned := headers.Get("X-MacProvider-Provider"); pinned != "" && owned[pinned] {
		return pool.Provider{}, s.ownershipRefusal(false, nil)
	}
	if session := headers.Get("X-MacProvider-Session"); session != "" {
		for _, p := range providers {
			if p.AssignedID == session && owned[p.ProviderID] {
				return pool.Provider{}, s.ownershipRefusal(false, nil)
			}
		}
	}
	providers = filterBuyerOwnedProviders(providers, owned)
	if len(providers) == 0 && len(owned) > 0 {
		return pool.Provider{}, s.ownershipRefusal(false, nil)
	}
	estimatedTokens := routingRequestPromptTokenEstimate(req.raw, req.hasVision)
	admissionCtx, admissionCancel := newRouteSnapshotDispatchContext(ctx)
	defer admissionCancel()
	classResolution := s.classForRequestWithBYOMContext(req.Model, providers, admissionCtx)
	if classResolution.requestCanceled {
		return pool.Provider{}, requestCanceledRouteError()
	}
	class := classResolution.class
	poolModelClass := class
	tier2Cfg := s.tier2Config()
	// SPEC-042 R005: capture a single consistent membership+generation
	// snapshot for the selected pool (nil for global). poolActive gates
	// every pool-specific branch below; when the pool feature is off
	// (s.trustPools == nil) or the request is poolless (req.poolID == "")
	// nothing here changes and selection stays byte-identical.
	var poolMembers map[string]bool
	var poolGen uint64
	var poolMin string
	var poolModelAllowlist []string
	var poolRequiresSettlementEnforce bool
	var poolRuntimeAllowlist []string
	poolRuntimeAllowlistWithheld := false
	var poolCreatorAccountID string
	var poolCreatorOwned map[string]bool
	var poolSnap trustpool.Snapshot
	var poolModelEntry *poolmanifest.PoolModelEntry
	poolActive := s.trustPools != nil && req.poolID != ""
	if poolActive {
		snap := req.poolSnapshot
		if !req.poolSnapshotSet {
			snap = s.trustPools.Snapshot(req.poolID)
		}
		if snap.Routeable && poolRouteableSnapshotExpiredAt(snap, time.Now().UTC()) {
			snap.Routeable = false
			snap.RouteableExpired = true
		}
		if !snap.Exists {
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_unavailable", message: "Pool unavailable"}
		}
		if !snap.Routeable {
			if snap.RouteableExpired {
				return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_policy_stale", message: "Pool policy/status freshness is stale"}
			}
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_unavailable", message: "Pool unavailable"}
		}
		settlementEnforce := s.settlementEnforceMode()
		poolRequiresSettlementEnforce = poolSettlementRequiresEnforce(snap.SettlementMode)
		if poolRequiresSettlementEnforce && !settlementEnforce {
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_settlement_mode_unsatisfied", message: "Pool requires enforce-mode settlement"}
		}
		poolMembers = snap.Members
		poolGen = snap.Generation
		poolMin = snap.MinBinaryVersion
		poolModelAllowlist = snap.ModelAllowlist
		poolRuntimeAllowlist = snap.RuntimeAllowlist
		// SPEC-022 R-12.8 (E2E-F10): an external-runtime member settles
		// pool_operator_attested, and only a gateway that negotiated
		// signed settlement finality can settle that; an older gateway
		// rejects the token source and holds the buyer forever while the
		// provider credit is payable. Without the negotiation the pool's
		// runtime allowlist is withheld for this request, so no loopback
		// member is selectable and the request fails closed before
		// dispatch.
		if len(poolRuntimeAllowlist) > 0 && (state == nil || !state.settlementTrailersNegotiated) {
			poolRuntimeAllowlist = nil
			poolRuntimeAllowlistWithheld = true
		}
		poolCreatorAccountID = snap.CreatorAccountID
		poolCreatorOwned = snap.CreatorOwnedMembers
		poolSnap = snap
		// #1816 VM A-1: a pool-model attempt and an R016 attested member's
		// attempt are pinned to route_snapshot_v2. A gateway that did not
		// negotiate v2 cannot settle that finality: it would deliver the
		// 200, hold the buyer forever and leave the provider credit
		// payable. Attestations are withheld for such a request (no R016
		// member is selectable) and a pool-model request is refused below,
		// before dispatch.
		gatewayV2 := state != nil && state.routeSnapshotV2Negotiated
		if !gatewayV2 {
			snap.AttestedMembers = nil
		}
		// SPEC-042-R015: a pool/ model id of this pool's active core is
		// authorized by the signed entry itself (it is part of the pool's
		// model set), and selects only sessions bound to that entry.
		if entry, ok := requestedPoolModelEntry(req.Model, req.poolID, snap); ok {
			if !gatewayV2 {
				return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_model_requires_gateway_upgrade", message: "Pool models are served only through a gateway that settles route_snapshot_v2 finality"}
			}
			poolModelEntry = &entry
			poolModelAllowlist = append(append([]string(nil), snap.ModelAllowlist...), entry.PoolModelID)
		} else if poolmanifest.IsPoolModelID(req.Model) {
			return pool.Provider{}, &routeError{status: http.StatusNotFound, code: "model_not_found", message: "No provider has advertised the requested model"}
		}
		if state != nil {
			state.poolID = req.poolID
			state.poolMembers = snap.Members
			state.poolGeneration = snap.Generation
			state.poolMinBinaryVersion = snap.MinBinaryVersion
			state.poolModelAllowlist = append([]string(nil), poolModelAllowlist...)
			state.poolModelEntry = poolModelEntry
			state.poolAttestedMembers = snap.AttestedMembers
			state.poolMemberOwnerAccounts = snap.MemberOwnerAccounts
			state.poolModelClass = poolModelClass
			state.poolRequiresSettlementEnforce = poolRequiresSettlementEnforce
			state.poolManifestVersion = snap.ManifestVersion
			state.poolManifestCoreDigest = snap.ManifestCoreDigest
			state.poolPriorManifestVersion, state.poolPriorManifestCoreDigest = poolModelPriorGeneration(snap, poolModelEntry)
			state.poolRuntimeAllowlist = append([]string(nil), poolRuntimeAllowlist...)
			state.poolCreatorAccountID = snap.CreatorAccountID
			state.poolCreatorOwnedMembers = snap.CreatorOwnedMembers
			state.poolGenSet = true
		}
	}
	// SPEC-042-R014 (a): a non-native engine needs a pool route whose active
	// allowlist (the snapshot captured above) contains it. Re-checked on every
	// selection attempt, failover included.
	engineClass := req.engineClass
	if poolRuntimeAllowlistWithheld && engineClass != "" && engineClass != engineClassNative {
		return pool.Provider{}, engineUnavailableRouteError(externalRuntimeNeedsSignedFinalityMessage)
	}
	if routeErr := engineRouteError(engineClass, poolActive, poolRuntimeAllowlist); routeErr != nil {
		return pool.Provider{}, routeErr
	}
	// SPEC-018 §3.8 on every selection attempt, with the pool's effective
	// runtime allowlist (after any SPEC-022 R-12.8 withholding): drop class
	// members without a multi-turn profile, and refuse a model that can only
	// reach a native provider that cannot render the tool history.
	if multiTurnToolGateApplies(req, poolRuntimeAllowlist) {
		if status, code, msg := unsupportedMultiTurnToolModel(req, tier2.Default().ModelIDs, class, poolRuntimeAllowlist); status != 0 {
			return pool.Provider{}, &routeError{status: status, code: code, message: msg}
		}
		if class != nil {
			class = multiTurnToolClass(class)
		}
	}
	if state != nil {
		state.engineClass = engineClass
		state.requestedModel = req.Model
		state.multiTurnToolHistory = req.multiTurnToolHistory
		state.nonStrictJSONSchema = req.nonStrictSchemaLegacyRejection != nil
		state.toolSelection = req.toolSelection
		// SPEC-018 §3.1.1: only a turn that declared tools under auto
		// tool_choice and asked for no structured output can end in
		// tool_calls_dropped.
		state.toolCallsDroppedAccepted = req.declaresTools && req.toolSelection == nil && !req.structuredOutput
		state.hasVision = req.hasVision
	}
	trustedInternalRouting := false
	if hasInternalRoutingHeader(headers) {
		if !s.internalBearerAuthorized(headers) {
			return pool.Provider{}, &routeError{status: http.StatusBadRequest, code: "invalid_request", message: "Internal routing header is not accepted on the buyer port"}
		}
		trustedInternalRouting = true
	}
	// SPEC-051-R028: the shard group route view of this request, shared by
	// the eligibility filter and both pin paths below (a pin never bypasses
	// the shard group gate).
	var shardRoute shardGroupRoute
	if poolActive {
		shardRoute = shardGroupRoute{poolID: req.poolID, members: poolMembers, minBinaryVersion: poolMin, groups: poolSnap.ShardGroups,
			resolve: func(id string) (pool.Provider, bool) { return s.pool.Resolve(id, "") }}
	}
	if state != nil {
		state.shardRoute = shardRoute
	}
	if session := headers.Get("X-MacProvider-Session"); session != "" {
		for _, p := range s.pinnedEntries(providers, req.Model, class) {
			if p.AssignedID == session {
				if !shardRoute.routable(p) {
					return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "shard_group_unavailable", message: "Pinned session provider is a shard group head not authorized for this route"}
				}
				if poolActive && !poolMembers[p.ProviderID] {
					// SPEC-042 R005: the pinned/self-route path bypasses the
					// eligibility filter, so re-apply pool membership here or
					// a pin would route a pool request to a non-member.
					return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_no_eligible_member", message: "Pinned session provider is not a member of the selected pool"}
				}
				if poolActive && !poolProviderSupportsTrustedPools(p) {
					return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_provider_capability_unsatisfied", message: "Pinned session provider does not advertise pool support"}
				}
				if poolActive && !poolBinaryFloorMet(p.BinaryVersion, poolMin) {
					// SPEC-042 R004/R010: same reason the filter drops an
					// under-version member — a pin must not bypass the floor.
					return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_binary_too_old", message: "Pinned session provider is below the pool minimum binary version"}
				}
				if poolActive && !poolModelAllowed(req.Model, poolModelClass, poolModelAllowlist) {
					return pool.Provider{}, &routeError{status: http.StatusBadRequest, code: "pool_model_not_allowed", message: "Requested model is not allowed by the selected pool"}
				}
				if poolActive && unsupportedMultiTurnNativeCandidate(req, p, tier2.Default().ModelIDs, poolModelClass) {
					return pool.Provider{}, &routeError{status: http.StatusBadRequest, code: "unsupported_modelID_for_multi_turn", message: "Model does not support multi-turn tool history rendering"}
				}
				if req.multiTurnToolHistory && !providerToolGrammarEligible(p) {
					return pool.Provider{}, toolGrammarProviderUnavailableRouteError()
				}
				if !providerServesModelOutput(p) {
					return pool.Provider{}, modelOutputRouteError(req.multiTurnToolHistory)
				}
				// SPEC-042-R014 (c): a pin never bypasses the engine filter.
				if engineClass != "" && providerEngineClass(p) != engineClass {
					return pool.Provider{}, engineUnavailableRouteError("Pinned session provider does not serve the selected engine")
				}
				if !providerSupportsToolSelection(p, req.toolSelection) {
					return pool.Provider{}, unsupportedToolChoiceRouteError()
				}
				if req.hasVision && !s.providerSupportsVision(p) {
					return pool.Provider{}, visionCapacityUnavailableRouteError()
				}
				if req.nonStrictSchemaLegacyRejection != nil && s.providerMatchesRequest(p, req.Model, class) && !providerAcceptsNonStrictJSONSchema(p.BinaryVersion) {
					return pool.Provider{}, nonStrictJSONSchemaRouteError(req)
				}
				provider, routeErr := s.validatePinnedProviderForRequestWithState(p, req.Model, estimatedTokens, "Pinned session not available", class, poolRequiresSettlementEnforce, admissionCtx, state)
				if routeErr != nil {
					return provider, routeErr
				}
				if reqParams := requiredProbedParams(req); len(reqParams) > 0 && !provider.SupportsAllProbedParams(provider.ModelID, reqParams) {
					return pool.Provider{}, unsupportedProbedCapabilityRouteError()
				}
				if !s.checkQuota(provider) {
					return pool.Provider{}, &routeError{status: http.StatusTooManyRequests, code: "provisional_quota_exceeded", message: "Pinned metered provider is over request quota"}
				}
				return s.selectReservedProvider(provider, req.Model, requestID, estimatedTokens, state)
			}
		}
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "session_ended", message: "Pinned session has ended"}
	}
	if providerID := headers.Get("X-MacProvider-Provider"); providerID != "" {
		for _, p := range s.pinnedEntries(providers, req.Model, class) {
			if p.ProviderID == providerID {
				if !shardRoute.routable(p) {
					return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "shard_group_unavailable", message: "Pinned provider is a shard group head not authorized for this route"}
				}
				if poolActive && !poolMembers[p.ProviderID] {
					return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_no_eligible_member", message: "Pinned provider is not a member of the selected pool"}
				}
				if poolActive && !poolProviderSupportsTrustedPools(p) {
					return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_provider_capability_unsatisfied", message: "Pinned provider does not advertise pool support"}
				}
				if poolActive && !poolBinaryFloorMet(p.BinaryVersion, poolMin) {
					return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_binary_too_old", message: "Pinned provider is below the pool minimum binary version"}
				}
				if poolActive && !poolModelAllowed(req.Model, poolModelClass, poolModelAllowlist) {
					return pool.Provider{}, &routeError{status: http.StatusBadRequest, code: "pool_model_not_allowed", message: "Requested model is not allowed by the selected pool"}
				}
				if poolActive && unsupportedMultiTurnNativeCandidate(req, p, tier2.Default().ModelIDs, poolModelClass) {
					return pool.Provider{}, &routeError{status: http.StatusBadRequest, code: "unsupported_modelID_for_multi_turn", message: "Model does not support multi-turn tool history rendering"}
				}
				if req.multiTurnToolHistory && !providerToolGrammarEligible(p) {
					return pool.Provider{}, toolGrammarProviderUnavailableRouteError()
				}
				if !providerServesModelOutput(p) {
					return pool.Provider{}, modelOutputRouteError(req.multiTurnToolHistory)
				}
				// SPEC-042-R014 (c): a pin never bypasses the engine filter.
				if engineClass != "" && providerEngineClass(p) != engineClass {
					return pool.Provider{}, engineUnavailableRouteError("Pinned provider does not serve the selected engine")
				}
				if !providerSupportsToolSelection(p, req.toolSelection) {
					return pool.Provider{}, unsupportedToolChoiceRouteError()
				}
				if req.hasVision && !s.providerSupportsVision(p) {
					return pool.Provider{}, visionCapacityUnavailableRouteError()
				}
				if req.nonStrictSchemaLegacyRejection != nil && s.providerMatchesRequest(p, req.Model, class) && !providerAcceptsNonStrictJSONSchema(p.BinaryVersion) {
					return pool.Provider{}, nonStrictJSONSchemaRouteError(req)
				}
				provider, routeErr := s.validatePinnedProviderForRequestWithState(p, req.Model, estimatedTokens, "Pinned provider not available", class, poolRequiresSettlementEnforce, admissionCtx, state)
				if routeErr != nil {
					return provider, routeErr
				}
				if reqParams := requiredProbedParams(req); len(reqParams) > 0 && !provider.SupportsAllProbedParams(provider.ModelID, reqParams) {
					return pool.Provider{}, unsupportedProbedCapabilityRouteError()
				}
				if !s.checkQuota(provider) {
					return pool.Provider{}, &routeError{status: http.StatusTooManyRequests, code: "provisional_quota_exceeded", message: "Pinned metered provider is over request quota"}
				}
				return s.selectReservedProvider(provider, req.Model, requestID, estimatedTokens, state)
			}
		}
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "no_provider_available", message: "Pinned provider not in pool"}
	}
	if poolActive && !poolModelAllowed(req.Model, poolModelClass, poolModelAllowlist) {
		return pool.Provider{}, &routeError{status: http.StatusBadRequest, code: "pool_model_not_allowed", message: "Requested model is not allowed by the selected pool"}
	}
	// Related: #2560 Track 1 — custom-tier (unverified BYOM) providers are
	// excluded from unpinned global/pool routing and reachable only via
	// explicit X-MacProvider-Provider pinning above.
	providers = excludeCustomVerificationTierProviders(providers)

	// SPEC-042-R014 (b)/(d): the candidate and slot-queue passes see only the
	// selected class, and a scope with no session of that class for the model
	// fails closed instead of spilling to another engine.
	if engineClass != "" {
		providers = providersForEngine(providers, engineClass)
		if !s.engineServesModelInScope(providers, req.Model, class, poolActive, poolMembers) {
			return pool.Provider{}, engineUnavailableRouteError("No provider serves the requested model with the selected engine")
		}
	}
	unsupportedNativeDropped := 0
	if poolActive {
		providers, unsupportedNativeDropped = filterUnsupportedMultiTurnNativeCandidates(req, providers, tier2.Default().ModelIDs, poolModelClass)
		if unsupportedNativeDropped > 0 && !anyProviderModelCandidate(providers, req.Model, poolModelClass) {
			return pool.Provider{}, &routeError{status: http.StatusBadRequest, code: "unsupported_modelID_for_multi_turn", message: "Model does not support multi-turn tool history rendering"}
		}
	}
	// #2107: a tool request (or tool history) reaches only native providers
	// that parse the model's grammar, the predicate /v1/models advertises
	// from, on every route (selection, pins, queued reconnects).
	if req.multiTurnToolHistory {
		before := len(providers)
		providers = toolGrammarEligibleProviders(providers)
		if before > 0 && len(providers) == 0 {
			return pool.Provider{}, toolGrammarProviderUnavailableRouteError()
		}
	}
	// #2189: every MiniMax M3 request, plain chat included, reaches only
	// native providers that split its reasoning (providerServesModelOutput).
	if eligible := modelOutputEligibleProviders(providers); len(eligible) < len(providers) {
		served := anyProviderModelCandidate(providers, req.Model, poolModelClass)
		providers = eligible
		if served && !anyProviderModelCandidate(providers, req.Model, poolModelClass) {
			return pool.Provider{}, modelOutputRouteError(req.multiTurnToolHistory)
		}
	}
	// SPEC-019 v0.3.0 §1a: a non-strict json_schema request reaches only
	// providers whose CLI implements non-strict mode. With none left for the
	// model it gets the pre-v0.3.0 400, so the coordinator and the provider CLI
	// can deploy in either order.
	if req.toolSelection != nil {
		compatible := make([]pool.Provider, 0, len(providers))
		for _, p := range providers {
			if providerSupportsToolSelection(p, req.toolSelection) {
				compatible = append(compatible, p)
			}
		}
		if len(compatible) == 0 {
			return pool.Provider{}, unsupportedToolChoiceRouteError()
		}
		providers = compatible
	}
	if compatible, rejected := filterProbedCapabilityCandidatesForModel(providers, req, func(p pool.Provider) bool {
		return s.providerMatchesRequest(p, req.Model, class)
	}); rejected {
		return pool.Provider{}, unsupportedProbedCapabilityRouteError()
	} else {
		providers = compatible
	}
	if req.hasVision {
		compatible := make([]pool.Provider, 0, len(providers))
		for _, p := range providers {
			if s.providerSupportsVision(p) {
				compatible = append(compatible, p)
			}
		}
		if len(compatible) == 0 {
			return pool.Provider{}, visionCapacityUnavailableRouteError()
		}
		providers = compatible
	}
	var nonStrictRejected bool
	if providers, nonStrictRejected = s.filterNonStrictJSONSchemaCandidates(req, providers, class); nonStrictRejected {
		return pool.Provider{}, nonStrictJSONSchemaRouteError(req)
	}
	exSet := routing.NewExcluded(len(excluded))
	for k := range excluded {
		exSet.AddKey(k)
	}
	checker := &eligibilityCtx{
		s:                 s,
		state:             state,
		routeAdmissionCtx: admissionCtx,
		model:             req.Model,
		class:             class,
		estimatedTokens:   estimatedTokens,
		tier2Cfg:          tier2Cfg,
		settlementEnforce: s.settlementEnforceMode(),
	}
	// Only arm the pool gate when the pool is active. Leaving poolID == ""
	// otherwise keeps ProviderInPool a no-op (byte-identical global routing)
	// even if a stray pool header arrives with the feature off.
	if poolActive {
		checker.poolID = req.poolID
		checker.poolMembers = poolMembers
		checker.poolGeneration = poolGen // local snapshot value; avoids a nil-state deref
		checker.poolMinBinaryVersion = poolMin
		checker.poolModelAllowlist = poolModelAllowlist
		checker.poolModelClass = poolModelClass
		checker.settlementEnforce = checker.settlementEnforce || poolRequiresSettlementEnforce
		checker.poolView = poolRouteView{
			poolID:              req.poolID,
			members:             poolMembers,
			runtimeAllowlist:    poolRuntimeAllowlist,
			creatorAccountID:    poolCreatorAccountID,
			creatorOwned:        poolCreatorOwned,
			attestedMembers:     poolSnap.AttestedMembers,
			memberOwnerAccounts: poolSnap.MemberOwnerAccounts,
			manifestVersion:     poolSnap.ManifestVersion,
			manifestCoreDigest:  poolSnap.ManifestCoreDigest,
			poolModel:           poolModelEntry,
		}
		checker.shardGroups = shardRoute
		checker.poolView.priorManifestVersion, checker.poolView.priorManifestCoreDigest = poolModelPriorGeneration(poolSnap, poolModelEntry)
		checker.routeAdmissionCtx = withPoolRouteView(admissionCtx, checker.poolView)
	}
	result := s.eligibleCandidates(providers, exSet, checker)
	candidates := result.Eligible
	// An eligible provider that this pass could not route to is busy, not
	// absent: the final shed is a capacity 429, not 503 (#1906).
	capacityBlocked := len(candidates) > 0
	queuedCandidates := []pool.Provider(nil)
	queueEligible := !hasPinnedRoute(headers)
	queueReservationOverflow := queueEligible && trustedInternalRouting && hasWholesaleRoutingHeader(headers)
	if queueEligible && len(candidates) > 0 {
		var normalCandidates []pool.Provider
		normalCandidates, queuedCandidates = s.splitQueuedCandidates(candidates, queueReservationOverflow)
		candidates = normalCandidates
	}
	if len(candidates) == 0 {
		if queueEligible {
			queuedCandidates = append(queuedCandidates, s.slotQueueCandidates(providers, exSet, checker)...)
		}
		if checker.byomAdmissionRequestCanceled {
			return pool.Provider{}, requestCanceledRouteError()
		}
		if checker.byomAdmissionStorePressure {
			return pool.Provider{}, routeSnapshotPressureRouteError("No provider available for model " + req.Model)
		}
		if len(queuedCandidates) > 0 {
			capacityBlocked = true
			waiterKind := slotWaiterStandard
			if queueReservationOverflow {
				waiterKind = slotWaiterReservationOverflow
			}
			provider, routeErr, queued := s.trySelectQueuedProvider(ctx, requestID, req.Model, queuedCandidates, headers, class, dailyKey, estimatedTokens, state, waiterKind)
			if queued {
				return provider, routeErr
			}
		}
		// PreQuotaCount distinguishes "first loop dropped everything"
		// from "every first-loop survivor was quota-blocked". Quota
		// is checked first because SPEC-002 reserves 429 for the
		// every-otherwise-eligible-blocked case; once we know the
		// first loop did produce survivors but all of them got quota-
		// blocked, the envelope MUST be 429 not 503.
		if result.PreQuotaCount > 0 && result.Counts[routing.ReasonQuotaBlocked] == result.PreQuotaCount {
			return pool.Provider{}, &routeError{status: http.StatusTooManyRequests, code: "provisional_quota_exceeded", message: "All otherwise eligible metered providers are over request quota"}
		}
		if result.Counts[routing.ReasonContextTooSmall] > 0 {
			return pool.Provider{}, &routeError{status: http.StatusRequestEntityTooLarge, code: "context_exceeds_capacity", message: pinnedContextOverflowMessage(checker.contextRejectedCapacity)}
		}
		if tier2Cfg.RequireHashVerified && (result.Counts[routing.ReasonTier2HashRequired] > 0 || len(result.HashMismatches) > 0) {
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "tier2_hash_verified_required", message: "No hash-verified provider available for model `" + req.Model + "`.", typ: "server_error"}
		}
		if len(result.HashMismatches) > 0 {
			providerID := result.HashMismatches[0].Provider.ProviderID
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "tier2_hash_mismatch", message: "Provider `" + providerID + "` hash verification failed; excluded from pool.", typ: "server_error"}
		}
		if poolActive && (result.Counts[routing.ReasonReceiptKeyMissing] > 0 || result.Counts[routing.ReasonCatalogMaterialMissing] > 0) {
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_settlement_mode_unsatisfied", message: "No pool member satisfies the required settlement mode"}
		}
		if result.Counts[routing.ReasonTier2EncryptedLeg] > 0 {
			if poolActive {
				return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_encrypted_leg_unsatisfied", message: "No pool member offers the required encrypted provider leg", typ: "server_error"}
			}
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "tier2_encrypted_leg_required", message: "No encrypted provider leg available for model `" + req.Model + "`.", typ: "server_error"}
		}
		if result.Counts[routing.ReasonTier2Attestation] > 0 {
			if poolActive {
				return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_attestation_unsatisfied", message: "No pool member satisfies the required attestation tier", typ: "server_error"}
			}
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "tier2_attestation_required", message: "No attested provider available for model `" + req.Model + "`.", typ: "server_error"}
		}
		// #768: the pool has boxes for this model, they are just too old to
		// serve it. Distinct from generic no_provider_available so operators
		// see a supply-version problem instead of a supply-volume one.
		if result.Counts[routing.ReasonModelVersionFloor] > 0 {
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "model_version_floor_unmet", message: "No provider running a new enough binary is available for model `" + req.Model + "`.", typ: "server_error"}
		}
		// SPEC-042 R005/R010: a pool request whose candidates were all dropped
		// for non-membership surfaces the non-retryable pool_no_eligible_member,
		// not the retryable generic no_provider_available (which would let
		// clients/gateways retry a condition the SPEC marks terminal). Placed
		// AFTER the member-specific gate errors above (quota/context/tier2/
		// version) so an actual pool MEMBER that failed a specific gate — the
		// pool gate is first in the filter, so those counts are members only —
		// still yields its specific, actionable error.
		// SPEC-042 R004/R010: the pool HAS members, they are just below the
		// pool's minimum binary version. Checked before pool_no_eligible_member
		// because a present-but-under-version member is a more specific,
		// actionable signal (upgrade the provider) than "no member". Non-
		// retryable — retrying cannot make an old binary new.
		if poolActive && result.Counts[routing.ReasonPoolBinaryTooOld] > 0 {
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_binary_too_old", message: "No pool member meets the minimum binary version for the selected pool"}
		}
		if poolActive && result.Counts[routing.ReasonPoolProviderCapability] > 0 {
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_provider_capability_unsatisfied", message: "No pool member advertises the required pool support capability"}
		}
		if poolActive && result.Counts[routing.ReasonPoolNotMember] > 0 {
			return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "pool_no_eligible_member", message: "No eligible member is available for the selected pool"}
		}
		if result.Counts[routing.ReasonBYOMNonSettlement] > 0 {
			routeErr := byomNonSettlementRouteError(req.Model)
			if poolRuntimeAllowlistWithheld {
				routeErr.message = externalRuntimeNeedsSignedFinalityMessage
			}
			return pool.Provider{}, routeErr
		}
		if poolRuntimeAllowlistWithheld && poolHasExternalRuntimeMember(providers, poolMembers) {
			routeErr := byomNonSettlementRouteError(req.Model)
			routeErr.message = externalRuntimeNeedsSignedFinalityMessage
			return pool.Provider{}, routeErr
		}
		if capacityBlocked || (state != nil && state.capacityRefused) {
			return pool.Provider{}, capacityShedRouteError(req.Model)
		}
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "no_provider_available", message: "No provider available for model " + req.Model}
	}
	objective := s.objectiveForRequest(headers, class)
	// #266 T3c: sortCandidates surfaces the balanced-score cache so
	// applySticky / applyRandomTiebreak / logRoutingDecisionFullWithCache
	// reuse it instead of recomputing the FR-SR-8 normative formula
	// at every epsilon comparison + log emission.
	//
	// Cache-lifecycle invariant: after EligibleCandidates returns,
	// no code path BELOW this line adds or removes candidates from
	// the `candidates` slice — only the ORDER changes (sort,
	// sticky-swap, tiebreak-swap). The cache is keyed by
	// pool.Provider.SortKey() which is stable across slice
	// reordering, so every downstream lookup (inEpsilonCohort,
	// applySticky's sticky-path log emitters,
	// logRoutingDecisionFullWithCache) finds the same value the
	// sort built. T3 R1 ARCHITECT-L2 audit clarification.
	view := s.sortCandidates(candidates, objective)
	// SPEC-004 sticky affinity is judged against the objective order. A
	// sticky hit keeps its provider first and skips the SPEC-002-R006 phase
	// reorder; otherwise the phase step reorders (only the order changes).
	candidates, stickyResult, stickyMissReason := s.applySticky(requestID, headers, req.Model, class, candidates, view)
	swarmResult := ""
	if stickyResult != "hit" {
		candidates, swarmResult, _ = s.applySwarmAffinity(requestID, headers, req.Model, class, candidates, view)
	}
	var phaseDecision routeDecision
	if stickyResult == "hit" || swarmResult == "hit" {
		phaseDecision = s.stickyRouteDecision(req, estimatedTokens, candidates)
		if swarmResult == "hit" && stickyResult != "hit" {
			phaseDecision.scope = "swarm"
		}
	} else {
		phaseDecision = s.applyPhaseOrder(requestID, req, estimatedTokens, candidates, dailyKey)
	}
	seed, draw, reason := int64(0), float64(0), "sticky_hit"
	if swarmResult == "hit" && stickyResult != "hit" {
		reason = "swarm_hit"
	}
	if stickyResult != "hit" && swarmResult != "hit" {
		if phaseDecision.basis == routing.BasisFallback {
			candidates, seed, draw, reason = s.applyRandomTiebreak(requestID, candidates, objective, dailyKey, view)
		} else {
			reason = "phase_" + string(phaseDecision.basis)
		}
	}
	// Thread real pre-filter pool size + per-reason rejection counts
	// into the SPEC-004 §7 routing-decision log per the FULL-IMPL
	// audit CODE-M2 finding (previously both counts were the
	// post-filter slice length, and filtered_counts was always
	// omitted). routeKeyedFilterCounts converts routing.RejectionReason
	// enum keys to SPEC-004 §7 stringly names.
	s.logRoutingDecisionFullWithCache(requestID, len(providers), routeKeyedFilterCounts(result.Counts), candidates, objective, seed, draw, reason, "", view)
	var capacityErr *routeError
	var busyCandidates []pool.Provider
	preflightRejected := false
	for _, candidate := range candidates {
		provider, routeErr := s.selectReservedProvider(candidate, req.Model, requestID, estimatedTokens, state)
		if routeErr == nil {
			if state != nil {
				state.routeDecision = &phaseDecision
				checker.rememberSelectedProvider(provider)
				state.stickyResult = stickyResult
				state.stickyMissReason = stickyMissReason
				if stickyResult == "hit" && !sameServedEntry(provider, candidates[0]) {
					state.stickyResult = "miss"
					state.stickyMissReason = "provider_not_candidate"
				}
			}
			return provider, nil
		}
		if routeErr.code == "no_provider_available" {
			capacityErr = routeErr
			if routeErr.providerBusy {
				busyCandidates = append(busyCandidates, candidate)
			}
			continue
		}
		preflightRejected = true
	}
	if capacityErr != nil && !preflightRejected {
		if queueReservationOverflow {
			queueOverflow := s.wholesaleReservationOverflowQueueCandidates(queuedCandidates, candidates)
			if len(queueOverflow) > 0 {
				provider, routeErr, queued := s.trySelectQueuedProvider(ctx, requestID, req.Model, queueOverflow, headers, class, dailyKey, estimatedTokens, state, slotWaiterReservationOverflow)
				if queued {
					return provider, routeErr
				}
			}
		} else if queueEligible {
			// A candidate that filled or entered a safety hold between the
			// selection snapshot and the reservation is a busy provider, not
			// reservation overflow: wait for it like any busy provider (#1906).
			if len(busyCandidates) > 0 {
				provider, routeErr, queued := s.trySelectQueuedProvider(ctx, requestID, req.Model, busyCandidates, headers, class, dailyKey, estimatedTokens, state, slotWaiterStandard)
				if queued {
					return provider, routeErr
				}
			}
		}
		return pool.Provider{}, capacityErr
	}
	return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "preflight_rejected", message: "All providers rejected the request"}
}

func (s *Server) selectReservedProvider(candidate pool.Provider, model string, requestID string, estimatedTokens int, state *forwardState) (pool.Provider, *routeError) {
	if reserved, busy := s.reserveSelectedProviderSlot(candidate, state); !reserved {
		routeErr := capacityShedRouteError(model)
		routeErr.providerBusy = busy
		return pool.Provider{}, routeErr
	}
	provider, routeErr := s.preflightCandidate(candidate, requestID, estimatedTokens)
	if routeErr != nil {
		s.releaseQueuedSlotReservation(state)
		if routeErr.entryNotLoaded {
			// The next candidate is tried; exhausted, the buyer gets the
			// answer for a model no provider can serve.
			routeErr = noProviderForModelRouteError(model)
		}
		return pool.Provider{}, routeErr
	}
	return provider, nil
}

func (s *Server) reserveSelectedProviderSlot(provider pool.Provider, state *forwardState) (reserved, busy bool) {
	if s.slotQueue == nil || state == nil || !state.slotReservationsEnabled {
		return true, false
	}
	if provider.ProviderID == "" {
		return false, false
	}
	key := slotKey(provider)
	if state.queuedSlotProviderID == key {
		return true, false
	}
	if state.queuedSlotProviderID != "" {
		s.releaseQueuedSlotReservation(state)
	}
	reserved, busy = s.slotQueue.reserveProviderLive(key, s.liveSlotsFree(provider))
	if !reserved {
		return false, busy || s.demandBelowAdvertisedCapacity(provider)
	}
	state.queuedSlotProviderID = key
	return true, false
}

// demandBelowAdvertisedCapacity reports whether the coordinator's own claims
// on provider (accepted chats in flight, seat leases and queued waiters) leave
// at least one of its advertised SlotsTotal seats for another request. Seat
// reservations are checked against slots_free, which can sit below SlotsTotal
// minus that demand while the Mac still counts chats the coordinator has seen
// finish, so a reservation miss with demand below SlotsTotal is a lagging
// count to wait out in the slot queue, not overflow to shed (#1906).
func (s *Server) demandBelowAdvertisedCapacity(provider pool.Provider) bool {
	if s.pool == nil || s.slotQueue == nil {
		return false
	}
	live, ok := s.pool.ResolveEntry(provider.ProviderID, provider.AssignedID, provider.ServedModelID)
	if !ok || live.SlotsTotal <= 0 {
		return false
	}
	demand := s.pool.ForwardedInFlightFor(provider.ProviderID, provider.AssignedID, provider.ServedModelID) + s.slotQueue.claims(slotKey(provider))
	return demand < live.SlotsTotal
}

// liveSlotsFree is routableSlotsFree as a callback the slot queue evaluates
// under its lock.
func (s *Server) liveSlotsFree(provider pool.Provider) func() int {
	return func() int { return s.routableSlotsFree(provider) }
}

// routableSlotsFree is the provider's live reservable seat count, falling
// back to the selection snapshot when the session is no longer registered
// (the dispatch path rejects that case on its own).
func (s *Server) routableSlotsFree(provider pool.Provider) int {
	if s.pool != nil {
		if free, ok := s.pool.RoutableSlotsFreeFor(provider.ProviderID, provider.AssignedID, provider.ServedModelID); ok {
			return free
		}
	}
	return provider.SlotsFree
}

func poolRouteableSnapshotExpiredAt(snap trustpool.Snapshot, now time.Time) bool {
	if !snap.RouteableExpired && !snap.RouteableUntilUTC.IsZero() && !now.UTC().Before(snap.RouteableUntilUTC.UTC()) {
		return true
	}
	return snap.RouteableExpired
}

func cloneModelClasses(in map[string]config.ModelClassConfig) map[string]config.ModelClassConfig {
	out := make(map[string]config.ModelClassConfig, len(in))
	for name, class := range in {
		out[name] = config.ModelClassConfig{Objective: class.Objective, Members: append([]string(nil), class.Members...), Models: append([]string(nil), class.Models...)}
	}
	return out
}

func (s *Server) resolveModelClass(model string) *config.ModelClassConfig {
	s.routingMu.RLock()
	defer s.routingMu.RUnlock()
	for name, class := range s.modelClasses {
		if strings.EqualFold(name, model) {
			cp := config.ModelClassConfig{Objective: class.Objective, Members: append([]string(nil), class.Members...), Models: append([]string(nil), class.Models...)}
			return &cp
		}
	}
	return nil
}

// snapshotModelClasses returns a read-only clone of the current
// routing.model_classes config. Callers iterate the returned map
// without holding routingMu. Used by handleModels (catalog list)
// and by SetRoutingClasses for diff computation.
func (s *Server) snapshotModelClasses() map[string]config.ModelClassConfig {
	s.routingMu.RLock()
	defer s.routingMu.RUnlock()
	return cloneModelClasses(s.modelClasses)
}

// SetRoutingClasses atomically swaps the routing.model_classes config
// and calls sticky.Map.InvalidateClass for each class whose membership
// shape changed (added, removed, or members differ). Returns the list
// of changed class names + the total number of sticky entries
// invalidated. Empty / nil input is treated as "no classes" — a full
// reset of any prior classes counts as shape changes for those.
//
// Issue #266 T1 — wires the SIGHUP-trigger half of FR-SR-5 paragraph 2
// ("invalidate on class reconfig"). The InvalidateClass primitive
// shipped with PR #263; PR #170 deferred the trigger wiring.
//
// Safe to call concurrently with hot-path readers (resolveModelClass,
// snapshotModelClasses); they take routingMu.RLock while this method
// holds the write lock.
func (s *Server) SetRoutingClasses(next map[string]config.ModelClassConfig) (changedClasses []string, invalidated int) {
	cloned := cloneModelClasses(next)
	s.routingMu.Lock()
	prev := s.modelClasses
	changed := diffModelClasses(prev, cloned)
	s.modelClasses = cloned
	s.routingMu.Unlock()
	if len(changed) == 0 {
		return nil, 0
	}
	if s.stickyMap != nil {
		for _, name := range changed {
			invalidated += s.stickyMap.InvalidateClass(name)
		}
	}
	if s.swarmAffinityMap != nil {
		for _, name := range changed {
			invalidated += s.swarmAffinityMap.InvalidateClass(name)
		}
	}
	return changed, invalidated
}

// diffModelClasses returns the names of classes whose membership
// shape differs between prev and next. Includes: classes added in
// next, classes removed from prev, classes whose Objective changed,
// classes whose Models OR Members slices differ ELEMENT-WISE
// (ordered comparison — `[a,b]` and `[b,a]` are treated as DIFFERENT
// because the upstream cloneModelClasses preserves operator-config
// ordering and the BUILD prompt's class-membership semantics
// reference the YAML-declared order). The returned slice is sorted
// ascending so caller log output is deterministic.
func diffModelClasses(prev, next map[string]config.ModelClassConfig) []string {
	seen := make(map[string]struct{}, len(prev)+len(next))
	var changed []string
	for name, prevClass := range prev {
		if _, ok := seen[name]; ok {
			continue
		}
		seen[name] = struct{}{}
		nextClass, ok := next[name]
		if !ok || !modelClassEqual(prevClass, nextClass) {
			changed = append(changed, name)
		}
	}
	for name := range next {
		if _, ok := seen[name]; ok {
			continue
		}
		seen[name] = struct{}{}
		if _, ok := prev[name]; !ok {
			changed = append(changed, name)
		}
	}
	sort.Strings(changed)
	return changed
}

func modelClassEqual(a, b config.ModelClassConfig) bool {
	if a.Objective != b.Objective {
		return false
	}
	if !stringSliceEqual(a.Models, b.Models) {
		return false
	}
	if !stringSliceEqual(a.Members, b.Members) {
		return false
	}
	return true
}

func stringSliceEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

type modelClassResolution struct {
	class                  *config.ModelClassConfig
	admissionStorePressure bool
	requestCanceled        bool
}

func (s *Server) classForRequestWithBYOMContext(model string, providers []pool.Provider, ctx context.Context) modelClassResolution {
	for _, p := range providers {
		if !modelIDEqual(p.ModelID, model) {
			continue
		}
		if s.providerSlotQueueEligible(p) {
			return modelClassResolution{}
		}
		eligibility := s.byomDefaultPaidRoutingEligibilityWithContext(ctx, p)
		if eligibility.requestCanceled {
			return modelClassResolution{requestCanceled: true}
		}
		if eligibility.storePressure {
			return modelClassResolution{admissionStorePressure: true}
		}
		if eligibility.eligible {
			return modelClassResolution{}
		}
	}
	return modelClassResolution{class: s.resolveModelClass(model)}
}

func (s *Server) providerMatchesRequest(provider pool.Provider, model string, class *config.ModelClassConfig) bool {
	// A pool/ model id matches only a session bound (SPEC-047-R011) to
	// exactly that entry; no served-model-name equivalence applies.
	if poolmanifest.IsPoolModelID(model) {
		return class == nil && provider.ModelAdmissionPoolModelID != "" && provider.ModelAdmissionPoolModelID == model
	}
	if class == nil {
		return modelIDEqual(provider.ModelID, model)
	}
	for _, member := range modelClassMembers(class) {
		if modelIDEqual(provider.ModelID, member) {
			return true
		}
	}
	return false
}

func (s *Server) objectiveForRequest(headers http.Header, class *config.ModelClassConfig) string {
	if class != nil {
		return class.Objective
	}
	switch headers.Get("X-MacProvider-Pref") {
	case "fast", "accurate":
		return headers.Get("X-MacProvider-Pref")
	default:
		s.routingMu.RLock()
		objective := s.defaultObjective
		s.routingMu.RUnlock()
		if objective != "" {
			return objective
		}
		return "default"
	}
}

func (s *Server) SetRoutingDefaultObjective(objective string) (changed bool) {
	if objective == "" {
		objective = "default"
	}
	s.routingMu.Lock()
	defer s.routingMu.Unlock()
	if s.defaultObjective == objective {
		return false
	}
	s.defaultObjective = objective
	return true
}

// SetMinProviderThroughputTPS hot-swaps the public-dispatch throughput floor.
// A value <= 0 disables the skip. This does not change /v1/pool/check
// buyer_serving; the floor is a routing filter only.
func (s *Server) SetMinProviderThroughputTPS(floor float64) (changed bool) {
	s.routingMu.Lock()
	defer s.routingMu.Unlock()
	if s.minProviderThroughput == floor {
		return false
	}
	s.minProviderThroughput = floor
	return true
}

// SetVisionQualifications hot-swaps routing.vision_qualifications on SIGHUP.
// The slice is copied; providerSupportsVision reads it under routingMu.
func (s *Server) SetVisionQualifications(next []config.VisionQualificationConfig) (changed bool) {
	s.routingMu.Lock()
	defer s.routingMu.Unlock()
	if slices.Equal(s.visionQualifications, next) {
		return false
	}
	s.visionQualifications = append([]config.VisionQualificationConfig(nil), next...)
	return true
}

func (s *Server) SetSlotQueueConfig(maxPendingPerProvider int, deadline, pollInterval time.Duration) {
	if maxPendingPerProvider > 0 {
		s.slotQueue = newSlotQueue(maxPendingPerProvider)
	}
	if deadline > 10*time.Second {
		deadline = 10 * time.Second
	}
	if deadline > 0 {
		s.slotQueueDeadline = deadline
	}
	if pollInterval > 0 {
		s.slotQueuePollInterval = pollInterval
	}
}

// sortCandidates delegates to routing.SortCandidatesWithScores. The
// pre-T2 inline 4-branch comparator moved into routing in #266 T2;
// #266 T3c surfaces the balanced-score cache via the returned map so
// downstream consumers (applySticky / applyRandomTiebreak via
// inEpsilonCohort / logRoutingDecisionFullWithCache) can reuse it instead of
// recomputing the FR-SR-8 normative formula O(N) times per request.
//
// Returns nil for non-balanced objectives — the cache is meaningless
// outside the balanced score-map shape, and downstream consumers
// gate on nil to fall through to their own per-objective compute.
func (s *Server) sortCandidates(candidates []pool.Provider, objective string) *objectiveView {
	weights := routing.Weights{Pinned: 1.0, Provisional: s.provisionalWeight}
	balanced := routing.SortCandidatesWithScores(candidates, routing.Objective(objective), weights, nil)
	// SPEC-002-R005 routed throughput: computed once, then only decode-fresh
	// candidates move, among the positions the estimate order gave them.
	weights.Measured = routing.MeasuredThroughputs(candidates, s.perf, s.now())
	if routing.Objective(objective) == routing.ObjectiveBalanced {
		weights.MeasuredBalanced = routing.MeasuredBalancedScores(candidates, weights)
	}
	routing.ReorderMeasured(candidates, routing.Objective(objective), weights)
	return &objectiveView{balanced: balanced, weights: weights}
}

// objectiveView is one selection's objective inputs: the FR-SR-8 balanced
// scores and the weights carrying SPEC-002-R005 routed throughput. The sort,
// sticky judgement, epsilon cohorts and the routing-decision log of one
// selection read the same view. A nil view means estimates only.
type objectiveView struct {
	balanced map[string]float64
	weights  routing.Weights
}

func (v *objectiveView) routingWeights(s *Server) routing.Weights {
	if v == nil {
		return routing.Weights{Pinned: 1.0, Provisional: s.provisionalWeight}
	}
	return v.weights
}

func (v *objectiveView) balancedScores() map[string]float64 {
	if v == nil {
		return nil
	}
	return v.balanced
}

func (s *Server) applyRandomTiebreak(requestID string, candidates []pool.Provider, objective, dailyKey string, view *objectiveView) ([]pool.Provider, int64, float64, string) {
	if !s.tiebreakRandomize || len(candidates) < 2 {
		return candidates, 0, 0, "deterministic"
	}
	cohortEnd := 1
	for cohortEnd < len(candidates) {
		if !s.inEpsilonCohort(candidates[0], candidates[cohortEnd], objective, candidates, view) {
			break
		}
		cohortEnd++
	}
	if cohortEnd < 2 {
		return candidates, 0, 0, "deterministic"
	}
	// dailyKey is the per-request UTC bucket snapshotted in
	// forwardState.dailyKey at request entry; threaded here so retries
	// that span UTC midnight reproduce the first-attempt seed.
	// Empty string falls back to defaultDailyKey() — defensive guard
	// for callers (admin paths, future entry points) that don't yet
	// carry forwardState. Issue #266 T1.
	if dailyKey == "" {
		dailyKey = defaultDailyKey()
	}
	seed := seedForRequestWithKey(requestID, dailyKey)
	rng := mrand.New(mrand.NewSource(seed))
	draw := rng.Float64()
	pick := int(draw * float64(cohortEnd))
	if pick >= cohortEnd {
		pick = cohortEnd - 1
	}
	if pick != 0 {
		candidates[0], candidates[pick] = candidates[pick], candidates[0]
	}
	return candidates, seed, draw, "randomized"
}

func (s *Server) applySticky(requestID string, headers http.Header, model string, class *config.ModelClassConfig, candidates []pool.Provider, view *objectiveView) ([]pool.Provider, string, string) {
	if !s.stickyEnabled || hasPinnedRoute(headers) {
		return candidates, "disabled", ""
	}
	if len(candidates) == 0 {
		return candidates, "miss", "provider_not_candidate"
	}
	key := strings.TrimSpace(headers.Get("X-MacProvider-Internal-Conv"))
	if !strings.HasPrefix(key, "conv:") {
		return candidates, "no_key", ""
	}
	entry, ok, reason := s.stickyLookup(key)
	if !ok {
		s.logRoutingDecisionWithCache(requestID, candidates, s.objectiveForRequest(headers, class), 0, 0, "sticky_miss_"+reason, "", view)
		return candidates, "miss", reason
	}
	for i, candidate := range candidates {
		// SPEC-002-R011: a sticky entry names one (provider, model) entry.
		if candidate.ProviderID != entry.ProviderID || !stickyServedMatch(candidate, entry.ServedModelID) {
			continue
		}
		if i == 0 {
			return candidates, "hit", ""
		}
		if !s.inEpsilonCohort(candidates[0], candidate, s.objectiveForRequest(headers, class), candidates, view) {
			s.logRoutingDecisionWithCache(requestID, candidates, s.objectiveForRequest(headers, class), 0, 0, "sticky_outside_epsilon", candidate.ProviderID, view)
			return candidates, "miss", "outside_epsilon"
		}
		candidates[0], candidates[i] = candidates[i], candidates[0]
		s.logRoutingDecisionWithCache(requestID, candidates, s.objectiveForRequest(headers, class), 0, 0, "sticky_hit", candidate.ProviderID, view)
		return candidates, "hit", ""
	}
	s.logRoutingDecisionWithCache(requestID, candidates, s.objectiveForRequest(headers, class), 0, 0, "sticky_miss_provider_not_candidate", "", view)
	return candidates, "miss", "provider_not_candidate"
}

// stickyLookup delegates to routing/sticky.Map.Lookup. Returns the
// sticky.Entry, a hit boolean, and the FR-SR-3 miss reason
// ("not_found" / "expired") matching the pre-Phase-A inline path.
func (s *Server) stickyLookup(key string) (sticky.Entry, bool, string) {
	res := s.stickyMap.Lookup(key)
	return res.Entry, res.Hit, res.MissReason
}

// stickyStore delegates to routing/sticky.Map.Update. The Update
// implementation has the refresh-path-FIRST guard that the old
// inline code lacked (preventing eviction of unrelated entries
// when refreshing an existing key at MaxEntries — adversarial /
// FULL-IMPL SEC R1 HIGH finding fix). Update also rejects refreshes
// where the supplied accountID differs from the existing entry's
// AccountID (FULL-IMPL adversarial-M5 fix); we log a
// sticky_account_mismatch audit event for ops visibility.
func (s *Server) stickyStore(headers http.Header, provider pool.Provider, modelScope string) {
	s.swarmAffinityStore(headers, provider, modelScope)
	if !s.stickyEnabled || hasPinnedRoute(headers) {
		return
	}
	key := strings.TrimSpace(headers.Get("X-MacProvider-Internal-Conv"))
	if !strings.HasPrefix(key, "conv:") {
		return
	}
	accountID := headers.Get("X-MacProvider-Account")
	mismatch := s.stickyMap.UpdateServed(key, accountID, provider.ProviderID, provider.ServedModelID, modelScope)
	if mismatch && s.stickyMismatchLimiter.allow(key) {
		// Rate-limited per-conversation_key (1 warn / minute / key,
		// bounded entry table). Suppressed warns are dropped, NOT
		// downgraded — under hostile-gateway pressure we don't want
		// even Info-level noise. The audit-event purpose is satisfied
		// by the throttled emission; cross-account refresh refusal
		// remains structurally rejected by sticky.Map.Update.
		s.log.Warn().
			Str("event", "sticky_account_mismatch").
			Str("provider_id", provider.ProviderID).
			Str("model_scope", modelScope).
			Msg("sticky.Map.Update refused refresh: account_id mismatch (existing entry attribution preserved)")
	}
}

// purgeStickyAccount delegates to routing/sticky.Map.PurgeAccount.
// Guards against accidental empty-accountID purge (which would
// wipe every entry with an unset AccountID) per the adversarial
// FULL-IMPL R1 finding.
func (s *Server) purgeStickyAccount(accountID string) int {
	if accountID == "" {
		return 0
	}
	removed := s.stickyMap.PurgeAccount(accountID)
	if s.swarmAffinityMap != nil {
		removed += s.swarmAffinityMap.PurgeAccount(accountID)
	}
	return removed
}

// shouldRetry delegates to routing.ShouldRetry. The pure-policy
// gate moved out of buyer in #266 T2; this wrapper threads the
// Server's per-request inputs (headers, clock, operator-config caps)
// into the explicit ShouldRetryInput so the routing package can be
// unit-tested without spinning up a buyer.Server.
func (s *Server) shouldRetry(r *http.Request, startedAt time.Time, explicitRetries, faultedProviders, status int, err error) bool {
	return routing.ShouldRetry(routing.ShouldRetryInput{
		MaxRetries:             s.maxRetries,
		RequestedRetries:       routing.RetryHeaderLimit(r.Header.Get("X-MacProvider-Retry")),
		HasPinnedRoute:         hasPinnedRoute(r.Header),
		ContextErr:             r.Context().Err(),
		ExplicitRetries:        explicitRetries,
		FaultedProviders:       faultedProviders,
		MaxFaultedPerRequest:   s.maxFaultedPerRequest,
		Now:                    s.now(),
		StartedAt:              startedAt,
		RequestTimeout:         s.requestTimeout,
		RetryPerAttemptTimeout: s.retryPerAttemptTimeout,
		Status:                 status,
		Err:                    err,
	})
}

// routingScores delegates to routing.ObjectiveScores. Moved out of
// buyer in #266 T2; the result is keyed by ProviderID+/+AssignedID
// (matching buyer.routeKey) so callers that look up per-candidate
// scores via p.SortKey() continue to work unchanged.
func (s *Server) routingScores(candidates []pool.Provider, objective string) map[string]float64 {
	return routing.ObjectiveScores(candidates, routing.Objective(objective), routing.Weights{Pinned: 1.0, Provisional: s.provisionalWeight})
}

// inEpsilonCohort delegates to routing.InEpsilonCohort so the
// hot-path epsilon check picks up the fail-closed NaN/±Inf guard
// from routing.WithinRelativeEpsilon. Prior to the FULL-IMPL audit
// fix-pass, server.go had its own inline `withinRelativeEpsilon`
// WITHOUT the non-finite guard — a buggy heartbeat with +Inf
// throughput could bypass the cohort filter via +Inf == +Inf.
//
// `balancedCache` (issue #266 T3c) is the per-request balanced-score
// cache surfaced by sortCandidates; when balanced is the objective
// AND the cache is non-nil, the cohort check reads scores from the
// cache instead of recomputing KeyedBalancedScores at every call.
// Pre-T3c the function recomputed the FR-SR-8 normative formula on
// EVERY epsilon comparison — O(N) per applySticky/applyRandomTiebreak
// iteration. nil cache + balanced objective falls through to a
// freshly-computed map (legacy / test path).
func (s *Server) inEpsilonCohort(top, candidate pool.Provider, objective string, candidates []pool.Provider, view *objectiveView) bool {
	weights := view.routingWeights(s)
	var scoreFn func(pool.Provider) float64
	if objective == "balanced" {
		scores := view.balancedScores()
		if scores == nil {
			scores = routing.KeyedBalancedScores(candidates)
		}
		scoreFn = func(p pool.Provider) float64 { return scores[p.SortKey()] }
	}
	return routing.InEpsilonCohort(top, candidate, routing.Objective(objective), s.tiebreakEpsilon, weights, scoreFn)
}

func defaultDailyKey() string {
	return time.Now().UTC().Format("2006-01-02")
}

func seedForRequestWithKey(requestID, dailyKey string) int64 {
	h := fnv.New64a()
	_, _ = h.Write([]byte(dailyKey))
	_, _ = h.Write([]byte("|"))
	_, _ = h.Write([]byte(requestID))
	return int64(h.Sum64())
}

// routeKeyedFilterCounts maps routing.RejectionReason enum keys to
// the SPEC-004 §7 'filtered_counts' string keys (model_mismatch,
// context_too_small, breaker_held, busy, quota_blocked, etc.).
// Returns nil when the input is empty so LogRoutingDecision omits
// the field per its "empty optional" contract.
func routeKeyedFilterCounts(counts map[routing.RejectionReason]int) map[string]int {
	if len(counts) == 0 {
		return nil
	}
	out := make(map[string]int, len(counts))
	for k, v := range counts {
		var key string
		switch k {
		case routing.ReasonExcluded:
			key = "excluded_retry"
		case routing.ReasonModelMismatch:
			// ProviderMatchesRequest combines model/class + FR-P5
			// state. Pre-Phase-C the inline loop conflated both
			// rejections; SPEC-004 §7 names them separately
			// (model_mismatch / not_ready). The combined reason
			// maps to model_mismatch here since the spec does not
			// require splitting and the pre-Phase-C log did the
			// same.
			key = "model_mismatch"
		case routing.ReasonContextTooSmall:
			key = "context_too_small"
		case routing.ReasonTier2HashMismatch:
			key = "tier2_hash_mismatch"
		case routing.ReasonTier2HashRequired:
			key = "tier2_hash_required"
		case routing.ReasonTier2EncryptedLeg:
			key = "tier2_encrypted_leg"
		case routing.ReasonTier2Attestation:
			key = "tier2_attestation"
		case routing.ReasonQuotaBlocked:
			key = "quota_blocked"
		case routing.ReasonReceiptKeyMissing:
			key = "receipt_key_missing"
		case routing.ReasonCatalogMaterialMissing:
			key = "catalog_material_missing" // SPEC-022-R002 R-2.7, distinct from a missing receipt key
		case routing.ReasonPoolNotMember:
			key = "pool_not_member" // SPEC-042 R005: distinct so pool-isolation drops are observable, not "other"
		case routing.ReasonPoolProviderCapability:
			key = "pool_provider_capability_unsatisfied" // SPEC-042 R010: provider-side positive capability advertisement missing
		case routing.ReasonPoolBinaryTooOld:
			key = "pool_binary_too_old" // SPEC-042 R004/R010: under-version pool member, observable distinctly
		case routing.ReasonBYOMNonSettlement:
			key = "byom_non_settlement"
		case routing.ReasonProviderThroughputFloor:
			key = "provider_throughput_floor"
		case routing.ReasonShardGroupNotAuthorized:
			key = "shard_group_not_authorized" // SPEC-051-R016/R028
		default:
			key = "other"
		}
		out[key] += v
	}
	return out
}

// logRoutingDecisionFullWithCache emits the SPEC-004 §7 routing
// decision log. Issue #266 T3c: callers in the main-
// selection path pass the balanced-score cache surfaced from
// sortCandidates so the SPEC-004 §7 candidate_set values reuse the
// already-computed map instead of recomputing KeyedBalancedScores
// at log-emit time. nil cache falls through to ObjectiveScores
// (which recomputes — used by retry / sticky-miss log paths that
// don't share the cache).
func (s *Server) logRoutingDecisionFullWithCache(requestID string, preFilterCount int, filteredCounts map[string]int, candidates []pool.Provider, objective string, seed int64, draw float64, reason, chosen string, view *objectiveView) {
	if chosen == "" && len(candidates) > 0 {
		chosen = candidates[0].ProviderID
	}
	weights := view.routingWeights(s)
	scores := routing.ObjectiveScoresWithCache(candidates, routing.Objective(objective), weights, view.balancedScores())
	set := make([]routing.CandidateLogEntry, 0, len(candidates))
	var chosenAssignedID string
	for _, p := range candidates {
		set = append(set, routing.ProviderToCandidateLogEntry(p, scores[p.SortKey()], weights))
		if p.ProviderID == chosen && chosenAssignedID == "" {
			chosenAssignedID = p.AssignedID
		}
	}
	tiebreakMode := ""
	switch reason {
	case "deterministic":
		tiebreakMode = "deterministic"
	case "randomized":
		tiebreakMode = "random_epsilon"
	}
	beforeCount := preFilterCount
	if beforeCount == 0 {
		beforeCount = len(candidates)
	}
	routing.LogRoutingDecision(s.log, routing.Decision{
		RequestID:                   requestID,
		Objective:                   objective,
		CandidateCountBeforeFilters: beforeCount,
		CandidateCountAfterFilters:  len(candidates),
		FilteredCounts:              filteredCounts,
		CandidateSet:                set,
		TiebreakMode:                tiebreakMode,
		TiebreakEpsilon:             s.tiebreakEpsilon,
		RandomSeed:                  seed,
		RandomDraw:                  draw,
		ChosenProviderID:            chosen,
		ChosenAssignedID:            chosenAssignedID,
		LegacyReason:                reason,
	})
}

// logRoutingDecisionWithCache is the short-form routing decision log —
// the sticky-path log emitters (hit / outside-epsilon / miss) thread
// the balanced-score cache through it so the FR-SR-8 normative
// formula doesn't recompute at every sticky log emission under
// balanced+sticky enabled. Issue #266 T3 R1 CODE audit LOW fix
// (closes the perf-cache integration gap in applySticky).
func (s *Server) logRoutingDecisionWithCache(requestID string, candidates []pool.Provider, objective string, seed int64, draw float64, reason, chosen string, view *objectiveView) {
	s.logRoutingDecisionFullWithCache(requestID, 0, nil, candidates, objective, seed, draw, reason, chosen, view)
}

// retryDecisionAttrs carries the per-attempt FR-SR-17 / SPEC-004 §7
// retry/preflight metadata threaded into the routing-decision log
// when the request is on a retry attempt past the first. Each field
// corresponds to a `routing.Decision` field of the same name. Issue
// #266 T1 — closes the "FR-SR-17 reproducibility log half-empty on
// retries" gap noted in PR #263's deferred follow-ups.
type retryDecisionAttrs struct {
	AttemptIndex    int    // 1-indexed attempt number (1 = first attempt)
	RetryCount      int    // count of explicit retries (state.explicitRetries)
	Retried         int    // count of additional provider attempts beyond first
	RetryReason     string // why this retry fired (e.g. "stream_timeout", "queue_full")
	PreflightResult string // last preflight check result, if any
}

// preflightLabel returns the SPEC-004 §7 PreflightResult label for a
// retry-attempt's routing-decision log. At afterAdvance time the
// just-selected provider has already PASSED preflight inside
// selectProviderExcluding (else selectProviderExcluding would have
// returned a routeError and afterAdvance would not fire). So the
// label is deterministic from request-time preflight-applicability:
// "accepted" when preflight actually ran, "not_applicable" when it
// was skipped because the estimate was below the threshold OR no
// preflight function was wired. Issue #266 T1 R1 audit MEDIUM fix
// (PreflightResult was previously empty on retries).
func (s *Server) preflightLabel(estimatedTokens int) string {
	if s.preflight == nil || estimatedTokens <= s.preflightThreshold {
		return "not_applicable"
	}
	return "accepted"
}

// logRoutingDecisionRetry emits the SPEC-004 §7 routing-decision log
// for a retry-attempt's post-advance provider selection, populating
// the per-attempt FR-SR-17 fields. `chosen` is the newly-selected
// provider for this attempt; `candidates` is the single-provider
// slice the existing retry-log call sites pass to keep the schema
// consistent. legacyReason is the back-compat `reason` string the
// pre-issue-#266 retry log used (e.g. "retry_2"), so log consumers
// keying off the legacy field keep working.
func (s *Server) logRoutingDecisionRetry(requestID string, candidates []pool.Provider, objective string, chosen string, legacyReason string, attrs retryDecisionAttrs) {
	if chosen == "" && len(candidates) > 0 {
		chosen = candidates[0].ProviderID
	}
	scores := s.routingScores(candidates, objective)
	weights := routing.Weights{Pinned: 1.0, Provisional: s.provisionalWeight}
	weights.Measured = routing.MeasuredThroughputs(candidates, s.perf, s.now())
	if routing.Objective(objective) == routing.ObjectiveBalanced {
		weights.MeasuredBalanced = routing.MeasuredBalancedScores(candidates, weights)
	}
	set := make([]routing.CandidateLogEntry, 0, len(candidates))
	var chosenAssignedID string
	for _, p := range candidates {
		set = append(set, routing.ProviderToCandidateLogEntry(p, scores[p.SortKey()], weights))
		if p.ProviderID == chosen && chosenAssignedID == "" {
			chosenAssignedID = p.AssignedID
		}
	}
	routing.LogRoutingDecision(s.log, routing.Decision{
		RequestID:                   requestID,
		Objective:                   objective,
		CandidateCountBeforeFilters: len(candidates),
		CandidateCountAfterFilters:  len(candidates),
		CandidateSet:                set,
		TiebreakEpsilon:             s.tiebreakEpsilon,
		ChosenProviderID:            chosen,
		ChosenAssignedID:            chosenAssignedID,
		AttemptIndex:                attrs.AttemptIndex,
		RetryCount:                  attrs.RetryCount,
		Retried:                     attrs.Retried,
		RetryReason:                 attrs.RetryReason,
		PreflightResult:             attrs.PreflightResult,
		LegacyReason:                legacyReason,
	})
}

func modelClassMembers(class *config.ModelClassConfig) []string {
	if class == nil {
		return nil
	}
	if len(class.Models) > 0 {
		return class.Models
	}
	return class.Members
}

// gatewayStreamDeadlineHeader is the gateway's absolute stream_ceiling deadline
// (Unix ms) for a plain streaming request. The gateway cuts the stream there
// and the coordinator sees the cut as a buyer cancel; the request_log row then
// carries error_code request_timeout so it is not read as an unexplained 200
// (SPEC-002 FR-P11a). Honored only with an authenticated gateway account.
const gatewayStreamDeadlineHeader = "X-MacProvider-Internal-Stream-Deadline-Unix-Ms"

const requestTimeoutErrorCode = "request_timeout"

// gatewayStreamDeadlineSkew tolerates the gateway's cancel reaching the
// coordinator just before its own clock passes the deadline.
const gatewayStreamDeadlineSkew = time.Second

// gatewayStreamDeadlineReached reports whether attempt is a buyer cancel the
// gateway made at its stream_ceiling; cancelledAt is when the cancel arrived. It only labels the row: the terminal
// state stays buyer_cancel, decided by the message, not the code.
func gatewayStreamDeadlineReached(attempt requestLogAttempt, deadline, cancelledAt time.Time) bool {
	return !deadline.IsZero() && attempt.ErrorCode == "" &&
		terminalStateFromAttempt(http.StatusOK, attempt.Error, "") == billing.TerminalStateBuyerCancel &&
		!cancelledAt.Before(deadline.Add(-gatewayStreamDeadlineSkew))
}

func hasInternalRoutingHeader(headers http.Header) bool {
	for key, values := range headers {
		lowerKey := strings.ToLower(key)
		// SPEC-042 R002: X-MacProvider-Pool is gateway-owned authority metadata
		// (like X-MacProvider-Account) — it selects Trusted Pool routing and
		// MUST NOT be honored on direct buyer traffic that lacks the internal
		// gateway bearer, or a client could self-select pool capacity.
		if lowerKey != "x-macprovider-account" && lowerKey != "x-macprovider-pool" && !strings.HasPrefix(lowerKey, "x-macprovider-internal-") {
			continue
		}
		for _, value := range values {
			if strings.TrimSpace(value) != "" {
				return true
			}
		}
	}
	return false
}

func effectiveMaxOutputTokens(headers http.Header) (int, bool, error) {
	values := headers.Values(effectiveMaxOutputTokensHeader)
	if len(values) == 0 {
		return 0, false, nil
	}
	if len(values) != 1 {
		return 0, false, errors.New("multiple authenticated output limits")
	}
	raw := strings.TrimSpace(values[0])
	limit, err := strconv.ParseInt(raw, 10, strconv.IntSize)
	if err != nil || limit < 0 {
		return 0, false, errors.New("invalid authenticated output limit")
	}
	return int(limit), true, nil
}

func setProviderMaxOutputTokensHeader(dst, src http.Header) {
	if limit, ok, err := effectiveMaxOutputTokens(src); err == nil && ok {
		dst.Set(providerMaxOutputTokensHeader, strconv.Itoa(limit))
	}
}

// internalBearerAuthorized guards the `/internal/routing` and
// `/internal/sticky` paths the gateway calls upstream. It accepts ONLY
// the gateway_service_token (M3-2 / SECU-4 / codex PR #73 HIGH-1). The
// legacy operator_key fallback is removed by PR #87 item 3 after the
// 30-day clean-cutover gate documented in the M3-2 tracker. The audit-log
// line continues to emit `event=internal_bearer_accepted key=service_token`
// for continuity with the operator's existing journald watchers.
func (s *Server) internalBearerAuthorized(headers http.Header) bool {
	return s.internalBearerAuthorizedRemote(headers, "")
}

// internalBearerAuthorizedRemote is the variant called from request
// handlers that have a *http.Request available, so the audit-log line
// can carry the originating address. The non-remote variant calls this
// with an empty string for legacy in-band call sites that only have
// headers (e.g., the buyer routing-eligibility check).
func (s *Server) internalBearerAuthorizedRemote(headers http.Header, remoteAddr string) bool {
	return s.internalBearerAuthorizedFull(headers, remoteAddr, "")
}

func (s *Server) internalBearerAuthorizedFull(headers http.Header, remoteAddr, path string) bool {
	kind := auth.GatewayInternalBearerMatches(headers, s.gatewayServiceToken)
	if kind == auth.BearerKindNone {
		return false
	}
	s.log.Info().
		Str("event", "internal_bearer_accepted").
		Str("key", kind.String()).
		Str("path", path).
		Str("remote_addr", remoteAddr).
		Msg("internal bearer accepted")
	return true
}

func (s *Server) validatePinnedProviderForRequest(p pool.Provider, model string, estimatedTokens int, unavailableMessage string, class *config.ModelClassConfig, poolRequiresSettlementEnforce bool) (pool.Provider, *routeError) {
	admissionCtx, admissionCancel := newRouteSnapshotDispatchContext(context.Background())
	defer admissionCancel()
	return s.validatePinnedProviderForRequestWithState(p, model, estimatedTokens, unavailableMessage, class, poolRequiresSettlementEnforce, admissionCtx, nil)
}

func (s *Server) validatePinnedProviderForRequestWithState(p pool.Provider, model string, estimatedTokens int, unavailableMessage string, class *config.ModelClassConfig, poolRequiresSettlementEnforce bool, admissionCtx context.Context, state *forwardState) (pool.Provider, *routeError) {
	if !s.providerMatchesRequest(p, model, class) {
		return pool.Provider{}, &routeError{status: http.StatusNotFound, code: "model_not_found", message: "Pinned provider serves different model"}
	}
	poolView := state.poolRouteView()
	byomEligibility := s.byomPaidRoutingEligibilityForRoute(admissionCtx, p, poolView)
	if !byomEligibility.eligible {
		if byomEligibility.requestCanceled {
			return pool.Provider{}, requestCanceledRouteError()
		}
		if byomEligibility.storePressure {
			return pool.Provider{}, routeSnapshotPressureRouteError(unavailableMessage)
		}
		return pool.Provider{}, byomNonSettlementRouteError(model)
	}
	// #768 self-route preflight gate. The pinned/self-route path bypasses
	// routing.EligibleCandidates entirely, so the floor must be re-applied here
	// or a hard pin would be a hole straight through the public routing gate.
	if !s.providerMeetsModelVersionFloor(p) {
		return pool.Provider{}, &routeError{
			status:  http.StatusServiceUnavailable,
			code:    "model_version_floor_unmet",
			message: "Pinned provider `" + p.ProviderID + "` runs a binary below the minimum version required for model `" + p.ModelID + "` (>= " + s.modelVersionFloorFor(p) + ").",
			typ:     "server_error",
		}
	}
	// SPEC-022 R-2.4/R-2.5: like the #768 floor above, the enforce-mode
	// receipt-key gate must be re-applied on the pinned/self-route path —
	// it bypasses routing.EligibleCandidates, so without this a hard pin
	// routes to a provider whose route snapshot is guaranteed to fail
	// pre-dispatch (500 route_snapshot_failed) instead of a clean 503.
	// Observe mode / nil store => settlementEnforceMode()==false => no-op.
	// SPEC-022-R002 R-2.7 (#1689) rides the same gate: no Tier-2 material.
	if s.settlementEnforceMode() && s.routeSnapshotUnsatisfiable(p) != 0 {
		if poolRequiresSettlementEnforce {
			return pool.Provider{}, poolSettlementModeUnsatisfiedRouteError()
		}
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "no_provider_available", message: unavailableMessage}
	}
	if p.MaxContextTokens < estimatedTokens {
		return pool.Provider{}, &routeError{status: http.StatusRequestEntityTooLarge, code: "context_exceeds_capacity", message: pinnedContextOverflowMessage(p.MaxContextTokens)}
	}
	if !routingEligibleForRoute(p, poolView) {
		if providerForRoute(p, poolView).SlotQueueEligible() {
			return pool.Provider{}, capacityShedRouteErrorWithLegacy(model, unavailableMessage)
		}
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "no_provider_available", message: unavailableMessage}
	}
	if s.slotQueue != nil && s.slotQueue.blocksProvider(slotKey(p), s.liveSlotsFree(p)) {
		return pool.Provider{}, capacityShedRouteErrorWithLegacy(model, unavailableMessage)
	}
	if s.tier2ProviderExcludedForRoute(p, poolView) {
		return pool.Provider{}, &routeError{
			status:  http.StatusBadRequest,
			code:    "tier2_hard_pin_predicate_failed",
			message: "Hard-pinned provider `" + p.ProviderID + "` does not satisfy enabled Tier-2 predicates.",
			typ:     "invalid_request",
		}
	}
	s.rememberLegacyModelAdmissionRouteExpectation(state, p, byomEligibility)
	return p, nil
}

func (s *Server) preflightCandidate(provider pool.Provider, requestID string, estimatedTokens int) (pool.Provider, *routeError) {
	if estimatedTokens <= s.preflightThreshold || s.preflight == nil {
		return provider, nil
	}
	result, ok, err := s.preflight(provider, requestID, estimatedTokens, s.preflightTimeout)
	if err != nil || !ok {
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "preflight_rejected", message: "Provider preflight timed out"}
	}
	if !result.Accepted && s.entryModelNotLoaded(provider, result.Reason, requestID) {
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "no_provider_available", message: "Provider preflight: model not loaded", entryNotLoaded: true}
	}
	if !result.Accepted {
		msg := "Provider rejected preflight"
		if result.Reason != "" {
			msg += ": " + result.Reason
		}
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "preflight_rejected", message: msg}
	}
	return provider, nil
}

func (s *Server) trySelectQueuedProvider(ctx context.Context, requestID, model string, candidates []pool.Provider, headers http.Header, class *config.ModelClassConfig, dailyKey string, estimatedTokens int, state *forwardState, waiterKind slotWaiterKind) (pool.Provider, *routeError, bool) {
	if s.slotQueue == nil || state == nil || len(candidates) == 0 {
		return pool.Provider{}, nil, false
	}
	ordered := append([]pool.Provider(nil), candidates...)
	objective := s.objectiveForRequest(headers, class)
	view := s.sortCandidates(ordered, objective)
	ordered, stickyResult, stickyMissReason := s.applySticky(requestID, headers, model, class, ordered, view)
	swarmResult := ""
	if stickyResult != "hit" {
		ordered, swarmResult, _ = s.applySwarmAffinity(requestID, headers, model, class, ordered, view)
	}
	seed, draw, reason := int64(0), float64(0), "sticky_hit"
	if swarmResult == "hit" && stickyResult != "hit" {
		reason = "swarm_hit"
	}
	if stickyResult != "hit" && swarmResult != "hit" {
		ordered, seed, draw, reason = s.applyRandomTiebreak(requestID, ordered, objective, dailyKey, view)
	}
	deadline := s.slotQueueDeadline
	if deadline <= 0 {
		deadline = slotQueueDefaultDeadline
	}
	pollInterval := s.slotQueuePollInterval
	if pollInterval <= 0 {
		pollInterval = slotQueueDefaultPollInterval
	}
	waitCtx, cancel := context.WithTimeout(ctx, deadline)
	defer cancel()
	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()
	lastPreflightErr := (*routeError)(nil)
	poolSettlementUnsatisfied := false
	queueWait := time.Duration(0)
	tried := map[string]struct{}{}
	queueCandidates := make([]poolQueueCandidate, 0, len(ordered))
	for _, candidate := range ordered {
		queueCandidates = append(queueCandidates, poolQueueCandidate{providerID: slotKey(candidate), slotsTotal: candidate.SlotsTotal})
	}
	queueFull := false
	for len(tried) < len(queueCandidates) {
		waiter, ok := s.slotQueue.enterBestWithKind(queueCandidates, tried, waiterKind)
		if !ok {
			if len(tried) == 0 {
				return pool.Provider{}, nil, false
			}
			queueFull = true
			break
		}
		queueSegmentStart := time.Now()
		for {
			provider, status := s.pollQueuedProviderWithContext(waitCtx, waiter, model, class, estimatedTokens, state)
			switch status {
			case queuedProviderAvailable:
				s.slotQueue.leave(waiter)
				queueWait += time.Since(queueSegmentStart)
				state.queueWait = queueWait
				selected, routeErr := s.preflightCandidate(provider, requestID, estimatedTokens)
				if routeErr != nil {
					s.slotQueue.releaseReservation(slotKey(provider))
					if routeErr.entryNotLoaded {
						routeErr = noProviderForModelRouteError(model)
					}
					lastPreflightErr = routeErr
					tried[slotKey(provider)] = struct{}{}
					goto nextQueueCandidate
				}
				state.queuedSlotProviderID = slotKey(provider)
				state.stickyResult = stickyResult
				state.stickyMissReason = stickyMissReason
				// SPEC-002-R007: the slot queue keeps its own order.
				state.routeDecision = &routeDecision{basis: routing.BasisFallback, scope: "slot_queue", inputTokens: estimatedTokens, candidates: len(candidates)}
				s.logRoutingDecisionFullWithCache(requestID, len(candidates), map[string]int{"busy": len(candidates)}, []pool.Provider{provider}, objective, seed, draw, "slot_queue_"+reason, provider.ProviderID, view)
				return selected, nil, true
			case queuedProviderTerminal:
				s.slotQueue.leave(waiter)
				queueWait += time.Since(queueSegmentStart)
				tried[waiter.providerID] = struct{}{}
				goto nextQueueCandidate
			case queuedProviderPoolSettlementUnsatisfied:
				s.slotQueue.leave(waiter)
				queueWait += time.Since(queueSegmentStart)
				poolSettlementUnsatisfied = true
				tried[waiter.providerID] = struct{}{}
				goto nextQueueCandidate
			case queuedProviderAdmissionStorePressure:
				s.slotQueue.leave(waiter)
				queueWait += time.Since(queueSegmentStart)
				state.queueWait = queueWait
				return pool.Provider{}, routeSnapshotPressureRouteError("No provider available for model " + model), true
			case queuedProviderRequestCanceled:
				s.slotQueue.leave(waiter)
				queueWait += time.Since(queueSegmentStart)
				state.queueWait = queueWait
				return pool.Provider{}, requestCanceledRouteError(), true
			default:
			}
			select {
			case <-waitCtx.Done():
				s.slotQueue.leave(waiter)
				queueWait += time.Since(queueSegmentStart)
				state.queueWait = queueWait
				if errors.Is(waitCtx.Err(), context.Canceled) {
					return pool.Provider{}, requestCanceledRouteError(), true
				}
				return pool.Provider{}, capacityShedRouteError(model), true
			case <-ticker.C:
			}
		}
	nextQueueCandidate:
	}
	if lastPreflightErr != nil {
		state.queueWait = queueWait
		return pool.Provider{}, lastPreflightErr, true
	}
	if poolSettlementUnsatisfied {
		state.queueWait = queueWait
		return pool.Provider{}, poolSettlementModeUnsatisfiedRouteError(), true
	}
	state.queueWait = queueWait
	if queueFull {
		return pool.Provider{}, capacityShedRouteError(model), true
	}
	return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "no_provider_available", message: "No provider available for model " + model}, true
}

type queuedProviderStatus int

const (
	queuedProviderWait queuedProviderStatus = iota
	queuedProviderAvailable
	queuedProviderTerminal
	queuedProviderPoolSettlementUnsatisfied
	queuedProviderAdmissionStorePressure
	queuedProviderRequestCanceled
)

func (s *Server) pollQueuedProvider(waiter *slotWaiter, model string, class *config.ModelClassConfig, estimatedTokens int, state *forwardState) (pool.Provider, queuedProviderStatus) {
	return s.pollQueuedProviderWithContext(context.Background(), waiter, model, class, estimatedTokens, state)
}

func (s *Server) pollQueuedProviderWithContext(ctx context.Context, waiter *slotWaiter, model string, class *config.ModelClassConfig, estimatedTokens int, state *forwardState) (pool.Provider, queuedProviderStatus) {
	if !s.slotQueue.head(waiter) {
		return pool.Provider{}, queuedProviderWait
	}
	for _, provider := range s.pool.EntrySnapshot() {
		if slotKey(provider) != waiter.providerID {
			continue
		}
		// SPEC-042 R005: the queue stores only providerID, so a same-ID
		// reconnect polled here may no longer be a pool member (e.g. revoked
		// while queued). Re-apply the pool-membership gate off the snapshot
		// captured at selection so a non-member is never served off the queue.
		if state != nil && state.poolID != "" && !state.poolMembers[provider.ProviderID] {
			return pool.Provider{}, queuedProviderTerminal
		}
		if state != nil && state.poolID != "" && !poolProviderSupportsTrustedPools(provider) {
			return pool.Provider{}, queuedProviderTerminal
		}
		// SPEC-051-R016/R028: a group head is reserved off the queue only while
		// the selection's shard route still authorizes it, with its active
		// members re-checked live; without a captured route it never is.
		var shardRoute shardGroupRoute
		if state != nil {
			shardRoute = state.shardRoute
		}
		if !shardRoute.routable(provider) {
			return pool.Provider{}, queuedProviderTerminal
		}
		// SPEC-042 R004/R010: same reason as the #768 per-model floor below —
		// a same-ID reconnect below the pool's binary floor must not be served
		// off the queue. Uses the floor from the selection snapshot.
		if state != nil && state.poolID != "" && !poolBinaryFloorMet(provider.BinaryVersion, state.poolMinBinaryVersion) {
			return pool.Provider{}, queuedProviderTerminal
		}
		poolModelClass := class
		if state != nil && state.poolModelClass != nil {
			poolModelClass = state.poolModelClass
		}
		if state != nil && state.poolID != "" && !poolModelAllowed(model, poolModelClass, state.poolModelAllowlist) {
			return pool.Provider{}, queuedProviderTerminal
		}
		pollReq := chatRequest{Model: model}
		if state != nil {
			pollReq.Model = state.requestedModel
			if pollReq.Model == "" {
				pollReq.Model = model
			}
			pollReq.multiTurnToolHistory = state.multiTurnToolHistory
		}
		if state != nil && state.poolID != "" && unsupportedMultiTurnNativeCandidate(pollReq, provider, tier2.Default().ModelIDs, poolModelClass) {
			return pool.Provider{}, queuedProviderTerminal
		}
		if state != nil && state.multiTurnToolHistory && !providerToolGrammarEligible(provider) {
			return pool.Provider{}, queuedProviderTerminal
		}
		if !providerServesModelOutput(provider) {
			return pool.Provider{}, queuedProviderTerminal
		}
		// SPEC-042-R014 (c): a same-ID reconnect of another class is terminal.
		if state != nil && state.engineClass != "" && providerEngineClass(provider) != state.engineClass {
			return pool.Provider{}, queuedProviderTerminal
		}
		// SPEC-019 §1a: a same-ID reconnect on a CLI without non-strict
		// json_schema support is terminal.
		if state != nil && !providerSupportsToolSelection(provider, state.toolSelection) {
			return pool.Provider{}, queuedProviderTerminal
		}
		if state != nil && state.hasVision && !s.providerSupportsVision(provider) {
			return pool.Provider{}, queuedProviderTerminal
		}
		if state != nil && state.nonStrictJSONSchema && !providerAcceptsNonStrictJSONSchema(provider.BinaryVersion) {
			return pool.Provider{}, queuedProviderTerminal
		}
		if s.poolSettlementModeUnsatisfied(state) {
			return pool.Provider{}, queuedProviderPoolSettlementUnsatisfied
		}
		if !s.providerMatchesRequest(provider, model, class) {
			return pool.Provider{}, queuedProviderTerminal
		}
		if provider.IsCustomVerificationTier() {
			return pool.Provider{}, queuedProviderTerminal
		}
		// SPEC-042-R005 site (2): the same pool-scoped sandbox view the
		// candidate and pinned paths use, so a valid external-runtime member
		// can recover a seat through the queue.
		routeProvider := providerForRoute(provider, state.poolRouteView())
		if !routeProvider.CapacityEligible() || s.tier2ProviderExcludedForRoute(provider, state.poolRouteView()) || !s.checkQuota(provider) {
			return pool.Provider{}, queuedProviderTerminal
		}
		if !routeProvider.RoutingEligible() {
			if routeProvider.SlotQueueEligible() {
				return pool.Provider{}, queuedProviderWait
			}
			return pool.Provider{}, queuedProviderTerminal
		}
		admissionCtx, admissionCancel := newRouteSnapshotDispatchContext(ctx)
		byomEligibility := s.byomPaidRoutingEligibilityForRoute(admissionCtx, provider, state.poolRouteView())
		admissionCancel()
		if byomEligibility.requestCanceled {
			return pool.Provider{}, queuedProviderRequestCanceled
		}
		if byomEligibility.storePressure {
			return pool.Provider{}, queuedProviderAdmissionStorePressure
		}
		if !byomEligibility.eligible || provider.MaxContextTokens < estimatedTokens {
			return pool.Provider{}, queuedProviderTerminal
		}
		// #768 audit R1 (security+architect MEDIUM): the waiter stores only
		// providerID, so the provider polled here may not be the one that
		// passed slotQueueCandidates — a same-ID reconnect below the
		// per-model floor must not be served off the queue.
		if !s.providerMeetsModelVersionFloor(provider) {
			return pool.Provider{}, queuedProviderTerminal
		}
		if !s.providerMeetsRoutingQuality(provider) {
			return pool.Provider{}, queuedProviderTerminal
		}
		// SPEC-022 R-2.4/R-2.5: re-check the enforce-mode receipt-key gate at
		// poll time. Like the #768 floor above, the waiter stores only
		// providerID, so a same-ID reconnect that lost its active receipt key
		// must not be served off the queue (its route snapshot would fail
		// pre-dispatch). Observe / nil store => no-op. SPEC-022-R002 R-2.7
		// (#1689) rides the same gate: no Tier-2 route-snapshot material.
		if s.settlementEnforceMode() && s.routeSnapshotUnsatisfiable(provider) != 0 {
			if state != nil && state.poolRequiresSettlementEnforce {
				return pool.Provider{}, queuedProviderPoolSettlementUnsatisfied
			}
			return pool.Provider{}, queuedProviderTerminal
		}
		if !routeProvider.RoutingEligible() {
			return pool.Provider{}, queuedProviderTerminal
		}
		if !s.slotQueue.reserveHead(waiter, s.liveSlotsFree(provider)) {
			return pool.Provider{}, queuedProviderWait
		}
		s.rememberLegacyModelAdmissionRouteExpectation(state, provider, byomEligibility)
		return provider, queuedProviderAvailable
	}
	return pool.Provider{}, queuedProviderTerminal
}

func (s *Server) slotQueueCandidates(providers []pool.Provider, excluded routing.Excluded, checker *eligibilityCtx) []pool.Provider {
	if checker != nil && !checker.PoolAllowsRequestedModel() {
		return nil
	}
	out := make([]pool.Provider, 0, len(providers))
	var view poolRouteView
	if checker != nil {
		view = checker.poolView
	}
	for _, provider := range providers {
		if excluded.Has(provider.SortKey()) || !s.providerSlotQueueEligible(providerForRoute(provider, view)) {
			continue
		}
		// SPEC-051-R016/R028: the queue re-derives the routing gates by hand,
		// so the shard group gate applies here too.
		if checker == nil || !checker.shardGroups.routable(provider) {
			continue
		}
		if !s.providerMatchesRequest(provider, checker.model, checker.class) || !checker.ProviderContextSufficient(provider) {
			continue
		}
		// SPEC-042 R005: the slot queue re-derives the routing gate by hand,
		// so the pool-membership gate must be re-applied here too or a
		// non-member could be queued for and eventually served a pool request.
		if !checker.ProviderInPool(provider) {
			continue
		}
		if !checker.ProviderSupportsTrustedPools(provider) {
			continue
		}
		// SPEC-042 R004/R010: re-apply the pool binary floor by hand too, so an
		// under-version member is never queued for the pool's traffic.
		if !checker.ProviderMeetsPoolBinaryFloor(provider) {
			continue
		}
		// The slot queue re-derives the public routing gate list by hand; the
		// #768 floor has to be re-applied here or a below-floor provider would
		// still be queued for (and eventually served) the model it is too old
		// to run.
		if !checker.ProviderMeetsModelVersionFloor(provider) {
			continue
		}
		if !checker.ProviderMeetsRoutingQuality(provider) {
			continue
		}
		// SPEC-022 R-2.4/R-2.5: re-apply the enforce-mode receipt-key gate
		// here too — the slot queue re-derives the routing gate by hand, so
		// without this an empty-receipt-key provider would be queued for and
		// eventually served a model whose route snapshot cannot be recorded.
		if !checker.ProviderHasSettlementReceiptKey(provider) {
			continue
		}
		reason, _ := checker.Tier2Decision(provider)
		if reason != 0 || !checker.QuotaPermits(provider) {
			continue
		}
		out = append(out, provider)
	}
	return out
}

func (s *Server) wholesaleReservationOverflowQueueCandidates(queuedCandidates, racedCandidates []pool.Provider) []pool.Provider {
	queueOverflow := make([]pool.Provider, 0, len(queuedCandidates)+len(racedCandidates))
	seen := make(map[string]struct{}, len(queuedCandidates)+len(racedCandidates))
	for _, candidate := range queuedCandidates {
		key := candidate.SortKey()
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		queueOverflow = append(queueOverflow, candidate)
	}
	for _, candidate := range racedCandidates {
		if !s.providerSlotQueueOverflowEligible(candidate) {
			continue
		}
		key := candidate.SortKey()
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		queueOverflow = append(queueOverflow, candidate)
	}
	return queueOverflow
}

func (s *Server) splitQueuedCandidates(candidates []pool.Provider, queueReservationOverflow bool) ([]pool.Provider, []pool.Provider) {
	if s.slotQueue == nil {
		return candidates, nil
	}
	normal := make([]pool.Provider, 0, len(candidates))
	queued := make([]pool.Provider, 0, len(candidates))
	for _, provider := range candidates {
		var slotsFree int
		if s.slotQueue.blocksProvider(slotKey(provider), func() int {
			slotsFree = s.routableSlotsFree(provider)
			return slotsFree
		}) {
			// A positive SlotsFree provider blocked only by coordinator-local
			// reservations represents same-moment demand beyond advertised
			// capacity. Public traffic sheds that overflow immediately.
			// Wholesale traffic may queue it because upstream provider
			// integrations prefer bounded capacity waits over retry churn.
			// When coordinator-owned demand is still below SlotsTotal the
			// block is a slots_free count that lags the Mac, not overflow,
			// so the request waits for the seat (#1906).
			if slotsFree <= 0 || s.slotQueue.hasStandardWaiters(slotKey(provider)) || queueReservationOverflow || s.demandBelowAdvertisedCapacity(provider) {
				queued = append(queued, provider)
			}
			continue
		}
		normal = append(normal, provider)
	}
	return normal, queued
}

func (s *Server) providerSlotQueueEligible(provider pool.Provider) bool {
	return provider.SlotQueueEligible()
}

func (s *Server) providerSlotQueueOverflowEligible(provider pool.Provider) bool {
	return provider.CapacityEligible() &&
		provider.State == pool.StateReady &&
		provider.SlotsTotal > 0 &&
		provider.SlotsFree > 0
}

func (s *Server) releaseQueuedSlotReservation(state *forwardState) {
	if state == nil || state.queuedSlotProviderID == "" || s.slotQueue == nil {
		return
	}
	s.slotQueue.releaseReservation(state.queuedSlotProviderID)
	state.queuedSlotProviderID = ""
}

// noteProviderAcceptedRequest drops the coordinator-local slot lease once
// the selected Mac has the chat (WS relay started, or HTTP headers returned).
// It also consumes one slot on the pool snapshot so a sibling select cannot
// reuse stale slots_free before the next heartbeat. Occupancy after this is
// the consumed snapshot plus provider state_update, not a second coordinator
// lease held for the rest of the stream. A prior attempt's consumed slot is
// restored first so failover/retry cannot leave the last Mac busy.
func (s *Server) noteProviderAcceptedRequest(state *forwardState) {
	if state == nil {
		return
	}
	s.restoreConsumedForwardedSlot(state)
	state.acceptedOnUnconfirmedOccupancy = false
	if s.pool != nil {
		provider := state.provider
		if provider.ProviderID == "" && state.queuedSlotProviderID != "" {
			if got, ok := s.resolveSlotKey(state.queuedSlotProviderID); ok {
				provider = got
				state.provider = got
			}
		}
		if provider.ProviderID != "" && provider.AssignedID != "" {
			// otherReserved counts sibling dispatches holding a seat lease on
			// this provider: chats the Mac may already be running that the
			// coordinator has not yet counted in flight.
			consume := func(otherReserved int) {
				if ok, unconfirmed, booked := s.pool.ConsumeForwardedSlotBooked(provider.ProviderID, provider.AssignedID, provider.ServedModelID); ok {
					state.acceptedOnUnconfirmedOccupancy = unconfirmed || otherReserved > 0
					state.slotConsumedOnAccept = true
					state.consumedProviderID = provider.ProviderID
					state.consumedAssignedID = provider.AssignedID
					state.consumedServedModelID = booked
				}
			}
			if s.slotQueue != nil && state.queuedSlotProviderID != "" {
				// Consume and lease release in one slot-queue critical
				// section: a sibling selector must never count this chat as
				// both a consumed seat and a live reservation (#1906).
				leaseProviderID := state.queuedSlotProviderID
				s.slotQueue.releaseReservationAfter(leaseProviderID, func(otherReserved int) {
					if leaseProviderID != slotKey(provider) {
						otherReserved = 0
					}
					consume(otherReserved)
				})
				state.queuedSlotProviderID = ""
				return
			}
			consume(0)
		}
	}
	s.releaseQueuedSlotReservation(state)
}

func (s *Server) restoreConsumedForwardedSlot(state *forwardState) {
	if s == nil || s.pool == nil || state == nil || !state.slotConsumedOnAccept {
		return
	}
	providerID := state.consumedProviderID
	assignedID := state.consumedAssignedID
	servedModelID := state.consumedServedModelID
	if providerID == "" {
		providerID = state.provider.ProviderID
		assignedID = state.provider.AssignedID
		servedModelID = state.provider.ServedModelID
	}
	if providerID != "" && assignedID != "" {
		s.pool.RestoreForwardedSlotFor(providerID, assignedID, servedModelID)
	}
	s.dropConsumedForwardedSlot(state)
}

func (s *Server) dropConsumedForwardedSlot(state *forwardState) {
	if state == nil {
		return
	}
	state.slotConsumedOnAccept = false
	state.consumedProviderID = ""
	state.consumedAssignedID = ""
	state.consumedServedModelID = ""
}

// requeueAfterQueueFull reports whether a provider error_queue_full refusal
// may send the request back to the same provider's slot queue: while other
// forwarded chats are open there (the next to finish clears the queue-full
// hold), or when the refused attempt was accepted against occupancy the Mac
// had not yet confirmed. In that case the refusal is a chat the coordinator
// already saw finish but the Mac has not retired, and the Mac's next ready
// report clears the hold even after every other chat finished. A refusal of
// a dispatch made against Mac-confirmed free seats with nothing in flight is
// a full node and sheds. Call it after the refusal is recorded.
func (s *Server) requeueAfterQueueFull(r *http.Request, state *forwardState) bool {
	if state == nil || hasPinnedRoute(r.Header) || s.pool == nil {
		return false
	}
	if s.pool.ForwardedInFlightFor(state.provider.ProviderID, state.provider.AssignedID, state.provider.ServedModelID) == 0 && !state.acceptedOnUnconfirmedOccupancy {
		return false
	}
	now := s.now()
	if state.queueFullRequeueUntil.IsZero() {
		deadline := s.slotQueueDeadline
		if deadline <= 0 {
			deadline = slotQueueDefaultDeadline
		}
		state.queueFullRequeueUntil = now.Add(deadline)
	}
	return now.Before(state.queueFullRequeueUntil)
}

// markForwardedSlotFull records a provider error_queue_full refusal. The
// refused attempt never ran, so its accept-consumed seat returns to the
// coordinator count in the same pool update that raises the queue-full hold.
func (s *Server) markForwardedSlotFull(state *forwardState) {
	if s == nil || state == nil {
		return
	}
	if s.pool != nil {
		providerID := state.provider.ProviderID
		assignedID := state.provider.AssignedID
		servedModelID := state.provider.ServedModelID
		if state.slotConsumedOnAccept && state.consumedProviderID != "" {
			providerID = state.consumedProviderID
			assignedID = state.consumedAssignedID
			servedModelID = state.consumedServedModelID
		}
		if providerID != "" && assignedID != "" {
			s.pool.MarkForwardedSlotFullFor(providerID, assignedID, servedModelID, state.slotConsumedOnAccept)
		}
	}
	s.dropConsumedForwardedSlot(state)
}

func (s *Server) reconcileForwardedSlotAvailable(state *forwardState) {
	if s == nil || s.pool == nil || state == nil {
		return
	}
	if state.slotReservationsEnabled && state.queuedSlotProviderID != "" {
		defer s.releaseQueuedSlotReservation(state)
	}
	if state.slotConsumedOnAccept {
		// Restore the one consumed slot. Do not republish the route-time
		// slots_free snapshot — that over-admits when the Mac already
		// decremented occupancy.
		s.restoreConsumedForwardedSlot(state)
		return
	}
	provider := state.provider
	// A further warm-set member's seats are its own and come back with its
	// next heartbeat; the session-level hint below describes the primary.
	if provider.ProviderID == "" || provider.AssignedID == "" || provider.SlotsTotal <= 0 || furtherWarmEntry(provider) {
		return
	}
	slotsFree := provider.SlotsFree
	if slotsFree <= 0 {
		slotsFree = 1
	}
	if slotsFree > provider.SlotsTotal {
		slotsFree = provider.SlotsTotal
	}
	s.pool.MarkForwardedSlotAvailable(provider.ProviderID, provider.AssignedID, slotsFree)
}

func validatePinnedProvider(p pool.Provider, model string, estimatedTokens int, unavailableMessage string) (pool.Provider, *routeError) {
	if !modelIDEqual(p.ModelID, model) {
		return pool.Provider{}, &routeError{status: http.StatusNotFound, code: "model_not_found", message: "Pinned provider serves different model"}
	}
	if p.MaxContextTokens < estimatedTokens {
		return pool.Provider{}, &routeError{status: http.StatusRequestEntityTooLarge, code: "context_exceeds_capacity", message: pinnedContextOverflowMessage(p.MaxContextTokens)}
	}
	if !p.RoutingEligible() {
		return pool.Provider{}, &routeError{status: http.StatusServiceUnavailable, code: "no_provider_available", message: unavailableMessage}
	}
	return p, nil
}

// hasAvailableSlot reports providers occupying a routable slot. Used by
// observability sites that branch on HashStatus and need to count
// mismatched/uncatalogued providers (which RoutingEligible excludes from
// routing entirely). Bearer-less duplicates are excluded here too —
// they hold a slot but are never legitimate.
//
// For routing decisions, use pool.Provider.RoutingEligible() — that is the
// single authority on whether a provider may receive traffic.
func hasAvailableSlot(p pool.Provider) bool {
	if !p.CapacityEligible() {
		return false
	}
	return (p.State == pool.StateReady || p.State == pool.StateBusy) && p.SlotsFree > 0
}

func (s *Server) tier2ProviderExcluded(p pool.Provider) bool {
	cfg := s.tier2Config()
	return s.tier2ProviderExcludedForConfig(p, cfg)
}

func (s *Server) tier2ProviderExcludedForConfig(p pool.Provider, cfg config.Tier2Config) bool {
	if s.tier2ProviderExcludedStatus(s.effectiveHashStatus(p, cfg), cfg) {
		return true
	}
	if cfg.RequireEncryptedLeg && !p.EncryptedLeg {
		return true
	}
	if cfg.RequireAttestation && p.AttestationStatus != pool.AttestationStatusAttested {
		return true
	}
	return false
}

func (s *Server) tier2ProviderExcludedStatus(status pool.HashStatus, cfg config.Tier2Config) bool {
	if !tier2.ModelHashActive(cfg) {
		return false
	}
	return tier2.IsHashPredicateFailure(status, cfg.RequireHashVerified)
}

func (s *Server) effectiveHashStatus(p pool.Provider, cfg config.Tier2Config) pool.HashStatus {
	if !tier2.ModelHashActive(cfg) {
		return p.HashStatus
	}
	// Admission and heartbeat verification bind this status to the session's
	// admitted signed autotune row. Empty remains unverified; buyer routing
	// must never reconstruct authority from the independent Tier-2 catalog.
	if p.HashStatus == "" {
		return pool.HashStatusUncatalogued
	}
	return p.HashStatus
}

func (s *Server) checkQuota(provider pool.Provider) bool {
	return s.admission == nil || s.admission.CheckQuota(provider)
}

// eligibilityCtx adapts buyer.Server's per-request state to the
// routing.EligibilityChecker interface so routing.EligibleCandidates
// can apply SPEC-002 + SPEC-004 FR-SR-18 composition gates without
// importing buyer-internal types. Phase C step 2 wiring.
type eligibilityCtx struct {
	// Largest advertised window among this request's context-refused candidates.
	contextRejectedCapacity      int
	s                            *Server
	state                        *forwardState
	routeAdmissionCtx            context.Context
	byomAdmissionStorePressure   bool
	byomAdmissionRequestCanceled bool
	model                        string
	class                        *config.ModelClassConfig
	estimatedTokens              int
	tier2Cfg                     config.Tier2Config
	// settlementEnforce is snapshotted ONCE at checker construction
	// (like tier2Cfg) so the EligibilityChecker contract "config
	// snapshots MUST NOT change mid-loop" holds across the per-provider
	// pass. False (the zero value) means observe / unavailable-store →
	// the receipt-key gate is a no-op, so any eligibilityCtx built
	// without setting it keeps pre-fix selection.
	settlementEnforce bool

	// SPEC-042 R005 tenant isolation. poolID is "" for global (poolless)
	// requests -- the zero value -- so ProviderInPool returns true for
	// every provider and selection stays byte-identical to pre-SPEC-042.
	// When a request selects a pool, poolID is set and poolMembers is the
	// consistent membership snapshot (member provider IDs) captured
	// together with poolGeneration (SPEC-042 R003 single-read rule). The
	// request path populates these only after coordinator-side buyer
	// authorization and routeability checks, so selected-pool requests fail
	// closed before quota/model routing when the snapshot is unavailable.
	poolID         string
	poolMembers    map[string]bool
	poolGeneration uint64
	// poolMinBinaryVersion is the selected pool's minimum provider binary
	// version floor (SPEC-042 R004), captured from the SAME consistent
	// snapshot as poolMembers/poolGeneration. "" means no floor -> the
	// ProviderMeetsPoolBinaryFloor gate is inert.
	poolMinBinaryVersion string
	// poolModelAllowlist is the selected pool's manifest request-model
	// allowlist. Empty means no allowlist -> inert.
	poolModelAllowlist []string
	// poolModelClass is the original class used for the request-half pool
	// authorization gate. It can differ from class when SPEC-018 narrows
	// selection for multi-turn tool history.
	poolModelClass *config.ModelClassConfig
	// poolView carries the SPEC-042-R004 external-runtime predicate inputs of
	// the same snapshot. Zero for global requests.
	poolView poolRouteView
	// shardGroups carries the SPEC-051-R028 inputs of the same snapshot. Zero
	// for global requests, which no shard group head may serve.
	shardGroups shardGroupRoute

	legacyModelAdmissionRouteGenerations map[string]uint64

	// routeSnapshotRejections is non-nil only during one eligibleCandidates
	// pass. It holds the exact reason the ProviderHasSettlementReceiptKey
	// gate rejected each provider for, keyed by SortKey, so that pass can
	// report each provider under its own reason.
	routeSnapshotRejections map[string]routing.RejectionReason
}

// ProviderMatchesRequest combines the model/class match and the
// SPEC-002 FR-P5 RoutingEligible() state check. The pre-Phase-C
// inline loop combined these two with `||` short-circuit
// (`!matches || !eligible → continue`), so the new helper reports
// either failure as ReasonModelMismatch to preserve byte identity.
func (c *eligibilityCtx) ProviderMatchesRequest(p pool.Provider) bool {
	return c.s.providerMatchesRequest(p, c.model, c.class) && routingEligibleForRoute(p, c.poolView)
}

func (c *eligibilityCtx) ProviderBYOMSettlementEligible(p pool.Provider) bool {
	eligibility := c.s.byomDefaultPaidRoutingEligibilityWithContext(c.routeAdmissionCtx, p)
	if eligibility.requestCanceled {
		c.byomAdmissionRequestCanceled = true
	}
	if eligibility.storePressure {
		c.byomAdmissionStorePressure = c.byomAdmissionStorePressure || c.pressuredProviderWouldDispatch(p)
	}
	if eligibility.eligible && eligibility.hasLegacyProviderRouteGeneration {
		if c.legacyModelAdmissionRouteGenerations == nil {
			c.legacyModelAdmissionRouteGenerations = map[string]uint64{}
		}
		c.legacyModelAdmissionRouteGenerations[p.SortKey()] = eligibility.legacyProviderRouteGeneration
	}
	return eligibility.eligible
}

func (c *eligibilityCtx) pressuredProviderWouldDispatch(p pool.Provider) bool {
	if !c.ProviderMeetsModelVersionFloor(p) || !c.ProviderMeetsRoutingQuality(p) || c.RouteSnapshotRejection(p) != 0 || !c.ProviderContextSufficient(p) {
		return false
	}
	if reason, _ := c.Tier2Decision(p); reason != 0 {
		return false
	}
	return c.QuotaPermits(p)
}

func (c *eligibilityCtx) rememberSelectedProvider(p pool.Provider) {
	if c == nil || c.s == nil || c.state == nil {
		return
	}
	generation, ok := c.legacyModelAdmissionRouteGenerations[p.SortKey()]
	c.s.rememberLegacyModelAdmissionRouteExpectation(c.state, p, modelAdmissionPaidRoutingEligibility{
		eligible:                         ok,
		legacyProviderRouteGeneration:    generation,
		hasLegacyProviderRouteGeneration: ok,
	})
}

// ProviderMeetsModelVersionFloor delegates to the shared #768 gate. See
// Server.providerMeetsModelVersionFloor.
func (c *eligibilityCtx) ProviderMeetsModelVersionFloor(p pool.Provider) bool {
	return c.s.providerMeetsModelVersionFloor(p)
}

func (c *eligibilityCtx) ProviderMeetsRoutingQuality(p pool.Provider) bool {
	return c.s.providerMeetsRoutingQuality(p)
}

func (c *eligibilityCtx) ProviderContextSufficient(p pool.Provider) bool {
	sufficient := p.MaxContextTokens >= c.estimatedTokens
	if !sufficient && p.MaxContextTokens > c.contextRejectedCapacity {
		c.contextRejectedCapacity = p.MaxContextTokens
	}
	return sufficient
}

// Tier2Decision mirrors the inline tier2 branch in the pre-Phase-C
// loop: hash status first (mismatch / invalid vs required), then
// encrypted-leg requirement, then attestation requirement. Logging
// side effects (LogHashRequiredProviderExcluded /
// LogEncryptedLegRequiredMissing) are preserved verbatim so the
// audit trail does not regress.
func (c *eligibilityCtx) Tier2Decision(p pool.Provider) (routing.RejectionReason, pool.HashStatus) {
	hashStatus := c.s.effectiveHashStatus(p, c.tier2Cfg)
	// A pool-model candidate's identity is its SPEC-047-R011 binding, so an
	// uncatalogued status does not exclude it on that pool's route.
	if c.poolView.poolModelCandidate(p) && (hashStatus == pool.HashStatusUncatalogued || hashStatus == pool.HashStatusCatalogUnavailable) {
		hashStatus = pool.HashStatusVerified
	}
	if c.s.tier2ProviderExcludedStatus(hashStatus, c.tier2Cfg) {
		if hashStatus == pool.HashStatusMismatch || hashStatus == pool.HashStatusInvalid {
			return routing.ReasonTier2HashMismatch, hashStatus
		}
		if c.tier2Cfg.RequireHashVerified && (hashStatus == pool.HashStatusUncatalogued || hashStatus == pool.HashStatusCatalogUnavailable) {
			tier2.LogHashRequiredProviderExcluded(c.s.log, p.ProviderID, p.AssignedID, p.ModelID, p.ModelHash, hashStatus)
		}
		return routing.ReasonTier2HashRequired, hashStatus
	}
	if c.tier2Cfg.RequireEncryptedLeg && !p.EncryptedLeg {
		tier2.LogEncryptedLegRequiredMissing(c.s.log, p.ProviderID, p.AssignedID, p.ModelID)
		return routing.ReasonTier2EncryptedLeg, hashStatus
	}
	if c.tier2Cfg.RequireAttestation && p.AttestationStatus != pool.AttestationStatusAttested {
		return routing.ReasonTier2Attestation, hashStatus
	}
	return 0, hashStatus
}

func (c *eligibilityCtx) QuotaPermits(p pool.Provider) bool {
	return c.s.checkQuota(p)
}

// ProviderInPool implements the SPEC-042 R005 tenant-isolation gate. For a
// global (poolless) request poolID is "" and every provider is a member, so
// this returns true and selection is byte-identical to pre-SPEC-042. For a
// pool request it returns true iff the provider is in the consistent
// membership snapshot captured for that pool (poolMembers), which already
// excludes revoked members (SPEC-042 R003).
func (c *eligibilityCtx) ProviderInPool(p pool.Provider) bool {
	if c.poolID == "" {
		return true
	}
	return c.poolMembers[p.ProviderID]
}

// ProviderSupportsTrustedPools implements the provider-side half of
// SPEC-042-R010 positive pool-capability negotiation. Global traffic is inert;
// pool traffic requires the current provider session to advertise support.
func (c *eligibilityCtx) ProviderSupportsTrustedPools(p pool.Provider) bool {
	if c.poolID == "" {
		return true
	}
	return poolProviderSupportsTrustedPools(p)
}

func poolProviderSupportsTrustedPools(p pool.Provider) bool {
	return p.TrustedPoolV1
}

// ProviderMeetsPoolBinaryFloor implements the SPEC-042 R004/R010 provider-half
// gate: a pool member is eligible only if its reported binary_version meets the
// pool's minimum. Inert for global requests (poolID == "") and for pools with
// no floor configured (poolMinBinaryVersion == ""), so poolless/floorless
// selection is byte-identical. Evaluated only after ProviderInPool, so a
// non-member is never reported here (membership dominates).
func (c *eligibilityCtx) ProviderMeetsPoolBinaryFloor(p pool.Provider) bool {
	if c.poolID == "" {
		return true
	}
	return poolBinaryFloorMet(p.BinaryVersion, c.poolMinBinaryVersion)
}

// PoolAllowsRequestedModel implements the SPEC-042 R004/R010 request-half gate:
// a selected pool with a manifest model allowlist accepts only requests whose
// requested model is in the allowlist. For class aliases, the request also
// passes when every member of the resolved class is allowlisted; a partial
// allowlist fails closed so an alias cannot widen the pool's model policy.
func (c *eligibilityCtx) PoolAllowsRequestedModel() bool {
	if c == nil || c.poolID == "" {
		return true
	}
	class := c.poolModelClass
	if class == nil {
		class = c.class
	}
	return poolModelAllowed(c.model, class, c.poolModelAllowlist)
}

func poolModelAllowed(model string, class *config.ModelClassConfig, allowlist []string) bool {
	if len(allowlist) == 0 {
		return true
	}
	members := modelClassMembers(class)
	if len(members) == 0 {
		for _, allowed := range allowlist {
			if modelIDEqual(allowed, model) {
				return true
			}
		}
		return false
	}
	for _, member := range members {
		memberAllowed := false
		for _, allowed := range allowlist {
			if modelIDEqual(allowed, member) {
				memberAllowed = true
				break
			}
		}
		if !memberAllowed {
			return false
		}
	}
	return true
}

// poolBinaryFloorMet reports whether providerVersion satisfies a pool binary
// floor. An empty floor is inert (always met). A non-empty floor requires the
// provider version to parse and be >= the floor via the coordinator's single
// canonical comparator; an empty or unparseable provider version is treated as
// below the floor (fail-safe, mirroring the #768 malformed-version posture and
// the global admission floor).
//
// TRUST NOTE (money-path audit, accepted carry): providerVersion is the
// provider's self-reported binary_version from the hello handshake — an
// unauthenticated advertisement, the SAME signal the #768 model-version floor
// already trusts. It is NOT the SPEC-020 signed release evidence R004 ultimately
// requires, so a compromised already-admitted member could spoof it. Membership
// (authenticated SPEC-003 identity, creator-admitted) is the primary boundary;
// this floor is a secondary predicate. When coordinator-held verified binary
// evidence exists, swap the compared value here — the rails are unchanged. See
// docs/design/spec-042-v0.1-slice-pool-binary-floor.md §7.
func poolBinaryFloorMet(providerVersion, floor string) bool {
	if floor == "" {
		return true
	}
	cmp, ok := versionfloor.Compare(providerVersion, floor)
	return ok && cmp >= 0
}

// poolGenerationStale implements the SPEC-042 R005 generation fence for the
// select->dispatch window: it reports whether the selected pool's membership
// generation advanced since the consistent snapshot was captured at
// selection. A change (e.g. the selected provider was revoked in that window,
// or membership otherwise mutated) means the candidate may no longer be a
// valid member, so the caller MUST fail closed with a retryable
// pool_state_stale and re-select against fresh membership rather than
// dispatch. Inert for global requests (poolGenSet false) and when the pool
// feature is off.
func (s *Server) poolGenerationStale(state *forwardState) bool {
	if state == nil || !state.poolGenSet || s.trustPools == nil {
		return false
	}
	return s.trustPools.Generation(state.poolID) != state.poolGeneration
}

func (s *Server) poolSettlementModeUnsatisfied(state *forwardState) bool {
	return state != nil && state.poolRequiresSettlementEnforce && !s.settlementEnforceMode()
}

func poolSettlementModeUnsatisfiedRouteError() *routeError {
	return &routeError{
		status:  http.StatusServiceUnavailable,
		code:    "pool_settlement_mode_unsatisfied",
		message: "No pool member satisfies the required settlement mode",
	}
}

// ProviderHasSettlementReceiptKey drops providers that can never have a
// route snapshot recorded under enforce mode (SPEC-022 R-2.4/R-2.5). It
// mirrors the pre-dispatch guard in route_snapshot.go
// (`len(provider.ReceiptPubkey) == 0` under enforce) but at the
// candidate-eligibility layer, so routing never selects a box whose
// route snapshot is guaranteed to fail. In observe mode — or whenever
// the settlement store/config is unavailable, captured as
// settlementEnforce == false — it returns true for every provider so
// observe / default selection stays byte-identical to pre-fix.
//
// SPEC-022-R002 R-2.7 (#1689) is the same kind of precondition: a session
// whose served model has no Tier-2 route-snapshot material fails the same
// pre-dispatch guard, so it is dropped here too (RouteSnapshotRejection).
// It is the routing filter's gate: only during an eligibleCandidates pass does
// it record the provider's exact rejection reason.
func (c *eligibilityCtx) ProviderHasSettlementReceiptKey(p pool.Provider) bool {
	reason := c.RouteSnapshotRejection(p)
	if reason == 0 {
		return true
	}
	c.s.logRouteSnapshotExcluded(p, reason)
	if c.routeSnapshotRejections != nil {
		c.routeSnapshotRejections[p.SortKey()] = reason
	}
	return false
}

// RouteSnapshotRejection is the pure typed verdict of the route-snapshot
// gate for p under this request's settlement mode: 0 when a route snapshot
// can be recorded. It records and logs nothing, so probes (the store-pressure
// check) can ask it without touching a pass's telemetry.
func (c *eligibilityCtx) RouteSnapshotRejection(p pool.Provider) routing.RejectionReason {
	if !c.settlementEnforce {
		return 0
	}
	return routeSnapshotRejection(p)
}

// eligibleCandidates runs routing.EligibleCandidates and reports each
// route-snapshot rejection under the exact reason the gate recorded for that
// provider: the filter counts every ProviderHasSettlementReceiptKey rejection
// as ReasonReceiptKeyMissing, and those the gate recorded as R-2.7 move to
// ReasonCatalogMaterialMissing. Eligibility is untouched.
func (s *Server) eligibleCandidates(providers []pool.Provider, excluded routing.Excluded, checker *eligibilityCtx) routing.FilterResult {
	checker.routeSnapshotRejections = map[string]routing.RejectionReason{}
	providers, shardRejected := checker.shardGroups.filter(providers, excluded)
	result := routing.EligibleCandidates(providers, excluded, pool.Provider.SortKey, checker)
	if shardRejected > 0 {
		result.Counts[routing.ReasonShardGroupNotAuthorized] += shardRejected
	}
	rejections := checker.routeSnapshotRejections
	checker.routeSnapshotRejections = nil
	for _, reason := range rejections {
		if reason != routing.ReasonCatalogMaterialMissing || result.Counts[routing.ReasonReceiptKeyMissing] == 0 {
			continue
		}
		result.Counts[routing.ReasonReceiptKeyMissing]--
		if result.Counts[routing.ReasonReceiptKeyMissing] == 0 {
			delete(result.Counts, routing.ReasonReceiptKeyMissing)
		}
		result.Counts[routing.ReasonCatalogMaterialMissing]++
	}
	return result
}

// routeSnapshotRejection is the one pure evaluator of the route-snapshot
// preconditions recordRouteSnapshot enforces: ReasonReceiptKeyMissing (no
// active receipt key, SPEC-022 R-2.4/R-2.5) or ReasonCatalogMaterialMissing
// (no Tier-2 route-snapshot material for the served model, R-2.7,
// catalogMaterialMissing — the predicate dispatch shares); 0 when both hold.
// Callers gate it on enforce mode.
func routeSnapshotRejection(p pool.Provider) routing.RejectionReason {
	if len(p.ReceiptPubkey) == 0 {
		return routing.ReasonReceiptKeyMissing
	}
	if catalogMaterialMissing(p) {
		return routing.ReasonCatalogMaterialMissing
	}
	return 0
}

// routeSnapshotUnsatisfiable is routeSnapshotRejection plus the operator log
// line, for the single-provider paths (pinned route, slot-queue poll).
func (s *Server) routeSnapshotUnsatisfiable(p pool.Provider) routing.RejectionReason {
	reason := routeSnapshotRejection(p)
	s.logRouteSnapshotExcluded(p, reason)
	return reason
}

func (s *Server) logRouteSnapshotExcluded(p pool.Provider, reason routing.RejectionReason) {
	switch reason {
	case routing.ReasonReceiptKeyMissing:
		s.logReceiptKeyExcluded(p)
	case routing.ReasonCatalogMaterialMissing:
		s.log.Debug().
			Str("event", "catalog_material_missing_excluded").
			Str("provider_id", p.ProviderID).
			Str("assigned_id", p.AssignedID).
			Str("model_id", p.ModelID).
			Msg("provider excluded from covered paid routing: no Tier-2 route-snapshot material for the served model")
	}
}

// logReceiptKeyExcluded is the operator-visible signal that supply exists
// but is unsettleable under enforce (empty active receipt key), mirroring
// the model_version_floor_excluded event. It is fired at every exclusion
// site (main filter, pinned, slot-queue admission, slot-queue poll) so the
// exclusion is observable even on the all-candidates-filtered 503 path,
// where the aggregate routing_decision log is not emitted for ANY reason (a
// pre-existing cross-cutting gap). Per-provider/per-request, hence debug;
// the request-level aggregate is the 503 no_provider_available envelope.
func (s *Server) logReceiptKeyExcluded(p pool.Provider) {
	s.log.Debug().
		Str("event", "receipt_key_missing_excluded").
		Str("provider_id", p.ProviderID).
		Str("assigned_id", p.AssignedID).
		Str("model_id", p.ModelID).
		Msg("provider excluded from covered paid routing: no active settlement receipt key")
}

// settlementEnforceMode reports whether verified-model settlement is in
// `enforce` mode right now, reading the SAME (store, SettlementConfig,
// VerifiedModelSettlementMode) source the pre-dispatch route-snapshot
// guard uses (route_snapshot.go), so the eligibility filter and the
// fail-closed backstop cannot diverge. A nil billing store (settlement
// not wired) reports false — observe-equivalent, no new exclusions.
func (s *Server) settlementEnforceMode() bool {
	store, _, _ := s.billingState()
	if store == nil {
		return false
	}
	settlementCfg := store.SettlementConfig(config.Default().Settlement)
	return billing.VerifiedModelSettlementMode(settlementCfg) == billing.RouteSnapshotModeEnforce
}

func poolSettlementRequiresEnforce(mode string) bool {
	return strings.TrimSpace(mode) == billing.RouteSnapshotModeEnforce
}

func modelIDEqual(a, b string) bool {
	// Catalog-key ↔ served HF-id equivalence via rate-card normalization
	// (issue #900). EqualFold alone rejects openai/gpt-oss-20b against
	// mlx-community/gpt-oss-20b-MXFP4-Q8 even though pricing already
	// collapses both to the same catalog key.
	return billing.ModelsEquivalent(a, b)
}

func (s *Server) zeroTokenFault(end providerws.InferenceResponseEnd, finishReason string) bool {
	completionTokens, ok := completionTokens(end.Usage)
	if !ok || completionTokens != 0 {
		return false
	}
	switch finishReason {
	case "stop", "length":
		return false
	default:
		return true
	}
}

func completionTokens(raw json.RawMessage) (int, bool) {
	if len(raw) == 0 {
		return 0, false
	}
	var usage struct {
		CompletionTokens *int `json:"completion_tokens"`
	}
	if err := json.Unmarshal(raw, &usage); err != nil || usage.CompletionTokens == nil {
		return 0, false
	}
	return *usage.CompletionTokens, true
}

func tokenPointersFromChatResponse(body []byte) (*int64, *int64, *int64) {
	var resp struct {
		Usage json.RawMessage `json:"usage"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		return nil, nil, nil
	}
	return tokenPointersFromUsageObject(resp.Usage)
}

func tokenPointersFromUsageObject(raw json.RawMessage) (*int64, *int64, *int64) {
	if len(raw) == 0 {
		return nil, nil, nil
	}
	var usage struct {
		PromptTokens       *int64          `json:"prompt_tokens"`
		CachedPromptTokens json.RawMessage `json:"cached_prompt_tokens"`
		CompletionTokens   *int64          `json:"completion_tokens"`
	}
	if err := json.Unmarshal(raw, &usage); err != nil {
		return nil, nil, nil
	}
	cachedPromptTokens := cachedPromptTokensPointer(usage.CachedPromptTokens)
	return usage.PromptTokens, cachedPromptTokens, usage.CompletionTokens
}

func cachedPromptTokensPointer(raw json.RawMessage) *int64 {
	if len(raw) == 0 {
		return nil
	}
	if bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		invalid := int64(-1)
		return &invalid
	}
	var value int64
	if err := json.Unmarshal(raw, &value); err != nil {
		invalid := int64(-1)
		return &invalid
	}
	return &value
}

func mergeStreamUsagePointers(currentPrompt, currentCached, currentCompletion, nextPrompt, nextCached, nextCompletion *int64) (*int64, *int64, *int64) {
	if nextPrompt == nil && nextCached == nil && nextCompletion == nil {
		return currentPrompt, currentCached, currentCompletion
	}
	prompt := nextPrompt
	if prompt == nil {
		prompt = currentPrompt
	}
	completion := nextCompletion
	if completion == nil {
		completion = currentCompletion
	}
	cached := nextCached
	if cached == nil {
		cached = currentCached
	}
	if invalidCachedPromptTokens(currentCached, currentPrompt) || invalidCachedPromptTokens(cached, prompt) {
		invalid := int64(-1)
		return prompt, &invalid, completion
	}
	return prompt, cached, completion
}

func invalidCachedPromptTokens(cachedPromptTokens, promptTokens *int64) bool {
	if cachedPromptTokens == nil {
		return false
	}
	cached := *cachedPromptTokens
	return cached < 0 || promptTokens == nil || cached > *promptTokens
}

func (s *Server) estimatedCompletionTokensFromBytes(n int) *int64 {
	return estimatedCompletionTokensFromBytes(n, s.tier2Config().OutputBytesPerTokenCeiling)
}

func (s *Server) observedCompletionTokensFromBytes(n int) *int64 {
	if n <= 0 {
		zero := int64(0)
		return &zero
	}
	return s.estimatedCompletionTokensFromBytes(n)
}

// nonStreamLedgerCompletionEstimate is the completion estimate a successful
// non-streaming attempt records. A provider-reported completion is bounded by
// the response's generated text; an unreported one keeps the
// tier2.output_bytes_per_token_ceiling estimate (SPEC-005 §5.3, §6.8).
func nonStreamLedgerCompletionEstimate(r *http.Request, completionTokens, estimate *int64, body []byte) *int64 {
	if completionTokens == nil {
		return estimate
	}
	return reportedCompletionCeiling(r, generatedText(body, false))
}

func estimatedCompletionTokensFromBytes(n, bytesPerToken int) *int64 {
	if n <= 0 {
		return nil
	}
	if bytesPerToken <= 0 {
		bytesPerToken = 4
	}
	tokens := int64((n + bytesPerToken - 1) / bytesPerToken)
	if tokens < 1 {
		tokens = 1
	}
	if tokens > maxRequestLogUsageTokens {
		tokens = maxRequestLogUsageTokens
	}
	return &tokens
}

func tokenPointersFromSSE(line []byte) (*int64, *int64, *int64) {
	text := strings.TrimSpace(string(line))
	if !strings.HasPrefix(text, "data:") {
		return nil, nil, nil
	}
	payload := strings.TrimSpace(strings.TrimPrefix(text, "data:"))
	if payload == "" || payload == "[DONE]" {
		return nil, nil, nil
	}
	return tokenPointersFromChatResponse([]byte(payload))
}

// streamingRequestOutputHardByteCeiling bounds a stream at 8 bytes per token
// of the body's max_tokens. When the body sets max_tokens, the gateway's
// authenticated output limit caps it: the gateway clamps max_tokens into that
// header and forwards the body unchanged (SPEC-006 v0.9.84), so a body value
// above the limit, or too large to validate, must not loosen or disable this
// provider over-generation tripwire. A body without max_tokens takes the
// header limit; with neither there is no ceiling.
func streamingRequestOutputHardByteCeiling(body []byte, headers http.Header) int64 {
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.UseNumber()
	var req struct {
		MaxTokens *json.Number `json:"max_tokens"`
	}
	if err := dec.Decode(&req); err != nil {
		return 0
	}
	maxTokens, ok := int64(0), false
	if req.MaxTokens != nil {
		maxTokens, ok = validatedTokenCount(req.MaxTokens)
	}
	if limit, limited, err := effectiveMaxOutputTokens(headers); err == nil && limited && (!ok || maxTokens > int64(limit)) {
		maxTokens, ok = int64(limit), true
	}
	if !ok {
		return 0
	}
	ceiling := maxTokens * 8
	if ceiling < 1 {
		return 1
	}
	return ceiling
}

func streamingOutputDeltaBytesFromSSELine(line []byte) (int64, bool) {
	data, ok := settlementSSEDataValue(strings.TrimRight(string(line), "\r\n"))
	if !ok || data == "" || data == "[DONE]" {
		return 0, true
	}
	return streamingCompletionDeltaBytes(data)
}

func streamingOutputDeltaBytesFromSSEBlock(block []byte) int64 {
	var total int64
	for _, line := range bytes.SplitAfter(block, []byte("\n")) {
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		deltaBytes, ok := streamingOutputDeltaBytesFromSSELine(line)
		if !ok {
			continue
		}
		total += deltaBytes
	}
	return total
}

func streamingCompletionDeltaBytes(data string) (int64, bool) {
	var envelope struct {
		Choices []struct {
			Delta json.RawMessage `json:"delta"`
		} `json:"choices"`
	}
	if err := json.Unmarshal([]byte(data), &envelope); err != nil {
		return 0, false
	}
	var n int64
	for _, choice := range envelope.Choices {
		if len(choice.Delta) == 0 || bytes.Equal(choice.Delta, []byte("null")) {
			continue
		}
		deltaBytes, ok := generatedDeltaStringBytes(choice.Delta)
		if !ok {
			return 0, false
		}
		n += deltaBytes
	}
	return n, true
}

func generatedDeltaStringBytes(raw json.RawMessage) (int64, bool) {
	var delta any
	if err := json.Unmarshal(raw, &delta); err != nil {
		return 0, false
	}
	if _, ok := delta.(map[string]any); !ok {
		return 0, false
	}
	return countGeneratedDeltaStrings("", delta), true
}

func countGeneratedDeltaStrings(key string, value any) int64 {
	switch v := value.(type) {
	case map[string]any:
		var n int64
		for childKey, childValue := range v {
			n += countGeneratedDeltaStrings(childKey, childValue)
		}
		return n
	case []any:
		var n int64
		for _, childValue := range v {
			n += countGeneratedDeltaStrings(key, childValue)
		}
		return n
	case string:
		if !countDeltaStringKey(key) {
			return 0
		}
		return int64(len(v))
	default:
		return 0
	}
}

func countDeltaStringKey(key string) bool {
	switch strings.ToLower(key) {
	case "", "role", "id", "type", "name":
		return false
	default:
		return true
	}
}

func effectiveCachedPromptTokensForBuyer(cachedPromptTokens, promptTokens *int64, state *forwardState, attemptN int) int64 {
	if cachedPromptTokens == nil || promptTokens == nil {
		return 0
	}
	cached := *cachedPromptTokens
	if cached < 0 || cached > *promptTokens || attemptN > 0 || !state.cacheCreditEligible() {
		return 0
	}
	return cached
}

func observedCachedPromptTokensForBuyer(cachedPromptTokens, promptTokens *int64, state *forwardState, attemptN int) int64 {
	if cachedPromptTokens == nil || promptTokens == nil {
		return 0
	}
	cached := *cachedPromptTokens
	if cached < 0 || cached > *promptTokens || attemptN > 0 {
		return 0
	}
	if state.cacheCreditEligible() {
		return cached
	}
	return 0
}

func buyerCachedPair(cachedPromptTokens, promptTokens *int64, state *forwardState, attemptN int) (billed, observed int64) {
	return effectiveCachedPromptTokensForBuyer(cachedPromptTokens, promptTokens, state, attemptN),
		observedCachedPromptTokensForBuyer(cachedPromptTokens, promptTokens, state, attemptN)
}

func requestLogCacheRecoveryFields(cachedPromptTokens, promptTokens *int64, state *forwardState, attemptN int) (*int64, string) {
	if cachedPromptTokens == nil {
		return nil, ""
	}
	cached := *cachedPromptTokens
	if cached < 0 || promptTokens == nil || cached > *promptTokens {
		return nil, "invalid_cached_prompt_tokens"
	}
	if attemptN > 0 {
		return nil, ""
	}
	if !state.cacheCreditEligible() {
		if cached == 0 {
			return nil, ""
		}
		return nil, "ambiguous_cache"
	}
	v := cached
	return &v, ""
}

func chatResponseWithCachedPromptTokens(body []byte, billedCached, observedCached int64) []byte {
	updated, ok := chatJSONWithCachedPromptTokens(body, billedCached, observedCached)
	if !ok {
		return body
	}
	return updated
}

// chatResponseWithReportedTokenCounts makes the usage in the response body match
// the counts recorded for the attempt. Gateway budgets trust the body, and a
// provider can report those counts separately from it. A body that already
// matches is returned unchanged.
func chatResponseWithReportedTokenCounts(body []byte, promptTokens, completionTokens *int64) []byte {
	if promptTokens == nil || completionTokens == nil || *promptTokens < 0 || *completionTokens < 0 {
		return body
	}
	var envelope, usage map[string]json.RawMessage
	if err := json.Unmarshal(body, &envelope); err != nil {
		return body
	}
	changed := foldJSONKey(envelope, "usage")
	if err := json.Unmarshal(envelope["usage"], &usage); err == nil && usage != nil {
		usageChanged := false
		for field, want := range map[string]int64{
			"prompt_tokens":     *promptTokens,
			"completion_tokens": *completionTokens,
			"total_tokens":      *promptTokens + *completionTokens,
		} {
			if foldJSONKey(usage, field) {
				usageChanged = true
			}
			var got *int64
			if err := json.Unmarshal(usage[field], &got); err == nil && got != nil && *got == want {
				continue
			}
			usage[field] = json.RawMessage(strconv.FormatInt(want, 10))
			usageChanged = true
		}
		if usageChanged {
			rawUsage, err := json.Marshal(usage)
			if err != nil {
				return body
			}
			envelope["usage"] = rawUsage
			changed = true
		}
	}
	if !changed {
		return body
	}
	updated, err := json.Marshal(envelope)
	if err != nil {
		return body
	}
	return updated
}

// foldJSONKey leaves name as the only spelling of that key in object. Go decodes
// struct fields case-insensitively, so a variant such as "Usage" could otherwise
// override the value we set. It reports whether it changed object.
func foldJSONKey(object map[string]json.RawMessage, name string) bool {
	changed := false
	for key, value := range object {
		if key == name || !strings.EqualFold(key, name) {
			continue
		}
		delete(object, key)
		if _, ok := object[name]; !ok {
			object[name] = value
		}
		changed = true
	}
	return changed
}

func chatResponseHasIncompleteUsage(body []byte) bool {
	var envelope struct {
		Usage json.RawMessage `json:"usage"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		return false
	}
	if len(envelope.Usage) == 0 || bytes.Equal(bytes.TrimSpace(envelope.Usage), []byte("null")) {
		return false
	}
	var usage struct {
		PromptTokens     *int64 `json:"prompt_tokens"`
		CompletionTokens *int64 `json:"completion_tokens"`
		TotalTokens      *int64 `json:"total_tokens"`
	}
	if err := json.Unmarshal(envelope.Usage, &usage); err != nil {
		return true
	}
	return usage.PromptTokens == nil || usage.CompletionTokens == nil || usage.TotalTokens == nil
}

func chatResponseWithCompleteUsage(body []byte, promptTokens, billedCached, observedCached, completionTokens int64) []byte {
	var envelope map[string]json.RawMessage
	if err := json.Unmarshal(body, &envelope); err != nil {
		return body
	}
	if billedCached < 0 {
		billedCached = 0
	}
	if observedCached < 0 {
		observedCached = 0
	}
	usage := map[string]any{
		"prompt_tokens":        promptTokens,
		"cached_prompt_tokens": billedCached,
		"completion_tokens":    completionTokens,
		"total_tokens":         promptTokens + completionTokens,
		"prompt_tokens_details": map[string]int64{
			"cached_tokens": observedCached,
		},
	}
	rawUsage, err := json.Marshal(usage)
	if err != nil {
		return body
	}
	envelope["usage"] = rawUsage
	updated, err := json.Marshal(envelope)
	if err != nil {
		return body
	}
	return updated
}

func sseLineWithCachedPromptTokens(line []byte, billedCached, observedCached int64) []byte {
	text := string(line)
	trimmed := strings.TrimRight(text, "\r\n")
	suffix := text[len(trimmed):]
	data := strings.TrimSpace(trimmed)
	if !strings.HasPrefix(data, "data:") {
		return line
	}
	payload := strings.TrimSpace(strings.TrimPrefix(data, "data:"))
	if payload == "" || payload == "[DONE]" {
		return line
	}
	updated, ok := streamingJSONWithCachedPromptTokens([]byte(payload), billedCached, observedCached)
	if !ok {
		return line
	}
	if updated == nil {
		return nil
	}
	return []byte("data: " + string(updated) + suffix)
}

func sseBlockWithCachedPromptTokens(block []byte, state *forwardState, attemptN int) ([]byte, *int64, *int64, *int64) {
	reader := bufio.NewReader(bytes.NewReader(block))
	var out bytes.Buffer
	var promptTok, cachedPromptTok, completionTok *int64
	changed := false
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			if p, cached, c := tokenPointersFromSSE(line); p != nil || cached != nil || c != nil {
				promptTok, cachedPromptTok, completionTok = mergeStreamUsagePointers(promptTok, cachedPromptTok, completionTok, p, cached, c)
				billed, observed := buyerCachedPair(cachedPromptTok, promptTok, state, attemptN)
				rewritten := sseLineWithCachedPromptTokens(line, billed, observed)
				if rewritten == nil {
					changed = true
					continue
				}
				if !bytes.Equal(rewritten, line) {
					changed = true
				}
				line = rewritten
			}
			out.Write(line)
		}
		if err != nil {
			break
		}
	}
	if !changed {
		return block, promptTok, cachedPromptTok, completionTok
	}
	return out.Bytes(), promptTok, cachedPromptTok, completionTok
}

func streamingJSONWithCachedPromptTokens(body []byte, billedCached, observedCached int64) ([]byte, bool) {
	if streamingUsageObjectComplete(body) {
		return chatJSONWithCachedPromptTokens(body, billedCached, observedCached)
	}
	var envelope map[string]json.RawMessage
	if err := json.Unmarshal(body, &envelope); err != nil {
		return nil, false
	}
	rawUsage, ok := envelope["usage"]
	if !ok || bytes.Equal(bytes.TrimSpace(rawUsage), []byte("null")) {
		return nil, false
	}
	delete(envelope, "usage")
	if len(envelope) == 0 {
		return nil, true
	}
	updated, err := json.Marshal(envelope)
	if err != nil {
		return nil, false
	}
	return updated, true
}

func streamingUsageObjectComplete(body []byte) bool {
	var envelope struct {
		Usage json.RawMessage `json:"usage"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil || len(envelope.Usage) == 0 || bytes.Equal(bytes.TrimSpace(envelope.Usage), []byte("null")) {
		return false
	}
	var usage struct {
		PromptTokens     *int64 `json:"prompt_tokens"`
		CompletionTokens *int64 `json:"completion_tokens"`
		TotalTokens      *int64 `json:"total_tokens"`
	}
	if err := json.Unmarshal(envelope.Usage, &usage); err != nil {
		return false
	}
	if usage.PromptTokens == nil || usage.CompletionTokens == nil || usage.TotalTokens == nil {
		return false
	}
	if *usage.PromptTokens < 0 || *usage.CompletionTokens < 0 || *usage.TotalTokens < 0 {
		return false
	}
	return *usage.TotalTokens == *usage.PromptTokens+*usage.CompletionTokens
}

func chatJSONWithCachedPromptTokens(body []byte, billedCached, observedCached int64) ([]byte, bool) {
	var envelope map[string]json.RawMessage
	if err := json.Unmarshal(body, &envelope); err != nil {
		return nil, false
	}
	rawUsage, ok := envelope["usage"]
	if !ok || bytes.Equal(bytes.TrimSpace(rawUsage), []byte("null")) {
		return nil, false
	}
	var usage map[string]json.RawMessage
	if err := json.Unmarshal(rawUsage, &usage); err != nil {
		return nil, false
	}
	if billedCached < 0 {
		billedCached = 0
	}
	if observedCached < 0 {
		observedCached = 0
	}
	encoded, err := json.Marshal(billedCached)
	if err != nil {
		return nil, false
	}
	usage["cached_prompt_tokens"] = encoded
	details, err := json.Marshal(map[string]int64{"cached_tokens": observedCached})
	if err != nil {
		return nil, false
	}
	usage["prompt_tokens_details"] = details
	rawUsage, err = json.Marshal(usage)
	if err != nil {
		return nil, false
	}
	envelope["usage"] = rawUsage
	updated, err := json.Marshal(envelope)
	if err != nil {
		return nil, false
	}
	return updated, true
}

func spec001StatusFromBody(body []byte) string {
	var msg struct {
		Status string `json:"status"`
	}
	if err := json.Unmarshal(body, &msg); err != nil {
		return ""
	}
	return spec001EndStatus(msg.Status)
}

func spec001EndStatus(status string) string {
	switch status {
	case "error_model_not_loaded", "error_context_exceeded", "error_queue_full", "error_internal", "malformed_json_response", "json_schema_validation_failed", "response_byte_cap_exceeded", "provider_timeout", "tool_selection_validation_failed", toolCallsDroppedCode:
		return status
	default:
		return ""
	}
}

func isSpec019ProviderDetailCode(code string) bool {
	// AC-V2-3a + AC-V2-9 + AC-V2-9b (SPEC-019 v0.2.4 §5): these
	// four terminal structured-output codes are the canonical table.
	// Asymmetry across provider WS, coordinator SSE, and gateway SSE
	// allow-lists is a money-path violation.
	switch code {
	case "malformed_json_response", "json_schema_validation_failed", "response_byte_cap_exceeded", "provider_timeout", "tool_selection_validation_failed":
		return true
	default:
		return false
	}
}

func isSpec019TerminalSSEErrorCode(code string) bool {
	switch code {
	case "malformed_json_response", "json_schema_validation_failed", "response_byte_cap_exceeded", "provider_timeout", "tool_selection_validation_failed":
		return true
	default:
		return false
	}
}

// isSpec019RetryableOverrideCode reports whether a structured-output terminal
// status is one whose retryable verdict a provider MAY override via
// inference_response_end.retryable. It MUST match the non-streaming override
// scope in writeWSEndError: only malformed_json_response and
// json_schema_validation_failed route through writeProviderStructuredOutputError
// (which reads end.Retryable). For response_byte_cap_exceeded and provider_timeout
// the provider override is ignored on both transports (streaming keeps the code's
// static spec018Retryable default; non-streaming writeWSEndError maps them to
// provider_error), so a provider cannot flip a non-retryable cap failure.
func isSpec019RetryableOverrideCode(code string) bool {
	switch code {
	case "malformed_json_response", "json_schema_validation_failed":
		return true
	default:
		return false
	}
}

func endErrorMessage(end providerws.InferenceResponseEnd) string {
	if spec001EndStatus(end.Status) != "" {
		return end.Status
	}
	return "Provider failed during inference"
}

func requestLogEndErrorMessage(end providerws.InferenceResponseEnd) string {
	if end.Status == "error_context_exceeded" {
		return contextOverflowMessage(end.Error)
	}
	status := endErrorMessage(end)
	detail := sanitizeRequestLogText(end.Error)
	if detail == "" {
		return status
	}
	if status == "" || status == "Provider failed during inference" {
		return detail
	}
	return status + ": " + detail
}

func requestIDForBuyerRequest() string {
	return uuid.NewString()
}

func normalizeIdempotencyKey(value string) string {
	value = strings.TrimSpace(value)
	if value == "" || len(value) > 256 {
		return ""
	}
	for _, r := range value {
		if r < 0x21 || r > 0x7e {
			return ""
		}
	}
	return value
}

// sanitizeExternalRequestID normalizes the inbound X-Request-ID header
// for persistent storage in request_log.external_request_id. SPEC-002
// §11 requires the coordinator to "honor any inbound X-Request-ID";
// this honoring is bounded by defense-in-depth:
//
//   - Trim surrounding whitespace.
//   - Cap at 128 bytes (UUID v4 is 36; allowing for vendor-prefixed
//     ids like "req_<48hex>" gives reasonable headroom without
//     unbounded growth).
//   - Reject control characters byte-by-byte (< 0x20, 0x7f, and the
//     C1 range 0x80-0x9f) so raw control bytes cannot slip past as
//     `utf8.RuneError` under rune iteration. (See SPEC-002 v1.5.1 +
//     issue #197 R1 security: raw 0x9b CSI bytes were bypassing the
//     prior rune-based loop.)
//   - Reject invalid UTF-8 outright; the coordinator stores this in
//     structured logs and SQLite, both of which assume UTF-8.
//
// On failure, returns "" — the coordinator treats the value as if no
// header was present, which is allowed by §11 ("If absent, coordinator
// MAY generate its own UUID v4"). The malformed header is not
// surfaced to the buyer; logging it as-is would replay any
// log-injection payload.
func sanitizeExternalRequestID(value string) string {
	return sanitizeOpaqueHeader(value)
}

// sanitizeAccountID normalizes the inbound X-MacProvider-Account header
// for persistent storage in request_log.account_id (SPEC-002 v1.5.0,
// issue #211). Same defense-in-depth shape as sanitizeExternalRequestID:
// trim, cap at 128 bytes (gateway account ids are "acct_<...>" or
// "demo:<ip>" — both well under 128), reject C0/C1 control characters
// byte-by-byte, reject invalid UTF-8. On failure, returns "" — the
// coordinator treats the value as if no header was present, which is
// allowed by SPEC-002 v1.5.0 ("Absent header MUST be tolerated; the
// column carries NULL in that case").
func sanitizeAccountID(value string) string {
	return sanitizeOpaqueHeader(value)
}

// sanitizeOpaqueHeader is the shared byte-level defense-in-depth filter
// for opaque-sanitized-text headers (X-Request-ID, X-MacProvider-Account).
// SPEC-002 v1.5.1 R-2: 1-128 bytes, valid UTF-8, no control characters
// in C0 (0x00-0x1f), DEL (0x7f), or C1 (0x80-0x9f). Iterating runes is
// NOT sufficient — raw bytes in the C1 range decode to utf8.RuneError
// (U+FFFD) which would pass a rune-only check.
func sanitizeOpaqueHeader(value string) string {
	value = strings.TrimSpace(value)
	if value == "" || len(value) > 128 {
		return ""
	}
	if !utf8.ValidString(value) {
		return ""
	}
	for i := 0; i < len(value); i++ {
		b := value[i]
		if b < 0x20 || b == 0x7f || (b >= 0x80 && b <= 0x9f) {
			return ""
		}
	}
	return value
}

func modelForRequestLog(body []byte) string {
	var raw struct {
		Model string `json:"model"`
	}
	if err := json.Unmarshal(body, &raw); err != nil {
		return ""
	}
	return raw.Model
}

func buyerIP(remoteAddr string) string {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		return remoteAddr
	}
	return host
}

func sanitizeRequestLogText(value string) string {
	const maxRunes = 256
	// SPEC-002 v1.5.1 / issue #197 R2 security: text fields persisted in
	// request_log (error, pref_header, provider_header, model) carry the
	// same log-injection / terminal-CSI risk as the opaque header IDs.
	// Reject invalid UTF-8 outright so raw C1 bytes (e.g. 0x9b) cannot
	// slip through as `utf8.RuneError` (U+FFFD) during rune iteration;
	// after that gate, strip C0/DEL/C1 codepoints via the rune map.
	// (Multi-byte UTF-8 continuation bytes 0x80-0xbf are only "in range"
	// at byte level, but valid UTF-8 sequences resolve to a single
	// codepoint outside C1 — so the rune-level strip is safe AFTER the
	// utf8.ValidString gate.)
	if !utf8.ValidString(value) {
		return ""
	}
	value = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) {
			return -1
		}
		return r
	}, value)
	runes := []rune(strings.TrimSpace(value))
	if len(runes) > maxRunes {
		runes = runes[:maxRunes]
	}
	return string(runes)
}

func finishReasonFromChatResponse(body []byte) string {
	var resp struct {
		Choices []struct {
			FinishReason *string `json:"finish_reason"`
		} `json:"choices"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		return ""
	}
	for _, choice := range resp.Choices {
		if choice.FinishReason != nil {
			return *choice.FinishReason
		}
	}
	return ""
}

func finishReasonFromSSE(data string) string {
	for _, line := range strings.Split(data, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "" || payload == "[DONE]" {
			continue
		}
		if reason := finishReasonFromChatResponse([]byte(payload)); reason != "" {
			return reason
		}
	}
	return ""
}

func terminalSSEErrorCodeFromLine(line []byte) string {
	text := strings.TrimSpace(string(line))
	if !strings.HasPrefix(text, "data:") {
		return ""
	}
	payload := strings.TrimSpace(strings.TrimPrefix(text, "data:"))
	if payload == "" || payload == "[DONE]" {
		return ""
	}
	var envelope struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(payload), &envelope); err != nil {
		return ""
	}
	return strings.TrimSpace(envelope.Error.Code)
}

func writeWSEndError(w http.ResponseWriter, end providerws.InferenceResponseEnd) {
	switch end.Status {
	case "error_context_exceeded":
		writeError(w, wsEndHTTPStatus(end.Status), "context_exceeds_capacity", contextOverflowMessage(end.Error))
	case "error_model_not_loaded", "error_queue_full":
		writeError(w, wsEndHTTPStatus(end.Status), "no_provider_available", "Selected provider is not reachable")
	case "tool_selection_validation_failed":
		retry := false
		writeProviderStructuredOutputError(w, http.StatusBadGateway, end.Status, end.Error, &retry)
	case "malformed_json_response", "json_schema_validation_failed":
		writeProviderStructuredOutputError(w, wsEndHTTPStatus(end.Status), end.Status, end.Error, end.Retryable)
	case "cancelled":
		return
	default:
		writeError(w, wsEndHTTPStatus(end.Status), "provider_error", "Selected provider failed; buyer should retry")
	}
}

func writeProviderStructuredOutputError(w http.ResponseWriter, status int, code, message string, retryable *bool) {
	if message == "" {
		message = http.StatusText(status)
	}
	retry := spec018Retryable(code)
	if retryable != nil {
		retry = *retryable
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]any{
			"message":        message,
			"type":           spec018ErrorType(code, errorType(status)),
			"param":          nil,
			"code":           code,
			"retryable":      retry,
			"request_id":     nil,
			"inference_ran":  true,
			"settlement_ran": true,
		},
	})
}

func wsEndHTTPStatus(status string) int {
	switch status {
	case "error_context_exceeded":
		return http.StatusRequestEntityTooLarge
	case "error_model_not_loaded", "error_queue_full":
		return http.StatusServiceUnavailable
	default:
		return http.StatusBadGateway
	}
}

// providerFailureReason is the buyer-readable reason code for a post-commit
// provider failure (SPEC-006 §17, #2107 D16): the provider's end status when it
// is a bounded snake_case code, else provider_error. It never carries provider
// free text.
func providerFailureReason(status string) string {
	if len(status) == 0 || len(status) > 64 {
		return "provider_error"
	}
	for _, r := range status {
		if (r < 'a' || r > 'z') && (r < '0' || r > '9') && r != '_' {
			return "provider_error"
		}
	}
	return status
}

// writeSSEProviderFailure is the post-commit provider_error terminal frame
// with the failure's reason code, so a buyer can tell a context overflow from
// a crash after the stream started.
func writeSSEProviderFailure(w http.ResponseWriter, reason, requestID string) {
	id := any(nil)
	if strings.TrimSpace(requestID) != "" {
		id = requestID
	}
	payload, _ := json.Marshal(map[string]any{
		"error": map[string]any{
			"message":        "Provider failed during streaming (" + reason + ")",
			"type":           spec018ErrorType("provider_error", "server_error"),
			"param":          nil,
			"code":           "provider_error",
			"reason":         reason,
			"retryable":      spec018Retryable("provider_error"),
			"request_id":     id,
			"inference_ran":  true,
			"settlement_ran": false,
		},
	})
	_, _ = w.Write([]byte("data: "))
	_, _ = w.Write(payload)
	_, _ = w.Write([]byte("\n\n"))
	_, _ = w.Write([]byte("data: [DONE]\n\n"))
}

func writeSSEError(w http.ResponseWriter, message, code string, requestID ...string) {
	id := ""
	if len(requestID) > 0 {
		id = requestID[0]
	}
	writeSSEErrorWithRetryable(w, message, code, nil, id)
}

// writeSSEErrorWithRetryable is writeSSEError with an explicit provider-supplied
// retryable override (SPEC-019 §8). When the coordinator SYNTHESIZES a terminal
// SSE error from a parsed inference_response_end frame (structured-output detail
// codes), the provider may have stamped end.Retryable to override the static
// spec018Retryable(code) default — the non-streaming path already honors it via
// writeProviderStructuredOutputError, so the streaming path MUST too or the two
// transports disagree on a buyer-visible contract signal (the retryable field)
// for the same terminal outcome. This is not a settlement/money-path change.
// Pass override=nil for the common case (coordinator-detected faults with no
// provider verdict), which keeps the static default.
func writeSSEErrorWithRetryable(w http.ResponseWriter, message, code string, retryableOverride *bool, requestID string) {
	id := any(nil)
	if strings.TrimSpace(requestID) != "" {
		id = requestID
	}
	retryable := spec018Retryable(code)
	if retryableOverride != nil {
		retryable = *retryableOverride
	}
	settlementRan := code == "malformed_json_response" ||
		code == "json_schema_validation_failed" ||
		code == "provider_timeout" ||
		code == "response_byte_cap_exceeded"
	payload, _ := json.Marshal(map[string]any{
		"error": map[string]any{
			"message":        message,
			"type":           spec018ErrorType(code, "server_error"),
			"param":          nil,
			"code":           code,
			"retryable":      retryable,
			"request_id":     id,
			"inference_ran":  true,
			"settlement_ran": settlementRan,
		},
	})
	_, _ = w.Write([]byte("data: "))
	_, _ = w.Write(payload)
	_, _ = w.Write([]byte("\n\n"))
	_, _ = w.Write([]byte("data: [DONE]\n\n"))
}

func spec018ErrorType(code, fallback string) string {
	switch code {
	case "request_body_too_large", "tool_result_too_large", "tool_results_aggregate_too_large",
		"tool_call_arguments_too_large", "tool_call_arguments_aggregate_too_large",
		"messages_too_long", "too_many_tool_calls", "invalid_tool_call_id",
		"tool_call_id_not_found", "duplicate_tool_call_id",
		"tool_call_result_out_of_order", "unsupported_modelID_for_multi_turn":
		return "invalid_request_error"
	case "byte_cap_exceeded", "response_byte_cap_exceeded", "malformed_tool_call_final_json":
		return "upstream_provider_error"
	case "malformed_json_response", "json_schema_validation_failed", "tool_selection_validation_failed", toolCallsDroppedCode:
		return "upstream_provider_error"
	case "provider_timeout":
		return "api_error"
	case "provider_stream_downgraded":
		return "api_error"
	default:
		return fallback
	}
}

func (s *Server) handleProviderFailure(provider pool.Provider, status int) {
	switch status {
	case http.StatusBadGateway, http.StatusGatewayTimeout:
		if s.pool.MarkDegradedForRecovery(provider.ProviderID, provider.AssignedID, pool.RecoveryReasonProviderFailure) {
			s.log.Warn().Str("provider_id", provider.ProviderID).Int("status", status).Msg("provider marked degraded after upstream failure")
			s.startRecoveryProbe(provider)
		}
	case 530:
		if s.pool.MarkState(provider.ProviderID, provider.AssignedID, pool.StateUnavailable) {
			s.log.Warn().Str("provider_id", provider.ProviderID).Int("status", status).Str("reason", "http_530_observed").Msg("provider marked unavailable after HTTP 530")
		}
		s.closeProviderConn(provider, "http_530_observed")
	default:
		if status >= 300 && status < 400 {
			if s.pool.MarkState(provider.ProviderID, provider.AssignedID, pool.StateUnavailable) {
				s.log.Warn().Str("provider_id", provider.ProviderID).Int("status", status).Str("reason", "provider_redirect_observed").Msg("provider marked unavailable after HTTP redirect")
			}
			s.closeProviderConn(provider, "provider_redirect_observed")
		}
	}
}

func (s *Server) closeProviderConn(provider pool.Provider, reason string) {
	conn, err := s.pool.Conn(provider.ProviderID, provider.AssignedID)
	if err != nil {
		return
	}
	if err := conn.Close(); err != nil {
		s.log.Warn().Err(err).Str("provider_id", provider.ProviderID).Str("reason", reason).Msg("provider websocket close after terminal HTTP failure failed")
	}
}

func (s *Server) startRecoveryProbe(provider pool.Provider) {
	if !s.recoveryProbe || s.preflight == nil || s.recoveryMaxRetries <= 0 {
		return
	}
	key := provider.SortKey()
	if _, loaded := s.recovering.LoadOrStore(key, struct{}{}); loaded {
		return
	}
	go func() {
		defer s.recovering.Delete(key)
		delay := s.recoveryBackoff
		for attempt := 1; attempt <= s.recoveryMaxRetries; attempt++ {
			time.Sleep(delay)
			requestID := fmt.Sprintf("recovery-probe-%s-%d", provider.AssignedID, attempt)
			result, ok, err := s.preflight(provider, requestID, 128, s.preflightTimeout)
			if err == nil && ok && result.Accepted {
				if s.pool.MarkRecovered(provider.ProviderID, provider.AssignedID, s.now()) {
					s.log.Info().Str("provider_id", provider.ProviderID).Str("request_id", requestID).Msg("provider recovery preflight accepted")
				}
				return
			}
			s.log.Warn().Err(err).Str("provider_id", provider.ProviderID).Str("request_id", requestID).Msg("provider recovery preflight failed")
			delay = s.recoveryBackoff * 2
		}
		if s.pool.MarkState(provider.ProviderID, provider.AssignedID, pool.StateUnavailable) {
			s.log.Warn().Str("provider_id", provider.ProviderID).Msg("provider marked unavailable after recovery preflight failures")
		}
	}()
}

// Match the gateway's chat-template allowance without changing the bare
// estimate used when provider usage is absent. This is a heuristic cap, not
// a tokenizer count or a quantity to bill automatically.
const promptHeadroomTokens = 64

// promptTokenUpperBound is the SPEC-006 §7.2.1 independent bound on a
// provider's reported prompt_tokens, the same formula as the gateway's prompt
// reservation: the larger of the bytes/4 estimate and the class-weighted upper
// estimate, plus headroom. #1570: bytes/4 alone charged token-dense prompts
// less than the provider's honest count.
func promptTokenUpperBound(raw json.RawMessage) int64 {
	// ceil(bytes/4), matching the gateway reservation; estimateTokens floors
	// and stays the billed fallback.
	bound := int64((len(raw) + 3) / 4)
	if upper, ok := promptTokenClassEstimate(raw, promptTokenUpperWeights); ok && upper > bound {
		bound = upper
	}
	return bound + promptHeadroomTokens
}

// routingPromptTokenEstimate is the SPEC-006 §7.2.1 context-fit estimate used
// for routing and provider preflight: the class-weighted central estimate,
// which stays at or below the tokenizer count on realistic text. Raw bytes/4
// over-counted Cyrillic, CJK and indented code and rejected prompts a
// provider could serve. The provider's tokenized check stays authoritative.
func routingPromptTokenEstimate(raw json.RawMessage) int {
	central, ok := promptTokenClassEstimate(raw, promptTokenCentralWeights)
	if !ok {
		return estimateTokens(raw)
	}
	if central < 1 {
		return 1
	}
	if central > math.MaxInt32 {
		return math.MaxInt32
	}
	return int(central)
}

func estimateTokens(raw json.RawMessage) int {
	n := len(raw) / 4
	if n < 1 {
		return 1
	}
	return n
}

func estimateRequestTokens(raw json.RawMessage, hasVision bool) int {
	if !hasVision {
		return estimateTokens(raw)
	}
	accounting, images := visionAccountingBody(raw)
	return estimateTokens(accounting) + images*visionMediaTokenAllowance
}

func routingRequestPromptTokenEstimate(raw json.RawMessage, hasVision bool) int {
	if !hasVision {
		return routingPromptTokenEstimate(raw)
	}
	accounting, images := visionAccountingBody(raw)
	return routingPromptTokenEstimate(accounting) + images*visionMediaTokenAllowance
}

func requestPromptTokenUpperBound(raw json.RawMessage, hasVision bool) int64 {
	if !hasVision {
		return promptTokenUpperBound(raw)
	}
	accounting, images := visionAccountingBody(raw)
	return promptTokenUpperBound(accounting) + int64(images*visionMediaTokenAllowance)
}

func copyReceiptHeaderForProvider(dst, src http.Header, provider pool.Provider) {
	if !providerReceiptEligible(provider) {
		return
	}
	if receipt := buyerVisibleReceiptHeader(src.Get("X-MacProvider-Receipt")); receipt != "" {
		dst.Set("X-MacProvider-Receipt", receipt)
	}
}

func setReceiptHeaderForProvider(dst http.Header, value string, provider pool.Provider) {
	if !providerReceiptEligible(provider) {
		return
	}
	if receipt := buyerVisibleReceiptHeader(value); receipt != "" {
		dst.Set("X-MacProvider-Receipt", receipt)
	}
}

func setSettlementMetadataHeader(dst http.Header, metadata *providerws.SettlementReceiptMetadata) {
	if metadata == nil {
		return
	}
	raw, err := json.Marshal(metadata)
	if err != nil {
		return
	}
	dst.Set(settlementMetadataHeaderName, base64.RawURLEncoding.EncodeToString(raw))
}

// normalizeReceiptHeaderValue enforces SPEC-015 AC-15: the receipt header
// is at most 4096 ASCII bytes and contains no CR/LF/NUL. Returns "" when
// the candidate value fails either constraint so the caller drops the
// header rather than poisoning the response (nginx upstream defaults are
// 8 KiB and a malicious provider header would otherwise convert into a
// 502 at the gateway hop).
func normalizeReceiptHeaderValue(raw string) string {
	value := strings.TrimSpace(raw)
	if value == "" {
		return ""
	}
	if len(value) > 4096 {
		return ""
	}
	for i := 0; i < len(value); i++ {
		c := value[i]
		if c < 0x20 || c > 0x7E {
			return ""
		}
	}
	return value
}

func buyerVisibleReceiptHeader(raw string) string {
	receipt := normalizeReceiptHeaderValue(raw)
	if receipt == "" || receiptHeaderVersion(receipt) == "4" {
		return ""
	}
	return receipt
}

func receiptHeaderVersion(header string) string {
	var payload struct {
		ReceiptVersion string `json:"receipt_version"`
	}
	if !decodeReceiptTuple(header, &payload) {
		return ""
	}
	return payload.ReceiptVersion
}

func trustedProviderTerminalStateTS(raw string, requestStartedAt, observedAt time.Time) (int64, bool) {
	value := strings.TrimSpace(raw)
	if value == "" {
		return 0, false
	}
	ts, err := strconv.ParseInt(value, 10, 64)
	if err != nil {
		return 0, false
	}
	return trustedProviderTerminalStateTSInt(ts, requestStartedAt, observedAt)
}

func trustedProviderTerminalStateTSInt(ts int64, requestStartedAt, observedAt time.Time) (int64, bool) {
	if ts <= 0 {
		return 0, false
	}
	lower := requestStartedAt.Add(-maxSettlementTerminalTimestampSkew).UnixMilli()
	upper := observedAt.Add(maxSettlementTerminalTimestampSkew).UnixMilli()
	if ts < lower || ts > upper {
		return 0, false
	}
	return ts, true
}

// providerCancelledWhileConnected reports whether end is a "cancelled"
// terminal the provider sent on its own. Every coordinator cancel retires the
// request, so its terminal arrives on CancelTerminal, never on Done: a
// "cancelled" end on Done while the buyer is still connected is the provider
// abandoning the attempt.
func providerCancelledWhileConnected(r *http.Request, end providerws.InferenceResponseEnd) bool {
	// Race: if the buyer disconnects at the same moment, a context that is
	// not yet cancelled here books the attempt as the provider's fault. The
	// provider takes the breaker fault and the buyer pays nothing, which is
	// the acceptable side to err on.
	return end.Status == "cancelled" && r.Context().Err() == nil
}

// providerCancelAttempt books a provider-sent cancel (see
// providerCancelledWhileConnected) on every forwarding path: terminal state
// provider_error, a breaker fault, and fault_flag breaker_qualifying, which
// prices at zero for both parties (SPEC-005 FR-P11a). The end frame's usage
// and receipt are never adopted (SPEC-022 R-5.6 v0.4.21).
func (s *Server) providerCancelAttempt(provider pool.Provider, requestID string, status int, estimate *int64, output *billing.SettlementOutput) requestLogAttempt {
	s.recordBreakerFault(provider, breakerFaultProviderCancel, requestID)
	return requestLogAttempt{Status: status, Error: "Provider cancelled the request", ErrorCode: "provider_cancelled", FaultFlag: billing.FaultBreakerQualifying, EstimatedCompTokens: estimate, SettlementOutput: output}
}

// awaitBuyerCancelTerminal waits, after relay.Cancel, for the provider's
// "cancelled" terminal frame and binds attempt to it. Without one the attempt
// stays as recorded and its receipt is missing (SPEC-015 §N.7).
func awaitBuyerCancelTerminal(attempt requestLogAttempt, relay *providerws.RelayStream, delivered *settlementStreamOutputTracker, started time.Time, adoptUsage bool) requestLogAttempt {
	end, ok := relay.AwaitCancelTerminal(providerws.CancelTerminalWait)
	if !ok {
		return attempt
	}
	return withProviderCancelTerminal(attempt, end, delivered, started, adoptUsage, nil)
}

// withProviderCancelTerminal records a buyer-cancelled attempt with the
// terminal state the provider signs, buyer_cancel, over the output that
// actually reached the buyer, and carries the provider's receipt into
// settlement (SPEC-015 §N.4, §N.7; SPEC-022 R-5.6). It is only for a cancel
// the buyer caused: the provider's answer to a buyer_disconnected cancel, or a
// "cancelled" end that arrived after the buyer had left. A "cancelled" end the
// provider sent while the buyer was connected never comes here
// (providerCancelAttempt). The provider's usage is
// used only when its receipt claims exactly the delivered byte count:
//   - delivered prefix: the ledger bills that usage and the receipt settles it;
//   - nothing delivered: the ledger bills nothing and the usage stays evidence,
//     so a valid receipt is zero_settled.
//
// Any other receipt keeps the byte estimate and fails verification.
//
// A delivered prefix adopts the provider's usage:
//   - loopback runtime (adoptUsage): the runtime reports usage for the
//     delivered prefix only, and the ledger write further requires the
//     receipt bound to the attempt;
//   - native runtime: only when the caller passes deliveredCeiling, the
//     completion ceiling of the generated text the buyer received. The native
//     receipt signs every generated token (stop-string holdback and tokens in
//     flight at the cancel included), so the ledger records that usage with
//     the delivered-text ceiling as its estimate. The hot path and the
//     verified receipt re-pricing both bill the lower of the two, so the buyer
//     debit and the provider credit stay bounded by the delivered text's
//     token ceiling, which includes its fixed allowance (SPEC-022 R-5.6
//     v0.4.20).
//
// A native attempt without a ceiling (a buffered stream, or a stream whose
// "cancelled" end arrived after the buyer had left), or whose end frame reports usage the
// ledger cannot record, keeps the byte estimate and its receipt cannot verify.
func withProviderCancelTerminal(attempt requestLogAttempt, end providerws.InferenceResponseEnd, delivered *settlementStreamOutputTracker, started time.Time, adoptUsage bool, deliveredCeiling *int64) requestLogAttempt {
	// Only a "cancelled" terminal answers a buyer cancel: a "complete" frame
	// that lost the race with the cancel signs normal_done, which the
	// buyer_cancel row cannot match. A stream the buyer read to [DONE] settles
	// that frame on its own path (forwardWSStreaming, #2084 V-3).
	if end.Status != "cancelled" {
		return attempt
	}
	terminalTS := int64(0)
	if providerTS, ok := trustedProviderTerminalStateTSInt(end.TerminalStateTSUnixMS, started, time.Now().UTC()); ok {
		terminalTS = providerTS
	}
	output := delivered.outputAt(billing.TerminalStateBuyerCancel, terminalTS)
	attempt.SettlementOutput = output
	attempt.SettlementReceipt = normalizeReceiptHeaderValue(end.Receipt)
	if attempt.SettlementReceipt == "" || !output.Available {
		return attempt
	}
	deliveredBytes := output.OutputPrefixEndByte - output.OutputPrefixStartByte
	if receiptBytes, ok := receiptDeliveredOutputBytes(attempt.SettlementReceipt); !ok || receiptBytes != deliveredBytes {
		return attempt
	}
	prompt, cached, completion := tokenPointersFromUsageObject(end.Usage)
	if prompt == nil || completion == nil {
		return attempt
	}
	if deliveredBytes == 0 {
		zero := int64(0)
		attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens = &zero, nil, &zero
		output.ObservedInputTokens, output.ObservedOutputTokens = prompt, completion
		return attempt
	}
	if adoptUsage {
		attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens = prompt, cached, completion
		return attempt
	}
	if deliveredCeiling == nil || *deliveredCeiling <= 0 || !validCancelFrameUsage(prompt, cached, completion) {
		return attempt
	}
	// The delivered-text ceiling alone is the estimate: the byte-derived
	// estimate the attempt carried is a lower bound on tokens and would bill
	// an honest provider below the delivered prefix.
	ceiling := *deliveredCeiling
	attempt.PromptTokens, attempt.CachedPromptTokens, attempt.CompletionTokens = prompt, cached, completion
	attempt.EstimatedCompTokens = &ceiling
	return attempt
}

// validCancelFrameUsage reports whether an end frame's usage is a count the
// ledger can record. Anything else keeps the byte estimate, which settles
// nothing in enforce mode, instead of failing the ledger write.
func validCancelFrameUsage(prompt, cached, completion *int64) bool {
	if *prompt < 0 || *prompt > maxRequestLogUsageTokens || *completion < 0 || *completion > maxRequestLogUsageTokens {
		return false
	}
	return cached == nil || (*cached >= 0 && *cached <= *prompt)
}

// receiptDeliveredOutputBytes reads usage.delivered_output_bytes from an
// unverified v0.4 receipt tuple. It only gates which usage the coordinator
// records; the settlement verifier still checks the signed receipt.
func receiptDeliveredOutputBytes(header string) (int64, bool) {
	var tuple struct {
		Usage struct {
			DeliveredOutputBytes json.Number `json:"delivered_output_bytes"`
		} `json:"usage"`
	}
	if !decodeReceiptTuple(header, &tuple) {
		return 0, false
	}
	n, err := tuple.Usage.DeliveredOutputBytes.Int64()
	return n, err == nil
}

func decodeReceiptTuple(header string, out any) bool {
	tupleB64, _, ok := strings.Cut(header, ".")
	if !ok || tupleB64 == "" {
		return false
	}
	raw, err := base64.StdEncoding.DecodeString(tupleB64)
	if err != nil || len(raw) == 0 {
		return false
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	return dec.Decode(out) == nil
}

func providerReceiptEligible(provider pool.Provider) bool {
	return len(provider.ReceiptPubkey) > 0
}

func nullUsageProviderErrorCode(body []byte) string {
	if code := spec001StatusFromBody(body); code != "" {
		return code
	}
	var envelope struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		return ""
	}
	return spec001EndStatus(envelope.Error.Code)
}

// providerLocalPreemptedCode is the SPEC-001-R011 provider refusal for local
// work. Coordinator dispatches carry the origin marker and are never local,
// so this answer only means the provider misclassified the request. It is a
// retryable provider failure: the attempt advances to another provider as a
// 502 and the provider is neither degraded nor breaker-faulted.
const providerLocalPreemptedCode = "local_preempted"

func httpProviderLocalPreempted(status int, body []byte) bool {
	if status != http.StatusServiceUnavailable {
		return false
	}
	var envelope struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		return false
	}
	return strings.TrimSpace(envelope.Error.Code) == providerLocalPreemptedCode
}

func httpProviderContextExceededCode(status int, body []byte) string {
	if status != http.StatusRequestEntityTooLarge {
		return ""
	}
	var envelope struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		return ""
	}
	if strings.TrimSpace(envelope.Error.Code) != "context_length_exceeded" {
		return ""
	}
	return "context_length_exceeded"
}

func writeError(w http.ResponseWriter, status int, code, message string) {
	writeErrorTyped(w, status, errorType(status), code, message)
}

func (s *Server) poolRejectionTimingFloorOrDefault() time.Duration {
	if s == nil || s.poolRejectionTimingFloor <= 0 {
		return 50 * time.Millisecond
	}
	if s.poolRejectionTimingFloor < 50*time.Millisecond {
		return 50 * time.Millisecond
	}
	return s.poolRejectionTimingFloor
}

// writePoolUnavailable emits the generic SPEC-042/043 pool_unavailable rejection
// after enforcing the active timing floor so rejection classes cannot be
// distinguished by response-commitment latency (SPEC-043-R007).
func (s *Server) writePoolUnavailable(w http.ResponseWriter, startedAt time.Time) {
	if !startedAt.IsZero() {
		remaining := s.poolRejectionTimingFloorOrDefault() - time.Since(startedAt)
		if remaining > 0 {
			time.Sleep(remaining)
		}
	}
	writeError(w, http.StatusServiceUnavailable, "pool_unavailable", "Pool unavailable")
}

func writeErrorWithParam(w http.ResponseWriter, status int, code, message, param string) {
	writeErrorTypedParam(w, status, errorType(status), code, message, param)
}

func writeRouteError(w http.ResponseWriter, err *routeError) {
	if err.routeSnapshotPressure {
		w.Header().Set(routeSnapshotPressureHeader, "1")
	}
	if err.typ != "" {
		writeErrorTyped(w, err.status, err.typ, err.code, err.message)
		return
	}
	writeError(w, err.status, err.code, err.message)
}

func writeErrorTyped(w http.ResponseWriter, status int, typ, code, message string) {
	writeErrorTypedParam(w, status, typ, code, message, "")
}

func writeErrorTypedParam(w http.ResponseWriter, status int, typ, code, message, param string) {
	w.Header().Set("Content-Type", "application/json")
	if status == http.StatusTooManyRequests && code == "provisional_quota_exceeded" {
		w.Header().Set("Retry-After", "3600")
	}
	if isCapacityShedStatus(status, code) {
		w.Header().Set("Retry-After", capacityShedRetryAfterSeconds)
		markCapacityShedResponse(w)
	}
	var paramValue any
	if param != "" {
		paramValue = param
	}
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]any{
			"message":        message,
			"type":           typ,
			"param":          paramValue,
			"code":           code,
			"retryable":      spec018Retryable(code),
			"request_id":     nil,
			"inference_ran":  false,
			"settlement_ran": false,
		},
	})
}

func contentEncodingSupported(values []string) bool {
	if len(values) == 0 {
		return true
	}
	normalized := strings.ToLower(strings.Join(values, ","))
	normalized = strings.Map(func(r rune) rune {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			return -1
		}
		return r
	}, normalized)
	return normalized == "identity"
}

func readLimitedBody(r io.Reader, maxBytes int64) ([]byte, error) {
	if maxBytes < 0 {
		maxBytes = 0
	}
	lr := &io.LimitedReader{R: r, N: maxBytes + 1}
	body, err := io.ReadAll(lr)
	if err != nil {
		return nil, err
	}
	if int64(len(body)) > maxBytes {
		return nil, errBodyTooLarge
	}
	return body, nil
}

func errorType(status int) string {
	switch status {
	case http.StatusBadRequest:
		return "invalid_request_error"
	case http.StatusNotFound:
		return "invalid_request_error"
	case http.StatusRequestEntityTooLarge:
		return "invalid_request_error"
	case http.StatusTooManyRequests:
		return "rate_limit_error"
	case http.StatusServiceUnavailable:
		return "service_unavailable"
	default:
		return "upstream_error"
	}
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	return string(b[i:])
}
