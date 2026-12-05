package ws

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/fleetcache"
	"github.com/augstar/macprovider-coordinator/internal/modelidentity"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/providerevents"
	"github.com/augstar/macprovider-coordinator/internal/providerhttp"
	"github.com/augstar/macprovider-coordinator/internal/relayblind"
	"github.com/augstar/macprovider-coordinator/internal/routing"
	"github.com/augstar/macprovider-coordinator/internal/shardgroup"
	"github.com/augstar/macprovider-coordinator/internal/tier2"
	"github.com/augstar/macprovider-coordinator/internal/versionfloor"
	gobwas "github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"
	"github.com/google/uuid"
	"github.com/rs/zerolog"

	"github.com/augstar/macprovider-coordinator/internal/artifactidentity"
	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/autotune"
	"github.com/augstar/macprovider-coordinator/internal/onboarding"
	"github.com/augstar/macprovider-coordinator/internal/pow"
)

const (
	CloseUnrecognizedAuthMessage   gobwas.StatusCode = 4000
	CloseInvalidHello              gobwas.StatusCode = 4001
	CloseUnknownProviderID         gobwas.StatusCode = 4002
	CloseTierUnsupported           gobwas.StatusCode = 4003
	CloseIdentitySignatureRequired gobwas.StatusCode = 4003
	CloseVersionUnsupported        gobwas.StatusCode = 4004
	CloseInvalidToken              gobwas.StatusCode = 4005
	CloseProvisionalPoolFull       gobwas.StatusCode = 4007
	CloseProvisionalRateLimited    gobwas.StatusCode = 4008
	CloseBanned                    gobwas.StatusCode = 4009
	CloseTier2AttestationFailed    gobwas.StatusCode = 4012
	CloseTier2KeyExchangeFailed    gobwas.StatusCode = 4013
	ClosePoolFull                  gobwas.StatusCode = 4429
)

const (
	autotuneEvidenceLookupTimeout          = 2 * time.Second
	modelAdmissionRuntimeRevocationTimeout = 2 * time.Second
	modelAdmissionSyntheticProbeTimeout    = 5 * time.Second
	admissionCeilingEventCooldown          = 5 * time.Minute
	admissionCeilingEventStateTTL          = 24 * time.Hour
	admissionCeilingEventStateMaxKeys      = 4096
	admissionCeilingDiagnosticValueRune    = 48
)

type admissionCeilingEventRateState struct {
	last       time.Time
	suppressed uint64
}

type Server struct {
	// catalogRecheckPendingHook, when set by an internal test, runs after a
	// catalog-bound session is registered and before its catalog re-check.
	catalogRecheckPendingHook func()
	// afterPublishHook, when set (tests only), runs at the start of
	// afterReleasePublished: the write lock is already dropped, and session
	// refresh plus the survivor sweep have not run. Set the func once and
	// gate it; a later write races the publisher under -race (#1996).
	afterPublishHook func()
	cfg              config.Config
	// recommendedBinaryVersion is the live latest_binary_version. A SIGHUP
	// stores a new value only after every fallible reload step has succeeded,
	// so a rejected reload keeps advertising the previous release.
	recommendedBinaryVersion  atomic.Value // string
	minProviderThroughputBits atomic.Uint64
	// perf is the buyer router's SPEC-002-R005 store, shared so /poolz
	// applies the floor to the same routed throughput. nil reads estimates.
	perf *routing.PerfStore

	// bindingRetries counts in-flight model-admission binding refresh retry
	// goroutines, and bindingRetryWake (nil in production, so a retry always
	// sleeps its full backoff) lets a test cut a sleeping retry short.
	// Production never uses either; they exist so tests can quiesce retries
	// before mutating Server fields the retries read (#2005).
	bindingRetries   sync.WaitGroup
	bindingRetryWake chan struct{}

	// catalogMaterialRoutingGate is the buyer router's SPEC-022 R-2.7 verdict
	// (true = excluded), injected at wiring time because ws cannot import buyer.
	catalogMaterialRoutingGate atomic.Pointer[func(pool.Provider) bool]
	// buyerUXConformanceStatus reports the buyer router's buyer-UX conformance
	// record file in force (SHA-256, record count) for /healthz.
	buyerUXConformanceStatus atomic.Pointer[func() (string, int)]

	// poolModels is the SPEC-047-R011 pool-manifest binding input (the
	// trust-pool registry and the configured pricing bounds), nil when
	// trusted pools are off.
	poolModels atomic.Pointer[poolModelWiring]
	// shardGroups is the SPEC-051 group registry wiring, nil when shard
	// groups are not wired (group messages are then ignored).
	shardGroups *shardGroupWiring
	// poolSweepKick wakes RunPoolManifestBindingSweep the moment a new
	// accepted generation becomes active (#1816 F3), not only on its timer.
	poolSweepKickOnce sync.Once
	poolSweepKick     chan struct{}

	proofOfWeightsAdmissionMu sync.RWMutex
	proofOfWeightsMu          sync.RWMutex
	proofOfWeights            config.ProofOfWeightsConfig
	proofOfWeightsGeneration  uint64
	proofOfWeightsLastMu      sync.RWMutex
	proofOfWeightsLastResult  ProofOfWeightsReloadResult
	proofOfWeightsLastConfig  config.ProofOfWeightsConfig
	proofOfWeightsLastAt      time.Time
	tier2Mu                   sync.RWMutex
	tier2                     config.Tier2Config
	compatibilitySetMu        sync.RWMutex
	compatibilitySet          config.CompatibilitySetConfig
	modelHashLegacyMu         sync.Mutex
	modelHashLegacyTimer      *time.Timer
	modelHashLegacyGeneration uint64
	pool                      *pool.Registry
	fleetCache                *fleetcache.Store
	log                       zerolog.Logger
	now                       func() time.Time
	newUUID                   func() string
	timers                    sync.Map
	pending                   sync.Map
	warmups                   sync.Map
	canaries                  sync.Map
	canaryDue                 sync.Map
	// canaryRecoveryMu fences operator recovery against canary result
	// application. Epochs invalidate probes that began before a recovery.
	canaryRecoveryMu sync.RWMutex
	canaryEpochs     sync.Map // provider_id -> *atomic.Uint64
	// enforceNextCanary marks provider IDs (presence = true) whose NEXT canary
	// probe must be enforced (no cold-start grace). Set after a graced-neutral
	// probe and cleared after any recorded (enforced) probe, so a graced probe
	// is always followed by an enforced one — a provider cannot arrange (via
	// reconnect / due-timing churn) to only ever be probed under grace and evade
	// the TTFT sanction. Keyed by PROVIDER ID so it survives reconnects.
	enforceNextCanary sync.Map
	// FR-CAN23 live correlation (package canarycorr). Open only while canary is
	// enabled; Pearl production keeps canary disabled under #584. Guarded by
	// canaryCorrMu. canaryBankGeneration is an interim monotonic bank/config
	// generation (FR-CAN26 full hot-reload generation remains a Gap).
	canaryCorrMu                  sync.Mutex
	canaryCorrByModel             map[string]*liveCorrelationEpoch
	canarySharedDispatch          map[string]sharedCanaryDispatch
	canaryBankGeneration          uint64
	nativePathDispatchMu          sync.Mutex
	nativePathPending             sync.Map // provider/session/profile -> *nativePathPending
	losslessnessPending           sync.Map
	losslessnessNonceIndex        sync.Map
	losslessnessDigestIndex       sync.Map
	losslessnessProfilesMu        sync.Mutex
	losslessnessProfiles          map[LosslessnessProfileKey]LosslessnessProfileRecord
	losslessnessStateMu           sync.Mutex
	losslessnessDraftAdmissions   map[losslessnessDraftAdmissionKey]LosslessnessDraftAdmissionRecord
	losslessnessTargetGenerations map[string]int
	losslessnessProfileCursor     map[string]int
	losslessnessTelemetry         []LosslessnessTelemetryEvent
	canarySanctions               CanarySanctionStore
	nativeMTPCanaryStore          NativeMTPCanaryStateStore
	nativeMTPCanaryBanks          atomic.Pointer[nativeMTPCanaryBankSet]
	nativeMTPCanaryBoot           *nativeMTPCanaryBootBanks
	// nativeMTPCanaryStagedBank is the canary bank transition a reload
	// staged; the publication that installs the catalog applies it
	// (SPEC-031-R033).
	nativeMTPCanaryStagedBank atomic.Pointer[nativeMTPCanaryBankTransition]
	// nativeMTPOfferCommitHook (tests only) runs between a tuple offer's bank
	// check and its guarded store, where a publication may interleave.
	nativeMTPOfferCommitHook func()
	nativeMTPCanaryJitter    func(time.Duration) time.Duration
	tokens                   TokenValidator
	relayBlindKeys           RelayBlindKeySink
	// SPEC-003 v0.8 FR-C9.1 — separate issuer field so validator and
	// issuer roles can be wired independently. Production wires the same
	// concrete *auth.Store to both (see main.go), but tests can override
	// mint behavior (e.g. mintFailingStore) without touching the
	// validator. Codex architect review on PR #44 flagged the
	// interface-segregation regression of mixing both on TokenValidator.
	issuer          TokenIssuer
	bootstrapTokens BootstrapTokenStore
	referralPolicy  auth.ReferralPolicy
	authStore       *auth.Store
	githubOAuth     githubOAuthClient
	admission       *AdmissionManager
	sessions        sync.Map
	started         time.Time
	explorer        http.Handler
	unauth          chan struct{}
	// unauthPerIP counts concurrent unauthenticated WS handshakes by remote IP.
	// Defense-in-depth against nginx limit_conn evasion: one host can still
	// burn the global 64-slot semaphore without per-IP shaping (M1-4 / SECU-1).
	unauthPerIPMu sync.Mutex
	unauthPerIP   map[string]int
	// credentialOverflow is a small pre-login pool used only when `unauth` is
	// full and the upgrade carries an established provider token. A slot is
	// held while that token is checked and, if it is valid, until hello is
	// handled, so idle tokenless sockets cannot lock out real providers.
	// credentialOverflowByProvider caps holders to one per provider ID and
	// credentialOverflowLastAdmit allows one admission per provider ID per
	// providerWSCredentialOverflowRedialInterval.
	credentialOverflow           chan struct{}
	credentialOverflowMu         sync.Mutex
	credentialOverflowByProvider map[string]bool
	credentialOverflowLastAdmit  map[string]time.Time
	version                      string
	// SPEC-002 v1.3.5 §7.9 — auth-attempt retention store, 1024 bound
	authAttempts *authAttemptStore
	// catalog holds an explicitly-injected tier2.Catalog for tests that
	// want isolation from the package-singleton; nil means "use
	// tier2.Default()". M3-8d (audit TEST-4). See s.catalogRef().
	catalog *tier2.Catalog
	// autotuneCatalogMu guards autotuneCatalog + autotuneCompatibleCatalogs so
	// the SIGHUP feed reload (SetAutotuneCatalog) can atomically swap them while
	// hello admission reads them concurrently. Construction-time Options write
	// the fields before Serve() starts any goroutine (happens-before), so they
	// stay lock-free; every runtime read goes through a getter under RLock.
	autotuneCatalogMu          sync.RWMutex
	autotuneCatalog            *autotune.Catalog
	autotuneCompatibleCatalogs map[string]*autotune.Catalog
	// artifactIdentityIndex is the SPEC-010 v1.7 R007 expected-identity set
	// derived from the artifact feed release-bound to the current candidate
	// catalog; nil for a rate-card-bound release (v1.6 primary-only path).
	artifactIdentitySets           releaseSnapshotState
	autotuneCatalogEnforced        bool
	autotuneCatalogBridgeDeadline  time.Time
	autotuneCatalogBridgeMu        sync.Mutex
	autotuneEvidence               autotune.EvidenceStore
	telemetryDriftMu               sync.RWMutex
	telemetryDrift                 *pow.Evaluator
	telemetryDriftGeneration       uint64
	identitySignatures             IdentitySignatureStore
	authPolicyAdmin                ProviderAuthPolicyAdminStore
	hardwareTrustAdmin             HardwareTrustAdminStore
	providerTrust                  ProviderTrustChecker
	rewardsTrust                   ProviderRewardsTrustTierStore
	admissionIdentityRecoveryAdmin AdmissionIdentityRecoveryAdminStore
	idlePrewarm                    IdlePrewarmRecorder
	idlePrewarmMetrics             IdlePrewarmMetrics
	modelHashMismatchMetrics       ModelHashMismatchMetrics
	credentialBootstrapMetrics     CredentialBootstrapMetrics
	capacityOverClaimMetrics       CapacityOverClaimMetrics
	connectionEvents               ConnectionEventStore
	modelAdmissions                ModelAdmissionStore
	modelAdmissionRouteReads       ModelAdmissionStore
	// probeEvidence is the SPEC-047-R011 known-answer evidence store, set
	// when the model admission store implements it.
	probeEvidence ModelAdmissionProbeEvidenceStore
	// knownAnswerInFlight counts, per provider\x00candidate key, the offer
	// handlers whose known-answer probe has not yet recorded (SPEC-047-R011
	// probe before bind).
	knownAnswerInFlightMu sync.Mutex
	knownAnswerInFlight   map[string]int
	modelAdmissionIntakeState
	modelAdmissionPoolProvenState
	modelAdmissionSubmitDisabled bool
	modelAdmissionAttemptMu      sync.Mutex
	modelAdmissionAttempts       map[string][]time.Time
	connectionEventMetrics       ConnectionEventMetrics
	closeEventMeta               sync.Map // net.Conn -> closeEventMeta
	connectionEventQueue         chan connectionEventJob
	connectionEventQueueMu       sync.Mutex
	connectionEventWorkerOnce    sync.Once
	connectionEventStopOnce      sync.Once
	connectionEventDone          chan struct{}
	connectionEventsStopped      atomic.Bool
	computeIntegrityStatus       ComputeIntegrityStatusSource
	admissionCeilingEventMu      sync.Mutex
	admissionCeilingEvents       map[string]admissionCeilingEventRateState
	providerConnWG               sync.WaitGroup
	anonymousEventMu             sync.Mutex
	anonymousEventWindow         time.Time
	anonymousEventCount          int
	lastKnownFlushMu             sync.Mutex
	lastKnownFlush               map[string]time.Time
	diagnosticLastKnownFlushMu   sync.Mutex
	diagnosticLastKnownFlush     map[string]time.Time
	bootstrapLimiter             *bootstrapMintLimiter
	idlePrewarmLimits            sync.Map
	idlePrewarmQueue             chan idlePrewarmRecord

	// Epic #1235 Child B: heartbeat-driven durable telemetry refresh.
	// hardwareProfileRefresher/autoupdateOutcomes are nil-checked optional
	// Postgres sinks (wired only when the onboarding store is available),
	// mirroring providerTrust/idlePrewarm above.
	hardwareProfileRefresher      HardwareProfileRefresher
	hardwareProfileRefreshFlushMu sync.Mutex
	hardwareProfileRefreshFlush   map[string]time.Time
	hardwareProfileRefreshSlots   chan struct{}
	autoupdateOutcomes            AutoupdateOutcomeSink
	autoupdateOutcomeSeen         sync.Map
	autoupdateOutcomeSlots        chan struct{}
	supervisorEvents              SupervisorEventSink
	supervisorEventSeen           sync.Map
	supervisorEventSlots          chan struct{}
	supervisorEventInFlight       sync.Map

	// SE liveness (Phase 1, Track P1-C).
	// seLivenessChans maps sessionKey → chan SELivenessResponse for in-flight probes.
	// seLivenessInFlight guards against concurrent probes for the same session.
	seLivenessChans    sync.Map
	seLivenessInFlight sync.Map

	// Privacy posture (SPEC-049). Nil authority leaves the class off.
	// Response channels carry the original frame; the authority re-parses it.
	privacyAuthority       *relayblind.PrivacyAuthority
	privacyPostureChans    sync.Map
	privacyPostureInFlight sync.Map
	// privacyCodeBoundEvidence holds at most one SPEC-049 §4.13 evidence
	// message per session while its posture challenge is outstanding, and
	// privacyCodeBoundEvidenceV2 the same for the v2 statement.
	privacyCodeBoundEvidence   sync.Map
	privacyCodeBoundEvidenceV2 sync.Map
	// SPEC-049-R031 identity key rotation exchanges, one per session.
	privacyRotationChans    sync.Map
	privacyRotationInFlight sync.Map
	// privacyAdvertised is the last accepted privacy key digest set per
	// session, so an unchanged heartbeat re-advertisement does not challenge.
	privacyAdvertised sync.Map
	// beforeHandshakeAckSend is a test seam run just before hello_ack /
	// auth_response v2 is enqueued; privacyPostureChallengeSent runs after a
	// posture challenge is enqueued. Both nil in production.
	beforeHandshakeAckSend      func()
	privacyPostureChallengeSent func()

	// Trust-revalidation sweep failure accounting (issue #582 FIX C). Bounds the
	// remaining fail-open: a single transient sweep DB error is skipped, but N
	// consecutive failures escalate to a degraded trust-authority signal + a
	// bounded quarantine of established gated sessions, so the coordinator cannot
	// serve indefinitely on an unverifiable trust store. trustSweepFailures is
	// only touched by the single sweep goroutine; trustAuthorityDegraded is read
	// concurrently by /healthz, hence atomic.
	trustSweepFailures     int
	trustAuthorityDegraded atomic.Bool
	// rewardsTrustSweepFailures bounds per-session fail-open trusted routing
	// quota when an individual rewards trust lookup becomes unreadable after a
	// trusted session is live.
	rewardsTrustSweepFailures sync.Map
	// rewardsTrustStoreFailures preserves the all-lookups-failed outage guard.
	rewardsTrustStoreFailures int

	// liveMDA is the Phase 3 observe-mode MDA upgrade service (may be nil when
	// MDM client is disabled or live_mda_enabled=false).
	liveMDA liveMDAUpgrader
	// modelAdmissionSections are the SPEC-047-R001 v0.1.5 per-provider
	// decision critical sections and binding generations.
	modelAdmissionSections providerSections
	// modelAdmissionOperatorLimiter rate-limits operator decision requests
	// per credential and source address, never drawing on a provider window.
	modelAdmissionOperatorLimiter operatorRateLimiter

	// computeScoring is the SPEC-036 §5A engine, set by StartComputeScoring.
	computeScoring atomic.Pointer[computeScoringEngine]
}

// liveMDAUpgrader is the minimal interface satisfied by mdm.LiveMDAService.
// Using an interface allows the WS package to avoid a hard import of mdm
// and keeps the wiring optional/nil-safe.
type liveMDAUpgrader interface {
	RequestAndMaybeUpgrade(providerID, assignedID, serial string)
	AttachCachedMDAProof(providerID, assignedID string) bool
}

// TokenValidator handles inspection of a Bearer header on the WS connect.
// Intentionally narrow — issuance is a separate concern (see TokenIssuer)
// so test seams can mock validation independently.
//
// SPEC-003 v0.8.4 (fix-pass-5) added `ValidateAndMarkTokenUsed` to close
// the TOCTOU window between `ValidateToken` and `MarkTokenUsed`. Ordinary
// and previously confirmed credentials are marked during that atomic
// validation. Fresh bootstrap credentials remain provisional until every
// provider-ID-bound hello/evidence/admission check succeeds; MarkTokenUsed
// commits that boundary before registration or an accepted response.
//
// `ValidateToken` is retained as a separate method for read-only
// validations that don't need to record use (operator tooling, status).
// `MarkTokenUsed` is retained for backwards compatibility and tests.
type TokenValidator interface {
	ValidateToken(context.Context, string) (string, bool, error)
	MarkTokenUsed(context.Context, string) error
	ValidateAndMarkTokenUsed(context.Context, string) (string, bool, error)
}

type providerTokenCustodyHistoryStore interface {
	HasRevokedTokenForProvider(context.Context, string) (bool, error)
}

// selfServeTokenIssuer is the optional tokenless-mint seam. *auth.Store
// implements it; it refuses provider_ids with revoked token history inside
// the mint transaction (SPEC-003 FR-C9.4(e)).
type selfServeTokenIssuer interface {
	IssueSelfServeToken(ctx context.Context, providerID, providerName, referralCode string, policy auth.ReferralPolicy) (auth.TokenRecord, string, error)
}

// TokenIssuer handles SPEC-003 v0.8 FR-C9.1 self-serve provisional token
// minting plus FR-C9.4 TOFU enforcement. Split from TokenValidator per
// the codex architect review on PR #44 (interface segregation): a future
// deployment may wire a validator backed by a remote service while
// issuance remains local, or vice versa. Production wires the same
// concrete *auth.Store to both, but the two roles are decoupled at the
// interface layer so the seam exists when needed.
type TokenIssuer interface {
	// IssueToken returns (record, cleartext_token, err). On success,
	// only the cleartext is used in the ack frame; the record is
	// logged. On `auth.ErrActiveTokenAlreadyExists` (the partial
	// unique index trapped a duplicate), the caller maps the error
	// to admit-tokenless with AuthBearerlessDuplicate marking — see
	// resolveProvisionalToken in this package and SPEC-003 v0.8.4
	// FR-C9.4 (composed self-heal + race-loss quarantine).
	IssueToken(ctx context.Context, providerID, providerName string) (auth.TokenRecord, string, error)
	// HasActiveTokenForProvider implements the Wave 2 custody gate:
	// when true, the server MUST refuse tokenless mutation for this
	// provider_id and close the connection. Changing an active token now
	// requires proof of the existing token or an operator recovery path.
	HasActiveTokenForProvider(ctx context.Context, providerID string) (bool, error)
}

type BootstrapTokenStore interface {
	MintBootstrapToken(context.Context, auth.BootstrapMintRequest) (auth.BootstrapMint, error)
	LookupBootstrapIdentityPubkey(context.Context, string) ([]byte, bool, error)
	BootstrapIdentityExists(context.Context, string) (bool, error)
}

// admissionIdentityStore is optional so bootstrap-only alternate stores and
// narrow test doubles remain source-compatible. Ordinary provider enrollment
// fails closed when this capability is unavailable.
type admissionIdentityStore interface {
	LookupAdmissionIdentityPubkey(context.Context, string) ([]byte, bool, error)
	AdmissionIdentityExists(context.Context, string) (bool, error)
	BindAdmissionIdentity(context.Context, string, string, []byte, time.Time) error
}

// admissionIdentityRotationStore is optional so narrow test doubles and
// alternate bootstrap stores remain source-compatible. Production *auth.Store
// implements it; a proposed rotation fails closed when the capability is not
// available.
type admissionIdentityRotationStore interface {
	LookupAdmissionIdentityState(context.Context, string, time.Time) (auth.AdmissionIdentityState, bool, error)
	RotateAdmissionIdentity(context.Context, string, string, []byte, []byte, int, time.Time) (auth.AdmissionIdentityState, error)
	RecoverAdmissionIdentity(context.Context, string, string, []byte, []byte, int, time.Time) (auth.AdmissionIdentityState, auth.AdmissionIdentityRecoveryAuthorization, error)
}

type providerAuth struct {
	validated  bool
	providerID string
	token      string
	tokenScope string
	sourceIP   string
	// handshakeDeadline, when set, is an absolute wall-clock bound on the
	// whole pre-session handshake. Overflow-admitted connections use it so
	// the v2 handshake cannot extend the short overflow deadline.
	handshakeDeadline time.Time
}

type IdentitySignatureStore interface {
	LookupProviderAuthPolicy(ctx context.Context, providerID string) (signatureExemptUntil *time.Time, grantedBy string, ok bool, err error)
	LookupProviderIdentityPubkey(ctx context.Context, providerID string) ([]byte, bool, error)
}

type AdmissionIdentityRecoveryAuthorization = auth.AdmissionIdentityRecoveryAuthorization

type ProviderAuthPolicyAdminStore interface {
	RequestProviderAuthPolicyExemption(ctx context.Context, pendingID, providerID, requestedBy string, requestedUntil time.Time, reason, incidentID string) error
	ApproveProviderAuthPolicyExemption(ctx context.Context, pendingID, approvedBy string) (providerID, requestedBy string, requestedUntil time.Time, reason, incidentID string, err error)
	SeedProviderAuthPolicyCutover(ctx context.Context, cutover time.Time, cliProviderIDs []string) (int64, error)
}

type AdmissionIdentityRecoveryAdminStore interface {
	RequestAdmissionIdentityRecovery(ctx context.Context, authorization AdmissionIdentityRecoveryAuthorization, now time.Time) (AdmissionIdentityRecoveryAuthorization, error)
	ApproveAdmissionIdentityRecovery(ctx context.Context, pendingID, approvedBy string, now time.Time) (AdmissionIdentityRecoveryAuthorization, error)
}

// HardwareTrustAdminStore backs the durable operator hardware-trust approval
// path (issue #582). The request/approve methods route through separate DB
// handles authenticated as the split hardware_trust_requester /
// hardware_trust_approver roles so no single operator key can both request and
// approve a trust root.
type HardwareTrustAdminStore interface {
	RequestHardwareTrustApproval(ctx context.Context, pendingID string, jobID int64, requestedBy string, expiresAt *time.Time, reason, incidentID string) (providerID, hardwareIdentityHash, chipNormalized string, unifiedMemoryGB int, err error)
	ApproveHardwareTrustApproval(ctx context.Context, pendingID, approvedBy string) (providerID, hardwareIdentityHash, chipNormalized string, unifiedMemoryGB int, expiresAt *time.Time, reason, incidentID, source string, effectiveExpiresAt *time.Time, err error)
	RevokeHardwareTrustApproval(ctx context.Context, providerID, hardwareIdentityHash, revokedBy, reason string) (chipNormalized string, unifiedMemoryGB int, nowUntrusted bool, err error)
	// ProviderHardwareTrustState reports, as of `at`, whether the provider
	// holds any hardware-trust root and whether one is active (SPEC-047 R009:
	// trust sanction = held and none active; intake eligibility = active).
	ProviderHardwareTrustState(ctx context.Context, providerID string, at time.Time) (held bool, active bool, err error)
	ListWaitingTrustJobs(ctx context.Context, afterID int64, limit int) ([]onboarding.WaitingTrustJob, error)
}

// ProviderTrustChecker backs active-session hardware-trust enforcement (issue
// #582 FIX B). SessionsWithoutActiveTrust is the single batched read for the
// bounded revalidation sweep: given each active session's EXACT admitted
// hardware tuple, it returns the subset whose tuple no longer has an active
// trust root. It is read-only against the provider_onboarding role. Wired only
// when the hardware trust hello gate (the admission trust join) is enabled, so
// non-onboarding deployments run no sweep.
//
// There is deliberately NO registration-time re-check (issue #582 FIX A): trust
// is authorized at the hello gate (checkAutotuneHelloGate → LatestVerified),
// which runs BEFORE any durable mutation (token/PairOT/referral). A
// commit-then-refuse recheck after minting is the exact onboarding/recovery
// deadlock #582 exists to remove; the residual hello-gate→register TOCTOU is
// covered by this bounded sweep, which evicts but NEVER refuses a committed session.
type ProviderTrustChecker interface {
	SessionsWithoutActiveTrust(ctx context.Context, admitted []onboarding.AdmittedTuple) ([]onboarding.AdmittedTuple, error)
}

type IdlePrewarmRecorder interface {
	RecordIdlePrewarmEvent(ctx context.Context, providerID, event, reason string) error
}

// HardwareProfileRefresher backs Epic #1235 Child B / B1: refreshing the
// onboarding-only provider_hardware_profiles row from heartbeat-observed
// fields (chip, unified memory, running binary version) so it does not go
// stale for a provider that stays connected across an autoupdate without
// re-registering. See onboarding.PGStore.RefreshProviderHardwareProfile for
// why this is UPDATE-only.
type HardwareProfileRefresher interface {
	RefreshProviderHardwareProfile(ctx context.Context, providerID, appVersion string, observedAt time.Time) error
}

// AutoupdateOutcomeSink backs Epic #1235 Child B / B2: durably ingesting each
// DISTINCT autoupdate outcome/reason a provider reports on heartbeat/
// state_update so fleet-wide autoupdate convergence is queryable. Callers
// must de-duplicate repeated heartbeat echoes of the same event themselves
// (see recordAutoupdateOutcomeIfChanged) — this sink always inserts.
type AutoupdateOutcomeSink interface {
	RecordAutoupdateOutcome(ctx context.Context, rec onboarding.AutoupdateOutcomeRecord) error
}

// SupervisorEventSink backs RFC-001 §7 / F5 (#1386): durably ingesting the
// SEPARATE supervisor-telemetry beacon a provider carries as
// `last_supervisor_event` (SPEC-025 §5.4) so coordinator-side liveness-recovery
// observability (restart/deferral counters, flap history, correlation) is
// queryable. Observability-only; never merged into provider_autoupdate_events.
// Callers de-duplicate identical heartbeat echoes upstream
// (see recordSupervisorEventIfChanged); the sink upserts latest-wins by seq.
type SupervisorEventSink interface {
	RecordSupervisorEvent(ctx context.Context, rec onboarding.SupervisorEventRecord) error
	// ResetSupervisorDwell breaks dwell continuity for a provider on disconnect/
	// session replacement (SPEC-025 §5.4): a pending restart's in-flight dwell
	// timer is cleared so a reconnect within the staleness window cannot bridge a
	// silent gap into a false "held".
	ResetSupervisorDwell(ctx context.Context, providerID string) error
}

type IdlePrewarmMetrics interface {
	IncIdlePrewarmEvent(event, reason string)
}

type ModelHashMismatchMetrics interface {
	IncModelHashMismatch()
}

type CredentialBootstrapMetrics interface {
	IncCredentialBootstrap(outcome string)
}

// CapacityOverClaimMetrics receives the issue-#764 tripwire. The counter is
// PERMANENT: it is a process-lifetime prometheus counter that never resets and
// is incremented on EVERY offending frame, not once per provider — a box that
// keeps over-claiming keeps counting, so the rate is itself the signal.
type CapacityOverClaimMetrics interface {
	IncCapacityOverClaim(phase string)
}

// EventProviderCapacityOverClaim is the structured-log event name for a
// provider-reported capacity claim above pool.max_concurrency_ceiling.
const EventProviderCapacityOverClaim = "provider_capacity_over_claim"

// EventProviderBenchmarkQuarantine is the structured-log event name for an
// issue-#765 fail-suspect transition (quarantined / released).
const EventProviderBenchmarkQuarantine = "provider_benchmark_quarantine"

// EventProviderAdmissionCeilingExclusion is the structured-log event name for a
// SPEC-032 FR-HG7 route-exclusion transition.
const EventProviderAdmissionCeilingExclusion = "provider_admission_ceiling_exclusion"

// EventProviderAdmissionEvidenceStale is the structured-log event name for a
// SPEC-032 FR-HG6 session-time evidence TTL route-exclusion transition.
const EventProviderAdmissionEvidenceStale = "provider_admission_evidence_stale"

// capacity-over-claim tripwire phases. Closed set — used as a prometheus label.
const (
	capacityPhaseHello       = "hello"
	capacityPhaseHeartbeat   = "heartbeat"
	capacityPhaseStateUpdate = "state_update"
)

const (
	idlePrewarmEventBurst           = 10
	idlePrewarmEventRefillPerSecond = 1
	idlePrewarmEventQueueSize       = 1024
	idlePrewarmLimiterTTL           = 15 * time.Minute
)

type idlePrewarmLimiter struct {
	mu     sync.Mutex
	tokens int
	last   time.Time
}

type idlePrewarmRecord struct {
	providerID string
	event      string
	reason     string
}

type Option func(*Server)

// WithPerfStore shares the buyer router's SPEC-002-R005 measured-performance
// store with /poolz.
func WithPerfStore(store *routing.PerfStore) Option {
	return func(s *Server) { s.perf = store }
}

func WithFleetCache(store *fleetcache.Store) Option {
	return func(s *Server) { s.fleetCache = store }
}

type RelayBlindKeySink interface {
	AcceptProviderKeys(context.Context, string, string, []relayblind.KeyRecord, time.Time) error
}

func WithRelayBlindKeySink(sink RelayBlindKeySink) Option {
	return func(s *Server) { s.relayBlindKeys = sink }
}

// WithPrivacyAuthority wires SPEC-049 posture verification. A nil authority
// leaves privacy-class challenges and key acceptance off.
func WithPrivacyAuthority(authority *relayblind.PrivacyAuthority) Option {
	return func(s *Server) { s.privacyAuthority = authority }
}

// WithAutotuneCatalog wires the verified release used for provider catalog
// compatibility and acknowledgement independently of the optional evidence
// gate.
func WithAutotuneCatalog(catalog *autotune.Catalog, compatible ...*autotune.Catalog) Option {
	return func(s *Server) {
		// Construction runs before Serve() launches any goroutine, so this
		// write is lock-free; runtime swaps use SetAutotuneCatalog.
		s.autotuneCatalog = catalog
		s.autotuneCompatibleCatalogs = buildCompatibleCatalogSet(catalog, compatible)
	}
}

// buildCompatibleCatalogSet rebuilds the previous/compatible admission map.
// Distinct version IDs are keyed by version (the #1268 previous-release path).
// A freshness restamp that keeps the same version id but changes generated_at
// (and therefore SHA) is keyed by SHA so a live process that still hellos the
// leftover signed bytes can be admitted without flipping current. Identical
// SHA to the active catalog is still dropped (not a leftover).
func buildCompatibleCatalogSet(catalog *autotune.Catalog, compatible []*autotune.Catalog) map[string]*autotune.Catalog {
	next := make(map[string]*autotune.Catalog, len(compatible)*2)
	for _, previous := range compatible {
		if previous == nil || previous.Version == "" || autotune.IsPermanentlyRejectedReleaseID(previous.Version) {
			continue
		}
		if catalog != nil && previous.Version == catalog.Version && previous.SignerKeyID != catalog.SignerKeyID {
			continue
		}
		if catalog == nil || previous.Version != catalog.Version {
			next[previous.Version] = previous
		}
		sha := strings.ToLower(strings.TrimSpace(previous.SHA256))
		if sha == "" || (catalog != nil && strings.EqualFold(sha, catalog.SHA256)) {
			continue
		}
		next[sha] = previous
	}
	return next
}

// CompatibleCatalogSet is the admission map SetAutotuneCatalog installs for
// current + compatible; exported so the offline release validator reports
// exactly what a reload would admit.
func CompatibleCatalogSet(catalog *autotune.Catalog, compatible []*autotune.Catalog) map[string]*autotune.Catalog {
	return buildCompatibleCatalogSet(catalog, compatible)
}

func compatibleCatalogBySHA(compatible map[string]*autotune.Catalog, sha string) *autotune.Catalog {
	if compatible == nil {
		return nil
	}
	return compatible[strings.ToLower(strings.TrimSpace(sha))]
}

// currentAutotuneCatalog returns the active catalog under RLock. The pointer is
// immutable once published, so it stays valid after the lock is released.
func (s *Server) currentAutotuneCatalog() *autotune.Catalog {
	s.autotuneCatalogMu.RLock()
	defer s.autotuneCatalogMu.RUnlock()
	return s.autotuneCatalog
}

// autotuneCatalogSnapshot returns the active catalog and the compatible map
// together under a single RLock, so a reader that consults both cannot observe
// a torn (current, compatible) pair across a concurrent SetAutotuneCatalog. The
// compatible map is replaced wholesale (never mutated in place), so the returned
// reference stays safe to read after the lock is released.
func (s *Server) autotuneCatalogSnapshot() (*autotune.Catalog, map[string]*autotune.Catalog) {
	s.autotuneCatalogMu.RLock()
	defer s.autotuneCatalogMu.RUnlock()
	return s.autotuneCatalog, s.autotuneCompatibleCatalogs
}

// catalogSanctionIdentity is the registry's SanctionResolver: the identity
// of the signed row a model id names (autotune.Catalog.CanonicalModelID) in
// the active release, else in the first compatible release (by key order)
// that carries it, so a session admitted on a retained previous release keys
// its sanctions on its own row.
func (s *Server) catalogSanctionIdentity(modelKey string) (string, bool) {
	current, compatible := s.autotuneCatalogSnapshot()
	if id, ok := current.CanonicalModelID(modelKey); ok {
		return id, true
	}
	if len(compatible) == 0 {
		return "", false
	}
	keys := make([]string, 0, len(compatible))
	for key := range compatible {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	for _, key := range keys {
		if id, ok := compatible[key].CanonicalModelID(modelKey); ok {
			return id, true
		}
	}
	return "", false
}

// SetAutotuneCatalog atomically swaps the active + compatible catalogs. The
// SIGHUP feed reload calls this only after the new feed is parsed and validated;
// on any validation failure the caller keeps the prior catalog (fail-closed).
func (s *Server) SetAutotuneCatalog(catalog *autotune.Catalog, compatible ...*autotune.Catalog) {
	if s.artifactIdentitySets.stagingEnabled() {
		// SPEC-047-R001 v0.1.5: the reload stages every part of the release
		// and publishes them as ONE act (SetArtifactIdentitySets, or the
		// end-of-reload RefreshTier2HashStatuses when no feed publish
		// follows), so no reader observes a catalog without its identity
		// sets and Tier-2 material.
		s.artifactIdentitySets.stageCatalog(catalog, compatible)
		return
	}
	s.publishRelease(catalog, compatible, nil, true)
	s.afterReleasePublished()
}

// publishRelease installs catalog + compatible set (when catalogGiven), the
// identity sets, and any staged Tier-2 material under the release write lock
// and bumps the release generation once.
func (s *Server) publishRelease(catalog *autotune.Catalog, compatible []*autotune.Catalog, sets map[string]*artifactidentity.Index, catalogGiven bool) uint64 {
	s.artifactIdentitySets.mu.Lock()
	defer s.artifactIdentitySets.mu.Unlock()
	return s.publishReleaseLocked(catalog, compatible, sets, catalogGiven)
}

// publishReleaseLocked is publishRelease for a caller holding the release
// write lock.
func (s *Server) publishReleaseLocked(catalog *autotune.Catalog, compatible []*autotune.Catalog, sets map[string]*artifactidentity.Index, catalogGiven bool) uint64 {
	if catalogGiven {
		s.installCatalogLocked(catalog, compatible)
	}
	return s.artifactIdentitySets.publishLocked(sets, false)
}

// installCatalogLocked swaps the admission catalog and compatible set and,
// in the same autotuneCatalogMu hold, applies the native-MTP canary bank
// transition the reload staged (SPEC-031-R033): the bank moves with the
// catalog, so no reader admits a new-release tuple against the old catalog
// or keeps an obsolete release's bank current. The caller holds the release
// write lock.
func (s *Server) installCatalogLocked(catalog *autotune.Catalog, compatible []*autotune.Catalog) {
	next := buildCompatibleCatalogSet(catalog, compatible)
	transition := s.nativeMTPCanaryStagedBank.Swap(nil)
	s.autotuneCatalogMu.Lock()
	s.autotuneCatalog = catalog
	s.autotuneCompatibleCatalogs = next
	s.applyNativeMTPCanaryBankTransitionLocked(transition)
	s.autotuneCatalogMu.Unlock()
}

// publishStagedKeepingSets publishes whatever a reload staged (catalog half,
// Tier-2 material) while keeping the current identity sets — the path for a
// reload whose feed publish never arrived.
func (s *Server) publishStagedKeepingSets() uint64 {
	s.artifactIdentitySets.mu.Lock()
	defer s.artifactIdentitySets.mu.Unlock()
	catalog, compatible, staged := s.artifactIdentitySets.takeStagedCatalog()
	if staged {
		s.installCatalogLocked(catalog, compatible)
	}
	return s.artifactIdentitySets.publishLocked(nil, true)
}

// SetArtifactIdentityIndex installs (or, with nil, removes) the expected-
// identity set at runtime; the SIGHUP feed publish observer calls it with the
// index rebuilt from the exact feeds just published.
func (s *Server) SetArtifactIdentityIndex(index *artifactidentity.Index) {
	var sets map[string]*artifactidentity.Index
	if index != nil {
		sets = map[string]*artifactidentity.Index{index.Provenance().CandidateCatalogSHA256: index}
	}
	s.SetArtifactIdentitySets(sets)
}

// SetArtifactIdentitySets publishes the release: the identity set of every
// retained release keyed by its candidate-catalog body digest (SPEC-010-R004
// v1.8), together with a staged admission catalog and staged Tier-2 material
// when the reload staged them — ONE atomic publication under the release
// write lock, one generation bump (SPEC-047-R001 v0.1.5). Called by the
// buyer feed-publish observer with the sets rebuilt from the exact feeds
// just published; nil publishes with no artifact-derived identity.
func (s *Server) SetArtifactIdentitySets(sets map[string]*artifactidentity.Index) uint64 {
	return s.PublishArtifactIdentitySets(sets, false)
}

// PublishArtifactIdentitySets is SetArtifactIdentitySets with the current
// release's feed-integrity outcome recorded (an offered feed-path pair is
// then `catalog_artifact_feed_integrity_failure` rather than
// `no_artifact_match`). After publication the SPEC-047-R006 sweeps run.
func (s *Server) PublishArtifactIdentitySets(sets map[string]*artifactidentity.Index, feedIntegrityFailed bool) uint64 {
	return s.PublishArtifactIdentitySetsWith(sets, feedIntegrityFailed, nil)
}

// PublishArtifactIdentitySetsWith is PublishArtifactIdentitySets that also
// runs `commit` (the buyer's served-feed-bytes swap) inside the same
// write-lock hold: the served feeds are part of the release snapshot.
func (s *Server) PublishArtifactIdentitySetsWith(sets map[string]*artifactidentity.Index, feedIntegrityFailed bool, commit func()) uint64 {
	s.artifactIdentitySets.mu.Lock()
	// The staged catalog is consumed, the integrity outcome recorded, and the
	// catalog / identity sets / Tier-2 material / generation swapped under
	// ONE write-lock hold: no release reader observes any part ahead of the
	// others. The served feed bytes are committed LAST inside the same hold:
	// a lock-free feed reader can at worst see the previous bytes against the
	// new internal release (a provider admitted from them is a retained
	// compatible-previous release), never new bytes the coordinator does not
	// yet recognise.
	catalog, compatible, staged := s.artifactIdentitySets.takeStagedCatalog()
	s.artifactIdentitySets.feedIntegrityFailed = feedIntegrityFailed
	generation := s.publishReleaseLocked(catalog, compatible, sets, staged)
	if commit != nil {
		commit()
	}
	s.artifactIdentitySets.mu.Unlock()
	s.afterReleasePublished()
	return generation
}

// ReleaseGeneration is the monotonic generation of the published release
// snapshot; decisions record the generation they evaluated under and route
// time requires a binding validated under the current one.
func (s *Server) ReleaseGeneration() uint64 { return s.artifactIdentitySets.generation() }

// withReleaseRead runs fn under the release read lock so it observes one
// consistent release snapshot (catalog, identity sets, Tier-2 material,
// generation). Never nest: a nested read lock deadlocks against a waiting
// publisher. Lock order: provider section → registry → release read lock.
func (s *Server) withReleaseRead(fn func()) {
	if hook := s.artifactIdentitySets.onReadLocked; hook != nil {
		s.artifactIdentitySets.mu.RLock()
		hook()
		defer s.artifactIdentitySets.mu.RUnlock()
		fn()
		return
	}
	s.artifactIdentitySets.mu.RLock()
	defer s.artifactIdentitySets.mu.RUnlock()
	fn()
}

// artifactIdentitySetFor is the identity set bound to the given release
// (candidate-catalog body digest), or nil when the coordinator holds none.
func (s *Server) artifactIdentitySetFor(release string) *artifactidentity.Index {
	return s.artifactIdentitySets.setFor(release)
}

// CurrentAutotuneCatalog exposes the live active catalog to the coordinator's
// SIGHUP reload so it validates the tier2 binding against the catalog actually
// in force (which a prior successful reload may have advanced past the boot
// pointer), never a stale boot capture.
func (s *Server) CurrentAutotuneCatalog() *autotune.Catalog {
	return s.currentAutotuneCatalog()
}

// resolveProviderCatalog resolves the catalog a live session was admitted
// against by the release id it presented at hello, NOT the stored
// current/previous mode label. A SIGHUP catalog swap (a freshness re-stamp)
// moves the active release, which makes the mode label stale but does not change
// CatalogReleaseID — the release whose SHA/evidence the session is bound to.
// Resolving by it keeps an already-admitted session valid across the swap
// (retained as a compatible "previous"), instead of resolving it against the new
// active catalog and failing its evidence SHA. Sessions without catalog metadata
// (legacy / not_required / bridge) return ok=false so callers skip catalog-bound
// checks exactly as before. isCurrent reports whether the resolved catalog is the
// active one, for callers that cross-check a previous release against the active.
func (s *Server) resolveProviderCatalog(provider pool.Provider) (resolved, current *autotune.Catalog, isCurrent, ok bool) {
	cur, compatible := s.autotuneCatalogSnapshot()
	return resolveProviderCatalogIn(provider, cur, compatible)
}

// resolveProviderCatalogIn is resolveProviderCatalog against one already
// captured (current, compatible) pair — a caller under the release read lock
// resolves the session's EXACT release (by release id, never by the stored
// admission mode, which goes stale after a re-stamp).
func resolveProviderCatalogIn(provider pool.Provider, cur *autotune.Catalog, compatible map[string]*autotune.Catalog) (resolved, current *autotune.Catalog, isCurrent, ok bool) {
	if !catalogEnvelopeAdmissionMode(provider.CatalogAdmissionMode) {
		return nil, nil, false, false
	}
	if sha := strings.ToLower(strings.TrimSpace(provider.CandidateCatalogSHA256)); sha != "" {
		// SHA first: same-id restamps share CatalogReleaseID with current, so
		// resolving by version alone would bind them to the active bytes.
		if cur != nil && strings.EqualFold(sha, cur.SHA256) {
			return cur, cur, true, true
		}
		if prev := compatible[sha]; prev != nil {
			return prev, cur, false, true
		}
	}
	if provider.CatalogReleaseID != "" {
		// Resolve by the exact release the session presented. This is the case
		// production catalogAdmission always produces, and it is what keeps a
		// live session valid across a swap: after a re-stamp the session's old
		// release is retained as a compatible "previous" and resolves here.
		if cur != nil && provider.CatalogReleaseID == cur.Version {
			return cur, cur, true, true
		}
		if prev := compatible[provider.CatalogReleaseID]; prev != nil {
			return prev, cur, false, true
		}
		// A non-empty release that is neither the active catalog nor a retained
		// compatible one is no longer served: resolution fails so the caller
		// treats the session as catalog-unavailable.
		return nil, cur, false, false
	}
	// Empty release id (a session admitted before catalog metadata existed):
	// honor the stored mode against the active catalog, matching pre-#1268
	// behavior. "previous" with no release id has no resolvable catalog.
	if provider.CatalogAdmissionMode == "current" && cur != nil {
		return cur, cur, true, true
	}
	return nil, cur, false, false
}

// WithArtifactIdentitySets installs the boot-time identity sets (one per
// retained release); construction runs before any goroutine, so lock-free.
func WithArtifactIdentitySets(sets map[string]*artifactidentity.Index) Option {
	return func(s *Server) {
		s.artifactIdentitySets.sets = sets
	}
}

// WithReleaseStaging makes SetAutotuneCatalog stage (rather than publish) so
// the SIGHUP reload's catalog, feeds, identity sets, and Tier-2 material
// become visible as one release publication (SPEC-047-R001 v0.1.5).
func WithReleaseStaging() Option {
	return func(s *Server) {
		s.artifactIdentitySets.staging = true
	}
}

// DiscardStagedRelease drops everything a reload staged (catalog half,
// Tier-2 material, canary bank transition) when the reload is rejected
// before publication, so the live release stays whole and no later
// publication promotes the rejected parts.
func (s *Server) DiscardStagedRelease() {
	s.nativeMTPCanaryStagedBank.Store(nil)
	tier2.DiscardStaged(s.artifactIdentitySets.discardStaged())
}

// StageTier2 implements tier2.ReleasePublisher: the reload's validated
// Tier-2 catalog is promoted with the next release publication.
func (s *Server) StageTier2(next *tier2.Catalog) {
	s.artifactIdentitySets.stageTier2(next)
}

func WithAutotuneCatalogEnforcement(enforced bool, bridgeDeadline time.Time) Option {
	return func(s *Server) {
		s.autotuneCatalogEnforced = enforced
		s.autotuneCatalogBridgeDeadline = bridgeDeadline.UTC()
	}
}

// WithAutotuneHelloGate wires Session B proof-of-weights capacity ceiling
// inputs. When cfg.ProofOfWeights.RequireAutotuneHelloGate is true, hello
// admission consults catalog + verified hardware-evidence before registering
// the provider.
func WithAutotuneHelloGate(catalog *autotune.Catalog, store autotune.EvidenceStore) Option {
	return func(s *Server) {
		s.autotuneCatalog = catalog
		s.autotuneEvidence = store
	}
}

func WithAutotuneEvidenceStore(store autotune.EvidenceStore) Option {
	return func(s *Server) {
		s.autotuneEvidence = store
	}
}

func WithTelemetryDriftEvaluator(evaluator *pow.Evaluator) Option {
	return func(s *Server) {
		s.SetTelemetryDriftEvaluator(evaluator)
	}
}

func WithTokenValidator(tokens TokenValidator) Option {
	return func(s *Server) {
		s.tokens = tokens
	}
}

// WithTokenIssuer installs the SPEC-003 v0.8 FR-C9 self-serve issuance
// backend. Separate from WithTokenValidator so tests can inject mint
// failures (mintFailingStore in provider_token_self_serve_test.go)
// without disturbing validator behavior. Production wiring passes the
// same *auth.Store to both options.
func WithTokenIssuer(issuer TokenIssuer) Option {
	return func(s *Server) {
		s.issuer = issuer
	}
}

func WithBootstrapTokenStore(store BootstrapTokenStore) Option {
	return func(s *Server) {
		s.bootstrapTokens = store
	}
}

func WithReferralPolicy(policy auth.ReferralPolicy) Option {
	return func(s *Server) {
		s.referralPolicy = policy
	}
}

func WithGitHubAuthStore(store *auth.Store) Option {
	return func(s *Server) {
		s.authStore = store
	}
}

func WithIdentitySignatureStore(store IdentitySignatureStore) Option {
	return func(s *Server) {
		s.identitySignatures = store
	}
}

func WithProviderAuthPolicyAdminStore(store ProviderAuthPolicyAdminStore) Option {
	return func(s *Server) {
		s.authPolicyAdmin = store
	}
}

func WithAdmissionIdentityRecoveryAdminStore(store AdmissionIdentityRecoveryAdminStore) Option {
	return func(s *Server) {
		s.admissionIdentityRecoveryAdmin = store
	}
}

func WithHardwareTrustAdminStore(store HardwareTrustAdminStore) Option {
	return func(s *Server) {
		s.hardwareTrustAdmin = store
	}
}

// WithProviderTrustChecker installs the active-session hardware-trust
// revalidation backend (issue #582 FIX A/B). Wired alongside the hardware trust
// hello gate; presence gates both the periodic revalidation sweep and the
// registration-time re-check.
func WithProviderTrustChecker(checker ProviderTrustChecker) Option {
	return func(s *Server) {
		s.providerTrust = checker
	}
}

func WithProviderRewardsTrustTierStore(store ProviderRewardsTrustTierStore) Option {
	return func(s *Server) {
		s.rewardsTrust = store
	}
}

func WithIdlePrewarmRecorder(recorder IdlePrewarmRecorder) Option {
	return func(s *Server) {
		s.idlePrewarm = recorder
	}
}

// WithHardwareProfileRefresher installs the Epic #1235 Child B / B1 durable
// hardware-profile freshness backend. Nil (unset) keeps heartbeat handling
// exactly as it was before Child B: no Postgres write is attempted.
func WithHardwareProfileRefresher(refresher HardwareProfileRefresher) Option {
	return func(s *Server) {
		s.hardwareProfileRefresher = refresher
	}
}

// WithAutoupdateOutcomeSink installs the Epic #1235 Child B / B2 durable
// autoupdate-outcome ingest backend. Nil (unset) keeps heartbeat/state_update
// handling exactly as it was before Child B: no Postgres write is attempted.
func WithAutoupdateOutcomeSink(sink AutoupdateOutcomeSink) Option {
	return func(s *Server) {
		s.autoupdateOutcomes = sink
	}
}

// WithSupervisorEventSink installs the RFC-001 §7 / F5 durable supervisor-
// telemetry ingest backend (SPEC-025 §5.4). Nil (unset) keeps heartbeat/
// state_update handling exactly as before: no Postgres write is attempted.
func WithSupervisorEventSink(sink SupervisorEventSink) Option {
	return func(s *Server) {
		s.supervisorEvents = sink
	}
}

func WithIdlePrewarmMetrics(metrics IdlePrewarmMetrics) Option {
	return func(s *Server) {
		s.idlePrewarmMetrics = metrics
	}
}

func WithModelHashMismatchMetrics(metrics ModelHashMismatchMetrics) Option {
	return func(s *Server) {
		s.modelHashMismatchMetrics = metrics
	}
}

func WithCredentialBootstrapMetrics(metrics CredentialBootstrapMetrics) Option {
	return func(s *Server) {
		s.credentialBootstrapMetrics = metrics
	}
}

func WithCapacityOverClaimMetrics(metrics CapacityOverClaimMetrics) Option {
	return func(s *Server) {
		s.capacityOverClaimMetrics = metrics
	}
}

func WithComputeIntegrityStatusSource(source ComputeIntegrityStatusSource) Option {
	return func(s *Server) {
		s.computeIntegrityStatus = source
	}
}

func WithModelAdmissionStore(store ModelAdmissionStore) Option {
	return func(s *Server) {
		if store != nil {
			s.modelAdmissions = store
			if evidence, ok := store.(ModelAdmissionProbeEvidenceStore); ok {
				s.probeEvidence = evidence
			}
		}
	}
}

func WithModelAdmissionRouteReadStore(store ModelAdmissionStore) Option {
	return func(s *Server) {
		if store != nil {
			s.modelAdmissionRouteReads = store
		}
	}
}

type modelAdmissionRouteReadSplitStore struct {
	ModelAdmissionStore
	routeReads ModelAdmissionStore
}

func (s modelAdmissionRouteReadSplitStore) LatestModelAdmissionStatus(ctx context.Context, providerID, candidateID string) (ModelAdmissionEvent, bool, error) {
	return s.routeReads.LatestModelAdmissionStatus(ctx, providerID, candidateID)
}

func (s modelAdmissionRouteReadSplitStore) ModelAdmissionProviderRouteGeneration(ctx context.Context, providerID string) (uint64, error) {
	store, ok := s.routeReads.(interface {
		ModelAdmissionProviderRouteGeneration(context.Context, string) (uint64, error)
	})
	if !ok {
		return 0, errors.New("model admission route read store does not expose route generation")
	}
	return store.ModelAdmissionProviderRouteGeneration(ctx, providerID)
}

func splitModelAdmissionRouteReads(writer, routeReads ModelAdmissionStore) ModelAdmissionStore {
	if writer == nil || routeReads == nil {
		return writer
	}
	return modelAdmissionRouteReadSplitStore{ModelAdmissionStore: writer, routeReads: routeReads}
}

// WithModelAdmissionSubmissionsDisabled is the #1248 "offer submit" staged
// rollout switch. When set, the coordinator rejects NEW SPEC-047 offer
// submissions with a closed reason and writes no admission event, while status
// readback and provider withdrawals of already-recorded offers keep working.
// Default (unset) is the current behaviour: submissions enabled.
func WithModelAdmissionSubmissionsDisabled(disabled bool) Option {
	return func(s *Server) {
		s.modelAdmissionSubmitDisabled = disabled
	}
}

func WithGitHubOAuthClient(client githubOAuthClient) Option {
	return func(s *Server) {
		s.githubOAuth = client
	}
}

func WithVersion(v string) Option {
	return func(s *Server) {
		if v != "" {
			s.version = v
		}
	}
}

func WithNow(now func() time.Time) Option {
	return func(s *Server) {
		if now == nil {
			return
		}
		s.now = now
		s.admission = NewAdmissionManager(s.cfg.Admission, s.now)
	}
}

func WithExplorerHandler(handler http.Handler) Option {
	return func(s *Server) {
		s.explorer = handler
	}
}

func WithAdmissionStore(store AdmissionStateStore) Option {
	return func(s *Server) {
		s.admission.SetPersistence(store, func(err error) {
			s.log.Warn().Err(err).Msg("admission state persistence failed")
		})
	}
}

func WithCanarySanctionStore(store CanarySanctionStore) Option {
	return func(s *Server) {
		s.canarySanctions = store
	}
}

func WithNativeMTPCanaryJitter(fn func(time.Duration) time.Duration) Option {
	return func(s *Server) {
		if fn != nil {
			s.nativeMTPCanaryJitter = fn
		}
	}
}

// WithAuthAttemptRetentionBound overrides the default 1024-bound
// on the SPEC-002 v1.3.5 §7.9 auth-attempt retention store.
// INTENDED USE: tests that exercise the AC-K.16 retention-bound
// rejection path with a smaller bound (commonly 1). Production
// deployments SHOULD NOT lower the bound below 1024 (per
// SPEC-002 v1.3.5 R-7.9.6 recommended value); lower values
// will reject legitimate auth attempts under normal traffic.
func WithAuthAttemptRetentionBound(maxBound int) Option {
	return func(s *Server) {
		s.authAttempts = newAuthAttemptStore(maxBound)
	}
}

// WithRegistryOptions applies test-facing pool Registry options to the
// server-owned registry. Production wiring installs the heartbeat hash verifier
// automatically in NewServer; tests use this to inject Phase 2C emitters.
func WithRegistryOptions(opts ...pool.RegistryOption) Option {
	return func(s *Server) {
		if s.pool == nil {
			return
		}
		for _, opt := range opts {
			opt(s.pool)
		}
	}
}

// WithLiveMDA injects a Phase 3 live MDA upgrade service. When set,
// the server will call svc.RequestAndMaybeUpgrade in a goroutine after
// successful SE attestation auth (observe mode; never blocks auth).
func WithLiveMDA(svc liveMDAUpgrader) Option {
	return func(s *Server) {
		s.liveMDA = svc
	}
}

// AuthAttemptCount returns the number of in-flight auth-attempt
// retention entries. Test-only — production code MUST NOT
// condition behavior on this value (the retention bound is the
// operational gate per SPEC-002 v1.3.5 R-7.9.6 / AC-K.16).
func (s *Server) AuthAttemptCount() int {
	return s.authAttempts.count()
}

// UnauthenticatedPerIPSnapshot returns the current sum of per-IP unauthenticated
// WS handshake counters. Test-only; lets regression tests wait for handler
// goroutines to actually reserve their slots after gobwas.Dial returns.
func (s *Server) UnauthenticatedPerIPSnapshot() int {
	s.unauthPerIPMu.Lock()
	defer s.unauthPerIPMu.Unlock()
	total := 0
	for _, n := range s.unauthPerIP {
		total += n
	}
	return total
}

type pendingPreflight struct {
	providerID string
	assignedID string
	ch         chan PreflightAck
}

func NewServer(cfg config.Config, registry *pool.Registry, logger zerolog.Logger, opts ...Option) *Server {
	// Config validation guarantees a valid deadline whenever strict provider
	// admission is disabled. Parse defensively here as well: a malformed value
	// becomes a zero deadline, which keeps the runtime fail-closed.
	providerAdmissionBridgeDeadline, _ := cfg.AutotuneFeeds.ProviderAdmissionBridgeDeadlineTime()
	s := &Server{
		cfg:                           cfg,
		proofOfWeights:                cfg.ProofOfWeights,
		tier2:                         cfg.Tier2,
		compatibilitySet:              cloneCompatibilitySetPolicy(cfg.Coordinator.CompatibilitySet),
		pool:                          registry,
		log:                           logger,
		now:                           func() time.Time { return time.Now().UTC() },
		newUUID:                       func() string { return uuid.NewString() },
		started:                       time.Now().UTC(),
		unauth:                        make(chan struct{}, cfg.ProviderWSMaxUnauthenticatedConn()),
		unauthPerIP:                   map[string]int{},
		credentialOverflow:            make(chan struct{}, providerWSCredentialOverflowSlots),
		credentialOverflowByProvider:  map[string]bool{},
		credentialOverflowLastAdmit:   map[string]time.Time{},
		losslessnessProfiles:          map[LosslessnessProfileKey]LosslessnessProfileRecord{},
		losslessnessDraftAdmissions:   map[losslessnessDraftAdmissionKey]LosslessnessDraftAdmissionRecord{},
		losslessnessTargetGenerations: map[string]int{},
		losslessnessProfileCursor:     map[string]int{},
		autotuneCatalogEnforced:       cfg.AutotuneFeeds.EnforceProviderAdmission,
		autotuneCatalogBridgeDeadline: providerAdmissionBridgeDeadline,
		modelAdmissions:               NewMemoryModelAdmissionStore(),
		nativeMTPCanaryStore:          NewMemoryNativeMTPCanaryStateStore(),
		nativeMTPCanaryJitter:         jitteredCanaryInterval,
		// The published release generation is never the zero value: a
		// binding stamped 0 was never validated under any release.
		artifactIdentitySets:   releaseSnapshotState{gen: 1},
		modelAdmissionAttempts: map[string][]time.Time{},
		version:                "dev",
	}
	s.minProviderThroughputBits.Store(math.Float64bits(cfg.Routing.MinProviderThroughputTPS))
	s.recommendedBinaryVersion.Store(cfg.CoordinatorAdvertisedVersion.LatestBinaryVersion)
	s.authAttempts = newAuthAttemptStore(1024)
	s.bootstrapLimiter = newBootstrapMintLimiter(cfg.Auth)
	s.admission = NewAdmissionManager(cfg.Admission, s.now)
	for _, opt := range opts {
		opt(s)
	}
	s.loadNativeMTPCanaryBank()
	// SPEC-047-R012 reads the shared ledger database through the read-only
	// route-read handle when configured and writes its rollup on the writer.
	if source, ok := newSQLitePoolProvenSource(s.modelAdmissions, s.modelAdmissionRouteReads); ok {
		s.poolProven = source
	}
	s.modelAdmissions = splitModelAdmissionRouteReads(s.modelAdmissions, s.modelAdmissionRouteReads)
	if tier2.ModelHashActive(s.tier2) || strings.TrimSpace(s.tier2.ModelHashLegacyUntil) != "" {
		s.scheduleModelHashLegacyDeadline(s.tier2.ModelHashLegacyUntil)
	}
	if s.modelAdmissions != nil {
		// SPEC-047 v0.1.6: materialize the intake aggregate at startup and on
		// a fixed cadence; GET never scans.
		go s.runModelAdmissionIntakeLoop()
	}
	if s.poolProven != nil && s.probeEvidence != nil {
		// SPEC-047-R012: materialized on the same cadence; GET never scans.
		go s.runModelAdmissionPoolProvenLoop()
	}
	if s.idlePrewarm != nil {
		s.idlePrewarmQueue = make(chan idlePrewarmRecord, idlePrewarmEventQueueSize)
		go s.runIdlePrewarmRecorder()
	}
	if registry != nil {
		// M3-8d: route the heartbeat verifier through s.catalogRef() so a
		// caller that overrides the catalog via s.catalog (and the
		// SIGHUP swap of tier2.Default()) is honored on every heartbeat
		// rather than frozen at NewServer time.
		pool.WithModelIdentityResolver(func(req pool.ModelIdentityRequest) pool.ModelIdentityVerdict {
			return s.verifyModelIdentity(req)
		})(registry)
		// SPEC-036 FR-25: every name of one signed catalog row keys one
		// set of per-model sanctions.
		pool.WithSanctionResolver(s.catalogSanctionIdentity)(registry)
	}
	if s.currentAutotuneCatalog() != nil && !s.autotuneCatalogEnforced && !s.autotuneCatalogBridgeDeadline.IsZero() && registry != nil {
		go s.runAutotuneCatalogBridgeDeadline()
	}
	if cfg.Pool.CanaryEnabled && registry != nil {
		go s.runCanaryLoop()
	}
	// The loop runs whenever the canary is enabled: a SIGHUP release reload
	// can install the first bank after boot. A sweep with no bank is a no-op.
	if cfg.Pool.NativeMTPCanary.Enabled && registry != nil {
		go s.runNativeMTPCanaryLoop()
	}
	if registry != nil {
		go s.runSELivenessLoop()
	}
	if s.fleetCache != nil && registry != nil {
		go s.runFleetCachePurgeLoop()
	}
	if s.privacyAuthority != nil && registry != nil {
		go s.runPrivacyPostureLoop()
	}
	if cfg.Pool.LosslessnessProbe.Enabled && registry != nil {
		go s.runLosslessnessProbeLoop()
	}
	if registry != nil {
		// Inject the request-independent buyer-serving predicate so the FR-CAN22 floor
		// and the redundancy count apply the coordinator's routability gates
		// (RoutingEligible + transport-reachable + positive context + not
		// Tier-2-excluded), not just ServingCapable — a busy, negative-slot, or
		// transport-unreachable peer must not lift the floor. Request-dependent
		// context/quota are omitted (deferred to FR-CAN23, see canaryBuyerServing).
		registry.SetBuyerServingPredicate(s.canaryBuyerServing)
	}
	// Issue #582 FIX A + SPEC-032 FR-HG6/B2: bounded active-session trust
	// revalidation. Hardware-trust checks run when the trust checker is wired;
	// strict autotune evidence TTL checks run only when the hello gate is enabled
	// and its catalog+evidence dependencies are wired. Both use the same 30s
	// sweep cadence.
	if (s.providerTrust != nil || s.rewardsTrust != nil || (s.currentAutotuneCatalog() != nil && s.autotuneEvidence != nil)) && registry != nil {
		go s.runTrustRevalidationLoop()
	}
	if s.issuer != nil && registry != nil {
		// SPEC-003 FR-C9.4(f): a revoke closes the provider's live sessions.
		go s.runProviderTokenCustodyLoop()
	}
	return s
}

func cloneCompatibilitySetPolicy(policy config.CompatibilitySetConfig) config.CompatibilitySetConfig {
	policy.AcceptedIDs = append([]string(nil), policy.AcceptedIDs...)
	policy.RevokedIDs = append([]string(nil), policy.RevokedIDs...)
	policy.FirstHopBridgeIDs = append([]string(nil), policy.FirstHopBridgeIDs...)
	return policy
}

func (s *Server) compatibilitySetPolicy() config.CompatibilitySetConfig {
	s.compatibilitySetMu.RLock()
	defer s.compatibilitySetMu.RUnlock()
	return cloneCompatibilitySetPolicy(s.compatibilitySet)
}

// CompatibilitySetPolicyReload reserves the compatibility admission/publication
// lane for a validated SIGHUP policy. Call Publish to commit the policy or Abort
// to release the reservation after a later reload preparation failure.
type CompatibilitySetPolicyReload struct {
	server   *Server
	policy   config.CompatibilitySetConfig
	released bool
}

// BeginCompatibilitySetPolicyReload refuses reload policies that would strand
// currently connected sessions through accidental floor/repository/allowlist
// drift. The server keeps compatibilitySetMu locked until Publish or Abort, so
// admission verdicts, final ack release, and policy publication are serialized.
func (s *Server) BeginCompatibilitySetPolicyReload(policy config.CompatibilitySetConfig) (*CompatibilitySetPolicyReload, error) {
	policy = cloneCompatibilitySetPolicy(policy)
	s.compatibilitySetMu.Lock()
	if err := s.compatibilitySetPolicyReloadErrorLocked(policy); err != nil {
		s.compatibilitySetMu.Unlock()
		return nil, err
	}
	return &CompatibilitySetPolicyReload{server: s, policy: policy}, nil
}

// SetCompatibilitySetPolicy publishes the already-validated SIGHUP policy.
// An exact revocation stays connected update-only. Any other rejection is
// fenced and closed.
func (s *Server) SetCompatibilitySetPolicy(policy config.CompatibilitySetConfig) (int, error) {
	reload, err := s.BeginCompatibilitySetPolicyReload(policy)
	if err != nil {
		return 0, err
	}
	closed, _ := reload.Publish()
	return closed, nil
}

func (r *CompatibilitySetPolicyReload) Publish() (closed, updateOnly int) {
	if r == nil || r.released {
		return 0, 0
	}
	s := r.server
	s.compatibilitySet = r.policy
	closed, updateOnly, pendingCloses := s.closeCompatibilitySetRejectedSessionsLocked(r.policy)
	notices := s.compatibilityPolicyNoticesLocked()
	r.released = true
	s.compatibilitySetMu.Unlock()
	for _, pending := range pendingCloses {
		s.closeSession(pending.session, CloseInvalidHello, pending.reason)
	}
	// After the unlock: session.send can block on the writer, and the
	// handshake ack is still pending for an in-flight admission, which
	// queues this frame behind that ack.
	for _, notice := range notices {
		_ = notice.session.send(notice.payload)
	}
	return closed, updateOnly
}

// compatibilityPolicyNotice is the post-reload recommendation on an open
// socket. It is not a hello_ack: a second hello_ack makes the shipped v2 CLI
// drop autoupdate eligibility (it treats only type auth_response as v2).
type compatibilityPolicyNotice struct {
	session *providerSession
	payload []byte
}

func (s *Server) compatibilityPolicyNoticesLocked() []compatibilityPolicyNotice {
	if s.pool == nil || !s.compatibilitySet.Configured() {
		return nil
	}
	policy := s.compatibilitySet
	version := s.liveRecommendedBinaryVersion()
	notices := make([]compatibilityPolicyNotice, 0)
	for _, provider := range s.pool.Snapshot() {
		if strings.TrimSpace(provider.CompatibilitySetID) == "" || !s.isProviderTransportConnected(provider) {
			continue
		}
		session, found := s.storedSessionFor(provider.ProviderID, provider.AssignedID)
		if !found || session == nil {
			continue
		}
		body, err := json.Marshal(struct {
			Type                          string `json:"type"`
			CompatibilityPolicy           string `json:"compatibility_policy"`
			AcceptedCompatibilitySetID    string `json:"accepted_compatibility_set_id"`
			RecommendedCompatibilitySetID string `json:"recommended_compatibility_set_id"`
			RecommendedBinaryVersion      string `json:"recommended_binary_version,omitempty"`
			CompatibilitySetRevoked       bool   `json:"compatibility_set_revoked,omitempty"`
		}{
			Type:                          "compatibility_policy_v1",
			CompatibilityPolicy:           "configured",
			AcceptedCompatibilitySetID:    provider.CompatibilitySetID,
			RecommendedCompatibilitySetID: policy.TargetID,
			RecommendedBinaryVersion:      version,
			CompatibilitySetRevoked:       policy.IsUpdateOnly(provider.CompatibilitySetID),
		})
		if err != nil {
			continue
		}
		notices = append(notices, compatibilityPolicyNotice{session: session, payload: body})
	}
	return notices
}

func (r *CompatibilitySetPolicyReload) Abort() {
	if r == nil || r.released {
		return
	}
	r.released = true
	r.server.compatibilitySetMu.Unlock()
}

type compatibilitySetPendingClose struct {
	session *providerSession
	reason  string
}

// canaryBuyerServing reports whether p passes the coordinator's REQUEST-INDEPENDENT
// buyer-routability gates, for the FR-CAN22 last-provider floor. It requires:
//   - RoutingEligible() — state ready AND SlotsFree>0 AND auth/catalog/receipt gates
//     (excludes busy [SlotsFree==0] and negative-slot peers, stored verbatim from
//     heartbeats); AND
//   - transport-reachable — a WS-tunneled peer needs a live, open STORED session
//     (storedSessionFor; excludes the registration/disconnect windows where
//     IsWSTunneled holds but no session is stored), else a non-empty EndpointURL;
//     excludes an HTTPForwardingOnly peer with no endpoint; AND
//   - MaxContextTokens > 0 — a sanity gate excluding the degenerate zero window; AND
//   - not Tier-2-excluded (hash/encryption/attestation) — in-memory config + catalog.
//
// routing.min_provider_throughput_tps is intentionally omitted. That floor is a
// public-dispatch skip (/poolz.routing_eligible via publicRoutingEligible).
// Folding it into this predicate would let a canary trip degrade the last
// below-floor admitted session, which then fails /v1/pool/check buyer_serving
// through ServingCapable. Session liveness stays on heartbeat/admission gates.
//
// It deliberately does NOT evaluate REQUEST-DEPENDENT eligibility, because the floor
// runs without a request in hand:
//   - per-request context sufficiency (ProviderContextSufficient needs
//     MaxContextTokens >= the request's token estimate, so a peer advertising a tiny
//     positive window — e.g. 1 — passes here yet is filtered per request); and
//   - provisional quota (admission.CheckQuota shares the admission mutex with the
//     synchronous DB write in TryReserveRequest, so calling it under the registry
//     lock would couple pool.mu to that DB write — an availability convoy).
//
// A same-model peer that passes these gates but is filtered per-request (tiny
// context, exhausted quota) can therefore still lift the floor, and buyer routing
// SKIPS it without recording an FR-P11a breaker fault — so the breaker is not a
// universal backstop for that case. This is NOT a regression: the floor only ever
// SPARES a provider the prior canary would have removed (it never removes one the
// old code kept), so the adversarial-peer empty-pool outcome equals the pre-floor
// baseline. Adversarial-safe multi-provider peer-genuineness (full request-aware /
// coordinator-observed-serving eligibility) is deferred to FR-CAN23, with NO
// current-prod impact (single provider, canary disabled). See DECISION_CRITERIA
// Entry 180 / SPEC-031 §14.
func (s *Server) canaryBuyerServing(p pool.Provider) bool {
	return p.RoutingEligible() && s.buyerServingGates(p)
}

// buyerServingGates is canaryBuyerServing without the pool RoutingEligible
// predicate: the transport, context, Tier-2 warm-up and version-floor gates.
func (s *Server) buyerServingGates(p pool.Provider) bool {
	// Transport reachability, matching dispatch. A WS-tunneled peer is dispatchable
	// only via a live, open STORED session — dispatch returns ErrRelayClosed otherwise,
	// e.g. during the registration/disconnect windows where IsWSTunneled holds but
	// the session is not yet stored / already deleted (checked via storedSessionFor,
	// which touches only the sessions map — no pool.mu, so it is safe under the
	// floor's registry lock). An HTTP-forwarding peer needs a non-empty endpoint; a
	// provider-controlled `unknown_message_type` NAK can drop IsWSTunneled without
	// establishing one. Either way an unreachable peer must not lift the floor.
	if p.IsWSTunneled() {
		session, ok := s.storedSessionFor(p.ProviderID, p.AssignedID)
		if !ok || !session.isOpen() {
			return false
		}
	} else if strings.TrimSpace(p.EndpointURL) == "" {
		return false
	}
	// Sanity gate: a zero/negative context window can serve no request. NOTE this
	// does NOT make the peer routable — per-request context sufficiency
	// (MaxContextTokens >= the request's token estimate) is request-dependent and is
	// NOT evaluated here; a peer advertising a tiny positive window (e.g. 1) still
	// passes yet is filtered per-request. That request-dependent adversarial case,
	// like provisional quota, is deferred to FR-CAN23 (see SPEC-031 §14). The floor
	// remains a monotonic improvement — it only ever SPARES a provider the prior
	// canary would have removed — so this is not a regression.
	if p.MaxContextTokens <= 0 {
		return false
	}
	if s.tier2WarmupExcluded(p) {
		return false
	}
	// #768: a peer below the per-model version floor is not routable, so it
	// must not count as a buyer-serving peer either. Silent, like the tier2
	// predicate above it: this runs under the pool registry lock and can be
	// evaluated repeatedly per provider, and the same exclusion is already
	// logged once at the warmup gate.
	if !s.modelVersionFloor(p).Allowed {
		return false
	}
	return true
}

func (s *Server) autotuneCatalogBridgeActive() bool {
	return !s.autotuneCatalogEnforced &&
		!s.autotuneCatalogBridgeDeadline.IsZero() &&
		s.now().Before(s.autotuneCatalogBridgeDeadline)
}

func (s *Server) runAutotuneCatalogBridgeDeadline() {
	delay := time.Until(s.autotuneCatalogBridgeDeadline)
	if delay > 0 {
		timer := time.NewTimer(delay)
		defer timer.Stop()
		<-timer.C
	}
	s.autotuneCatalogBridgeMu.Lock()
	updated := s.pool.ExpireLegacyBridgeAdmissions()
	s.autotuneCatalogBridgeMu.Unlock()
	s.log.Warn().
		Time("autotune_provider_admission_bridge_deadline", s.autotuneCatalogBridgeDeadline).
		Int("legacy_sessions_excluded", updated).
		Msg("provider catalog migration bridge deadline reached; metadata-free sessions excluded from buyer serving")
}

// catalogRef returns the *tier2.Catalog this server reads through. Returns
// the explicit s.catalog override when present; otherwise the
// package singleton via tier2.Default(). Safe under SIGHUP reload because
// tier2.Default() is an atomic.Pointer load.
func (s *Server) catalogRef() *tier2.Catalog {
	if s.catalog != nil {
		return s.catalog
	}
	return tier2.Default()
}

func (s *Server) Admission() *AdmissionManager {
	return s.admission
}

// PoolSnapshot returns connected providers for uptime/trust evaluation hooks.
func (s *Server) PoolSnapshot() []pool.Provider {
	if s == nil || s.pool == nil {
		return nil
	}
	return s.pool.Snapshot()
}

func (s *Server) SetTier2Config(cfg config.Tier2Config) {
	s.tier2Mu.Lock()
	s.tier2 = cfg
	s.tier2Mu.Unlock()
	if tier2.ModelHashActive(cfg) || strings.TrimSpace(cfg.ModelHashLegacyUntil) != "" {
		s.scheduleModelHashLegacyDeadline(cfg.ModelHashLegacyUntil)
	} else {
		s.cancelModelHashLegacyDeadline()
	}
}

// SetMinProviderThroughputTPS hot-swaps the dispatch-quality floor used by
// /poolz.routing_eligible. A value <= 0 disables the skip. Session liveness
// (/v1/pool/check buyer_serving) and FR-CAN22 last-provider protection do
// not consult this floor.
func (s *Server) SetMinProviderThroughputTPS(floor float64) (changed bool) {
	prev := math.Float64frombits(s.minProviderThroughputBits.Swap(math.Float64bits(floor)))
	return prev != floor
}

func (s *Server) providerMeetsDispatchThroughputFloor(p pool.Provider) bool {
	floor := math.Float64frombits(s.minProviderThroughputBits.Load())
	if floor <= 0 {
		return true
	}
	routed, _ := routing.RoutedThroughput(p, s.perf, s.now())
	return routed >= floor
}

// publicRoutingEligible is the /poolz.routing_eligible predicate: request-
// independent buyer-serving gates plus the optional public-dispatch
// throughput skip and the buyer router's SPEC-022 R-2.7 catalog-material
// gate. FR-CAN22 last-provider protection uses canaryBuyerServing without
// either so a below-floor admitted session is not canary-degraded.
func (s *Server) publicRoutingEligible(p pool.Provider) bool {
	return s.canaryBuyerServing(p) && s.publicDispatchGates(p)
}

// publicDispatchGates are the public-projection gates beyond canaryBuyerServing:
// the optional dispatch throughput floor and the catalog-material gate.
func (s *Server) publicDispatchGates(p pool.Provider) bool {
	if !s.providerMeetsDispatchThroughputFloor(p) {
		return false
	}
	if gate := s.catalogMaterialRoutingGate.Load(); gate != nil && (*gate)(p) {
		return false
	}
	return true
}

// publicInService is the /poolz.in_service predicate (#2371): the same gates
// as publicRoutingEligible with pool.Provider.InService in place of
// RoutingEligible, so a provider that is busy on every slot or under a
// capacity hold is in service. Public status and health surfaces count it;
// buyer routing keeps routing_eligible, and serving_eligible keeps its #1570
// meaning for the gateway's served-context grant.
func (s *Server) publicInService(p pool.Provider) bool {
	return p.InService() && s.buyerServingGates(p) && s.publicDispatchGates(p)
}

// publicServingEligible is the /poolz.serving_eligible predicate (#1570):
// publicRoutingEligible apart from the free-slot term, so a provider that is
// serving but momentarily full still counts. The gateway uses it for the
// context the OpenRouter document advertises; buyer routing keeps
// routing_eligible.
func (s *Server) publicServingEligible(p pool.Provider) bool {
	if p.SlotsTotal > 0 && p.SlotsFree < 1 {
		p.SlotsFree = p.SlotsTotal
	}
	return s.publicRoutingEligible(p)
}

// SetCatalogMaterialRoutingGate injects the buyer router's request-independent
// SPEC-022 R-2.7 verdict (enforce mode and no Tier-2 route-snapshot material
// => excluded) so /poolz.routing_eligible agrees with buyer routing. Like the
// throughput floor it applies to the public projection only; the FR-CAN22
// last-provider floor (canaryBuyerServing) does not consult it. nil clears it.
func (s *Server) SetCatalogMaterialRoutingGate(excluded func(pool.Provider) bool) {
	if excluded == nil {
		s.catalogMaterialRoutingGate.Store(nil)
		return
	}
	s.catalogMaterialRoutingGate.Store(&excluded)
}

// SetBuyerUXConformanceStatus injects the buyer router's conformance record
// status (SPEC-023 §16.11) so /healthz can report which record file is in
// force. nil clears it.
func (s *Server) SetBuyerUXConformanceStatus(status func() (string, int)) {
	if status == nil {
		s.buyerUXConformanceStatus.Store(nil)
		return
	}
	s.buyerUXConformanceStatus.Store(&status)
}

func (s *Server) proofOfWeightsConfig() config.ProofOfWeightsConfig {
	s.proofOfWeightsMu.RLock()
	defer s.proofOfWeightsMu.RUnlock()
	return s.proofOfWeights
}

func (s *Server) SetTelemetryDriftEvaluator(evaluator *pow.Evaluator) {
	s.telemetryDriftMu.Lock()
	s.telemetryDrift = evaluator
	s.telemetryDriftGeneration++
	s.telemetryDriftMu.Unlock()
}

func (s *Server) ClearBenchmarkQuarantines() int {
	if s == nil || s.pool == nil {
		return 0
	}
	return s.pool.ClearBenchmarkQuarantines()
}

func (s *Server) telemetryDriftEvaluator() (*pow.Evaluator, uint64) {
	s.telemetryDriftMu.RLock()
	defer s.telemetryDriftMu.RUnlock()
	return s.telemetryDrift, s.telemetryDriftGeneration
}

type ProofOfWeightsReloadResult struct {
	Generation            uint64
	PreQuarantined        int
	Revalidated           int
	Sandboxed             int
	RouteExcluded         int
	StillEvidenceStale    int
	ClearedGateExclusions int
}

func (s *Server) SetProofOfWeightsConfig(next config.ProofOfWeightsConfig) ProofOfWeightsReloadResult {
	s.proofOfWeightsAdmissionMu.Lock()
	defer s.proofOfWeightsAdmissionMu.Unlock()

	result := ProofOfWeightsReloadResult{}
	defer func() {
		s.recordProofOfWeightsReloadResult(next, result)
	}()
	if next.RequireAutotuneHelloGate && s.pool != nil {
		result.PreQuarantined = s.pool.QuarantineForProofOfWeightsReload()
	}

	s.proofOfWeightsMu.Lock()
	s.proofOfWeights = next
	s.proofOfWeightsGeneration++
	result.Generation = s.proofOfWeightsGeneration
	s.proofOfWeightsMu.Unlock()

	if s.pool == nil {
		return result
	}
	if !next.RequireAutotuneHelloGate {
		for _, provider := range s.pool.Snapshot() {
			if !provider.AdmissionSandboxCredentialBypassed && s.pool.SetAdmissionSandboxed(provider.ProviderID, provider.AssignedID, false) {
				result.ClearedGateExclusions++
			}
			if s.pool.SetAdmissionEvidenceStale(provider.ProviderID, provider.AssignedID, false) {
				result.ClearedGateExclusions++
			}
			if s.pool.SetAdmissionCeilingExcluded(provider.ProviderID, provider.AssignedID, false) {
				result.ClearedGateExclusions++
			}
		}
		return result
	}

	result = s.revalidateProofOfWeightsAdmissions(next, result)
	return result
}

func (s *Server) recordProofOfWeightsReloadResult(cfg config.ProofOfWeightsConfig, result ProofOfWeightsReloadResult) {
	s.proofOfWeightsLastMu.Lock()
	defer s.proofOfWeightsLastMu.Unlock()
	s.proofOfWeightsLastConfig = cfg
	s.proofOfWeightsLastResult = result
	s.proofOfWeightsLastAt = s.now()
}

func (s *Server) LastProofOfWeightsReloadResult() (config.ProofOfWeightsConfig, ProofOfWeightsReloadResult, time.Time, bool) {
	s.proofOfWeightsLastMu.RLock()
	defer s.proofOfWeightsLastMu.RUnlock()
	if s.proofOfWeightsLastAt.IsZero() {
		return config.ProofOfWeightsConfig{}, ProofOfWeightsReloadResult{}, time.Time{}, false
	}
	return s.proofOfWeightsLastConfig, s.proofOfWeightsLastResult, s.proofOfWeightsLastAt, true
}

func (s *Server) revalidateProofOfWeightsAdmissions(cfg config.ProofOfWeightsConfig, result ProofOfWeightsReloadResult) ProofOfWeightsReloadResult {
	if s.currentAutotuneCatalog() == nil || s.autotuneEvidence == nil {
		for _, provider := range s.pool.Snapshot() {
			if s.pool.SetAdmissionEvidenceStale(provider.ProviderID, provider.AssignedID, true) {
				result.StillEvidenceStale++
			}
		}
		return result
	}
	ctx, cancel := context.WithTimeout(context.Background(), trustRevalidationSweepDeadlineCap)
	defer cancel()
	for _, provider := range s.pool.Snapshot() {
		if _, ok := s.sessionFor(provider.ProviderID, provider.AssignedID); !ok {
			continue
		}
		result.Revalidated++
		if provider.MaxAdmittedMinRAMGB <= 0 || !providerHasAdmittedTuple(provider) {
			prior, _, ok := s.pool.SetAdmissionGateFlags(provider.ProviderID, provider.AssignedID, pool.AdmissionGateFlags{
				AdmissionSandboxed: true,
			})
			if ok && !prior.AdmissionSandboxed {
				result.Sandboxed++
			}
			continue
		}
		stale, _ := s.admissionEvidenceStaleVerdict(ctx, provider)
		if stale {
			prior, _, ok := s.pool.SetAdmissionGateFlags(provider.ProviderID, provider.AssignedID, pool.AdmissionGateFlags{
				AdmissionEvidenceStale: true,
			})
			if ok && !prior.AdmissionEvidenceStale {
				result.StillEvidenceStale++
			}
			continue
		}
		verdict := s.admissionCeilingRouteVerdict(provider)
		prior, _, ok := s.pool.SetAdmissionGateFlags(provider.ProviderID, provider.AssignedID, pool.AdmissionGateFlags{
			AdmissionCeilingExcluded: verdict.excluded,
		})
		if ok && verdict.excluded && !prior.AdmissionCeilingExcluded {
			result.RouteExcluded++
		}
	}
	return result
}

func (s *Server) cancelModelHashLegacyDeadline() {
	s.modelHashLegacyMu.Lock()
	defer s.modelHashLegacyMu.Unlock()
	s.modelHashLegacyGeneration++
	if s.modelHashLegacyTimer != nil {
		s.modelHashLegacyTimer.Stop()
		s.modelHashLegacyTimer = nil
	}
}

func (s *Server) scheduleModelHashLegacyDeadline(raw string) {
	deadline, err := modelidentity.ParseLegacyDeadline(raw)
	s.modelHashLegacyMu.Lock()
	s.modelHashLegacyGeneration++
	generation := s.modelHashLegacyGeneration
	if s.modelHashLegacyTimer != nil {
		s.modelHashLegacyTimer.Stop()
		s.modelHashLegacyTimer = nil
	}
	if err != nil {
		s.modelHashLegacyMu.Unlock()
		return
	}
	if deadline.IsZero() {
		s.modelHashLegacyMu.Unlock()
		s.expireLegacyModelHashAdmissions(s.now())
		return
	}
	delay := deadline.Sub(s.now())
	if delay <= 0 {
		s.modelHashLegacyMu.Unlock()
		s.expireLegacyModelHashAdmissions(deadline)
		return
	}
	s.modelHashLegacyTimer = time.AfterFunc(delay, func() {
		s.modelHashLegacyMu.Lock()
		if generation != s.modelHashLegacyGeneration {
			s.modelHashLegacyMu.Unlock()
			return
		}
		s.modelHashLegacyTimer = nil
		s.modelHashLegacyMu.Unlock()
		s.expireLegacyModelHashAdmissions(deadline)
	})
	s.modelHashLegacyMu.Unlock()
}

func (s *Server) expireLegacyModelHashAdmissions(deadline time.Time) {
	if s.pool == nil {
		return
	}
	expired := s.pool.ExpireLegacyModelHashAdmissions()
	for _, provider := range expired {
		s.observeHashStatusTransition(
			provider.HashStatus,
			pool.HashStatusInvalid,
			provider.ProviderID,
			provider.AssignedID,
			provider.ModelID,
			provider.ModelHash,
		)
		if session, ok := s.storedSessionFor(provider.ProviderID, provider.AssignedID); ok {
			s.closeSession(session, CloseInvalidHello, "model_hash_algorithm_required")
		}
	}
	s.log.Warn().
		Time("model_hash_legacy_until", deadline).
		Int("legacy_sessions_fenced", len(expired)).
		Msg("model hash legacy bridge deadline reached")
}

// providerIdentityRequest is the SPEC-010 verdict input for a live session
// record (heartbeat refresh, drift sweeps, routing predicates).
func providerIdentityRequest(p pool.Provider) pool.ModelIdentityRequest {
	return pool.ModelIdentityRequest{
		ModelID:                p.ModelID,
		ExpectedHash:           p.ExpectedModelHash,
		ReportedHash:           p.ModelHash,
		ReportedAlgorithm:      p.ModelHashAlgorithm,
		CandidateCatalogSHA256: p.CandidateCatalogSHA256,
		CatalogAdmissionMode:   p.CatalogAdmissionMode,
		CatalogModelKey:        p.ModelAdmissionCatalogModelKey,
	}
}

// admittedCandidateCatalogSHA256 is the release a session may bind artifact
// identity to: only a catalog envelope the coordinator validated ("current"
// or a compatible "previous"). A bridge or legacy session presented no
// validated envelope, so its digest never reaches the index. A
// "row_continuity" session is excluded too: its older document was
// authenticated as candidate-catalog evidence only, without an artifact feed,
// so artifact-derived identity fails closed and only the primary row binds
// (SPEC-023-R010 item 4). Applied inside resolveArtifactIdentity, so no
// caller can forget it.
func admittedCandidateCatalogSHA256(catalogAdmissionMode, candidateCatalogSHA256 string) string {
	if catalogAdmissionMode != "current" && catalogAdmissionMode != "previous" {
		return ""
	}
	return candidateCatalogSHA256
}

func (s *Server) RefreshTier2HashStatuses() int {
	// A reload whose catalog half never arrived (or a Tier-2-only reload)
	// still publishes what it staged, as one act — whatever the Tier-2 hash
	// policy says; publication re-verifies every session and sweeps.
	if s.artifactIdentitySets.hasStaged() {
		s.publishStagedKeepingSets()
		s.afterReleasePublished()
	}
	return s.refreshSessionIdentities()
}

// refreshSessionIdentities re-verifies every live session's model identity
// against the published release (SPEC-047-R006(a) "refresh"): the registry
// stores the pinned verdict and advances the session identity epoch of every
// session whose identity facts changed. Lock order: registry → release
// read; no provider section is held.
func (s *Server) refreshSessionIdentities() int {
	// Every release publication re-verifies sessions here, so the
	// SPEC-023-R010 row-continuity invariant is re-checked on the same edge.
	s.closeCatalogDivergedSessions()
	cfg := s.tier2Config()
	if !tier2.ModelHashActive(cfg) {
		return s.pool.UpdateHashStatuses(func(pool.Provider) pool.HashStatus {
			return ""
		})
	}
	s.withReleaseRead(func() {
		for release, index := range s.artifactIdentitySets.currentSets() {
			if index != nil && !index.Fresh(s.now()) {
				// SPEC-023 §3.7.6 rules 4–5 in effect: distinguishable from provider
				// drift, which the per-session transition log below cannot tell apart.
				s.log.Warn().
					Str("event", "artifact_identity_index_stale").
					Str("release_candidate_catalog_sha256", release).
					Time("feed_generated_at", index.Provenance().FeedGeneratedAt).
					Msg("artifact feed is stale; artifact-derived identity is disabled for that release until the feed is re-issued and reloaded (primary-row identity unaffected)")
			}
		}
	})
	return s.pool.UpdateModelIdentities(func(provider pool.Provider) pool.ModelIdentityVerdict {
		// The registry applies the session pin again when it stores the
		// verdict; applying it here too keeps the transition log honest.
		verdict := provider.PinnedVerdict(s.verifyModelIdentity(providerIdentityRequest(provider)))
		next := verdict.Status
		s.observeHashStatusTransition(provider.HashStatus, next, provider.ProviderID, provider.AssignedID, provider.ModelID, provider.ModelHash)
		if cfg.RequireHashVerified && (next == pool.HashStatusUncatalogued || next == pool.HashStatusCatalogUnavailable) {
			tier2.LogHashRequiredProviderExcluded(s.log, provider.ProviderID, provider.AssignedID, provider.ModelID, provider.ModelHash, next)
		}
		return verdict
	})
}

func (s *Server) observeHashStatusTransition(prev, next pool.HashStatus, providerID, assignedID, modelID, reportedHash string) {
	if next == prev {
		return
	}
	tier2.LogProviderHashStatus(s.log, providerID, assignedID, modelID, reportedHash, next)
	if next == pool.HashStatusMismatch && s.modelHashMismatchMetrics != nil {
		s.modelHashMismatchMetrics.IncModelHashMismatch()
	}
}

func (s *Server) tier2Config() config.Tier2Config {
	s.tier2Mu.RLock()
	defer s.tier2Mu.RUnlock()
	return s.tier2
}

// verifyProviderModelIdentity is the SPEC-010 identity verdict for one
// provider report. The primary-row path (R001/R004) is unchanged from v1.6:
// a snapshot-manifest pair equal to the admitted row's digest is verified.
// The v1.7 R007 path applies only when the pair is not the row's own: the
// named pair must equal, exactly, one `verified` member of the artifact feed
// release-bound to the candidate catalog THIS provider was admitted against,
// and that member's model key must be the key the session is admitted for.
// Everything else is unverified — never "approximately matched".
// verifyProviderModelIdentity is the v1.6 primary-row verdict: a request that
// carries no admitted catalog digest can never resolve through the artifact
// feed, so this is exactly the pre-R007 behaviour (kept for the SPEC-010-R005
// conformance mapping and legacy callers).
func (s *Server) verifyProviderModelIdentity(modelID, expectedHash, reportedHash, reportedAlgorithm string) pool.HashStatus {
	return s.verifyModelIdentity(pool.ModelIdentityRequest{
		ModelID:           modelID,
		ExpectedHash:      expectedHash,
		ReportedHash:      reportedHash,
		ReportedAlgorithm: reportedAlgorithm,
	}).Status
}

func (s *Server) verifyModelIdentity(req pool.ModelIdentityRequest) pool.ModelIdentityVerdict {
	var verdict pool.ModelIdentityVerdict
	s.withReleaseRead(func() { verdict = s.resolveModelIdentityVerdict(req) })
	return verdict
}

// resolveModelIdentityVerdict is the verdict computation for a caller that
// already holds the release read lock (verifyModelIdentity is its only
// caller today); it MUST NOT be called without the lock.
func (s *Server) resolveModelIdentityVerdict(req pool.ModelIdentityRequest) pool.ModelIdentityVerdict {
	cfg := s.tier2Config()
	algorithm := strings.TrimSpace(req.ReportedAlgorithm)
	reported := strings.TrimSpace(req.ReportedHash)
	if algorithm != "" && (!modelidentity.CanonicalAlgorithm(algorithm) || !modelidentity.ValidSHA256(reported)) {
		return pool.ModelIdentityVerdict{Status: pool.HashStatusInvalid}
	}
	if !tier2.ModelHashActive(cfg) {
		return pool.ModelIdentityVerdict{Status: pool.HashStatusUncatalogued}
	}
	if algorithm == "" {
		if modelidentity.LegacyMissingAlgorithmAllowed(cfg.ModelHashLegacyUntil, s.now()) {
			return pool.ModelIdentityVerdict{Status: pool.HashStatusUncatalogued}
		}
		return pool.ModelIdentityVerdict{Status: pool.HashStatusInvalid}
	}
	expected := strings.TrimSpace(req.ExpectedHash)
	if expected != "" && algorithm == modelidentity.SnapshotManifestV1 && strings.EqualFold(expected, reported) {
		return pool.ModelIdentityVerdict{Status: pool.HashStatusVerified}
	}
	if binding, ok := s.resolveArtifactIdentity(req, algorithm, reported); ok {
		return pool.ModelIdentityVerdict{Status: pool.HashStatusVerified, Artifact: &binding}
	}
	if expected != "" {
		return pool.ModelIdentityVerdict{Status: pool.HashStatusMismatch}
	}
	if s.currentAutotuneCatalog() == nil {
		return pool.ModelIdentityVerdict{Status: pool.HashStatusCatalogUnavailable}
	}
	return pool.ModelIdentityVerdict{Status: pool.HashStatusUncatalogued}
}

// resolveArtifactIdentity is SPEC-010-R007(b)(c): exact pair equality against
// the index, the index bound to the provider's admitted candidate catalog,
// and the resolved member's model key equal to the session's admitted key.
func (s *Server) resolveArtifactIdentity(req pool.ModelIdentityRequest, algorithm, reported string) (artifactidentity.Binding, bool) {
	// Only a validated catalog envelope ("current" / compatible "previous")
	// binds a release; a bridge or legacy session presented none, on every
	// leg (hello, heartbeat, refresh) since the gate lives here. The session
	// resolves in the identity set of its OWN admitted release (SPEC-010-R004
	// v1.8): a retained compatible-previous release keeps its set, so a
	// scheduled re-stamp changes nothing for live sessions.
	release := admittedCandidateCatalogSHA256(req.CatalogAdmissionMode, req.CandidateCatalogSHA256)
	if release == "" {
		return artifactidentity.Binding{}, false
	}
	index := s.artifactIdentitySetFor(release)
	// SPEC-023 §3.7.6 rules 4–5: a stale or future-stamped feed authorizes no
	// artifact-derived capability; the primary-row path is unaffected.
	if index == nil || !index.BoundTo(release) || !index.Fresh(s.now()) {
		return artifactidentity.Binding{}, false
	}
	binding, ok := index.Resolve(algorithm, reported)
	if !ok {
		return artifactidentity.Binding{}, false
	}
	// The session serves, routes, and prices under the catalog row's
	// `model_id` (what hello names as model_catalog_model_id); the member must
	// belong to that row. A row KEY is a different namespace: when the session
	// asserted one at offer time it must agree with the resolved key
	// (SPEC-010-R007(c)); an asserted key is never a substitute for the row.
	if binding.Member.ModelID != strings.ToLower(strings.TrimSpace(req.ModelID)) {
		return artifactidentity.Binding{}, false
	}
	if asserted := strings.ToLower(strings.TrimSpace(req.CatalogModelKey)); asserted != "" && asserted != binding.Member.ModelKey {
		return artifactidentity.Binding{}, false
	}
	return binding, true
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	if s.cfg.Explorer.Enabled && s.explorer != nil {
		bindPath := s.cfg.Explorer.BindPath
		mux.Handle(bindPath, s.explorer)
		mux.Handle(strings.TrimSuffix(bindPath, "/"), s.explorer)
	}
	mux.HandleFunc("/ws/provider", s.handleProvider)
	mux.HandleFunc("/healthz", s.handleHealthz)
	mux.HandleFunc("/poolz", s.handlePoolz)
	mux.HandleFunc("/admin/blacklist", s.handleBlacklist)
	mux.HandleFunc("/admin/providers", s.handleAdminProviders)
	mux.HandleFunc("/admin/providers/", s.handleAdminProviders)
	mux.HandleFunc("/admin/onboarding", s.handleAdminOnboarding)
	mux.HandleFunc("/admin/native-mtp-path-diagnostic", s.handleAdminNativePathProbe)
	mux.HandleFunc("/admin/compute-integrity", s.handleAdminComputeIntegrity)
	mux.HandleFunc("/admin/compute-integrity/", s.handleAdminComputeIntegrity)
	mux.HandleFunc("/admin/provisional", s.handleAdminProvisional)
	mux.HandleFunc("/admin/promote/", s.handleAdminPromote)
	mux.HandleFunc("/admin/reject/", s.handleAdminReject)
	mux.HandleFunc("/admin/provider-auth-policy/seed-cutover", s.handleProviderAuthPolicySeedCutover)
	mux.HandleFunc("/admin/provider-auth-policy/exempt", s.handleProviderAuthPolicyExemptRequest)
	mux.HandleFunc("/admin/provider-auth-policy/exempt/", s.handleProviderAuthPolicyExemptApprove)
	mux.HandleFunc("/admin/hardware-trust/waiting", s.handleHardwareTrustWaiting)
	mux.HandleFunc("/admin/hardware-trust/approve", s.handleHardwareTrustApproveRequest)
	mux.HandleFunc("/admin/hardware-trust/approve/", s.handleHardwareTrustApproveApprove)
	mux.HandleFunc("/admin/hardware-trust/revoke", s.handleHardwareTrustRevoke)
	mux.HandleFunc("/admin/provider-admission-identity/recover", s.handleAdmissionIdentityRecoveryRequest)
	mux.HandleFunc("/admin/provider-admission-identity/recover/", s.handleAdmissionIdentityRecoveryApprove)
	mux.HandleFunc("/v1/provider/compute-integrity", s.handleProviderComputeIntegrity)
	if s.cfg.AdmissionCanaryHarness.Enabled {
		mux.HandleFunc("/admin/admission-canary/clear-admitted-tuple", s.handleAdmissionCanaryClearAdmittedTuple)
		mux.HandleFunc("/admin/admission-canary/proof-of-weights", s.handleAdmissionCanaryProofOfWeights)
	}
	mux.HandleFunc("/admin/model-admission/decisions", s.handleAdminModelAdmissionDecisions)
	mux.HandleFunc("/admin/model-admission/decisions/", s.handleAdminModelAdmissionApprove)
	mux.HandleFunc("/admin/model-admission/offers", s.handleAdminModelAdmissionOffers)
	mux.HandleFunc("/admin/model-admission/intake", s.handleAdminModelAdmissionIntake)
	mux.HandleFunc("/admin/model-admission/pool-proven", s.handleAdminModelAdmissionPoolProven)
	mux.HandleFunc("/v1/provider/model-admission/offers", s.handleProviderModelAdmissionOffer)
	mux.HandleFunc("/v1/provider/model-admission/withdrawals", s.handleProviderModelAdmissionWithdrawal)
	mux.HandleFunc("/v1/provider/model-admission/status", s.handleProviderModelAdmissionStatus)
	if s.cfg.Auth.GitHubOAuth.Enabled {
		mux.HandleFunc("/v1/auth/github/start", s.handleGitHubStart)
		mux.HandleFunc("/v1/auth/github/callback", s.handleGitHubCallback)
		mux.HandleFunc("/v1/auth/me/providers", s.handleAuthMeProviders)
		mux.HandleFunc("/v1/auth/me/providers/bind", s.handleAuthMeProvidersBind)
		mux.HandleFunc("/v1/auth/logout", s.handleAuthLogout)
		mux.HandleFunc("/v1/install/pair/refresh", s.handleInstallPairRefresh)
		return s.redactedRequestLogMiddleware(mux)
	}
	return mux
}

func (s *Server) handleProvider(w http.ResponseWriter, r *http.Request) {
	conn, _, _, err := gobwas.UpgradeHTTP(r, w)
	if err != nil {
		s.log.Warn().Err(err).Msg("provider websocket upgrade failed")
		s.recordConnectionEvent(providerevents.Event{
			Kind:          providerevents.KindUpgradeFailed,
			Outcome:       providerevents.OutcomeFailure,
			FailureReason: providerevents.ReasonUpgradeFailed,
			AuthStage:     providerevents.AuthStageUpgrade,
			MessageFamily: providerevents.MessageFamilyNone,
			Diagnostic:    "websocket_upgrade_failed",
		})
		return
	}
	s.enableProviderTCPKeepAlive(conn)
	// M1-4 / SECU-1: per-IP gate runs first so one source cannot starve all
	// admissions even within the global unauth budget. Proxy-aware (M1-4
	// follow-up): when nginx fronts the coordinator on loopback, X-Real-IP
	// carries the real client IP — otherwise the per-IP bucket collapses
	// to a single shared 127.0.0.1 slot.
	remoteIP := remoteIPForUnauthSemaphore(r.RemoteAddr, r.Header)
	perIPOK, releasePerIP := s.reserveUnauthenticatedConnForIP(remoteIP)
	if !perIPOK {
		s.rememberCloseEvent(conn, closeEventMeta{authStage: providerevents.AuthStageUpgrade, messageFamily: providerevents.MessageFamilyNone})
		s.close(conn, ClosePoolFull, "too_many_unauthenticated_connections_per_ip")
		time.AfterFunc(100*time.Millisecond, func() { _ = conn.Close() })
		return
	}
	if !s.reserveUnauthenticatedConn() {
		// The shared pool is full (possibly with idle tokenless sockets). A
		// connection presenting a well-formed bearer token may still enter
		// through the small credential overflow pool; anything else is
		// refused as before.
		if s.handleProviderCredentialOverflow(conn, r, remoteIP, releasePerIP) {
			return
		}
		s.rememberCloseEvent(conn, closeEventMeta{authStage: providerevents.AuthStageUpgrade, messageFamily: providerevents.MessageFamilyNone})
		s.close(conn, ClosePoolFull, "too_many_unauthenticated_connections")
		releasePerIP()
		time.AfterFunc(100*time.Millisecond, func() { _ = conn.Close() })
		return
	}
	s.setReadDeadline(conn, s.cfg.ProviderWSHandshakeTimeout())
	auth, ok := s.validateProviderToken(r)
	if !ok {
		s.rememberCloseEvent(conn, closeEventMeta{
			providerID:       auth.providerID,
			authStage:        providerevents.AuthStageUpgrade,
			messageFamily:    providerevents.MessageFamilyNone,
			diagnostic:       "bearer_validation_failed",
			identityVerified: false,
		})
		s.close(conn, CloseInvalidToken, "invalid_token")
		s.releaseUnauthenticatedConn()
		releasePerIP()
		time.AfterFunc(100*time.Millisecond, func() { _ = conn.Close() })
		return
	}
	auth.sourceIP = remoteIP
	s.providerConnWG.Add(1)
	go func() {
		defer s.providerConnWG.Done()
		s.handleConn(conn, auth, func() {
			s.releaseUnauthenticatedConn()
			releasePerIP()
		})
	}()
}

// Credential overflow pool limits (SPEC-002 R-7.9.6a).
const (
	// providerWSCredentialOverflowSlots bounds the pool. It also bounds
	// concurrent token lookups reaching the store through it.
	providerWSCredentialOverflowSlots = 8
	// providerWSCredentialOverflowHelloTimeout is the pre-hello read
	// deadline for an overflow-admitted connection.
	providerWSCredentialOverflowHelloTimeout = 3 * time.Second
	// providerWSCredentialOverflowRedialInterval allows one overflow
	// admission per provider ID per interval, so a re-dial loop cannot hold
	// the pool.
	providerWSCredentialOverflowRedialInterval = 30 * time.Second
	// providerWSCredentialOverflowMinTokenAge keeps fresh tokens out of the
	// pool. Tokenless provisional bootstrap lets anyone mint a token, so only
	// a token that has been used and is older than this counts as an
	// established provider.
	providerWSCredentialOverflowMinTokenAge = 24 * time.Hour
)

// establishedTokenChecker is the read-only lookup the overflow pool uses
// before any write transaction (*auth.Store implements it). A validator
// without it gets no overflow admissions.
type establishedTokenChecker interface {
	EstablishedProviderToken(ctx context.Context, token string, createdBefore time.Time) (string, bool, error)
}

// handleProviderCredentialOverflow admits a provider upgrade through the
// credential overflow pool after the shared unauthenticated pool refused it.
// It returns false, having taken no slot and done no write-transaction store
// work, when the upgrade carries no provider-shaped bearer, the pool is full,
// or a read-only lookup does not find an established token (used, and older
// than providerWSCredentialOverflowMinTokenAge); the caller then refuses as
// usual. Otherwise it owns conn and releasePerIP: a provider ID already
// holding a slot or admitted within providerWSCredentialOverflowRedialInterval
// is refused, a token that fails full validation is closed with
// invalid_token, and a valid one proceeds to handleConn holding the overflow
// slot, with a shorter pre-hello read deadline.
func (s *Server) handleProviderCredentialOverflow(conn net.Conn, r *http.Request, remoteIP string, releasePerIP func()) bool {
	if s.tokens == nil {
		return false
	}
	checker, ok := s.tokens.(establishedTokenChecker)
	if !ok {
		return false
	}
	token, ok := providerBearerToken(r.Header.Get("Authorization"))
	if !ok || !auth.IsProviderTokenShape(token) {
		return false
	}
	select {
	case s.credentialOverflow <- struct{}{}:
	default:
		return false
	}
	releaseSlot := func() {
		select {
		case <-s.credentialOverflow:
		default:
		}
	}
	now := s.now()
	providerID, established, err := checker.EstablishedProviderToken(r.Context(), token, now.Add(-providerWSCredentialOverflowMinTokenAge))
	if err != nil {
		s.log.Warn().Err(err).Msg("provider overflow token lookup failed")
	}
	if err != nil || !established || providerID == "" {
		releaseSlot()
		return false
	}
	refuse := func() bool {
		s.rememberCloseEvent(conn, closeEventMeta{authStage: providerevents.AuthStageUpgrade, messageFamily: providerevents.MessageFamilyNone})
		s.close(conn, ClosePoolFull, "too_many_unauthenticated_connections")
		releaseSlot()
		releasePerIP()
		time.AfterFunc(100*time.Millisecond, func() { _ = conn.Close() })
		return true
	}
	s.credentialOverflowMu.Lock()
	for id, at := range s.credentialOverflowLastAdmit {
		if now.Sub(at) >= providerWSCredentialOverflowRedialInterval {
			delete(s.credentialOverflowLastAdmit, id)
		}
	}
	_, held := s.credentialOverflowByProvider[providerID]
	_, recent := s.credentialOverflowLastAdmit[providerID]
	if !held && !recent {
		s.credentialOverflowByProvider[providerID] = true
		s.credentialOverflowLastAdmit[providerID] = now
	}
	s.credentialOverflowMu.Unlock()
	if held || recent {
		return refuse()
	}
	releaseHeld := func() {
		s.credentialOverflowMu.Lock()
		delete(s.credentialOverflowByProvider, providerID)
		s.credentialOverflowMu.Unlock()
	}
	// A failed full validation (for example a transient store error) must not
	// start the re-dial wait, or a real provider is locked out for the whole
	// interval while the shared pool is flooded.
	forgetAdmit := func() {
		s.credentialOverflowMu.Lock()
		if at, ok := s.credentialOverflowLastAdmit[providerID]; ok && at.Equal(now) {
			delete(s.credentialOverflowLastAdmit, providerID)
		}
		s.credentialOverflowMu.Unlock()
	}
	overflowDeadline := time.Now().Add(providerWSCredentialOverflowHelloTimeout)
	_ = conn.SetReadDeadline(overflowDeadline)
	connAuth, ok := s.validateProviderToken(r)
	if !ok || !connAuth.validated || connAuth.providerID != providerID {
		s.rememberCloseEvent(conn, closeEventMeta{
			providerID:       connAuth.providerID,
			authStage:        providerevents.AuthStageUpgrade,
			messageFamily:    providerevents.MessageFamilyNone,
			diagnostic:       "bearer_validation_failed",
			identityVerified: false,
		})
		s.close(conn, CloseInvalidToken, "invalid_token")
		releaseHeld()
		forgetAdmit()
		releaseSlot()
		releasePerIP()
		time.AfterFunc(100*time.Millisecond, func() { _ = conn.Close() })
		return true
	}
	connAuth.sourceIP = remoteIP
	connAuth.handshakeDeadline = overflowDeadline
	s.providerConnWG.Add(1)
	go func() {
		defer s.providerConnWG.Done()
		s.handleConn(conn, connAuth, func() {
			releaseHeld()
			releaseSlot()
			releasePerIP()
		})
	}()
	return true
}

// providerBearerToken extracts the token from an Authorization header the
// same way validateProviderToken does.
func providerBearerToken(authz string) (string, bool) {
	const prefix = "Bearer "
	if !strings.HasPrefix(authz, prefix) {
		return "", false
	}
	return strings.TrimSpace(strings.TrimPrefix(authz, prefix)), true
}

func (s *Server) validateProviderToken(r *http.Request) (providerAuth, bool) {
	authz := r.Header.Get("Authorization")
	if s.cfg.Auth.RequireProviderTokens && s.tokens == nil {
		s.log.Error().Msg("provider token validation is required but no token validator is configured")
		return providerAuth{}, false
	}
	// SPEC-003 v0.8 FR-C9.1 — gating semantics changed at v0.8: prior to
	// v0.8, `s.tokens != nil` implied strict enforcement (tokenless
	// always rejected). With self-serve provisional minting, the token
	// store has dual purpose — issuance AND enforcement — so the
	// enforcement gate now depends on `cfg.Auth.RequireProviderTokens`.
	// When the flag is false, tokenless connects are admitted with
	// validated=false so the v1/v2 ack-write path can mint and return
	// `assigned_provider_token`. When the flag is true, the public
	// onboarding path needs the narrower
	// AllowTokenlessProvisionalBootstrap exception to reach the same
	// self-mint/TOFU gate. Pinned-tier providers that fail the tokenless
	// check are still rejected at `prepareProviderAdmission` rather than
	// at this gate — same close code, same reason string, same blast
	// radius.
	if authz == "" {
		if s.cfg.Auth.RequireProviderTokens {
			if !s.cfg.Auth.AllowTokenlessProvisionalBootstrap {
				return providerAuth{}, false
			}
			if s.issuer == nil {
				s.log.Error().Msg("tokenless provisional bootstrap is enabled but no token issuer is configured")
				return providerAuth{}, false
			}
		}
		return providerAuth{}, true
	}
	if s.tokens == nil {
		return providerAuth{}, true
	}
	const prefix = "Bearer "
	if !strings.HasPrefix(authz, prefix) {
		return providerAuth{}, false
	}
	token := strings.TrimSpace(strings.TrimPrefix(authz, prefix))
	// Validate ordinary and confirmed credentials while atomically recording
	// use. A fresh bootstrap credential remains provisional until the admitted
	// provider-ID-bound hello is confirmed immediately before registration.
	providerID, ok, err := s.tokens.ValidateAndMarkTokenUsed(r.Context(), token)
	if err != nil {
		s.log.Warn().Err(err).Msg("provider token validation failed")
		return providerAuth{}, false
	}
	var tokenScope string
	if ok {
		if scoped, hasScope := s.tokens.(interface {
			ValidateTokenWithScope(context.Context, string) (string, string, bool, error)
		}); hasScope {
			if _, scope, valid, scopeErr := scoped.ValidateTokenWithScope(r.Context(), token); scopeErr == nil && valid {
				tokenScope = scope
			}
		}
	}
	return providerAuth{validated: ok, providerID: providerID, token: token, tokenScope: tokenScope}, ok
}

func (s *Server) handleConn(conn net.Conn, auth providerAuth, releaseUnauthenticated func()) {
	defer conn.Close()
	defer func() { _ = s.takeCloseEvent(conn) }()
	var releaseOnce sync.Once
	releaseUnauth := func() {
		if releaseUnauthenticated != nil {
			releaseOnce.Do(releaseUnauthenticated)
		}
	}
	defer releaseUnauth()
	var providerID string
	var assignedID string
	defer func() {
		if providerID != "" && assignedID != "" {
			s.handleDisconnect(providerID, assignedID)
		}
	}()

	payload, op, err := s.readClientData(conn, s.directControlReply(conn), s.handshakeMessageLimit())
	if err != nil {
		s.rememberCloseEvent(conn, closeEventMeta{
			providerID:    auth.providerID,
			authStage:     providerevents.AuthStageFirstMessage,
			messageFamily: providerevents.MessageFamilyMissing,
			diagnostic:    "first_message_read_failed",
		})
		s.close(conn, CloseInvalidHello, "invalid_hello: read")
		return
	}
	if op != gobwas.OpText {
		s.log.Warn().Str("bad_field", "opcode").Msg("provider first auth message rejected")
		s.rememberCloseEvent(conn, closeEventMeta{
			providerID:    auth.providerID,
			authStage:     providerevents.AuthStageFirstMessage,
			messageFamily: providerevents.MessageFamilyOther,
			diagnostic:    "bad_field=opcode",
		})
		s.close(conn, CloseUnrecognizedAuthMessage, "unrecognized auth message")
		return
	}

	typ, version, badField, err := parseFirstAuthMessageWithField(payload)
	if err != nil {
		if badField == "" {
			badField = "unknown"
		}
		s.log.Warn().
			Str("bad_field", badField).
			Str("message_type", firstAuthMessageTypeForLog(typ)).
			Msg("provider first auth message rejected")
		s.rememberCloseEvent(conn, closeEventMeta{
			providerID:    auth.providerID,
			authStage:     providerevents.AuthStageFirstMessage,
			messageFamily: firstAuthMessageTypeForLog(typ),
			diagnostic:    "bad_field=" + badField,
		})
		s.close(conn, CloseUnrecognizedAuthMessage, "unrecognized auth message")
		return
	}
	switch {
	case typ == "hello" && version == 1:
		providerID, assignedID = s.handleV1Conn(conn, auth, payload, releaseUnauth)
	case typ == "auth_request" && version == 2:
		providerID, assignedID = s.handleV2Conn(conn, auth, payload, releaseUnauth)
	default:
		badField := "dispatch"
		switch typ {
		case "hello", "auth_request":
			badField = "version"
		default:
			badField = "type"
		}
		s.log.Warn().
			Str("bad_field", badField).
			Str("message_type", firstAuthMessageTypeForLog(typ)).
			Msg("provider first auth message rejected")
		s.rememberCloseEvent(conn, closeEventMeta{
			providerID:    auth.providerID,
			authStage:     providerevents.AuthStageFirstMessage,
			messageFamily: firstAuthMessageTypeForLog(typ),
			diagnostic:    "bad_field=" + badField,
		})
		s.close(conn, CloseUnrecognizedAuthMessage, "unrecognized auth message")
	}
}

func firstAuthMessageTypeForLog(typ string) string {
	switch typ {
	case "hello", "auth_request":
		return typ
	case "":
		return "missing"
	default:
		return "other"
	}
}

// provisionalTokenOutcome captures the three possible results of a
// tokenless admission's pre-ack mint decision under the v0.8.4 composed
// FR-C9.4 contract:
//
//   - Skip:        admit without minting, optionally with an AuthState
//     marker (BearerValidated / BearerlessDuplicate / empty).
//   - Minted:      admit with a freshly-minted token in the ack frame.
//   - RejectTOFU:  close the connection with CloseInvalidToken. Fires
//     when the existing row has last_used_at IS NOT NULL
//     (credential-capture closure) or a DB error blocked
//     the gate evaluation (fail closed).
//
// The auth state is carried separately via pool.AuthState so registry +
// routing + billing can distinguish bearer-less-duplicate from other
// admit-tokenless cases (PR #69 fix-pass-3 + fix-pass-4 + PR #78
// composition).
type provisionalTokenOutcome int

const (
	// provisionalTokenSkip — caller MUST NOT include assigned_provider_token
	// in the ack and SHOULD proceed with admission. Triggers: no issuer
	// configured, connect arrived with a validated Bearer, IssueToken DB
	// error (admitted bearer-less, binary retries next reconnect), or
	// IssueToken race-loss (admitted with AuthBearerlessDuplicate marking;
	// non-routable, eviction-defended).
	provisionalTokenSkip provisionalTokenOutcome = iota
	// provisionalTokenMinted — caller MUST include the returned token in
	// the ack frame so the binary can persist it (FR-C9.3).
	provisionalTokenMinted
	// provisionalTokenRejectTOFU — caller MUST close the connection with
	// CloseInvalidToken / "invalid_token". Triggers: last_used_at IS NOT NULL
	// on the existing row (strict TOFU credential-capture closure), or the
	// active-token lookup returned an error (fail closed).
	provisionalTokenRejectTOFU
)

// resolveProvisionalToken implements SPEC-003 v0.8.4 FR-C9.1 (mint),
// Wave 2 token-custody strict TOFU (refuse tokenless mutation for any
// identity with an active token), and race-loss admit-tokenless
// quarantine (PR #69, AuthBearerlessDuplicate). It is
// the single decision point the v1 hello_ack and v2 auth_response
// paths both call before constructing their ack frame.
//
// Returns (outcome, cleartextToken, authState):
//   - outcome:        provisionalTokenSkip | provisionalTokenMinted | provisionalTokenRejectTOFU
//   - cleartextToken: populated only when outcome == provisionalTokenMinted
//   - authState:      pool.AuthState assigned to the provider entry —
//     drives registry eviction defense, buyer routing
//     exclusion, and billing exclusion.
//
// Algorithm:
//  1. If the issuer is not wired: return Skip + empty authState (legacy
//     pre-FR-C9 mode; provider is routable as before).
//  2. If the connect arrived with a validated Bearer: return Skip +
//     authState=BearerValidated (no mint needed).
//  3. Call HasActiveTokenForProvider; if true, an active row already exists
//     and any tokenless replacement would mutate credential custody without
//     proof of the existing token. Return RejectTOFU.
//     3a. If the provider_id has any revoked token row, return RejectTOFU
//     (FR-C9.4(e)); only an operator issue can give it a new token. The
//     self-serve store mints repeat this check inside the insert
//     transaction.
//  4. Mint via IssueToken:
//     - success: return Minted + cleartext + authState=SelfMinted.
//     - ErrActiveTokenAlreadyExists: a concurrent connect won the race
//     between our active-token check and our INSERT. Return Skip + authState=
//     BearerlessDuplicate. The connection is admitted bearer-less,
//     but pool.Registry.Register refuses to evict an existing
//     routable session, and buyer routing + billing exclude this
//     entry (PR #69 fix-pass-3 + fix-pass-4).
//     - other DB error: return Skip + empty authState (transient infra
//     failure; binary retries next reconnect).
//
// Settling-window posture:
// validateProviderToken rejects all tokenless connects at the WS
// upgrade gate when RequireProviderTokens=true, so this function is
// only reached for tokenless admissions during the settling window
// (flag=false). The unique index prevents minting a parallel bearer
// for someone else's provider_id. Whoever races first owns the
// bearer; race-losers are quarantined as AuthBearerlessDuplicate.
//
// authParam is renamed to disambiguate from the auth package import.
func (s *Server) resolveProvisionalToken(authParam providerAuth, providerID, providerName, referralCode string) (provisionalTokenOutcome, string, string, string, pool.AuthState) {
	if s.issuer == nil {
		return provisionalTokenSkip, "", "", "", ""
	}
	if authParam.validated {
		return provisionalTokenSkip, "", "", "", pool.AuthBearerValidated
	}
	ctx := context.Background()
	hasActive, err := s.issuer.HasActiveTokenForProvider(ctx, providerID)
	if err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("FR-C9.4 TOFU gate evaluation failed; closing tokenless connect (fail closed)")
		return provisionalTokenRejectTOFU, "", "", "", ""
	}
	if hasActive {
		s.log.Info().Str("provider_id", providerID).Str("event", "fr_c9_4_tofu_reject").Msg("FR-C9.4 TOFU: tokenless connect refused; an active token already exists for this provider_id and mutation requires existing-token proof or operator recovery")
		return provisionalTokenRejectTOFU, "", "", "", ""
	}
	// FR-C9.4(e): a provider_id with revoked token history is not
	// re-claimable by a tokenless connect. This early read gives a clear
	// log line; the self-serve store mints repeat the check inside their
	// insert transaction, so a revoke that lands after this read is still
	// refused.
	selfServe, ok := s.issuer.(selfServeTokenIssuer)
	if !ok {
		s.log.Error().Str("provider_id", providerID).Msg("FR-C9.4 token issuer cannot refuse revoked provider_ids; closing tokenless connect (fail closed)")
		return provisionalTokenRejectTOFU, "", "", "", ""
	}
	if history, ok := s.issuer.(providerTokenCustodyHistoryStore); ok {
		revoked, err := history.HasRevokedTokenForProvider(ctx, providerID)
		if err != nil {
			s.log.Warn().Err(err).Str("provider_id", providerID).Msg("FR-C9.4 revoked-history evaluation failed; closing tokenless connect (fail closed)")
			return provisionalTokenRejectTOFU, "", "", "", ""
		}
		if revoked {
			s.logRevokedHistoryReject(providerID)
			return provisionalTokenRejectTOFU, "", "", "", ""
		}
	}
	if s.cfg.Auth.GitHubOAuth.Enabled && s.authStore != nil {
		mint, err := s.authStore.MintSelfServeAdmissionTokenAndPairOT(ctx, providerID, providerName, s.now(), referralCode, s.referralPolicy)
		if err == nil {
			claimURL := ""
			if mint.Paired {
				claimURL = s.claimURL(mint.PairOT)
			}
			s.log.Info().Str("provider_id", providerID).Msg("FR-C9.1 self-serve provisional token minted on first tokenless admission")
			return provisionalTokenMinted, mint.ProviderToken, mint.PairOT, claimURL, pool.AuthSelfMinted
		}
		if errors.Is(err, auth.ErrActiveTokenAlreadyExists) {
			s.log.Info().Str("provider_id", providerID).Str("event", "fr_c9_4_race_loss_admit_quarantined").Msg("FR-C9.4 race-loss: concurrent connect won IssueToken; admitting bearer-less-duplicate (non-routable; operator MUST revoke before legitimate provider can reconnect cleanly)")
			return provisionalTokenSkip, "", "", "", pool.AuthBearerlessDuplicate
		}
		if errors.Is(err, auth.ErrProviderTokenRevokedHistory) {
			s.logRevokedHistoryReject(providerID)
			return provisionalTokenRejectTOFU, "", "", "", ""
		}
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("FR-C10 pair_ot compound mint failed; falling back to plain FR-C9 provider token mint")
	}
	code, policy := "", auth.ReferralPolicy{}
	if s.referralPolicy.RequireForRegistration {
		code, policy = referralCode, s.referralPolicy
	}
	_, token, err := selfServe.IssueSelfServeToken(ctx, providerID, providerName, code, policy)
	if err != nil {
		if errors.Is(err, auth.ErrProviderTokenRevokedHistory) {
			s.logRevokedHistoryReject(providerID)
			return provisionalTokenRejectTOFU, "", "", "", ""
		}
		if errors.Is(err, auth.ErrActiveTokenAlreadyExists) {
			// SPEC-003 v0.8.4 race-loss path: a concurrent tokenless
			// connect won the IssueToken race after our active-token
			// custody gate passed. Admit bearer-less-duplicate;
			// the registry eviction defense + routing/billing
			// exclusion neutralize impact.
			s.log.Info().Str("provider_id", providerID).Str("event", "fr_c9_4_race_loss_admit_quarantined").Msg("FR-C9.4 race-loss: concurrent connect won IssueToken; admitting bearer-less-duplicate (non-routable; operator MUST revoke before legitimate provider can reconnect cleanly)")
			return provisionalTokenSkip, "", "", "", pool.AuthBearerlessDuplicate
		}
		// SPEC-003 v0.8.4 (fix-pass-5) — fail-closed on transient DB
		// error. Previously this path returned (Skip, "", "") and the
		// empty AuthState was treated as routable, which would amplify
		// a token-store outage into a routing-admission DoS where
		// attackers could be admitted as fully-routable empty-state
		// sessions (codex security MAJOR-1 on fix-pass-4). Now we
		// surface the failure via AuthMintFailed for /poolz observability
		// and close the connection so the binary retries cleanly on
		// next reconnect.
		s.log.Warn().Err(err).Str("provider_id", providerID).Str("event", "fr_c9_1_mint_failed").Msg("FR-C9.1 self-serve mint failed (transient DB error); closing tokenless connect (fail closed)")
		return provisionalTokenRejectTOFU, "", "", "", pool.AuthMintFailed
	}
	s.log.Info().Str("provider_id", providerID).Msg("FR-C9.1 self-serve provisional token minted on first tokenless admission")
	return provisionalTokenMinted, token, "", "", pool.AuthSelfMinted
}

func (s *Server) logRevokedHistoryReject(providerID string) {
	s.log.Info().Str("provider_id", providerID).Str("event", "fr_c9_4_revoked_history_reject").Msg("FR-C9.4 TOFU: tokenless connect refused; this provider_id has a revoked token and needs operator recovery (coordinator-cli issue-token)")
}

func (s *Server) resolveSandboxAuthState(conn net.Conn, authParam providerAuth, providerID string) (pool.AuthState, bool) {
	if authParam.validated {
		if !s.confirmAdmittedProviderToken(conn, authParam) {
			return "", false
		}
		return pool.AuthBearerValidated, true
	}
	if s.issuer == nil {
		return "", true
	}
	hasActive, err := s.issuer.HasActiveTokenForProvider(context.Background(), providerID)
	if err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("sandbox TOFU gate evaluation failed; closing tokenless connect (fail closed)")
		s.close(conn, CloseInvalidToken, "invalid_token")
		return "", false
	}
	if hasActive {
		s.log.Info().Str("provider_id", providerID).Str("event", "sandbox_tofu_reject").Msg("sandbox tokenless connect refused; an active token already exists for this provider_id and mutation requires existing-token proof or operator recovery")
		s.close(conn, CloseInvalidToken, "invalid_token")
		return "", false
	}
	history, ok := s.issuer.(providerTokenCustodyHistoryStore)
	if !ok {
		s.close(conn, CloseInvalidToken, "invalid_token")
		return "", false
	}
	revoked, err := history.HasRevokedTokenForProvider(context.Background(), providerID)
	if err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("sandbox revoked-history evaluation failed; closing tokenless connect (fail closed)")
		s.close(conn, CloseInvalidToken, "invalid_token")
		return "", false
	}
	if revoked {
		s.logRevokedHistoryReject(providerID)
		s.close(conn, CloseInvalidToken, "invalid_token")
		return "", false
	}
	return "", true
}

func (s *Server) handleV1Conn(conn net.Conn, connectionAuth providerAuth, payload []byte, releaseUnauth func()) (string, string) {
	hello, badField, err := ParseHello(payload)
	if err != nil {
		s.rememberCloseEvent(conn, closeEventMeta{
			providerID:    connectionAuth.providerID,
			authStage:     providerevents.AuthStageFirstMessage,
			messageFamily: providerevents.MessageFamilyHello,
			diagnostic:    "invalid_hello",
		})
		s.close(conn, CloseInvalidHello, "invalid_hello: "+badField)
		return "", ""
	}
	if err := s.warmModelsSameCatalogRow(hello.WarmModels, nil); err != nil {
		hello.WarmModels, hello.WarmModelsErr = nil, err
	}
	s.logHandshakeWarmModelsDropped(hello.ProviderID, "hello", hello.WarmModelsErr)
	s.rememberCloseEvent(conn, closeEventMeta{
		providerID:       hello.ProviderID,
		authStage:        providerevents.AuthStageFirstMessage,
		messageFamily:    providerevents.MessageFamilyHello,
		binaryVersion:    hello.BinaryVersion,
		identityVerified: connectionAuth.validated && connectionAuth.providerID != "" && connectionAuth.providerID == hello.ProviderID,
	})
	if hello.Version != 1 {
		s.close(conn, CloseVersionUnsupported, "version_unsupported: protocol version "+itoa(hello.Version))
		return "", ""
	}
	if hello.Tier != 1 {
		s.close(conn, CloseTierUnsupported, "tier_unsupported: tier "+itoa(hello.Tier)+" not supported")
		return "", ""
	}
	if !s.requireCompatibleSet(conn, hello.CompatibilitySetID, hello.BinaryVersion, false) {
		return "", ""
	}
	if s.tier2Config().RequireEncryptedLeg {
		s.close(conn, CloseTier2KeyExchangeFailed, "tier2_encrypted_leg_required")
		return "", ""
	}
	if hello.CredentialBootstrap {
		s.observeCredentialBootstrap("rejected_v1")
		s.close(conn, CloseInvalidHello, "credential_bootstrap_requires_v2")
		return "", ""
	}
	if auth.IsCredentialBootstrapPrincipal(hello.ProviderID) && s.bootstrapTokens != nil {
		exists, lookupErr := s.bootstrapTokens.BootstrapIdentityExists(context.Background(), hello.ProviderID)
		if lookupErr != nil {
			s.log.Warn().Err(lookupErr).Str("provider_id", hello.ProviderID).Msg("bootstrap identity v1 downgrade lookup failed")
			s.close(conn, CloseIdentitySignatureRequired, "bootstrap_identity_lookup_failed")
			return "", ""
		}
		if exists {
			s.close(conn, CloseIdentitySignatureRequired, "bootstrap_identity_requires_v2")
			return "", ""
		}
	}
	if _, found, blocked := s.durableIdentitySignaturePubkey(context.Background(), hello.ProviderID); found || blocked {
		s.close(conn, CloseIdentitySignatureRequired, "durable_identity_requires_v2")
		return "", ""
	}
	s.proofOfWeightsAdmissionMu.RLock()
	admissionLockHeld := true
	defer func() {
		if admissionLockHeld {
			s.proofOfWeightsAdmissionMu.RUnlock()
		}
	}()
	entry, ok := s.prepareProviderAdmission(conn, connectionAuth, hello)
	if !ok {
		return "", ""
	}
	registered := false
	reservedAdmission := false
	defer func() {
		if !registered && reservedAdmission && entry.Tier == pool.TierProvisional {
			s.admission.ReleasePendingProvisional()
		}
	}()
	var assignedProviderToken, pairOT, claimURL string
	var authState pool.AuthState
	// SPEC-003 FR-C9.1/FR-C9.2 plus Wave 2 token custody:
	// reject any tokenless connect for a provider_id that already has
	// an active token; keep the race-loss quarantine for concurrent
	// first-token mints. On RejectTOFU close;
	// on Minted embed the token in hello_ack; on Skip admit with
	// the provided AuthState (BearerValidated / BearerlessDuplicate /
	// empty) and let the registry eviction defense + RoutingEligible
	// gates take over.
	if entry.AdmissionSandboxed {
		if tier, ok := s.reserveProviderAdmission(conn, hello, entry.Tier); !ok {
			return "", ""
		} else {
			entry.Tier = tier
			reservedAdmission = true
		}
		var ok bool
		authState, ok = s.resolveSandboxAuthState(conn, connectionAuth, entry.ProviderID)
		if !ok {
			return "", ""
		}
		entry.AdmissionSandboxCredentialBypassed = authState != pool.AuthBearerValidated
		entry.Tier = s.commitProviderAdmission(hello, entry.Tier)
	} else {
		if tier, ok := s.reserveProviderAdmission(conn, hello, entry.Tier); !ok {
			return "", ""
		} else {
			entry.Tier = tier
			reservedAdmission = true
		}
		outcome, token, ot, url, resolvedAuthState := s.resolveProvisionalToken(connectionAuth, entry.ProviderID, hello.Hostname, hello.ReferralCode)
		if outcome == provisionalTokenRejectTOFU {
			s.close(conn, CloseInvalidToken, "invalid_token")
			return "", ""
		}
		if !s.confirmAdmittedProviderToken(conn, connectionAuth) {
			return "", ""
		}
		assignedProviderToken = token
		pairOT = ot
		claimURL = url
		authState = resolvedAuthState
		entry.Tier = s.commitProviderAdmission(hello, entry.Tier)
	}
	entry.AuthState = authState
	entry.AdmittedTokenHash = admittedTokenHash(connectionAuth, assignedProviderToken)
	// Unroutable until hello_ack is enqueued (cleared below).
	entry.HandshakeAckPending = true
	session, _ := s.registerProviderSession(conn, entry)
	if session == nil {
		// Eviction defense fired: bearer-less duplicate tried to
		// displace a routable session for the same provider_id.
		s.close(conn, CloseInvalidToken, "invalid_token")
		return "", ""
	}
	registered = true
	s.acceptRelayBlindKeyRecords(entry.ProviderID, entry.AssignedID, hello.RelayBlindKeyRecords)
	if reservedAdmission && entry.Tier == pool.TierProvisional {
		s.admission.ReleasePendingProvisional()
	}
	releaseUnauth()
	s.proofOfWeightsAdmissionMu.RUnlock()
	admissionLockHeld = false

	ack := HelloAck{
		Type:                      "hello_ack",
		CoordinatorVersion:        1,
		AssignedID:                entry.AssignedID,
		HeartbeatIntervalS:        int(s.cfg.HeartbeatInterval().Seconds()),
		Tier:                      string(entry.Tier),
		RequiredBinaryVersion:     s.cfg.CoordinatorAdvertisedVersion.RequiredBinaryVersion,
		AutoupdateDrainExtensions: true,
		AssignedProviderToken:     assignedProviderToken,
		PairOT:                    pairOT,
		ClaimURL:                  claimURL,
		AuthState:                 string(authState),
	}
	s.populateCatalogHelloAck(&ack)
	s.populateCompatibilityHelloAck(&ack, hello.CompatibilitySetID)
	b, err := json.Marshal(ack)
	if err != nil {
		// runWriter is already running for `session`; route the Close through
		// it instead of writing directly to conn so we don't race an in-flight
		// frame on the wire.
		s.closeSession(session, CloseInvalidHello, "invalid_hello: ack")
		return "", ""
	}
	if s.beforeHandshakeAckSend != nil {
		s.beforeHandshakeAckSend()
	}
	if err := session.sendHandshakeAck(b); err != nil {
		s.log.Warn().Err(err).Str("provider_id", hello.ProviderID).Msg("hello_ack write failed")
		// The session is registered: return its IDs so handleConn runs
		// handleDisconnect for exactly this session.
		return entry.ProviderID, entry.AssignedID
	}
	if !s.releaseAckedSessionIfCompatibilityAllowed(session, entry) {
		return entry.ProviderID, entry.AssignedID
	}
	s.replayConversationCachePurges(entry.ProviderID, entry.AssignedID)
	// Privacy key acceptance schedules a posture challenge on this session's
	// FIFO writer. The provider requires hello_ack as the next frame, so the
	// challenge may only be enqueued after the ack (SPEC-049).
	s.acceptPrivacyKeyRecords(entry.ProviderID, entry.AssignedID, hello.PrivacyKeyRecords, hello.PrivacyEnrollment)
	if s.cfg.Pool.WarmupGateEnabled {
		s.startWarmupGate(*entry)
	}
	s.readProviderLoop(conn, entry.ProviderID, entry.AssignedID)
	return entry.ProviderID, entry.AssignedID
}

func (s *Server) handleV2Conn(conn net.Conn, connectionAuth providerAuth, payload []byte, releaseUnauth func()) (string, string) {
	initial, initialPresence, badField, err := ParseAuthRequest(payload)
	if err != nil || initial.Stage != "initial" {
		if badField == "" {
			badField = "stage"
		}
		s.log.Warn().Str("bad_field", badField).Msg("provider auth_request initial rejected")
		s.rememberCloseEvent(conn, closeEventMeta{
			providerID:    connectionAuth.providerID,
			authStage:     providerevents.AuthStageFirstMessage,
			messageFamily: providerevents.MessageFamilyAuthRequest,
			diagnostic:    "bad_field=" + badField,
		})
		// SPEC-002 v1.3.5 §11 AC-K.15 / SPEC-010 v1.5 R-3.1.9 — when
		// initial-stage parse fails on a SPEC-010 catalog validation
		// rule, surface the LOCKED reason substring on the wire so
		// the AC-K.15 grep-based test oracle holds. Envelope-level
		// and stage-mismatch failures keep the existing generic
		// rejection.
		if isSpec010CatalogBadField(badField) {
			s.sendAuthRejection(conn, "bad_request", badField)
			s.close(conn, CloseInvalidHello, badField)
			return "", ""
		}
		s.close(conn, CloseUnrecognizedAuthMessage, "unrecognized auth message")
		return "", ""
	}
	if err := s.warmModelsSameCatalogRow(initial.WarmModels, initial.SupportedModels); err != nil {
		initial.WarmModels, initial.WarmModelsErr = nil, err
	}
	s.logHandshakeWarmModelsDropped(initial.ProviderID, "auth_request", initial.WarmModelsErr)
	s.rememberCloseEvent(conn, closeEventMeta{
		providerID:       initial.ProviderID,
		authStage:        providerevents.AuthStageFirstMessage,
		messageFamily:    providerevents.MessageFamilyAuthRequest,
		binaryVersion:    initial.BinaryVersion,
		identityVerified: connectionAuth.validated && connectionAuth.providerID != "" && connectionAuth.providerID == initial.ProviderID,
	})
	if !s.requireCompatibleSet(conn, initial.CompatibilitySetID, initial.BinaryVersion, true) {
		return "", ""
	}
	initialTranscriptHash, err := initialAuthTranscriptHash(payload)
	if err != nil {
		s.close(conn, CloseInvalidHello, "invalid_auth_request: transcript")
		return "", ""
	}
	tier2Cfg := s.tier2Config()
	selectedAEAD, ok := negotiateAEAD(initial.Tier2Capabilities.AEADSuites, tier2Cfg)
	if !ok || !initial.Tier2Capabilities.EncryptedLeg {
		s.close(conn, CloseInvalidHello, "no_common_aead_suite")
		return "", ""
	}
	providerPublic, _, err := tier2.ParseX25519PublicKey(initial.ProviderECDHPublicKey)
	if err != nil {
		s.close(conn, CloseTier2KeyExchangeFailed, "tier2_key_exchange_failed")
		return "", ""
	}
	var entry *pool.Provider
	if initial.CredentialBootstrap {
		entry, ok = s.prepareCredentialBootstrap(conn, connectionAuth, initial)
	} else {
		entry, ok = s.prepareProviderAdmissionDeferredQuota(conn, connectionAuth, initial.Hello())
	}
	if !ok {
		return "", ""
	}
	coordinatorPrivate, coordinatorPublicRaw, err := tier2.NewX25519Keypair()
	if err != nil {
		s.close(conn, CloseTier2KeyExchangeFailed, "tier2_key_exchange_failed")
		return "", ""
	}
	keys, err := tier2.DerivePillarBKeys(coordinatorPrivate, providerPublic, initial.ProviderID, entry.AssignedID, selectedAEAD)
	if err != nil {
		s.close(conn, CloseTier2KeyExchangeFailed, "tier2_key_exchange_failed")
		return "", ""
	}
	challengeBytes, err := randomBytes(32)
	if err != nil {
		s.close(conn, CloseTier2KeyExchangeFailed, "tier2_key_exchange_failed")
		return "", ""
	}
	authAttemptID := "auth-" + s.newUUID()
	s.rememberCloseEvent(conn, closeEventMeta{
		providerID:       initial.ProviderID,
		sessionID:        entry.AssignedID,
		attemptID:        authAttemptID,
		authStage:        providerevents.AuthStageProof,
		messageFamily:    providerevents.MessageFamilyAuthRequest,
		binaryVersion:    initial.BinaryVersion,
		identityVerified: connectionAuth.validated && connectionAuth.providerID != "" && connectionAuth.providerID == initial.ProviderID,
	})
	challengeExpiresAt := s.now().Add(10 * time.Minute).UTC()
	// SPEC-002 v1.3.5 §7.9 + R-7.9.8 — L-1 baseline gate:
	// create retention state only if the initial-stage frame
	// carried at least one SPEC-010 field. Absence of both means
	// a pre-SPEC-010 (or single-entry-default v1.3) binary —
	// no retention entry, no defer, no metric.
	supportedModelsPresent := initialPresence.SupportedModels
	publishesPresent := initialPresence.PublishesSupportedModels
	retainSpec010 := supportedModelsPresent || publishesPresent
	durableAdmissionIdentity := false
	identities, supportsAdmissionIdentity := s.bootstrapTokens.(admissionIdentityStore)
	if !initial.CredentialBootstrap && supportsAdmissionIdentity {
		var lookupErr error
		durableAdmissionIdentity, lookupErr = identities.AdmissionIdentityExists(context.Background(), initial.ProviderID)
		if lookupErr != nil {
			s.log.Warn().Err(lookupErr).Str("provider_id", initial.ProviderID).Msg("admission identity proof requirement lookup failed")
			s.close(conn, CloseIdentitySignatureRequired, "bootstrap_identity_lookup_failed")
			return "", ""
		}
	}
	identityEnrollmentOffered := !initial.CredentialBootstrap && supportsAdmissionIdentity &&
		connectionAuth.validated && connectionAuth.providerID == initial.ProviderID &&
		len(initial.ProviderAdmissionPubkey) == ed25519.PublicKeySize
	identityVerificationRequired := !initial.CredentialBootstrap &&
		(s.identitySignatures != nil || durableAdmissionIdentity || identityEnrollmentOffered)
	retainAuthAttempt := retainSpec010 || identityVerificationRequired || initial.CredentialBootstrap
	if retainAuthAttempt {
		state := AuthAttemptState{
			AuthAttemptID:            authAttemptID,
			ProviderID:               initial.ProviderID,
			SupportedModels:          append([]string(nil), initial.SupportedModels...),
			PublishesSupportedModels: initial.PublishesSupportedModels,
			SupportedModelsPresent:   supportedModelsPresent,
			PublishesPresent:         publishesPresent,
			BinaryVersion:            initial.BinaryVersion,
			ProviderECDHPublicKey:    initial.ProviderECDHPublicKey,
			InitialTranscriptSHA256:  initialTranscriptHash,
			StartedAt:                s.now(),
			ExpiresAt:                challengeExpiresAt,
		}
		// R-7.9.6 / AC-K.16 — defensive 1024 bound. Reject
		// BEFORE creating the entry; tryReserve does the test +
		// insert atomically.
		if !s.authAttempts.tryReserve(state) {
			s.sendAuthRejection(conn, "too_many_auth_attempts", "auth-attempt retention bound exceeded")
			s.close(conn, ClosePoolFull, "too_many_auth_attempts")
			return "", ""
		}
		// R-7.9.7 — defer-based release scoped to the
		// auth-attempt, installed AFTER reserve and BEFORE
		// auth_challenge write. Any terminal path (proof success,
		// proof reject, expiry, disconnect-before-proof, read/
		// parse error, challenge write failure) hits this defer.
		defer s.authAttempts.release(authAttemptID)
	}
	challenge := AuthChallenge{
		Type:                     "auth_challenge",
		Version:                  2,
		AuthAttemptID:            authAttemptID,
		AssignedID:               entry.AssignedID,
		AttestationChallenge:     base64.RawURLEncoding.EncodeToString(challengeBytes),
		AttestationFormats:       append([]string(nil), tier2Cfg.AttestationFormats...),
		CoordinatorECDHPublicKey: base64.RawURLEncoding.EncodeToString(coordinatorPublicRaw),
		SelectedAEADSuite:        selectedAEAD,
		SelectedAEAD:             selectedAEAD,
		KeyID:                    keys.KeyID,
		ExpiresAt:                challengeExpiresAt.Format(time.RFC3339),
	}
	if !initial.CredentialBootstrap && identityVerificationRequired {
		selection := s.durableIdentitySignatureSelection(context.Background(), initial)
		if selection.Found {
			verificationPubkey := selection.VerificationPubkey
			if initial.ProviderAdmissionRecovery &&
				len(initial.ProviderAdmissionPubkey) == ed25519.PublicKeySize &&
				!bytes.Equal(initial.ProviderAdmissionPubkey, selection.ActivePubkey) {
				verificationPubkey = initial.ProviderAdmissionPubkey
			}
			challenge.AdmissionIdentityPubkey = base64.StdEncoding.EncodeToString(verificationPubkey)
			challenge.AdmissionIdentityGeneration = selection.Generation
			if auth.IsCredentialBootstrapPrincipal(initial.ProviderID) {
				challenge.BootstrapIdentityPubkey = challenge.AdmissionIdentityPubkey
			}
		} else if !selection.Blocked && identityEnrollmentOffered {
			challenge.AdmissionIdentityPubkey = base64.StdEncoding.EncodeToString(initial.ProviderAdmissionPubkey)
			challenge.AdmissionIdentityGeneration = 1
		}
	}
	rawChallenge, err := json.Marshal(challenge)
	if err != nil {
		s.close(conn, CloseTier2KeyExchangeFailed, "tier2_key_exchange_failed")
		return "", ""
	}
	if err := s.writeServerText(conn, rawChallenge); err != nil {
		s.log.Warn().Err(err).Str("provider_id", initial.ProviderID).Msg("auth_challenge write failed")
		return "", ""
	}

	s.setHandshakeReadDeadline(conn, connectionAuth)
	proofPayload, op, err := s.readClientData(conn, s.directControlReply(conn), s.handshakeMessageLimit())
	if err != nil {
		s.close(conn, CloseInvalidHello, "invalid_auth_request: read")
		return "", ""
	}
	if op != gobwas.OpText {
		s.close(conn, CloseInvalidHello, "invalid_auth_request: type")
		return "", ""
	}
	proof, proofPresence, badField, err := ParseAuthRequest(proofPayload)
	if err != nil || proof.Stage != "proof" {
		if badField == "" {
			badField = "stage"
		}
		s.log.Warn().Str("bad_field", badField).Msg("provider auth_request proof rejected")
		s.sendAuthRejection(conn, "invalid_auth_request", "invalid auth_request")
		s.close(conn, CloseInvalidHello, "invalid_auth_request: "+badField)
		return "", ""
	}
	if proof.AuthAttemptID != authAttemptID || proof.ProviderID != initial.ProviderID ||
		proof.CredentialBootstrap != initial.CredentialBootstrap || proof.ReferralCode != initial.ReferralCode ||
		s.now().After(challengeExpiresAt) {
		s.sendAuthRejection(conn, "attestation_failed", "attestation failed")
		s.close(conn, CloseTier2AttestationFailed, "tier2_attestation_failed")
		return "", ""
	}
	retained, retainedOK := AuthAttemptState{}, false
	if retainAuthAttempt {
		retained, retainedOK = s.authAttempts.lookup(authAttemptID)
		if !retainedOK {
			s.sendAuthRejection(conn, "attestation_failed", "attestation failed")
			s.close(conn, CloseTier2AttestationFailed, "tier2_attestation_failed")
			return "", ""
		}
	}
	if initial.CredentialBootstrap && (!retainedOK || !verifyCredentialBootstrapIdentity(initial, proof, retained, challenge)) {
		s.observeCredentialBootstrap("rejected_identity")
		s.sendAuthRejection(conn, "bootstrap_identity_proof_required", "bootstrap_identity_proof_required")
		s.close(conn, CloseIdentitySignatureRequired, "bootstrap_identity_proof_required")
		return "", ""
	}
	identityProof := identityProofResult{}
	if identityVerificationRequired {
		identityProof = s.verifyIdentitySignature(context.Background(), initial, proof, retained, connectionAuth)
		if !identityProof.Accepted {
			s.sendAuthRejection(conn, "identity_signature_required", "identity_signature_required")
			s.close(conn, CloseIdentitySignatureRequired, "identity_signature_required")
			return "", ""
		}
	}
	// SPEC-002 v1.3.5 §7.8 R-7.8.7 + AC-K.3 — when proof carries
	// SPEC-010 fields, they MUST byte-identical-compare to the
	// retained initial-stage values after NFC + ASCII case-fold.
	// Absent proof fields = no comparison (accept). The locked
	// test oracle is the exact substring
	// "supported_models mismatch between auth_request stages".
	if retainSpec010 {
		if retainedOK && proofPresence.SupportedModels {
			if !supportedModelsEqualUnderNFCASCIIFold(retained.SupportedModels, proof.SupportedModels) {
				s.sendAuthRejection(conn, "bad_request", "supported_models mismatch between auth_request stages")
				s.close(conn, CloseInvalidHello, "supported_models mismatch between auth_request stages")
				return "", ""
			}
		}
		if retainedOK && proofPresence.PublishesSupportedModels {
			if proof.PublishesSupportedModels != retained.PublishesSupportedModels {
				s.sendAuthRejection(conn, "bad_request", "publishes_supported_models mismatch between auth_request stages")
				s.close(conn, CloseInvalidHello, "publishes_supported_models mismatch between auth_request stages")
				return "", ""
			}
		}
	}
	// For MDA attestation tokens: look up the provider's stored SE public key
	// (from a prior SE auth) so verifyMDAFreshness can accept SHA256(sePublicKey)
	// as the freshness nonce (Phase 3 MDM DeviceAttestationNonce mode).
	// Nil when provider has no prior SE auth — falls back to legacy token-hash path.
	storedSEKey := s.pool.ProviderSEPublicKey(initial.ProviderID)
	attestResult := tier2.VerifyAttestationTokenExtWithCatalog(proof.AttestationToken, tier2Cfg, challengeBytes, authAttemptID, initial.ProviderID, initial.ProviderECDHPublicKey, entry.ModelID, s.catalogRef(), storedSEKey, s.now(), s.log)
	attestationStatus := attestResult.Status
	if tier2Cfg.RequireAttestation && attestationStatus != pool.AttestationStatusAttested {
		s.sendAuthRejection(conn, string(attestationStatus), string(attestationStatus))
		s.close(conn, CloseTier2AttestationFailed, "tier2_attestation_failed")
		return "", ""
	}
	if initial.CredentialBootstrap {
		if !s.bootstrapLimiter.allow(connectionAuth.sourceIP, entry.ProviderID, s.now()) {
			s.observeCredentialBootstrap("rejected_rate")
			s.sendAuthRejection(conn, "credential_bootstrap_rate_limited", "credential bootstrap rate limited")
			s.close(conn, CloseProvisionalRateLimited, "credential_bootstrap_rate_limited")
			return "", ""
		}
		mint, err := s.bootstrapTokens.MintBootstrapToken(context.Background(), auth.BootstrapMintRequest{
			ProviderID:          entry.ProviderID,
			ProviderName:        initial.Hostname,
			SourceIP:            connectionAuth.sourceIP,
			ReceiptPubkey:       append([]byte(nil), initial.ProviderReceiptPubkey...),
			Now:                 s.now(),
			TTL:                 time.Duration(s.cfg.Auth.CredentialBootstrapTokenTTLS) * time.Second,
			PerIPLimitPerHour:   s.cfg.Auth.CredentialBootstrapMintsPerIPHour,
			PerProviderPerHour:  s.cfg.Auth.CredentialBootstrapMintsPerIDHour,
			GlobalLimitPerHour:  s.cfg.Auth.CredentialBootstrapMintsGlobalHour,
			UnconfirmedIDMax:    s.cfg.Auth.CredentialBootstrapUnconfirmedMax,
			OutstandingTokenMax: s.cfg.Auth.CredentialBootstrapOutstandingMax,
			IdentityRetention:   time.Duration(s.cfg.Auth.CredentialBootstrapIdentityRetentionS) * time.Second,
			ReferralCode:        initial.ReferralCode,
			ReferralPolicy:      s.referralPolicy,
		})
		if err != nil {
			s.rejectCredentialBootstrap(conn, err)
			return "", ""
		}
		response := AuthResponse{
			Type: "auth_response", Version: 2, Status: "accepted", AssignedID: entry.AssignedID,
			HeartbeatIntervalS: int(s.cfg.HeartbeatInterval().Seconds()), Tier: string(pool.TierProvisional),
			AssignedProviderToken: mint.ProviderToken,
			IdentityAdmissionMode: identityAdmissionSignature,
			IdentityGeneration:    1,
			Tier2Session: &AuthTier2Session{
				EncryptedLeg: AuthEncryptedLegSession{
					Enabled: true, Alg: selectedAEAD, KID: keys.KeyID,
					RekeyAfterRequests:             tier2Cfg.EncryptedLegRekeyAfterRequests,
					RekeyAfterSeconds:              tier2Cfg.EncryptedLegRekeyAfterSeconds,
					ResponseChunkPlaintextEnvelope: initial.Tier2Capabilities.ResponseChunkPlaintextEnvelope,
					InBandAEADRekeyV1:              initial.Tier2Capabilities.InBandAEADRekeyV1,
				},
				Attestation: AuthAttestationSession{Status: string(attestationStatus), RAMTierAttested: false},
				ModelHash:   AuthModelHashSession{Status: string(entry.HashStatus)},
			},
		}
		s.populateCatalogAuthResponse(&response)
		s.populateCompatibilityAuthResponse(&response, initial.CompatibilitySetID)
		rawResponse, err := json.Marshal(response)
		if err != nil || s.writeServerText(conn, rawResponse) != nil {
			return "", ""
		}
		if mint.Replaced {
			s.observeCredentialBootstrap("recovered")
		} else {
			s.observeCredentialBootstrap("minted")
		}
		// The unauthenticated global/per-IP semaphores remain held until the
		// credential-bearing response has been completely written.
		releaseUnauth()
		return "", ""
	}
	entry.EncryptedLeg = true
	entry.TrustedPoolV1 = initial.Tier2Capabilities.TrustedPoolV1
	entry.CatalogMaterialHoldV1 = initial.Tier2Capabilities.CatalogMaterialHoldV1
	entry.RelayBlindSettlementReceiptV1 = initial.Tier2Capabilities.RelayBlindSettlementReceiptV1
	entry.ComputeScoreV1 = initial.Tier2Capabilities.ComputeScoreV1
	entry.ComputeScoreReference = initial.Tier2Capabilities.ComputeScoreReference
	entry.ShardGroupHeadV1 = initial.Tier2Capabilities.ShardGroupHeadV1
	entry.ShardMemberV1 = initial.Tier2Capabilities.ShardMemberV1
	entry.WSMaxMessageBytes = int64(initial.Tier2Capabilities.WSMaxMessageBytes)
	entry.AttestationStatus = attestationStatus
	if attestResult.SEResult != nil {
		entry.SEPublicKey = append([]byte(nil), attestResult.SEResult.SEPublicKey...)
		entry.AttestationTier = pool.AttestationTierSelfSigned
	}
	// R3-M1: static/legacy MDA may still yield AttestationStatusAttested via
	// the verifier, but public AttestationTierHardware is only published by
	// LiveMDAService SetMDAProof / tryUpgradeFromCache — never from
	// attestResult.MDAHardware alone.
	if len(initial.ProviderReceiptPubkey) > 0 {
		entry.ReceiptPubkey = append([]byte(nil), initial.ProviderReceiptPubkey...)
	} else {
		s.log.Info().
			Str("provider_id", initial.ProviderID).
			Bool("receipt_omitted", true).
			Str("reason", "no_keypair").
			Msg("provider receipt public key omitted")
	}
	// SPEC-002 v1.3.5 §3.X.1 / §3.X.2 + SPEC-010 v1.5 R-3.3.1 /
	// R-3.3.2 — populate the catalog onto Provider. The fallback
	// synthesis [ModelID] applies when supported_models was
	// absent on the wire OR when the parsed slice is empty
	// (pre-SPEC-010 binary, defensive guard).
	if len(initial.SupportedModels) > 0 {
		entry.SupportedModels = append([]string(nil), initial.SupportedModels...)
	} else {
		entry.SupportedModels = []string{entry.ModelID}
	}
	entry.PublishesSupportedModels = initial.PublishesSupportedModels
	entry.Tier2Session = &pool.Tier2Session{
		AEADSuite:                      selectedAEAD,
		ResponseChunkPlaintextEnvelope: initial.Tier2Capabilities.ResponseChunkPlaintextEnvelope,
		InBandAEADRekeyV1:              initial.Tier2Capabilities.InBandAEADRekeyV1,
		C2PKey:                         keys.C2PKey,
		P2CKey:                         keys.P2CKey,
		C2PNonceBase:                   keys.C2PNonceBase,
		P2CNonceBase:                   keys.P2CNonceBase,
		KeyID:                          keys.KeyID,
		StartedAt:                      s.now(),
	}
	if retainAuthAttempt {
		// SPEC-002 v1.3.5 §7.9 — explicit early release so the
		// retention entry does not persist for the WS-session lifetime
		// (handleV2Conn does not return until readProviderLoop exits,
		// which for a healthy provider is hours or days). The auth-
		// handler-scoped defer at the top of this function remains as
		// the safety net for terminal failure paths between initial
		// parse and proof acceptance. Double-release is a harmless
		// no-op delete.
		s.authAttempts.release(authAttemptID)
	}
	// SPEC-003 v0.8.4 FR-C9.1/FR-C9.2/FR-C9.4 — v2 mirrors v1 composed
	// flow: RejectTOFU closes; Minted embeds; Skip admits with the
	// provided AuthState; eviction defense protects existing routable
	// sessions from bearer-less duplicates.
	s.proofOfWeightsAdmissionMu.RLock()
	admissionLockHeld := true
	defer func() {
		if admissionLockHeld {
			s.proofOfWeightsAdmissionMu.RUnlock()
		}
	}()
	if s.proofOfWeightsConfig().RequireAutotuneHelloGate {
		admissionObservation, gateOK := s.checkAutotuneHelloGate(conn, initial.Hello())
		if !gateOK {
			return "", ""
		}
		entry.MaxAdmittedModelKey = admissionObservation.MaxAdmittedModelKey
		entry.MaxAdmittedModelID = admissionObservation.MaxAdmittedModelID
		entry.MaxAdmittedMinRAMGB = admissionObservation.MaxAdmittedMinRAMGB
		entry.AdmissionSandboxed = admissionObservation.Sandboxed
		// FIX B (issue #582): admitted hardware-trust tuple for the revalidation sweep.
		entry.AdmittedHardwareIdentityHash = admissionObservation.AdmittedTuple.HardwareIdentityHash
		entry.AdmittedChipNormalized = admissionObservation.AdmittedTuple.ChipNormalized
		entry.AdmittedUnifiedMemoryGB = admissionObservation.AdmittedTuple.UnifiedMemoryGB
	}
	entry.DurableAdmissionIdentityVerified = identityProof.DurableAdmissionIdentityVerified
	entry.Tier = s.routingAdmissionTierWithCustody(
		context.Background(),
		connectionAuth,
		initial.ProviderID,
		entry.Tier == pool.TierPinned,
		entry.DurableAdmissionIdentityVerified,
	)
	registered := false
	reservedAdmission := false
	defer func() {
		if !registered && reservedAdmission && entry.Tier == pool.TierProvisional {
			s.admission.ReleasePendingProvisional()
		}
	}()
	var assignedProviderToken, pairOT, claimURL string
	var authState pool.AuthState
	if entry.AdmissionSandboxed {
		if tier, ok := s.reserveProviderAdmission(conn, initial.Hello(), entry.Tier); !ok {
			return "", ""
		} else {
			entry.Tier = tier
			reservedAdmission = true
		}
		var ok bool
		authState, ok = s.resolveSandboxAuthState(conn, connectionAuth, entry.ProviderID)
		if !ok {
			return "", ""
		}
		entry.AdmissionSandboxCredentialBypassed = authState != pool.AuthBearerValidated
		entry.Tier = s.commitProviderAdmission(initial.Hello(), entry.Tier)
	} else {
		// Reserve after the post-challenge evidence recheck, but defer the durable
		// admission record until credential minting succeeds.
		if tier, ok := s.reserveProviderAdmission(conn, initial.Hello(), entry.Tier); !ok {
			return "", ""
		} else {
			entry.Tier = tier
			reservedAdmission = true
		}
		outcome, token, ot, url, resolvedAuthState := s.resolveProvisionalToken(connectionAuth, entry.ProviderID, initial.Hostname, initial.ReferralCode)
		if outcome == provisionalTokenRejectTOFU {
			s.close(conn, CloseInvalidToken, "invalid_token")
			return "", ""
		}
		if !s.confirmAdmittedProviderToken(conn, connectionAuth) {
			return "", ""
		}
		assignedProviderToken = token
		pairOT = ot
		claimURL = url
		authState = resolvedAuthState
		if len(identityProof.EnrollmentPubkey) > 0 {
			identities, ok := s.bootstrapTokens.(admissionIdentityStore)
			if !ok {
				s.close(conn, CloseIdentitySignatureRequired, "identity_enrollment_unavailable")
				return "", ""
			}
			if err := identities.BindAdmissionIdentity(
				context.Background(), initial.ProviderID, connectionAuth.token,
				identityProof.EnrollmentPubkey, s.now(),
			); err != nil {
				s.log.Warn().Err(err).Str("provider_id", initial.ProviderID).Msg("durable admission identity enrollment failed")
				s.close(conn, CloseIdentitySignatureRequired, "identity_enrollment_failed")
				return "", ""
			}
			s.log.Info().
				Str("provider_id", initial.ProviderID).
				Int("identity_generation", identityProof.Generation).
				Msg("durable admission identity enrolled")
		}
		if len(identityProof.RotationPubkey) > 0 {
			rotations, ok := s.bootstrapTokens.(admissionIdentityRotationStore)
			if !ok {
				s.close(conn, CloseIdentitySignatureRequired, "identity_rotation_unavailable")
				return "", ""
			}
			state, err := rotations.RotateAdmissionIdentity(
				context.Background(), initial.ProviderID, connectionAuth.token,
				identityProof.VerifiedPubkey, identityProof.RotationPubkey,
				identityProof.Generation, s.now(),
			)
			if err != nil {
				s.log.Warn().Err(err).Str("provider_id", initial.ProviderID).Msg("durable admission identity rotation failed")
				s.close(conn, CloseIdentitySignatureRequired, "identity_rotation_failed")
				return "", ""
			}
			identityProof.Generation = state.Generation
			identityProof.ActivePubkey = append([]byte(nil), state.CurrentPublicKey...)
			identityProof.PreviousValidUntil = state.PreviousValidUntil
			s.log.Info().
				Str("provider_id", initial.ProviderID).
				Int("identity_generation", state.Generation).
				Msg("durable admission identity rotated")
		}
		if len(identityProof.RecoveryPubkey) > 0 {
			rotations, ok := s.bootstrapTokens.(admissionIdentityRotationStore)
			if !ok {
				s.close(conn, CloseIdentitySignatureRequired, "identity_recovery_unavailable")
				return "", ""
			}
			state, authorization, err := rotations.RecoverAdmissionIdentity(
				context.Background(), initial.ProviderID, connectionAuth.token,
				identityProof.ActivePubkey, identityProof.RecoveryPubkey,
				identityProof.Generation, s.now(),
			)
			if err != nil {
				s.log.Warn().Err(err).Str("provider_id", initial.ProviderID).Msg("durable admission identity recovery failed")
				s.sendAuthRejection(conn, "identity_signature_required", "identity_signature_required")
				s.close(conn, CloseIdentitySignatureRequired, "identity_recovery_failed")
				return "", ""
			}
			identityProof.Generation = state.Generation
			identityProof.ActivePubkey = append([]byte(nil), state.CurrentPublicKey...)
			identityProof.RecoveryGrantedBy = authorization.ApprovedBy
			s.log.Warn().
				Str("provider_id", initial.ProviderID).
				Str("recovery_authorization_id", authorization.PendingID).
				Str("incident_id", authorization.IncidentID).
				Str("granted_by", identityProof.RecoveryGrantedBy).
				Int("identity_generation", state.Generation).
				Msg("durable admission identity recovered under operator authorization")
		}
		entry.Tier = s.commitProviderAdmission(initial.Hello(), entry.Tier)
	}
	entry.AuthState = authState
	entry.AdmittedTokenHash = admittedTokenHash(connectionAuth, assignedProviderToken)
	// Issue #582 FIX A: no post-mint hardware-trust re-check. Trust was authorized
	// at the hello gate (checkAutotuneHelloGate) BEFORE resolveProvisionalToken
	// committed the token/PairOT/referral above; refusing here would strand a
	// minted token. The bounded revalidation sweep evicts (never refuses) a
	// session whose trust lapses after commit.
	// Unroutable until auth_response v2 is enqueued (cleared below).
	entry.HandshakeAckPending = true
	session, refusal := s.registerProviderSession(conn, entry)
	if session == nil {
		switch refusal {
		case pool.RegisterRefusalReceiptRotationGraceActive:
			s.sendAuthRejection(conn, "receipt_rotation_grace_active", "receipt key rotation already has an active previous-key grace window")
			s.close(conn, CloseInvalidHello, "receipt_key_rotation_grace_active")
		default:
			s.close(conn, CloseInvalidToken, "invalid_token")
		}
		return "", ""
	}
	registered = true
	s.acceptRelayBlindKeyRecords(entry.ProviderID, entry.AssignedID, initial.RelayBlindKeyRecords)
	// Phase 3 observe-mode: trigger live MDA upgrade asynchronously after
	// SE attestation auth. Never blocks auth. Serial comes from the SE
	// attestation blob when present (MicroMDM device lookup).
	if s.liveMDA != nil && attestResult.SEResult != nil {
		svc := s.liveMDA
		provID := entry.ProviderID
		assignID := entry.AssignedID
		serial := attestResult.SEResult.SerialNumber
		go svc.RequestAndMaybeUpgrade(provID, assignID, serial)
	}
	if reservedAdmission && entry.Tier == pool.TierProvisional {
		s.admission.ReleasePendingProvisional()
	}
	releaseUnauth()
	s.proofOfWeightsAdmissionMu.RUnlock()
	admissionLockHeld = false
	response := AuthResponse{
		Type:                      "auth_response",
		Version:                   2,
		Status:                    "accepted",
		AssignedID:                entry.AssignedID,
		HeartbeatIntervalS:        int(s.cfg.HeartbeatInterval().Seconds()),
		Tier:                      string(entry.Tier),
		RequiredBinaryVersion:     s.cfg.CoordinatorAdvertisedVersion.RequiredBinaryVersion,
		AutoupdateDrainExtensions: true,
		AssignedProviderToken:     assignedProviderToken,
		PairOT:                    pairOT,
		ClaimURL:                  claimURL,
		AuthState:                 string(authState),
		IdentityAdmissionMode:     identityProof.AdmissionMode,
		IdentityAdmissionKeyRole:  identityProof.VerifiedKeyRole,
		IdentityGeneration:        identityProof.Generation,
		TokenScope:                connectionAuth.tokenScope,
		Tier2Session: &AuthTier2Session{
			EncryptedLeg: AuthEncryptedLegSession{
				Enabled:                        true,
				Alg:                            selectedAEAD,
				KID:                            keys.KeyID,
				RekeyAfterRequests:             tier2Cfg.EncryptedLegRekeyAfterRequests,
				RekeyAfterSeconds:              tier2Cfg.EncryptedLegRekeyAfterSeconds,
				ResponseChunkPlaintextEnvelope: initial.Tier2Capabilities.ResponseChunkPlaintextEnvelope,
				InBandAEADRekeyV1:              initial.Tier2Capabilities.InBandAEADRekeyV1,
			},
			Attestation: AuthAttestationSession{
				Status:          string(attestationStatus),
				RAMTierAttested: false,
			},
			ModelHash: AuthModelHashSession{Status: string(entry.HashStatus)},
		},
	}
	if len(identityProof.ActivePubkey) == ed25519.PublicKeySize {
		response.AdmissionIdentityPubkey = base64.StdEncoding.EncodeToString(identityProof.ActivePubkey)
	}
	if identityProof.PreviousValidUntil != nil {
		response.AdmissionIdentityPreviousValidUntil = identityProof.PreviousValidUntil.UTC().Format(time.RFC3339Nano)
	}
	s.populateCatalogAuthResponse(&response)
	s.populateCompatibilityAuthResponse(&response, initial.CompatibilitySetID)
	rawResponse, err := json.Marshal(response)
	if err != nil {
		// runWriter is already running for `session`; route the Close through
		// it instead of writing directly to conn so we don't race an in-flight
		// frame on the wire.
		s.closeSession(session, CloseInvalidHello, "invalid_auth_response")
		return "", ""
	}
	if s.beforeHandshakeAckSend != nil {
		s.beforeHandshakeAckSend()
	}
	if err := session.sendHandshakeAck(rawResponse); err != nil {
		s.log.Warn().Err(err).Str("provider_id", initial.ProviderID).Msg("auth_response write failed")
		// See handleV1Conn: handleConn tears down this registered session.
		return entry.ProviderID, entry.AssignedID
	}
	if !s.releaseAckedSessionIfCompatibilityAllowed(session, entry) {
		return entry.ProviderID, entry.AssignedID
	}
	s.replayConversationCachePurges(entry.ProviderID, entry.AssignedID)
	// See handleV1Conn: the posture challenge must follow auth_response v2.
	s.acceptPrivacyKeyRecords(entry.ProviderID, entry.AssignedID, initial.PrivacyKeyRecords, initial.PrivacyEnrollment)
	if s.cfg.Pool.WarmupGateEnabled {
		s.startWarmupGate(*entry)
	}
	s.readProviderLoop(conn, entry.ProviderID, entry.AssignedID)
	return entry.ProviderID, entry.AssignedID
}

// confirmAdmittedProviderToken runs only after provider-ID binding and every
// hello, evidence, attestation, and admission check, but before the provider is
// registered or an acceptance frame is queued. MarkTokenUsed is confirmation-
// neutral for ordinary credentials and atomically consumes a fresh bootstrap
// credential. A store failure therefore cannot create a routable provider or
// send a false accepted response.
func (s *Server) confirmAdmittedProviderToken(conn net.Conn, connectionAuth providerAuth) bool {
	if !connectionAuth.validated || s.tokens == nil {
		return true
	}
	if err := s.tokens.MarkTokenUsed(context.Background(), connectionAuth.token); err != nil {
		s.log.Warn().Err(err).Str("provider_id", connectionAuth.providerID).Msg("admitted provider token confirmation failed")
		s.close(conn, CloseInvalidToken, "invalid_token")
		return false
	}
	return true
}

// prepareCredentialBootstrap validates the narrow mint-only handshake. It
// deliberately does not reserve admission capacity, evaluate model evidence,
// or create a routable pool entry. The caller must complete the normal v2
// cryptographic proof (when configured), mint a brand-new token, send it, and
// close. A bearer-authenticated or pinned provider can never use this path.
func (s *Server) prepareCredentialBootstrap(conn net.Conn, connectionAuth providerAuth, initial AuthRequest) (*pool.Provider, bool) {
	hello := initial.Hello()
	if connectionAuth.validated || s.bootstrapTokens == nil || connectionAuth.sourceIP == "" {
		s.close(conn, CloseInvalidToken, "invalid_token")
		return nil, false
	}
	if !auth.IsCredentialBootstrapPrincipal(hello.ProviderID) || len(initial.ProviderReceiptPubkey) != ed25519.PublicKeySize {
		s.observeCredentialBootstrap("rejected_identity")
		s.close(conn, CloseIdentitySignatureRequired, "bootstrap_receipt_identity_required")
		return nil, false
	}
	if _, pinned := s.pool.Endpoint(hello.ProviderID); pinned {
		s.close(conn, CloseInvalidToken, "invalid_token")
		return nil, false
	}
	if required := strings.TrimSpace(s.cfg.CoordinatorAdvertisedVersion.RequiredBinaryVersion); required != "" {
		cmp, valid := compareSemver(hello.BinaryVersion, required)
		if !valid || cmp < 0 {
			s.close(conn, CloseVersionUnsupported, "version_unsupported: binary_version "+hello.BinaryVersion+" below required "+required)
			return nil, false
		}
	}
	return &pool.Provider{
		ProviderID: hello.ProviderID,
		AssignedID: s.newUUID(),
		Tier:       pool.TierProvisional,
		ModelID:    hello.ModelID,
	}, true
}

func (s *Server) rejectCredentialBootstrap(conn net.Conn, err error) {
	switch {
	case errors.Is(err, auth.ErrBootstrapIdentityMismatch):
		s.observeCredentialBootstrap("rejected_identity")
		s.close(conn, CloseInvalidToken, "bootstrap_identity_mismatch")
	case errors.Is(err, auth.ErrBootstrapTokenUsed):
		s.observeCredentialBootstrap("rejected_used")
		s.close(conn, CloseInvalidToken, "bootstrap_token_used")
	case errors.Is(err, auth.ErrBootstrapTokenExpired):
		s.observeCredentialBootstrap("rejected_expired")
		s.close(conn, CloseInvalidToken, "bootstrap_token_expired")
	case errors.Is(err, auth.ErrBootstrapRateLimited):
		s.observeCredentialBootstrap("rejected_rate")
		s.close(conn, CloseProvisionalRateLimited, "credential_bootstrap_rate_limited")
	case errors.Is(err, auth.ErrBootstrapOutstandingLimit):
		s.observeCredentialBootstrap("rejected_outstanding")
		s.close(conn, CloseProvisionalPoolFull, "credential_bootstrap_outstanding_full")
	case errors.Is(err, auth.ErrReferralRequired):
		s.observeCredentialBootstrap("rejected_referral_required")
		s.close(conn, CloseInvalidToken, "referral_required")
	case errors.Is(err, auth.ErrReferralInvalid), errors.Is(err, auth.ErrReferralExpired),
		errors.Is(err, auth.ErrReferralRevoked), errors.Is(err, auth.ErrReferralExhausted),
		errors.Is(err, auth.ErrReferralConflict):
		s.observeCredentialBootstrap("rejected_referral")
		s.close(conn, CloseInvalidToken, referralCloseReason(err))
	default:
		s.observeCredentialBootstrap("store_error")
		s.log.Warn().Err(err).Msg("credential bootstrap token transaction failed")
		s.close(conn, CloseInvalidToken, "invalid_token")
	}
}

func referralCloseReason(err error) string {
	switch {
	case errors.Is(err, auth.ErrReferralExpired):
		return "referral_expired"
	case errors.Is(err, auth.ErrReferralRevoked):
		return "referral_revoked"
	case errors.Is(err, auth.ErrReferralExhausted):
		return "referral_exhausted"
	case errors.Is(err, auth.ErrReferralConflict):
		return "referral_conflict"
	default:
		return "referral_invalid"
	}
}

func (s *Server) observeCredentialBootstrap(outcome string) {
	if s.credentialBootstrapMetrics != nil {
		s.credentialBootstrapMetrics.IncCredentialBootstrap(outcome)
	}
}

func (s *Server) prepareProviderAdmission(conn net.Conn, auth providerAuth, hello Hello) (*pool.Provider, bool) {
	return s.prepareProviderAdmissionWithQuotaCheck(conn, auth, hello, true)
}

func (s *Server) prepareProviderAdmissionDeferredQuota(conn net.Conn, auth providerAuth, hello Hello) (*pool.Provider, bool) {
	return s.prepareProviderAdmissionWithQuotaCheck(conn, auth, hello, false)
}

func (s *Server) prepareProviderAdmissionWithQuotaCheck(conn net.Conn, auth providerAuth, hello Hello, checkQuota bool) (*pool.Provider, bool) {
	// An exactly revoked release opens an update-only session: it receives
	// the recommended set and binary version so its updater moves it forward,
	// and it never becomes buyer-routable (SPEC-002-R004).
	policy := s.compatibilitySetPolicy()
	firstHopOnly := policy.IsUpdateOnly(hello.CompatibilitySetID)
	if !firstHopOnly {
		if required := strings.TrimSpace(s.cfg.CoordinatorAdvertisedVersion.RequiredBinaryVersion); required != "" {
			cmp, ok := compareSemver(hello.BinaryVersion, required)
			if !ok || cmp < 0 {
				if !policy.Configured() {
					s.close(conn, CloseVersionUnsupported, "version_unsupported: binary_version "+hello.BinaryVersion+" below required "+required)
					return nil, false
				}
				// SPEC-002-R004 has no admission floor: an admitted release
				// below required_binary_version connects update-only, so it
				// still receives the recommendation and updates itself.
				firstHopOnly = true
			}
		}
	}
	// #1268 MED-2: pin ONE autotune catalog generation for the whole of this
	// admission. catalogAdmission classifies the hello, expectedAdmissionModelHash
	// derives the expected hash, and the hello gate authorizes hardware trust —
	// all three must see the same (current, compatible) pair even if an operator
	// SIGHUP-swaps the feed between these reads.
	admissionCurrent, admissionCompatible := s.autotuneCatalogSnapshot()
	catalogAdmissionMode, catalogCompatible := s.catalogAdmissionWithCatalog(hello, admissionCurrent, admissionCompatible)
	if !catalogCompatible {
		if firstHopOnly {
			catalogAdmissionMode = "update_bridge"
		} else {
			s.log.Warn().
				Str("provider_id", hello.ProviderID).
				Str("catalog_release_id", hello.CatalogReleaseID).
				Str("catalog_policy_version", hello.CatalogPolicyVersion).
				Str("catalog_candidate_sha256", hello.CandidateCatalogSHA256).
				Str("catalog_signer_key_id", hello.CatalogSignerKeyID).
				Msg("provider catalog release is incompatible with coordinator")
			s.close(conn, CloseInvalidHello, "catalog_incompatible")
			return nil, false
		}
	} else if firstHopOnly {
		catalogAdmissionMode = "update_bridge"
	} else if catalogAdmissionMode == catalogAdmissionRowContinuity {
		s.log.Info().
			Str("provider_id", hello.ProviderID).
			Str("catalog_release_id", hello.CatalogReleaseID).
			Str("catalog_candidate_sha256", hello.CandidateCatalogSHA256).
			Str("catalog_signer_key_id", hello.CatalogSignerKeyID).
			Str("current_catalog_release_id", admissionCurrent.Version).
			Bool("catalog_refresh_recommended", true).
			Msg("provider admitted by catalog row continuity")
	}
	now := s.now()
	expectedModelHash := s.expectedAdmissionModelHashWithCatalog(hello, catalogAdmissionMode, admissionCurrent, admissionCompatible)
	hashStatus := pool.HashStatus("")
	var artifactIdentity *artifactidentity.Binding
	tier2Cfg := s.tier2Config()
	if tier2.ModelHashActive(tier2Cfg) {
		verdict := s.verifyModelIdentity(pool.ModelIdentityRequest{
			ModelID:                hello.ModelID,
			ExpectedHash:           expectedModelHash,
			ReportedHash:           hello.ModelHash,
			ReportedAlgorithm:      hello.ModelHashAlgorithm,
			CandidateCatalogSHA256: hello.CandidateCatalogSHA256,
			CatalogAdmissionMode:   catalogAdmissionMode,
		})
		hashStatus = verdict.Status
		artifactIdentity = verdict.Artifact
		if hashStatus == pool.HashStatusInvalid {
			s.close(conn, CloseInvalidHello, "invalid_model_hash_identity")
			return nil, false
		}
	}
	providerCfg, pinned := s.pool.Endpoint(hello.ProviderID)
	if s.tokens != nil {
		if auth.validated && auth.providerID != hello.ProviderID {
			s.close(conn, CloseInvalidToken, "invalid_token")
			return nil, false
		}
		if pinned && !auth.validated {
			s.close(conn, CloseInvalidToken, "invalid_token")
			return nil, false
		}
		// Ordinary and confirmed credentials have `last_used_at` stamped by
		// validateProviderToken at upgrade. A fresh bootstrap credential is
		// consumed only after this admission path and all evidence checks pass.
	}
	requestedTier := s.routingAdmissionTier(context.Background(), auth, hello.ProviderID, pinned)
	tier := requestedTier
	if checkQuota {
		var closeCode gobwas.StatusCode
		var closeReason string
		tier, closeCode, closeReason = s.checkOrRecordAdmission(hello, requestedTier, false)
		if closeCode != 0 {
			s.close(conn, closeCode, closeReason)
			return nil, false
		}
	} else {
		var closeCode gobwas.StatusCode
		var closeReason string
		tier, closeCode, closeReason = s.checkAdmissionWithoutCapacity(hello, requestedTier)
		if closeCode != 0 {
			s.close(conn, closeCode, closeReason)
			return nil, false
		}
	}
	endpointURL := ""
	inferencePath := pool.InferencePathWSTunneled
	if pinned {
		if providerCfg.EndpointURL != "" {
			endpointURL = providerCfg.EndpointURL
			if hello.EndpointURL != nil && strings.TrimSpace(*hello.EndpointURL) != "" && strings.TrimSpace(*hello.EndpointURL) != providerCfg.EndpointURL {
				s.log.Warn().
					Str("provider_id", hello.ProviderID).
					Str("configured_endpoint_url", providerCfg.EndpointURL).
					Str("hello_endpoint_url", strings.TrimSpace(*hello.EndpointURL)).
					Msg("pinned provider endpoint_url override ignored")
			}
		} else if hello.EndpointURL != nil && strings.TrimSpace(*hello.EndpointURL) != "" {
			s.log.Warn().
				Str("provider_id", hello.ProviderID).
				Str("hello_endpoint_url", strings.TrimSpace(*hello.EndpointURL)).
				Msg("pinned provider endpoint_url ignored because no configured endpoint_url exists")
		}
		if endpointURL != "" {
			inferencePath = pool.InferencePathHTTPForwarding
		}
	} else if hello.EndpointURL != nil && strings.TrimSpace(*hello.EndpointURL) != "" {
		// Unpinned providers stay WS-tunneled unless this coordinator is tokenless
		// lab mode (auth.require_provider_tokens=false) AND the URL parses as loopback HTTP.
		if loopback, ok := admitProvisionalLoopbackHTTP(!s.cfg.Auth.RequireProviderTokens, *hello.EndpointURL); ok {
			endpointURL = loopback
			inferencePath = pool.InferencePathHTTPForwarding
		} else {
			s.log.Warn().Str("provider_id", hello.ProviderID).Str("endpoint_url", *hello.EndpointURL).Msg("provisional provider sent endpoint_url; ignoring and forcing ws-tunneled mode")
		}
	}

	assignedID := s.newUUID()
	if tier2.ModelHashActive(tier2Cfg) {
		if strings.TrimSpace(hello.ModelHashAlgorithm) == "" &&
			modelidentity.LegacyMissingAlgorithmAllowed(tier2Cfg.ModelHashLegacyUntil, now) {
			s.log.Warn().
				Str("event", "model_hash_algorithm_legacy_bridge").
				Str("provider_id", hello.ProviderID).
				Str("model_id", hello.ModelID).
				Str("legacy_until", tier2Cfg.ModelHashLegacyUntil).
				Msg("provider admitted without a model hash algorithm during the bounded legacy window")
		}
		s.observeHashStatusTransition("", hashStatus, hello.ProviderID, assignedID, hello.ModelID, hello.ModelHash)
		if tier2Cfg.RequireHashVerified && (hashStatus == pool.HashStatusUncatalogued || hashStatus == pool.HashStatusCatalogUnavailable) {
			tier2.LogHashRequiredProviderExcluded(s.log, hello.ProviderID, assignedID, hello.ModelID, hello.ModelHash, hashStatus)
		}
	}
	var (
		maxAdmittedModelKey string
		maxAdmittedModelID  string
		maxAdmittedMinRAMGB int
		admittedTuple       onboarding.AdmittedTuple
		admissionSandboxed  bool
	)
	if firstHopOnly {
		s.log.Info().
			Str("provider_id", hello.ProviderID).
			Str("event", "compatibility_set_update_only").
			Str("compatibility_set_id", hello.CompatibilitySetID).
			Str("binary_version", hello.BinaryVersion).
			Str("recommended_compatibility_set_id", policy.TargetID).
			Msg("admitting update-only session for a revoked or below-required release")
	} else {
		var gateOK bool
		gateCatalog := resolveAdmissionCatalog(hello, catalogAdmissionMode, admissionCurrent, admissionCompatible)
		if gateCatalog == nil {
			gateCatalog = admissionCurrent
		}
		admissionObservation, gateOK := s.checkAutotuneHelloGateWithCatalog(conn, hello, gateCatalog)
		if !gateOK {
			return nil, false
		}
		maxAdmittedModelKey = admissionObservation.MaxAdmittedModelKey
		maxAdmittedModelID = admissionObservation.MaxAdmittedModelID
		maxAdmittedMinRAMGB = admissionObservation.MaxAdmittedMinRAMGB
		admittedTuple = admissionObservation.AdmittedTuple
		admissionSandboxed = admissionObservation.Sandboxed
	}
	// #1354 / SPEC-002 v1.6.0: the warm-up capability gate is now fail-open and
	// observe-only. A provider that clears the trust/identity admission gates is
	// admitted `ready` and immediately routable; the warm-up probe (started by
	// the caller when WarmupGateEnabled) runs in the background purely for a
	// fitness verdict and never withholds routing. Admitting `degraded` here was
	// the onboarding deadlock: the released CLI awaits buyer-serving readiness
	// before it starts reading the WS, so the probe frame was never answered and
	// the provider could never leave `degraded`.
	initialState := pool.StateReady
	// Issue #764: clamp the reported capacity BEFORE it enters the registry, so
	// no downstream consumer ever sees the raw claim. A fresh session starts
	// fully free, so the reported triple is (max, max, max).
	capacity := s.clampProviderCapacity(hello.MaxConcurrency, hello.MaxConcurrency, hello.MaxConcurrency)
	if capacity.OverClaimed {
		s.recordCapacityOverClaim(capacityPhaseHello)
		s.log.Warn().
			Str("event", EventProviderCapacityOverClaim).
			Str("provider_id", hello.ProviderID).
			Str("phase", capacityPhaseHello).
			Int("reported_max_concurrency", capacity.ReportedMax).
			Int("ceiling", s.maxConcurrencyCeiling()).
			Int("effective_max_concurrency", capacity.MaxConcurrency).
			Msg("provider capacity claim exceeds the operator ceiling; clamped")
	}
	entry := &pool.Provider{
		ProviderID:         hello.ProviderID,
		AssignedID:         assignedID,
		Hostname:           hello.Hostname,
		ModelID:            hello.ModelID,
		RuntimeSource:      hello.RuntimeSource,
		FleetCacheProtocol: hello.FleetCacheProtocol,

		ToolSelectionCapabilities:  hello.ToolSelectionCapabilities,
		VisionRuntimeCapabilities:  hello.VisionRuntimeCapabilities,
		ProbedCapabilities:         hello.ProbedCapabilities,
		ProbedCapabilitiesReported: hello.ProbedCapabilitiesPresent || len(hello.ProbedCapabilities) > 0,
		VerificationTier:           pool.NormalizeVerificationTier(hello.VerificationTier),

		ModelParamsB:           hello.ModelParamsB,
		RAMGB:                  hello.RAMGB,
		MaxContextTokens:       hello.MaxContextTokens,
		MaxConcurrency:         capacity.MaxConcurrency,
		SlotsFree:              capacity.SlotsFree,
		SlotsTotal:             capacity.SlotsTotal,
		ThroughputTPSEstimate:  hello.ThroughputTPSEstimate,
		ModelLoadTimeMs:        hello.ModelLoadTimeMs,
		EndpointURL:            endpointURL,
		Tier:                   tier,
		InferencePath:          inferencePath,
		AdmittedAt:             now,
		State:                  initialState,
		LastHeartbeatAt:        now,
		LastActivityAt:         now,
		ConnectedAt:            now,
		BinaryVersion:          hello.BinaryVersion,
		CompatibilitySetID:     hello.CompatibilitySetID,
		ModelHash:              hello.ModelHash,
		ModelHashAlgorithm:     hello.ModelHashAlgorithm,
		WeightsManifestSHA256:  hello.WeightsManifestSHA256,
		WeightsHashAlgorithm:   hello.WeightsHashAlgorithm,
		ExpectedModelHash:      expectedModelHash,
		HashStatus:             hashStatus,
		ArtifactIdentity:       artifactIdentity,
		CatalogAdmissionMode:   catalogAdmissionMode,
		CatalogReleaseID:       hello.CatalogReleaseID,
		CatalogPolicyVersion:   hello.CatalogPolicyVersion,
		CandidateCatalogSHA256: hello.CandidateCatalogSHA256,
		CatalogSignerKeyID:     hello.CatalogSignerKeyID,
		CandidateRowIdentity:   hello.CandidateRowIdentity,
		MaxAdmittedModelKey:    maxAdmittedModelKey,
		MaxAdmittedModelID:     maxAdmittedModelID,
		MaxAdmittedMinRAMGB:    maxAdmittedMinRAMGB,
		// FIX B (issue #582): admitted hardware-trust tuple for the sweep.
		AdmittedHardwareIdentityHash: admittedTuple.HardwareIdentityHash,
		AdmittedChipNormalized:       admittedTuple.ChipNormalized,
		AdmittedUnifiedMemoryGB:      admittedTuple.UnifiedMemoryGB,
	}
	entry.WarmModels = s.warmModelsForPool(hello.WarmModels, func(modelID string) string {
		member := hello
		member.ModelID = modelID
		return s.expectedAdmissionModelHashWithCatalog(member, catalogAdmissionMode, admissionCurrent, admissionCompatible)
	})
	if s.proofOfWeightsConfig().RequireAutotuneHelloGate {
		entry.AdmissionCeilingExcluded = s.admissionCeilingRouteVerdict(*entry).excluded
		entry.AdmissionSandboxed = admissionSandboxed
	}
	return entry, true
}

func (s *Server) expectedAdmissionModelHash(hello Hello, admissionMode string) string {
	current, compatible := s.autotuneCatalogSnapshot()
	return s.expectedAdmissionModelHashWithCatalog(hello, admissionMode, current, compatible)
}

// expectedAdmissionModelHashWithCatalog is the snapshot-free core so a single
// admission can thread ONE (current, compatible) generation through
// catalogAdmission, this hash lookup, and the hello gate — a SIGHUP swap between
// those reads must not mix an old current with a new compatible within one hello
// (#1268 MED-2).
func (s *Server) expectedAdmissionModelHashWithCatalog(hello Hello, admissionMode string, current *autotune.Catalog, compatible map[string]*autotune.Catalog) string {
	catalog := resolveAdmissionCatalog(hello, admissionMode, current, compatible)
	if catalog == nil || !catalogEnvelopeAdmissionMode(admissionMode) {
		return ""
	}
	_, row, ok := catalog.HighestClaimedTier(hello.ModelID)
	if !ok {
		return ""
	}
	return strings.TrimSpace(row.ModelSHA256)
}

func resolveAdmissionCatalog(hello Hello, admissionMode string, current *autotune.Catalog, compatible map[string]*autotune.Catalog) *autotune.Catalog {
	if admissionMode == "previous" || admissionMode == catalogAdmissionRowContinuity {
		catalog := compatibleCatalogBySHA(compatible, hello.CandidateCatalogSHA256)
		if catalog == nil {
			catalog = compatible[hello.CatalogReleaseID]
		}
		return catalog
	}
	if admissionMode == "current" {
		return current
	}
	return nil
}

func (s *Server) expectedProviderModelHash(providerID, assignedID, modelID string) string {
	provider, ok := s.pool.Resolve(providerID, assignedID)
	if !ok {
		return ""
	}
	catalog, _, _, resolvedOK := s.resolveProviderCatalog(provider)
	if !resolvedOK || catalog == nil {
		return ""
	}
	_, row, ok := catalog.HighestClaimedTier(modelID)
	if !ok {
		return ""
	}
	return strings.TrimSpace(row.ModelSHA256)
}

type autotuneAdmissionObservation struct {
	MaxAdmittedModelKey string
	MaxAdmittedModelID  string
	MaxAdmittedMinRAMGB int
	AdmittedTuple       onboarding.AdmittedTuple
	Sandboxed           bool
}

// checkAutotuneHelloGate is the hardware-trust AUTHORIZATION POINT when the
// strict gate is enabled (issue #582 FIX A). LatestVerified joins live
// hardware_verification_trust and admits only a provider whose verified hardware
// tuple is still backed by an active trust root. When the strict gate is off,
// the same evidence read runs observe-only so heartbeat model changes can be
// compared against the admitted RAM ceiling without affecting routing.
func (s *Server) checkAutotuneHelloGate(conn net.Conn, hello Hello) (autotuneAdmissionObservation, bool) {
	return s.checkAutotuneHelloGateWithCatalog(conn, hello, s.currentAutotuneCatalog())
}

// checkAutotuneHelloGateWithCatalog is the snapshot-free core so the caller can
// pass the same active catalog it used for catalogAdmission / expected-hash,
// keeping one admission on a single catalog generation across a SIGHUP swap
// (#1268 MED-2).
func (s *Server) checkAutotuneHelloGateWithCatalog(conn net.Conn, hello Hello, catalog *autotune.Catalog) (autotuneAdmissionObservation, bool) {
	powCfg := s.proofOfWeightsConfig()
	requireGate := powCfg.RequireAutotuneHelloGate
	if catalog == nil || s.autotuneEvidence == nil {
		if requireGate {
			s.log.Error().Str("provider_id", hello.ProviderID).Msg("autotune hello gate enabled but dependencies are not wired")
			s.close(conn, CloseInvalidHello, "autotune_gate_unavailable")
			return autotuneAdmissionObservation{}, false
		}
		return autotuneAdmissionObservation{}, true
	}
	// SPEC-032 FR-HG8 (#1569): a SPEC-046 BYOM loopback runtime source advertises a
	// bring-your-own-model candidate that is, by design, not in the signed catalog.
	// The catalog proof-of-weights gate governs catalog/earning admission, so it MUST
	// NOT hard-close such a hello as autotune_model_uncatalogued. Admit it as a
	// route-excluded, non-earning `admission_sandboxed` session (FR-HG8 semantics),
	// leaving network eligibility to SPEC-047. The sandbox flag keeps it non-routable
	// and a null catalog_model_key keeps it non-settlement-capable (SPEC-047-R003/R005),
	// so no earning/buyer-serving path is opened. mlx_cache (catalog MLX) and any
	// absent/other runtime source stay fully gated below. This runs AFTER the
	// dependency-wired check so an unwired gate still fails closed for everyone
	// (autotune_gate_unavailable), not silently sandbox-admits.
	if requireGate && isBYOMLoopbackRuntimeSource(hello.RuntimeSource) {
		s.log.Info().
			Str("provider_id", hello.ProviderID).
			Str("event", "autotune_byom_loopback_sandboxed").
			Str("model_id", hello.ModelID).
			Str("runtime_source", hello.RuntimeSource).
			Msg("autotune hello gate exempted a BYOM loopback runtime as a non-earning sandbox (SPEC-032 FR-HG8)")
		return autotuneAdmissionObservation{Sandboxed: true}, true
	}
	// SPEC-032-R004 pool-entry exemption (#1816): a native session whose
	// uncatalogued model is the exact snapshot-manifest pair of a current
	// SPEC-042-R015 entry listing mlx_cache, in a pool the provider is a member
	// of, is admitted `admission_sandboxed` so it can serve that pool's routes
	// only (the buyer pool predicate is the sole path that selects it). Every
	// other uncatalogued native hello stays closed below.
	if requireGate && modelAdmissionRuntimeClass(hello.RuntimeSource) == modelAdmissionRuntimeSourceMLXCache {
		if _, _, catalogued := catalog.HighestClaimedTier(hello.ModelID); !catalogued {
			if poolID, ok := s.poolEntryForSession(hello.ProviderID, hello.RuntimeSource, hello.ModelHashAlgorithm, hello.ModelHash); ok {
				s.log.Info().
					Str("provider_id", hello.ProviderID).
					Str("event", "autotune_pool_entry_native_sandboxed").
					Str("model_id", hello.ModelID).
					Str("pool_id", poolID).
					Msg("autotune hello gate admitted a native pool-entry session as pool-only sandbox (SPEC-032-R004)")
				return autotuneAdmissionObservation{Sandboxed: true}, true
			}
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), autotuneEvidenceLookupTimeout)
	defer cancel()
	evidence, ok, err := s.autotuneEvidence.LatestVerified(ctx, hello.ProviderID)
	if err != nil {
		event := s.log.Warn().Err(err).Str("provider_id", hello.ProviderID)
		if requireGate {
			event.Msg("autotune hello gate evidence lookup failed")
			s.close(conn, CloseInvalidHello, "autotune_gate_unavailable")
			return autotuneAdmissionObservation{}, false
		}
		event.Msg("autotune evidence observation lookup failed")
		return autotuneAdmissionObservation{}, true
	}
	if !ok {
		// SPEC-032 redundancy decision (runbook item 1c): rejecting a would-be
		// second provider for lack of verified hardware evidence is correct — the
		// gate is NOT weakened here. Surface the redundancy cost so an operator sees
		// a rejection that leaves the model non-redundant (the 2026-07-10 air5
		// gated-out condition). NOTE: this is *partial rejection telemetry*, NOT the
		// full SPEC-032 FR-HG5 below-two operator alert (which additionally requires
		// a catalogued-demand-filtered structural count across ALL gate actions +
		// episode dedup/cooldown — still a Gap). Count buyer-serving providers.
		if requireGate {
			serving := s.pool.BuyerServingCountForModel(hello.ModelID)
			event := s.log.Info().
				Str("provider_id", hello.ProviderID).
				Str("event", "autotune_evidence_required").
				Str("model_id", hello.ModelID).
				Int("buyer_serving_for_model", serving)
			if serving < 2 {
				event = event.Bool("pool_redundancy_low", true)
			}
			event.Msg("autotune hello gate sandboxed connect without verified hardware evidence")
			return autotuneAdmissionObservation{Sandboxed: true}, true
		}
		return autotuneAdmissionObservation{}, true
	}
	decision := autotune.EvaluateHelloGateForHello(catalog, evidence, hello.ModelID)
	if !decision.Allowed {
		if !requireGate {
			return autotuneAdmissionObservation{
				MaxAdmittedModelKey: decision.MaxAdmittedModelKey,
				MaxAdmittedModelID:  decision.MaxAdmittedModelID,
				MaxAdmittedMinRAMGB: decision.MaxAdmittedMinRAMGB,
				AdmittedTuple: onboarding.AdmittedTuple{
					ProviderID:           hello.ProviderID,
					HardwareIdentityHash: evidence.HardwareIdentityHash,
					ChipNormalized:       evidence.ChipNormalized,
					UnifiedMemoryGB:      evidence.UnifiedMemoryGB,
				},
			}, true
		}
		s.log.Info().
			Str("provider_id", hello.ProviderID).
			Str("event", decision.Reason).
			Str("model_id", hello.ModelID).
			Str("claimed_model_key", decision.ClaimedModelKey).
			Str("max_admitted_model_class", decision.MaxAdmittedModelKey).
			Str("max_admitted_model_id", decision.MaxAdmittedModelID).
			Int("claimed_min_ram_gb", decision.ClaimedMinRAMGB).
			Int("max_admitted_min_ram_gb", decision.MaxAdmittedMinRAMGB).
			Msg("autotune hello gate rejected provider model claim")
		s.close(conn, CloseInvalidHello, decision.Reason)
		return autotuneAdmissionObservation{}, false
	}
	// FIX B (issue #582): bind the admitted session to the exact trust tuple that
	// authorized it, for the tuple-aware revalidation sweep.
	tuple := onboarding.AdmittedTuple{
		ProviderID:           hello.ProviderID,
		HardwareIdentityHash: evidence.HardwareIdentityHash,
		ChipNormalized:       evidence.ChipNormalized,
		UnifiedMemoryGB:      evidence.UnifiedMemoryGB,
	}
	return autotuneAdmissionObservation{
		MaxAdmittedModelKey: decision.MaxAdmittedModelKey,
		MaxAdmittedModelID:  decision.MaxAdmittedModelID,
		MaxAdmittedMinRAMGB: decision.MaxAdmittedMinRAMGB,
		AdmittedTuple:       tuple,
	}, true
}

// catalogAdmissionWithCatalog is the snapshot-free core so a single admission
// can pin one (current, compatible) generation and reuse it for the expected
// model hash and the hello gate — a SIGHUP swap mid-admission must not classify
// a hello against one generation and hash it against another (#1268 MED-2).
func (s *Server) catalogAdmissionWithCatalog(hello Hello, catalog *autotune.Catalog, compatible map[string]*autotune.Catalog) (string, bool) {
	if catalog == nil {
		return "not_required", true
	}
	metadata := []string{
		hello.CatalogReleaseID,
		hello.CatalogPolicyVersion,
		hello.CatalogSignerKeyID,
		hello.CandidateCatalogSHA256,
		hello.CandidateRowIdentity,
	}
	present := 0
	for _, value := range metadata {
		if strings.TrimSpace(value) != "" {
			present++
		}
	}
	// SPEC-032-R004 / SPEC-042-R015 (#1816): a session whose exact pair and
	// runtime class are a current pool entry of a pool it is a member of is
	// admitted in the pool_entry mode, whatever catalog row its model id
	// lacks; it can serve only that pool's routes.
	poolEntry := false
	if _, ok := s.poolEntryForSession(hello.ProviderID, hello.RuntimeSource, hello.ModelHashAlgorithm, hello.ModelHash); ok {
		if _, _, catalogued := catalog.HighestClaimedTier(hello.ModelID); !catalogued {
			poolEntry = true
		}
	}
	// Bridge window: pre-catalog-handshake binaries are admitted through the
	// existing signed-catalog model/evidence gates. Once a client sends any
	// catalog metadata it must send and match the complete release envelope.
	if present == 0 {
		if poolEntry {
			return catalogAdmissionPoolEntry, true
		}
		if s.autotuneCatalogBridgeActive() {
			return "legacy_bridge", true
		}
		return "legacy", true
	}
	if present != len(metadata) {
		return "", false
	}
	providerCatalog := catalog
	admissionMode := "current"
	if !strings.EqualFold(hello.CandidateCatalogSHA256, catalog.SHA256) {
		admissionMode = "previous"
		providerCatalog = compatibleCatalogBySHA(compatible, hello.CandidateCatalogSHA256)
		if providerCatalog == nil {
			providerCatalog = compatible[hello.CatalogReleaseID]
		}
		if providerCatalog != nil && providerCatalog.RowContinuityOnly {
			admissionMode = catalogAdmissionRowContinuity
		}
	}
	if providerCatalog == nil ||
		hello.CatalogReleaseID != providerCatalog.Version ||
		hello.CatalogPolicyVersion != providerCatalog.PolicyVersion ||
		hello.CatalogSignerKeyID != providerCatalog.SignerKeyID ||
		!strings.EqualFold(hello.CandidateCatalogSHA256, providerCatalog.SHA256) {
		return "", false
	}
	if admissionMode != "current" && providerCatalog.Version == catalog.Version && providerCatalog.SignerKeyID != catalog.SignerKeyID {
		return "", false
	}
	key, _, ok := providerCatalog.HighestClaimedTier(hello.ModelID)
	if !ok {
		if poolEntry {
			return catalogAdmissionPoolEntry, true
		}
		return "", false
	}
	providerRowIdentity, ok := providerCatalog.RowIdentity(key)
	if !ok || !strings.EqualFold(hello.CandidateRowIdentity, providerRowIdentity) {
		return "", false
	}
	// A recognized previous release — from the previous-target window or the
	// row-continuity evidence list (SPEC-023-R010) — is compatible only while
	// the selected model row identity and policy-bearing structured fields are
	// semantically equivalent to the active release. This permits unrelated
	// catalog updates without admitting stale model artifacts, gates,
	// speculative decoding, or workload policy.
	activeKey, _, ok := catalog.HighestClaimedTier(hello.ModelID)
	if !ok {
		return "", false
	}
	activeRowIdentity, ok := catalog.RowIdentity(activeKey)
	if !ok || !strings.EqualFold(providerRowIdentity, activeRowIdentity) {
		return "", false
	}
	if admissionMode != "current" && !providerCatalog.PolicyEquivalent(key, catalog, activeKey) {
		return "", false
	}
	return admissionMode, true
}

// closeCatalogDivergedSessions keeps SPEC-023-R010 a release-generation
// invariant rather than a hello-time check: after a publication, a session
// whose advertised document is no longer the active one stays connected only
// while its selected row identity and PolicyEquivalent policy still equal the
// new active row. A diverged session is closed catalog_incompatible so it
// re-hellos (and a current CLI refreshes its envelope). A session whose
// document no longer resolves keeps the existing catalog-unavailable handling.
func (s *Server) closeCatalogDivergedSessions() int {
	if s.pool == nil {
		return 0
	}
	current, compatible := s.autotuneCatalogSnapshot()
	if current == nil {
		return 0
	}
	closed := 0
	for _, provider := range s.pool.Snapshot() {
		if s.fenceCatalogDivergedSession(provider, current, compatible) {
			closed++
		}
	}
	return closed
}

func (s *Server) releaseAckedSessionIfCompatibilityAllowed(session *providerSession, entry *pool.Provider) bool {
	s.compatibilitySetMu.RLock()
	code := compatibilitySetProviderRejectionLocked(s.compatibilitySet, entry.CompatibilitySetID, entry.BinaryVersion, entry.CatalogAdmissionMode)
	if code == "" {
		s.releaseAckedSession(entry.ProviderID, entry.AssignedID)
		s.compatibilitySetMu.RUnlock()
		return true
	}
	policy := cloneCompatibilitySetPolicy(s.compatibilitySet)
	if compatibilitySetExactRevocation(policy, entry.CompatibilitySetID, code) {
		s.pool.MarkCompatibilityUpdateOnly(entry.ProviderID, entry.AssignedID)
		s.releaseAckedSession(entry.ProviderID, entry.AssignedID)
		s.compatibilitySetMu.RUnlock()
		s.log.Info().
			Str("provider_id", entry.ProviderID).
			Str("assigned_id", entry.AssignedID).
			Str("compatibility_set_id", entry.CompatibilitySetID).
			Str("compatibility_rejection", code).
			Msg("provider session marked update-only after credential delivery by reloaded compatibility policy")
		return true
	}
	s.pool.FenceCompatibilityPolicy(entry.ProviderID, entry.AssignedID)
	s.compatibilitySetMu.RUnlock()
	s.log.Info().
		Str("provider_id", entry.ProviderID).
		Str("assigned_id", entry.AssignedID).
		Str("compatibility_set_id", entry.CompatibilitySetID).
		Str("compatibility_rejection", code).
		Msg("provider session closed after credential delivery by reloaded compatibility policy")
	s.closeSessionAndWait(session, CloseInvalidHello, compatibilitySetCloseReason(policy, code))
	return false
}

func (s *Server) compatibilitySetPolicyReloadErrorLocked(policy config.CompatibilitySetConfig) error {
	if s.pool == nil {
		return nil
	}
	for _, provider := range s.pool.Snapshot() {
		if !s.isProviderTransportConnected(provider) {
			continue
		}
		code := compatibilitySetProviderRejectionLocked(policy, provider.CompatibilitySetID, provider.BinaryVersion, provider.CatalogAdmissionMode)
		if code == "" || compatibilitySetExactRevocation(policy, provider.CompatibilitySetID, code) {
			continue
		}
		return fmt.Errorf("compatibility policy reload would reject connected provider %s/%s set %q binary %q: %s", provider.ProviderID, provider.AssignedID, provider.CompatibilitySetID, provider.BinaryVersion, code)
	}
	return nil
}

func compatibilitySetExactRevocation(policy config.CompatibilitySetConfig, id, code string) bool {
	if code != "provider_release_revoked" {
		return false
	}
	for _, revoked := range policy.RevokedIDs {
		if id == revoked {
			return true
		}
	}
	return false
}

func (s *Server) closeCompatibilitySetRejectedSessionsLocked(policy config.CompatibilitySetConfig) (int, int, []compatibilitySetPendingClose) {
	if s.pool == nil {
		return 0, 0, nil
	}
	closed := 0
	updateOnly := 0
	pendingCloses := []compatibilitySetPendingClose{}
	for _, provider := range s.pool.Snapshot() {
		code := compatibilitySetProviderRejectionLocked(policy, provider.CompatibilitySetID, provider.BinaryVersion, provider.CatalogAdmissionMode)
		if code == "" {
			continue
		}
		if compatibilitySetExactRevocation(policy, provider.CompatibilitySetID, code) {
			if s.pool.MarkCompatibilityUpdateOnly(provider.ProviderID, provider.AssignedID) {
				updateOnly++
			}
			s.log.Info().
				Str("provider_id", provider.ProviderID).
				Str("assigned_id", provider.AssignedID).
				Str("compatibility_set_id", provider.CompatibilitySetID).
				Str("binary_version", provider.BinaryVersion).
				Str("compatibility_rejection", code).
				Msg("provider compatibility policy reloaded; session stays connected update-only")
			continue
		}
		wasHandshakeAckPending := provider.HandshakeAckPending
		s.pool.FenceCompatibilityPolicy(provider.ProviderID, provider.AssignedID)
		event := s.log.Warn().
			Str("provider_id", provider.ProviderID).
			Str("assigned_id", provider.AssignedID).
			Str("compatibility_set_id", provider.CompatibilitySetID).
			Str("binary_version", provider.BinaryVersion).
			Str("compatibility_rejection", code)
		if wasHandshakeAckPending {
			event.Msg("provider compatibility policy reloaded; session held unavailable until handshake ack")
			continue
		}
		event.Msg("provider compatibility policy reloaded; closing session")
		if session, found := s.storedSessionFor(provider.ProviderID, provider.AssignedID); found {
			pendingCloses = append(pendingCloses, compatibilitySetPendingClose{session: session, reason: compatibilitySetCloseReason(policy, code)})
		}
		closed++
	}
	return closed, updateOnly, pendingCloses
}

// fenceCatalogDivergedSession makes one diverged session unroutable at once,
// then closes it catalog_incompatible; closeSession's delayed teardown must
// not leave a routable window. It reports whether the session was fenced.
func (s *Server) fenceCatalogDivergedSession(provider pool.Provider, current *autotune.Catalog, compatible map[string]*autotune.Catalog) bool {
	if current == nil || !catalogEnvelopeAdmissionMode(provider.CatalogAdmissionMode) {
		return false
	}
	resolved, _, isCurrent, ok := resolveProviderCatalogIn(provider, current, compatible)
	if !ok || resolved == nil {
		// Row continuity was authorized only by its A-side evidence; once that
		// document no longer resolves it is unverifiable and fails closed
		// (R010 item 4). Other modes keep the catalog-unavailable handling so
		// a window rotation does not mass-close the fleet.
		if provider.CatalogAdmissionMode != catalogAdmissionRowContinuity {
			return false
		}
	} else if isCurrent || catalogRowStillEquivalent(provider, resolved, current) {
		return false
	}
	s.pool.MarkState(provider.ProviderID, provider.AssignedID, pool.StateUnavailable)
	s.log.Warn().
		Str("provider_id", provider.ProviderID).
		Str("assigned_id", provider.AssignedID).
		Str("catalog_admission_mode", provider.CatalogAdmissionMode).
		Str("catalog_release_id", provider.CatalogReleaseID).
		Str("current_catalog_release_id", current.Version).
		Msg("provider catalog row diverged from the published release; closing session")
	if session, found := s.storedSessionFor(provider.ProviderID, provider.AssignedID); found {
		s.closeSession(session, CloseInvalidHello, "catalog_incompatible")
	}
	return true
}

// catalogRowStillEquivalent is the hello-time row-continuity rule applied to a
// live session: its advertised row identity is the resolved document's row,
// which equals the active row with PolicyEquivalent structured policy.
func catalogRowStillEquivalent(provider pool.Provider, resolved, current *autotune.Catalog) bool {
	key, _, ok := resolved.HighestClaimedTier(provider.ModelID)
	if !ok {
		return false
	}
	rowIdentity, ok := resolved.RowIdentity(key)
	if !ok || (provider.CandidateRowIdentity != "" && !strings.EqualFold(provider.CandidateRowIdentity, rowIdentity)) {
		return false
	}
	activeKey, _, ok := current.HighestClaimedTier(provider.ModelID)
	if !ok {
		return false
	}
	activeRowIdentity, ok := current.RowIdentity(activeKey)
	if !ok || !strings.EqualFold(rowIdentity, activeRowIdentity) {
		return false
	}
	return resolved.PolicyEquivalent(key, current, activeKey)
}

// catalogAdmissionRowContinuity is the admission mode of a provider whose
// hello names an older signed document authenticated only through the
// `.row-continuity-target` evidence list (SPEC-023-R010, AC-CAT-22). The hello
// ack still advertises the active catalog so the provider can refresh.
const catalogAdmissionRowContinuity = "row_continuity"

// catalogEnvelopeAdmissionMode reports whether a session presented a catalog
// envelope the coordinator validated against a loaded signed document, so its
// catalog-bound checks (model hash, ceiling, route) resolve that document.
func catalogEnvelopeAdmissionMode(mode string) bool {
	return mode == "current" || mode == "previous" || mode == catalogAdmissionRowContinuity
}

func (s *Server) populateCatalogHelloAck(ack *HelloAck) {
	catalog := s.currentAutotuneCatalog()
	if ack == nil || catalog == nil {
		return
	}
	ack.CatalogCompatible = true
	ack.CatalogReleaseID = catalog.Version
	ack.CatalogPolicyVersion = catalog.PolicyVersion
	ack.CandidateCatalogSHA256 = catalog.SHA256
	ack.CatalogSignerKeyID = catalog.SignerKeyID
}

func (s *Server) populateCatalogAuthResponse(response *AuthResponse) {
	catalog := s.currentAutotuneCatalog()
	if response == nil || catalog == nil {
		return
	}
	response.CatalogCompatible = true
	response.CatalogReleaseID = catalog.Version
	response.CatalogPolicyVersion = catalog.PolicyVersion
	response.CandidateCatalogSHA256 = catalog.SHA256
	response.CatalogSignerKeyID = catalog.SignerKeyID
}

func (s *Server) requireCompatibleSet(conn net.Conn, providedID, binaryVersion string, authV2 bool) bool {
	policy := s.compatibilitySetPolicy()
	code := compatibilitySetRejectionLocked(policy, providedID, binaryVersion)
	if code == "" {
		return true
	}
	message := compatibilitySetRejectionMessage(policy, code)
	reject := func(code string) bool {
		if authV2 {
			s.sendAuthRejection(conn, code, message)
		}
		s.close(conn, CloseInvalidHello, code)
		return false
	}
	return reject(code)
}

func compatibilitySetRejectionLocked(policy config.CompatibilitySetConfig, providedID, binaryVersion string) string {
	if !policy.Configured() {
		return ""
	}
	if providedID == "" {
		return "compatibility_set_required"
	}
	if err := config.ValidateCompatibilitySetID(providedID); err != nil {
		return "compatibility_set_invalid"
	}
	// Every well-formed target-repository release passes the hello/auth gate.
	// Revoked releases still receive the recommended target admission but are
	// marked update-only (non-routable) at admission.
	if code := policy.SessionRejectionCode(providedID); code != "" {
		return code
	}
	// Sanity check: the hello's binary_version must be exactly the version
	// its compatibility_set_id encodes.
	if version, ok := config.CompatibilitySetIDVersion(providedID); !ok || binaryVersion != version {
		return "provider_binary_version_mismatch"
	}
	return ""
}

func compatibilitySetProviderRejectionLocked(policy config.CompatibilitySetConfig, providedID, binaryVersion, admissionMode string) string {
	if code := compatibilitySetRejectionLocked(policy, providedID, binaryVersion); code != "" {
		return code
	}
	if policy.IsUpdateOnly(providedID) && admissionMode != "update_bridge" {
		return "provider_release_revoked"
	}
	return ""
}

func compatibilitySetRejectionMessage(policy config.CompatibilitySetConfig, code string) string {
	switch code {
	case "provider_binary_version_mismatch":
		return "provider_binary_version_mismatch: binary_version must equal the compatibility_set_id version"
	case "provider_release_revoked":
		return "provider_release_revoked: reconnect to receive the update to " + policy.TargetID
	default:
		return code + ": install the current release " + policy.TargetID
	}
}

func compatibilitySetCloseReason(_ config.CompatibilitySetConfig, code string) string {
	return code
}

func (s *Server) populateCompatibilityHelloAck(ack *HelloAck, acceptedID string) {
	if ack == nil {
		return
	}
	// Policy and the live recommendation are one snapshot. A SIGHUP stores
	// the new latest_binary_version while it holds compatibilitySetMu, then
	// publishes the policy, so a reader of this lock cannot see one without
	// the other.
	s.compatibilitySetMu.RLock()
	policy := cloneCompatibilitySetPolicy(s.compatibilitySet)
	version := s.gatedRecommendedBinaryVersion(acceptedID)
	s.compatibilitySetMu.RUnlock()
	ack.RecommendedBinaryVersion = version
	if !policy.Configured() {
		ack.CompatibilityPolicy = "unconfigured"
		return
	}
	ack.CompatibilityPolicy = "configured"
	ack.AcceptedCompatibilitySetID = acceptedID
	ack.RecommendedCompatibilitySetID = policy.TargetID
	ack.CompatibilitySetRevoked = policy.IsUpdateOnly(acceptedID)
}

func (s *Server) populateCompatibilityAuthResponse(response *AuthResponse, acceptedID string) {
	if response == nil {
		return
	}
	s.compatibilitySetMu.RLock()
	policy := cloneCompatibilitySetPolicy(s.compatibilitySet)
	version := s.gatedRecommendedBinaryVersion(acceptedID)
	s.compatibilitySetMu.RUnlock()
	response.RecommendedBinaryVersion = version
	if !policy.Configured() {
		response.CompatibilityPolicy = "unconfigured"
		return
	}
	response.CompatibilityPolicy = "configured"
	response.AcceptedCompatibilitySetID = acceptedID
	response.RecommendedCompatibilitySetID = policy.TargetID
	response.CompatibilitySetRevoked = policy.IsUpdateOnly(acceptedID)
}

func compatibilityPolicyMode(policy config.CompatibilitySetConfig) string {
	if !policy.Configured() {
		return "unconfigured"
	}
	return "repository"
}

// gatedRecommendedBinaryVersion is a per-connection capability gate for the
// coordinator's advertised `latest_binary_version` (S-H1). The configured
// value (`coordinator_advertised_version.latest_binary_version`) is delivered
// to a provider as `recommended_binary_version` and drives its autoupdater.
//
// Pre-compatibility-set CLIs (<=1.8.32, verified against v1.8.30) ship a
// default-enabled autoupdater that performs a BINARY-ONLY swap when they see a
// newer recommendation — bypassing the operator-assisted full signed
// compatibility-set installer, the only sanctioned recovery path for that
// cohort (DECISION_CRITERIA entries 155/158/161). Those clients do not send
// `compatibility_set_id` in their hello, so an empty capability => legacy =>
// emit no recommendation (the field is `omitempty`, so the wire key is absent;
// the legacy client treats an absent recommendation as a clean no-op).
//
// Providers that declare a compatibility-set identity (v1.8.33+) own a
// full-set updater that performs signed compatibility-set transactions and
// receive the configured recommendation unchanged. `required_binary_version`
// semantics are intentionally untouched — it is a hard admission floor, not an
// autoupdate target, so it is gated separately (or not at all) by design.
func (s *Server) gatedRecommendedBinaryVersion(compatibilitySetID string) string {
	if strings.TrimSpace(compatibilitySetID) == "" {
		return ""
	}
	return s.liveRecommendedBinaryVersion()
}

func (s *Server) liveRecommendedBinaryVersion() string {
	if v := s.recommendedBinaryVersion.Load(); v != nil {
		if version, ok := v.(string); ok {
			return version
		}
	}
	return s.cfg.CoordinatorAdvertisedVersion.LatestBinaryVersion
}

// SetRecommendedBinaryVersion publishes latest_binary_version after a SIGHUP
// reload has passed every fallible step. A rejected reload never calls it.
func (s *Server) SetRecommendedBinaryVersion(version string) {
	s.recommendedBinaryVersion.Store(version)
}

// StartupOnlyReloadDrift reports a SIGHUP that would change a field the
// running process keeps from boot. required_binary_version, the per-model
// floors, and privacy_class stay on s.cfg. Logging the new file as applied
// would make release tooling treat those bytes as live.
func (s *Server) StartupOnlyReloadDrift(cfg config.Config) error {
	if s == nil {
		return nil
	}
	live := s.cfg.CoordinatorAdvertisedVersion
	next := cfg.CoordinatorAdvertisedVersion
	if live.RequiredBinaryVersion != next.RequiredBinaryVersion {
		return fmt.Errorf("required_binary_version is startup-only")
	}
	if !sameStringMap(live.PerModelRequiredBinaryVersion, next.PerModelRequiredBinaryVersion) {
		return fmt.Errorf("per_model_required_binary_version is startup-only")
	}
	if !privacyClassEqual(s.cfg.PrivacyClass, cfg.PrivacyClass) {
		return fmt.Errorf("privacy_class is startup-only")
	}
	return nil
}

// privacyClassEqual treats a missing list and an empty list as the same
// policy. YAML reload parses an omitted list as empty, while the booted
// value can be nil. A real identity, backend, interval, or path change
// still rejects the reload.
func privacyClassEqual(left, right config.PrivacyClassConfig) bool {
	return left.Enabled == right.Enabled &&
		sameStringMap(left.ProviderSEPublicKeys, right.ProviderSEPublicKeys) &&
		sameSlice(left.ApprovedCodeIdentities, right.ApprovedCodeIdentities) &&
		sameSlice(left.DeniedCodeCDHashes, right.DeniedCodeCDHashes) &&
		left.ReleaseCodeIdentities == right.ReleaseCodeIdentities &&
		left.ApprovedCDHashList == right.ApprovedCDHashList &&
		left.Directory == right.Directory &&
		sameSlice(left.AllowedSEKeyBackends, right.AllowedSEKeyBackends) &&
		left.PostureChallengeIntervalSeconds == right.PostureChallengeIntervalSeconds &&
		left.PostureMaxAgeSeconds == right.PostureMaxAgeSeconds &&
		left.PostureResponseTimeoutSeconds == right.PostureResponseTimeoutSeconds &&
		left.QuarantineSeconds == right.QuarantineSeconds
}

func sameSlice[T any](left, right []T) bool {
	if len(left) != len(right) {
		return false
	}
	for i := range left {
		if !reflect.DeepEqual(left[i], right[i]) {
			return false
		}
	}
	return true
}

func sameStringMap(left, right map[string]string) bool {
	if len(left) != len(right) {
		return false
	}
	for key, value := range left {
		if right[key] != value {
			return false
		}
	}
	return true
}

func (s *Server) reserveProviderAdmission(conn net.Conn, hello Hello, tier pool.Tier) (pool.Tier, bool) {
	tier, closeCode, closeReason := s.admission.ReserveAdmissionAs(hello, tier, s.connectedProvisional())
	if closeCode != 0 {
		s.close(conn, closeCode, closeReason)
		return "", false
	}
	return tier, true
}

func (s *Server) commitProviderAdmission(hello Hello, tier pool.Tier) pool.Tier {
	return s.admission.CommitReservedAdmissionAs(hello, tier)
}

func (s *Server) checkOrRecordAdmission(hello Hello, tier pool.Tier, record bool) (pool.Tier, gobwas.StatusCode, string) {
	if record {
		return s.admission.AdmitAs(hello, tier, s.connectedProvisional())
	}
	return s.admission.CheckAdmitAs(hello, tier, s.connectedProvisional())
}

func (s *Server) checkAdmissionWithoutCapacity(hello Hello, tier pool.Tier) (pool.Tier, gobwas.StatusCode, string) {
	return s.admission.CheckAdmitAsWithoutCapacity(hello, tier)
}

// compareSemver is a thin alias for the coordinator's single version
// comparator. The implementation moved to internal/versionfloor (#768) so the
// per-model floors evaluated in internal/buyer and the global admission floor
// enforced here cannot drift into two different orderings.
func compareSemver(lhs, rhs string) (int, bool) {
	return versionfloor.Compare(lhs, rhs)
}

// modelVersionFloor evaluates the per-model minimum-binary-version floor
// (#768) for a pool provider. Same map, same helper, same verdict as the
// buyer-side routing gates — see versionfloor.Check.
func (s *Server) modelVersionFloor(p pool.Provider) versionfloor.Result {
	return versionfloor.Check(
		s.cfg.CoordinatorAdvertisedVersion.PerModelRequiredBinaryVersion,
		p.ModelID,
		p.BinaryVersion,
	)
}

// belowModelVersionFloor is the warm-pool half of the #768 gate: a provider we
// would refuse to route to must not be warmed or counted as a serving peer.
func (s *Server) belowModelVersionFloor(p pool.Provider, gate string) bool {
	result := s.modelVersionFloor(p)
	if result.Allowed {
		return false
	}
	event := s.log.Info()
	if result.Malformed {
		event = s.log.Warn()
	}
	event.
		Str("event", "model_version_floor_excluded").
		Str("gate", gate).
		Str("provider_id", p.ProviderID).
		Str("assigned_id", p.AssignedID).
		Str("model_id", p.ModelID).
		Str("binary_version", p.BinaryVersion).
		Str("required_binary_version", result.Floor).
		Bool("binary_version_malformed", result.Malformed).
		Msg("provider excluded by per-model binary version floor")
	return true
}

// registerProviderSession installs the WS session in the registry +
// starts heartbeat monitoring. Returns nil with a non-empty refusal when
// registration is refused: bearer-less duplicate eviction defense
// (RegisterRefusalBearerlessDuplicate / BearerDowngrade) or receipt-key rotation
// grace conflicts (RegisterRefusalReceiptRotationGraceActive).
// On refusal the caller MUST close the connection (mapping the refusal to its
// close code, defaulting to CloseInvalidToken / "invalid_token") and not
// advance to ack-write.
//
// Issue #582 FIX A: there is deliberately NO hardware-trust re-check here.
// resolveProvisionalToken has already minted the provider token, PairOT, and
// redeemed any referral by the time this runs, so a trust re-check that refused
// now would strand a durably-committed token that never reaches the provider —
// the exact commit-then-refuse onboarding/recovery deadlock #582 removes. Trust
// is authorized earlier, at the hello gate (checkAutotuneHelloGate →
// LatestVerified), BEFORE any durable mutation; the residual hello-gate→register
// TOCTOU is covered by the bounded revalidation sweep, which evicts (never
// refuses) a session whose trust lapsed after it was committed.
func (s *Server) registerProviderSession(conn net.Conn, entry *pool.Provider) (*providerSession, pool.RegisterRefusal) {
	var (
		session *providerSession
		refusal pool.RegisterRefusal
	)
	// Hold the compatibility-policy read lock across the provider-section,
	// registry publication, and session storage. SIGHUP publication takes the
	// write lock before its sweep, so reload and admission share one lock order:
	// compatibility policy → provider section → registry/session.
	s.compatibilitySetMu.RLock()
	defer s.compatibilitySetMu.RUnlock()
	// A catalog-bound session is published held out of routing and released
	// only after the catalog re-check below, so no buyer route can observe it
	// between registration and that check. The hold is a registry flag, not a
	// State, so a drain or blacklist landing meanwhile is never undone.
	catalogPending := catalogEnvelopeAdmissionMode(entry.CatalogAdmissionMode)
	entry.CatalogRecheckPending = catalogPending
	// SPEC-047-R001/R006: the session replacement, the (a)/(d) evaluation
	// against the candidate the replaced session's binding named, and the
	// new binding are one linearization point under the provider's section
	// (section → registry): no decision observes the new session before it
	// was evaluated.
	s.withProviderSection(entry.ProviderID, func(section *providerSection) {
		prior, hadPrior := s.pool.Resolve(entry.ProviderID, "")
		session, refusal = s.registerProviderSessionLocked(conn, entry)
		if session != nil {
			s.helloSessionBindingLocked(entry.ProviderID, prior, hadPrior, section)
		}
	})
	if session != nil && catalogPending {
		if s.catalogRecheckPendingHook != nil {
			s.catalogRecheckPendingHook()
		}
		// The hello classified its catalog against the snapshot pinned at
		// admission; a publication between that and this registration was
		// swept before the session existed. Re-check against the active
		// release now that it is registered (SPEC-023-R010, evict-not-refuse
		// like the trust revalidation sweep above), then promote.
		if registered, ok := s.pool.Resolve(entry.ProviderID, entry.AssignedID); ok {
			current, compatible := s.autotuneCatalogSnapshot()
			if !s.fenceCatalogDivergedSession(registered, current, compatible) {
				s.pool.ClearCatalogRecheckPending(entry.ProviderID, entry.AssignedID)
			}
		}
	} else if session == nil {
		entry.CatalogRecheckPending = false
	}
	return session, refusal
}

func (s *Server) registerProviderSessionLocked(conn net.Conn, entry *pool.Provider) (*providerSession, pool.RegisterRefusal) {
	s.autotuneCatalogBridgeMu.Lock()
	defer s.autotuneCatalogBridgeMu.Unlock()
	if entry.CatalogAdmissionMode == "legacy_bridge" && !s.autotuneCatalogBridgeActive() {
		entry.CatalogAdmissionMode = "legacy"
	}
	old, ok, refusal := s.pool.RegisterAtDetailed(entry, conn, s.now())
	if !ok {
		// SPEC-003 v0.8.3 FR-C9.4 eviction defense fired: a
		// bearer-less duplicate tried to evict an existing routable
		// session for the same provider_id. Log + signal the caller
		// to close.
		s.log.Info().Str("provider_id", entry.ProviderID).Str("refusal", string(refusal)).Msg("provider session registration refused")
		return nil, refusal
	}
	if old != nil {
		_ = old.Close()
	}
	session := newProviderSession(entry.ProviderID, entry.AssignedID, conn, s.cfg.WS.WriteBufferSize, s.cfg.ProviderWSWriteTimeout())
	session.retiredTTL = retiredRelayRequestTTL(time.Duration(s.cfg.Routing.RequestTimeoutS) * time.Second)
	session.useTier2Session(entry.Tier2Session)
	session.maxTextFrameBytes = providerInboundMessageLimit(entry.WSMaxMessageBytes)
	session.probeWrites = true
	session.onWriteFailure = s.handleProviderWriteFailure
	session.ackPending = entry.HandshakeAckPending
	s.sessions.Store(sessionKey(entry.ProviderID, entry.AssignedID), session)
	_ = s.takeCloseEvent(conn) // successful admission: drop pre-auth close metadata
	s.rememberProviderSnapshot(*entry)
	s.recordConnectionEvent(providerevents.Event{
		ProviderID:    entry.ProviderID,
		SessionID:     entry.AssignedID,
		Kind:          providerevents.KindAuthAccepted,
		Outcome:       providerevents.OutcomeSuccess,
		AuthStage:     providerevents.AuthStagePostAuth,
		MessageFamily: providerevents.MessageFamilyNone,
		BinaryVersion: entry.BinaryVersion,
	})
	go session.runWriter()
	go s.monitorHeartbeat(entry.ProviderID, entry.AssignedID, conn)
	return session, pool.RegisterRefusalNone
}

// releaseAckedSession lifts the handshake-ack hold once the ack is enqueued
// and re-persists the last-known snapshot, which registration wrote while
// the session was still held out of routing.
func (s *Server) releaseAckedSession(providerID, assignedID string) {
	if !s.pool.ClearHandshakeAckPending(providerID, assignedID) {
		return
	}
	if provider, ok := s.pool.Resolve(providerID, assignedID); ok {
		s.rememberProviderSnapshot(provider)
	}
}

func (s *Server) readProviderLoop(conn net.Conn, providerID, assignedID string) {
	// Resolve the session once so reactive PONG / Close-echo writes funnel
	// through session.enqueueRaw — i.e. through the single runWriter goroutine.
	// Without this, gobwas's ControlHandler would emit reply frames directly to
	// conn from THIS read goroutine, racing runWriter mid-text-frame and
	// corrupting WS framing on the wire. The race is invisible to -race because
	// net.TCPConn.Write itself is internally locked; the corruption lives one
	// layer up at the WS framing boundary.
	//
	// Fallback to directControlReply when no session is registered (only
	// reachable from tests that drive readProviderLoop without a sessions-map
	// entry) — keeps the historical behaviour for those callers.
	var controlReply func([]byte) error
	if session, ok := s.storedSessionFor(providerID, assignedID); ok {
		controlReply = session.enqueueRaw
	} else {
		controlReply = s.directControlReply(conn)
	}
	for {
		s.setReadDeadline(conn, s.providerReadTimeout(providerID, assignedID))
		payload, op, err := s.readClientData(conn, controlReply, s.cfg.ProviderWSMaxFrameBytes())
		if err != nil {
			// Do not log the raw net.OpError: it embeds loopback TCP
			// tuples (`127.0.0.1:18444->127.0.0.1:N`) which the physical
			// admission-journey step-12 redaction scan refuses.
			s.log.Warn().
				Str("provider_id", providerID).
				Str("reason", providerWSReadFailReason(err)).
				Msg("provider websocket read failed")
			return
		}
		if op != gobwas.OpText {
			s.log.Warn().Str("provider_id", providerID).Uint8("op", uint8(op)).Msg("ignoring non-text provider frame")
			continue
		}
		s.handleMessage(conn, providerID, assignedID, payload)
	}
}

func providerWSReadFailReason(err error) string {
	if err == nil {
		return "read_failed"
	}
	// A Close frame from the provider is a deliberate peer close, not a read
	// fault; report its status code so a provider-side close (e.g. 1001
	// going-away) is not hidden under read_failed.
	var closed wsutil.ClosedError
	if errors.As(err, &closed) {
		return "peer_close_" + strconv.FormatUint(uint64(closed.Code), 10)
	}
	msg := err.Error()
	switch {
	case errors.Is(err, net.ErrClosed) || strings.Contains(msg, "use of closed network connection"):
		return "connection_closed"
	case errors.Is(err, io.EOF) || strings.Contains(msg, "EOF"):
		return "eof"
	default:
		return "read_failed"
	}
}

func negotiateAEAD(suites []string, cfg config.Tier2Config) (string, bool) {
	supported := strings.TrimSpace(cfg.EncryptedLegAEAD)
	if supported == "" {
		supported = tier2.PillarBAEADA256GCM
	}
	if supported != tier2.PillarBAEADA256GCM {
		return "", false
	}
	for _, suite := range suites {
		if suite == tier2.PillarBAEADA256GCM {
			return tier2.PillarBAEADA256GCM, true
		}
	}
	return "", false
}

func randomBytes(n int) ([]byte, error) {
	b := make([]byte, n)
	if _, err := io.ReadFull(rand.Reader, b); err != nil {
		return nil, err
	}
	return b, nil
}

func (s *Server) sendAuthRejection(conn net.Conn, code, message string) {
	raw, err := json.Marshal(AuthResponse{
		Type:    "auth_response",
		Version: 2,
		Status:  "rejected",
		Error:   &AuthResponseError{Code: code, Message: message},
	})
	if err != nil {
		return
	}
	_ = s.writeServerText(conn, raw)
}

func (s *Server) close(conn net.Conn, code gobwas.StatusCode, reason string) {
	// Log every WS close at warn level so silent failures (like the v1.1.2
	// deploy's invalid_token rejection of M4/M1) are visible in the journal.
	s.log.Warn().Int("close_code", int(code)).Str("reason", reason).Msg("provider websocket closing")
	s.recordCloseEvent(conn, code, reason)
	_ = s.writeServerMessage(conn, gobwas.OpClose, gobwas.NewCloseFrameBody(code, reason))
}

// closeSession is the post-handshake equivalent of close: it enqueues a Close
// frame through the providerSession's writer (so it serializes with any
// in-flight text frame from runWriter instead of racing it on the wire) and
// schedules conn.Close after a short grace period so runWriter can actually
// flush the frame before the TCP conn dies. Callers MUST use this instead of
// close(session.conn, ...) once runWriter is running — i.e. after
// registerProviderSession has returned.
func (s *Server) closeSession(session *providerSession, code gobwas.StatusCode, reason string) {
	s.closeSessionInternal(session, code, reason, false)
}

func (s *Server) closeSessionAndWait(session *providerSession, code gobwas.StatusCode, reason string) {
	s.closeSessionInternal(session, code, reason, true)
}

func (s *Server) closeSessionInternal(session *providerSession, code gobwas.StatusCode, reason string, waitForClose bool) {
	s.log.Warn().Int("close_code", int(code)).Str("reason", reason).Msg("provider websocket closing")
	if session != nil {
		session.closeEventOnce.Do(func() {
			meta := closeEventMeta{
				providerID:       session.providerID,
				sessionID:        session.assignedID,
				authStage:        providerevents.AuthStagePostAuth,
				messageFamily:    providerevents.MessageFamilyNone,
				identityVerified: true,
			}
			if p, ok := s.pool.Resolve(session.providerID, session.assignedID); ok {
				meta.binaryVersion = p.BinaryVersion
			}
			// Drop any stale conn-keyed meta so a later takeCloseEvent cannot
			// emit a second unattributed close event for the same socket.
			_ = s.takeCloseEvent(session.conn)
			s.recordCloseEventFromMeta(meta, code, reason)
		})
	}
	body := gobwas.NewCloseFrameBody(code, reason)
	var buf bytes.Buffer
	if err := gobwas.WriteFrame(&buf, gobwas.NewCloseFrame(body)); err != nil {
		// Writing to bytes.Buffer cannot realistically fail; fall back to a
		// hard conn.Close so the session still tears down.
		_ = session.conn.Close()
		return
	}
	if waitForClose {
		result := make(chan error, 1)
		if err := session.enqueueFrame(providerFrame{raw: true, payload: buf.Bytes(), result: result}); err != nil {
			_ = session.conn.Close()
			return
		}
		select {
		case <-result:
		case <-time.After(100 * time.Millisecond):
		}
		_ = session.conn.Close()
		return
	}
	_ = session.enqueueRaw(buf.Bytes())
	time.AfterFunc(100*time.Millisecond, func() {
		_ = session.conn.Close()
	})
}

func (s *Server) reserveUnauthenticatedConn() bool {
	select {
	case s.unauth <- struct{}{}:
		return true
	default:
		return false
	}
}

func (s *Server) releaseUnauthenticatedConn() {
	select {
	case <-s.unauth:
	default:
	}
}

// reserveUnauthenticatedConnForIP returns true if the per-IP cap for
// unauthenticated handshakes has room for one more. The release closure
// MUST be called exactly once per successful reservation (defer it at the
// caller). Empty ip is not tracked — pass r.RemoteAddr's host portion.
func (s *Server) reserveUnauthenticatedConnForIP(ip string) (bool, func()) {
	if ip == "" {
		return true, func() {}
	}
	cap := s.cfg.ProviderWSMaxUnauthenticatedConnPerIP()
	s.unauthPerIPMu.Lock()
	if s.unauthPerIP[ip] >= cap {
		s.unauthPerIPMu.Unlock()
		return false, func() {}
	}
	s.unauthPerIP[ip]++
	s.unauthPerIPMu.Unlock()
	return true, func() {
		s.unauthPerIPMu.Lock()
		defer s.unauthPerIPMu.Unlock()
		if s.unauthPerIP[ip] <= 1 {
			delete(s.unauthPerIP, ip)
			return
		}
		s.unauthPerIP[ip]--
	}
}

// remoteIPForUnauthSemaphore extracts the per-source IP for unauth tracking.
// Pre-fix (M1-4 v1) used r.RemoteAddr only, but production sits behind nginx
// on loopback so every public client appeared as 127.0.0.1 and the per-IP
// cap collapsed to one shared bucket (codex security audit, 2026-06-11).
// Fix: when r.RemoteAddr is a loopback address, honor X-Real-IP (which the
// on-host nginx site sets — see nginx-coordinator.malibu.tech.conf).
// Direct, non-loopback hits (no proxy in front) use r.RemoteAddr unchanged.
// Returns "" if parsing fails so the caller skips the per-IP gate (the
// global semaphore still applies).
func remoteIPForUnauthSemaphore(remoteAddr string, header http.Header) string {
	if remoteAddr == "" {
		return ""
	}
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		host = remoteAddr
	}
	if isLoopbackHost(host) {
		if realIP := strings.TrimSpace(header.Get("X-Real-IP")); realIP != "" {
			return realIP
		}
	}
	return host
}

// isLoopbackHost reports whether host is an IPv4 or IPv6 loopback address.
// Anything not parseable as an IP is treated as non-loopback so the
// fallback path through r.RemoteAddr stays in play.
func isLoopbackHost(host string) bool {
	ip := net.ParseIP(host)
	if ip == nil {
		return false
	}
	return ip.IsLoopback()
}

// setHandshakeReadDeadline sets the normal handshake read deadline, capped
// by the connection's absolute handshake deadline when it has one.
func (s *Server) setHandshakeReadDeadline(conn net.Conn, connectionAuth providerAuth) {
	deadline := time.Now().Add(s.cfg.ProviderWSHandshakeTimeout())
	if !connectionAuth.handshakeDeadline.IsZero() && connectionAuth.handshakeDeadline.Before(deadline) {
		deadline = connectionAuth.handshakeDeadline
	}
	_ = conn.SetReadDeadline(deadline)
}

func (s *Server) setReadDeadline(conn net.Conn, timeout time.Duration) {
	// Physical socket deadlines MUST use the real wall clock — the OS poller
	// compares SetReadDeadline against time.Now(), not our injectable logical
	// clock. In production s.now() == time.Now().UTC() so this is unchanged, but
	// a test that injects a frozen/offset clock (WithNow) would otherwise hand
	// the poller a deadline in the past, expiring the read immediately and
	// closing the handshake ("read auth_challenge: EOF"). s.now() stays the
	// source of truth for LOGICAL time (token/challenge expiry, epoch age).
	_ = conn.SetReadDeadline(time.Now().Add(timeout))
}

func (s *Server) enableProviderTCPKeepAlive(conn net.Conn) {
	tcp, ok := conn.(*net.TCPConn)
	if !ok {
		return
	}
	if err := tcp.SetKeepAlive(true); err != nil {
		s.log.Warn().Err(err).Msg("provider tcp keepalive enable failed")
	}
	if err := tcp.SetKeepAlivePeriod(30 * time.Second); err != nil {
		s.log.Warn().Err(err).Msg("provider tcp keepalive period failed")
	}
}

func (s *Server) setWriteDeadline(conn net.Conn) {
	// Real wall clock for the physical socket deadline — see setReadDeadline.
	_ = conn.SetWriteDeadline(time.Now().Add(s.cfg.ProviderWSWriteTimeout()))
}

func (s *Server) writeServerText(conn net.Conn, payload []byte) error {
	s.setWriteDeadline(conn)
	return wsutil.WriteServerText(conn, payload)
}

func (s *Server) writeServerMessage(conn net.Conn, op gobwas.OpCode, payload []byte) error {
	s.setWriteDeadline(conn)
	return wsutil.WriteServerMessage(conn, op, payload)
}

// readClientData reads the next data frame from conn, handling any inbound
// control frames inline. Control-frame replies (PONG, Close echo, protocol-
// error Close) are assembled into a single contiguous frame and delivered via
// controlReply.
//
// Two reply paths exist:
//
//   - Pre-handshake (handleConn / handleV2Conn before a providerSession has
//     been registered): callers pass directControlReply, which writes the
//     assembled frame straight to conn after re-arming the write deadline.
//     No runWriter exists yet, so there is no goroutine to race against.
//
//   - Post-handshake (readProviderLoop): callers pass session.enqueueRaw, so
//     the assembled frame is serialized through writeCh and emitted by the
//     single runWriter goroutine. This closes the framing-corruption hazard
//     where gobwas's ControlHandler would otherwise write header+payload in
//     two separate conn.Write calls that could interleave with an in-flight
//     coordinator→provider text frame (inference_request, cancel_request, …).
//
// We capture into a bytes.Buffer rather than writing through ControlHandler's
// destination directly because HandlePing/HandleClose emit the frame as
// TWO underlying Writes (one for the header, one for the body). Buffering
// folds them into a single payload runWriter (or directControlReply) can ship
// with one conn.Write — the unit of atomicity at the WS framing layer.
func (s *Server) readClientData(conn net.Conn, controlReply func([]byte) error, maxMessageBytes int64) ([]byte, gobwas.OpCode, error) {
	controlHandler := func(hdr gobwas.Header, src io.Reader) error {
		var buf bytes.Buffer
		h := wsutil.ControlHandler{
			Src: src,
			Dst: &buf,
			// src is the enclosing wsutil.Reader which already unmasks the
			// frame payload as it Reads. ControlHandler's own cipher reader
			// would XOR a second time and corrupt the bytes — match the
			// invariant wsutil.ControlFrameHandler relies on.
			DisableSrcCiphering: true,
			State:               gobwas.StateServerSide,
		}
		handleErr := h.Handle(hdr)
		// Always attempt delivery if any reply bytes were assembled. HandleClose
		// returns a wsutil.ClosedError after the echo write succeeds, and the
		// internal protocol-error path returns its error after writing a Close
		// frame — in both cases the bytes still belong on the wire.
		if buf.Len() > 0 {
			reply := append([]byte(nil), buf.Bytes()...)
			if err := controlReply(reply); err != nil && handleErr == nil {
				handleErr = err
			}
		}
		return handleErr
	}
	rd := wsutil.Reader{
		Source:          conn,
		State:           gobwas.StateServerSide,
		CheckUTF8:       true,
		SkipHeaderCheck: false,
		MaxFrameSize:    maxMessageBytes,
		MaxMessageSize:  maxMessageBytes,
		OnIntermediate:  controlHandler,
	}
	for {
		hdr, err := rd.NextFrame()
		if err != nil {
			return nil, 0, err
		}
		if hdr.OpCode.IsControl() {
			if err := controlHandler(hdr, &rd); err != nil {
				return nil, 0, err
			}
			continue
		}
		if hdr.OpCode&(gobwas.OpText|gobwas.OpBinary) == 0 {
			if err := rd.Discard(); err != nil {
				return nil, 0, err
			}
			continue
		}
		payload, err := io.ReadAll(&rd)
		return payload, hdr.OpCode, err
	}
}

// directControlReply is the pre-handshake reply path. Writes the fully-assembled
// control frame straight to conn after re-arming the write deadline. Socket
// write deadlines are absolute and are never cleared after a successful write,
// so an idle handshake conn's reactive PONG would otherwise inherit a stale,
// expired deadline and fail instantly with i/o timeout. Used only before a
// providerSession (and its runWriter) exists; once registerProviderSession has
// started runWriter the post-handshake reply path is session.enqueueRaw.
func (s *Server) directControlReply(conn net.Conn) func([]byte) error {
	return func(frame []byte) error {
		s.setWriteDeadline(conn)
		_, err := conn.Write(frame)
		return err
	}
}

func sessionKey(providerID, assignedID string) string {
	return providerID + "/" + assignedID
}

func (s *Server) storedSessionFor(providerID, assignedID string) (*providerSession, bool) {
	v, ok := s.sessions.Load(sessionKey(providerID, assignedID))
	if !ok {
		return nil, false
	}
	session, ok := v.(*providerSession)
	return session, ok
}

func (s *Server) sessionFor(providerID, assignedID string) (*providerSession, bool) {
	if _, ok := s.pool.Resolve(providerID, assignedID); !ok {
		return nil, false
	}
	return s.storedSessionFor(providerID, assignedID)
}

func (s *Server) connectedProvisional() int {
	n := 0
	for _, p := range s.pool.Snapshot() {
		if p.Tier == pool.TierProvisional {
			n++
		}
	}
	return n
}

func (s *Server) handleMessage(conn net.Conn, providerID, assignedID string, payload []byte) {
	var envelope struct {
		Type string `json:"type"`
	}
	if err := json.Unmarshal(payload, &envelope); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("invalid provider message json")
		return
	}
	// Any well-formed inbound frame (heartbeat OR in-flight inference response)
	// proves the provider is alive and following protocol — record activity so
	// the liveness monitor does not close a provider that cannot heartbeat
	// while its single slot is busy streaming a long generation. Unparseable
	// or non-text frames deliberately do NOT count, so a malfunctioning
	// provider emitting garbage is still reaped after the threshold.
	s.pool.Touch(providerID, assignedID, s.now())
	switch envelope.Type {
	case "heartbeat":
		// Privacy keys are accepted before handleHeartbeat updates session
		// state. handleHeartbeat itself stays the frozen SPEC-047 fragment.
		s.acceptHeartbeatPrivacyKeys(providerID, assignedID, payload)
		s.handleHeartbeat(conn, providerID, assignedID, payload)
	case "diagnostic_status":
		s.handleDiagnosticStatus(conn, providerID, assignedID, payload)
	case "idle_prewarm_event":
		s.handleIdlePrewarmEvent(providerID, payload)
	case "state_update":
		s.handleStateUpdate(providerID, assignedID, payload)
	case "preflight_ack":
		s.handlePreflightAck(providerID, assignedID, payload)
	case "aead_rekey_response":
		s.handleAEADRekeyResponse(providerID, assignedID, payload)
	case "aead_rekey_committed":
		s.handleAEADRekeyCommitted(providerID, assignedID, payload)
	case "inference_response_chunk":
		s.handleInferenceChunk(providerID, assignedID, payload)
	case "inference_response_progress":
		s.handleInferenceProgress(providerID, assignedID, payload)
	case "inference_response_validation":
		s.handleInferenceValidation(providerID, assignedID, payload)
	case "inference_response_end":
		s.handleInferenceEnd(providerID, assignedID, payload)
	case "nak":
		s.handleNAK(providerID, assignedID, payload)
	case "drain_status":
		s.handleDrainStatus(conn, providerID, assignedID, payload)
	case "se_liveness_response":
		s.handleSELivenessResponse(providerID, assignedID, payload)
	case "privacy_posture_response":
		s.handlePrivacyPostureResponse(providerID, assignedID, payload)
	case "privacy_code_bound_evidence":
		s.handlePrivacyCodeBoundEvidence(&s.privacyCodeBoundEvidence, providerID, assignedID, payload)
	case "privacy_code_bound_evidence_v2":
		s.handlePrivacyCodeBoundEvidence(&s.privacyCodeBoundEvidenceV2, providerID, assignedID, payload)
	case "privacy_key_rotation_request":
		s.handlePrivacyKeyRotationRequest(providerID, assignedID, payload)
	case "privacy_key_rotation":
		s.handlePrivacyKeyRotation(providerID, assignedID, payload)
	case "conversation_cache_purge_ack":
		s.handleConversationCachePurgeAck(providerID, assignedID, payload)
	case "native_mtp_tuple_offer_v1":
		s.handleNativeMTPTupleOffer(providerID, assignedID, payload)
	case "native_mtp_canary_result_v1":
		s.handleNativeMTPCanaryResult(providerID, assignedID, payload)
	case losslessnessResultType, losslessnessEncryptedResultType:
		s.handleLosslessnessProbeResult(providerID, assignedID, payload)
	case "compute_integrity_probe_v1.result", "compute_integrity_probe_v1.encrypted_result":
		s.handleComputeNativePathProbeResult(providerID, assignedID, payload)
	case computeScoreResultType:
		s.handleComputeScoreResult(providerID, assignedID, payload)
	case shardgroup.TypeRegister:
		s.handleShardGroupRegister(providerID, assignedID, payload)
	case shardgroup.TypeHeartbeat:
		s.handleShardGroupHeartbeat(providerID, assignedID, payload)
	case shardgroup.TypeMemberHello:
		s.handleShardMemberHello(providerID, assignedID, payload)
	case shardgroup.TypeMemberHealth:
		s.handleShardMemberHealth(providerID, assignedID, payload)
	default:
		// SPEC-002 v1.5.1 R-2 / issue #197 R5 security: envelope.Type
		// is provider-controlled and reaches structured logs only on
		// this unknown-message path. Reject control characters before
		// logging to defeat terminal-CSI log injection.
		safeType := envelope.Type
		if containsControlChar(safeType) {
			safeType = "[redacted_control_chars]"
		}
		s.log.Warn().Str("provider_id", providerID).Str("type", safeType).Msg("unknown provider message type")
	}
}

func (s *Server) handleDiagnosticStatus(conn net.Conn, providerID, assignedID string, payload []byte) {
	diag, field, err := ParseDiagnosticStatus(payload)
	if err != nil {
		s.log.Warn().Err(err).Str("field", field).Str("provider_id", providerID).Msg("invalid diagnostic_status")
		return
	}
	if diag.ProviderID != providerID {
		s.log.Warn().Str("provider_id", providerID).Msg("diagnostic_status provider_id mismatch")
		return
	}
	if diag.AssignedID == "" || diag.AssignedID != assignedID {
		s.log.Warn().Str("provider_id", providerID).Msg("diagnostic_status assigned_id mismatch")
		return
	}
	state := pool.State(diag.Status)
	if !validState(state) {
		s.log.Warn().Str("state", diag.Status).Str("provider_id", providerID).Msg("invalid diagnostic_status state")
		return
	}
	live, ok := s.pool.Resolve(providerID, assignedID)
	if !ok {
		s.log.Warn().Str("provider_id", providerID).Str("assigned_id", assignedID).Msg("diagnostic_status inactive session")
		return
	}
	activeConn, err := s.pool.Conn(providerID, assignedID)
	if err != nil || activeConn != conn {
		s.log.Warn().Err(err).Str("provider_id", providerID).Str("assigned_id", assignedID).Msg("diagnostic_status stale session")
		return
	}
	now := s.now().UTC()
	var observedAt *time.Time
	if diag.ObservedAt != "" {
		if parsed, parseErr := time.Parse(time.RFC3339Nano, diag.ObservedAt); parseErr == nil {
			t := parsed.UTC()
			observedAt = &t
		}
	}
	lastFailure, diagnosticAt := diagnosticFailureSummary(diag.LastConnectionFailure)
	if lastFailure != "" && diagnosticAt == nil {
		if observedAt != nil {
			diagnosticAt = observedAt
		} else {
			t := now
			diagnosticAt = &t
		}
	}
	lastKnown := providerevents.LastKnown{
		ProviderID:      providerID,
		AssignedID:      assignedID,
		BinaryVersion:   diag.BinaryVersion,
		ModelID:         diag.ModelID,
		ModelLoaded:     diag.ModelLoaded,
		ModelHash:       diag.ModelHash,
		State:           diag.Status,
		LastSeenAt:      now,
		RoutingEligible: state == pool.StateReady || state == pool.StateBusy,
		Presence:        "connected",
		Diagnostic:      lastFailure,
		DiagnosticAt:    diagnosticAt,
	}
	lastKnown.RoutingEligible = live.RoutingEligible()
	lastKnown.AuthState = string(live.AuthState)
	// Durable classification scalars come from the authoritative live session,
	// not the provider-reported diagnostic payload, so offline triage buckets
	// match admission truth.
	lastKnown.Hostname = live.Hostname
	lastKnown.Tier = string(live.Tier)
	lastKnown.HashStatus = string(live.HashStatus)
	lastKnown.AttestationStatus = string(live.AttestationStatus)
	lastKnown.AttestationTier = live.AttestationTier
	lastKnown.EncryptedLeg = live.EncryptedLeg
	lastKnown.CatalogAdmissionMode = live.CatalogAdmissionMode
	lastKnown.BenchmarkQuarantined = live.BenchmarkQuarantined
	lastKnown.AdmissionCeilingExcluded = live.AdmissionCeilingExcluded
	lastKnown.AdmissionEvidenceStale = live.AdmissionEvidenceStale
	lastKnown.AdmissionSandboxed = live.AdmissionSandboxed
	if lastKnown.BinaryVersion == "" {
		lastKnown.BinaryVersion = live.BinaryVersion
	}
	if !live.ConnectedAt.IsZero() {
		t := live.ConnectedAt.UTC()
		lastKnown.ConnectedAt = &t
	}
	if !live.LastHeartbeatAt.IsZero() {
		t := live.LastHeartbeatAt.UTC()
		lastKnown.LastHeartbeatAt = &t
	}
	if !live.LastActivityAt.IsZero() {
		t := live.LastActivityAt.UTC()
		lastKnown.LastActivityAt = &t
	}
	s.enqueueDiagnosticLastKnown(lastKnown)
}

func diagnosticFailureSummary(raw json.RawMessage) (string, *time.Time) {
	if len(raw) == 0 || string(raw) == "null" {
		return "", nil
	}
	var object struct {
		At         string `json:"at"`
		Diagnostic string `json:"diagnostic"`
	}
	if err := json.Unmarshal(raw, &object); err != nil {
		return "", nil
	}
	var failureAt *time.Time
	if object.At != "" {
		if parsed, err := time.Parse(time.RFC3339Nano, object.At); err == nil {
			t := parsed.UTC()
			failureAt = &t
		}
	}
	return providerevents.RedactDiagnostic(object.Diagnostic, providerevents.DefaultMaxDiagnostic), failureAt
}

func (s *Server) handleSELivenessResponse(providerID, assignedID string, payload []byte) {
	var resp SELivenessResponse
	if err := json.Unmarshal(payload, &resp); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("se_liveness: invalid response json")
		return
	}
	s.deliverSELivenessResponse(providerID, assignedID, resp)
}

func (s *Server) handleIdlePrewarmEvent(providerID string, payload []byte) {
	if s.idlePrewarm == nil {
		return
	}
	ev, field, err := ParseIdlePrewarmEvent(payload)
	if err != nil {
		s.log.Warn().Err(err).Str("field", field).Str("provider_id", providerID).Msg("invalid idle_prewarm_event")
		return
	}
	if !s.allowIdlePrewarmEvent(providerID) {
		s.log.Warn().Str("provider_id", providerID).Str("event", ev.Event).Msg("idle prewarm event rate limited")
		return
	}
	if s.idlePrewarmMetrics != nil {
		s.idlePrewarmMetrics.IncIdlePrewarmEvent(ev.Event, ev.Reason)
	}
	record := idlePrewarmRecord{providerID: providerID, event: ev.Event, reason: ev.Reason}
	select {
	case s.idlePrewarmQueue <- record:
	default:
		s.log.Warn().Str("provider_id", providerID).Str("event", ev.Event).Msg("idle prewarm event queue full; dropped")
	}
}

func (s *Server) runIdlePrewarmRecorder() {
	for record := range s.idlePrewarmQueue {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		err := s.idlePrewarm.RecordIdlePrewarmEvent(ctx, record.providerID, record.event, record.reason)
		cancel()
		if err != nil {
			s.log.Warn().Err(err).Str("provider_id", record.providerID).Str("event", record.event).Msg("idle prewarm event record failed")
		}
	}
}

func (s *Server) allowIdlePrewarmEvent(providerID string) bool {
	now := s.now()
	s.pruneIdlePrewarmLimits(now)
	v, _ := s.idlePrewarmLimits.LoadOrStore(providerID, &idlePrewarmLimiter{
		tokens: idlePrewarmEventBurst,
		last:   now,
	})
	limiter := v.(*idlePrewarmLimiter)
	limiter.mu.Lock()
	defer limiter.mu.Unlock()
	if now.Before(limiter.last) {
		limiter.last = now
	}
	elapsed := int(now.Sub(limiter.last).Seconds())
	if elapsed > 0 {
		limiter.tokens += elapsed * idlePrewarmEventRefillPerSecond
		if limiter.tokens > idlePrewarmEventBurst {
			limiter.tokens = idlePrewarmEventBurst
		}
		limiter.last = limiter.last.Add(time.Duration(elapsed) * time.Second)
	}
	if limiter.tokens <= 0 {
		return false
	}
	limiter.tokens--
	return true
}

func (s *Server) pruneIdlePrewarmLimits(now time.Time) {
	s.idlePrewarmLimits.Range(func(key, value any) bool {
		limiter, ok := value.(*idlePrewarmLimiter)
		if !ok {
			s.idlePrewarmLimits.Delete(key)
			return true
		}
		limiter.mu.Lock()
		expired := now.Sub(limiter.last) > idlePrewarmLimiterTTL
		limiter.mu.Unlock()
		if expired {
			s.idlePrewarmLimits.Delete(key)
		}
		return true
	})
}

func (s *Server) handleDrainStatus(conn net.Conn, providerID, assignedID string, payload []byte) {
	status, field, err := ParseDrainStatus(payload)
	if err != nil {
		s.log.Warn().Err(err).Str("field", field).Str("provider_id", providerID).Msg("invalid drain_status")
		return
	}
	if status.Phase == "starting" {
		s.pool.MarkState(providerID, assignedID, pool.StateDraining)
	}
	s.log.Info().
		Str("provider_id", providerID).
		Str("phase", status.Phase).
		Int("inflight_requests", status.InflightRequests).
		Int("estimated_drain_seconds", status.EstimatedDrainSeconds).
		Msg("provider drain progress")
	if status.Phase == "complete" {
		_ = conn.Close()
	}
}

func (s *Server) Preflight(provider pool.Provider, requestID string, estimatedTokens int, timeout time.Duration) (PreflightAck, bool, error) {
	session, ok := s.sessionFor(provider.ProviderID, provider.AssignedID)
	if !ok {
		return PreflightAck{}, false, ErrRelayClosed
	}
	ch := make(chan PreflightAck, 1)
	s.pending.Store(requestID, pendingPreflight{providerID: provider.ProviderID, assignedID: provider.AssignedID, ch: ch})
	defer s.pending.Delete(requestID)
	msg := map[string]any{
		"type":             "preflight",
		"request_id":       requestID,
		"estimated_tokens": estimatedTokens,
	}
	// SPEC-001-R016: only an entry of a warm-set provider names its model, so
	// a provider without warm_models gets the same preflight as before.
	if provider.ServedModelID != "" {
		msg["served_model_id"] = provider.ServedModelID
	}
	payload, err := json.Marshal(msg)
	if err != nil {
		return PreflightAck{}, false, err
	}
	if err := session.sendProbe(payload, providerDispatchWriteProbeTimeout); err != nil {
		if errors.Is(err, ErrRelayClosed) {
			s.handleProviderWriteFailure(session, err)
		}
		return PreflightAck{}, false, err
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case ack := <-ch:
		return ack, true, nil
	case <-timer.C:
		return PreflightAck{}, false, nil
	}
}

// startWarmupGate records a per-session marker and launches the observe-only
// probe. Since SPEC-002 v1.6.0 the marker (`warmups` / warmupGatePending) is NOT
// a routing gate — the provider is already `ready`. It survives only to (a)
// de-duplicate concurrent probes for the same session and (b) avoid overlapping
// an OPoI canary probe with the admission probe (canaryProbeEligible). The
// marker clears when the probe finishes (bounded by DegradedMaxRetries ×
// backoff), so any canary suppression is a short, bounded window on an
// already-routable provider, not an eligibility hold.
func (s *Server) startWarmupGate(provider pool.Provider) {
	s.warmups.Store(provider.ProviderID, provider.AssignedID)
	go s.runWarmupGate(provider)
}

// runWarmupGate runs the FR-P8a warm-up capability probe as a fail-open,
// observe-only background observation (SPEC-002 v1.6.0, issue #1354). The
// provider is already admitted `ready` and buyer-routable; this probe records a
// fitness verdict for telemetry/connection-event history but MUST NOT change
// routing state. It never marks the provider `ready` (it already is) and never
// marks it `degraded`/`unavailable`. A provider that genuinely cannot serve is
// removed by the in-flight circuit breaker (FR-P11a) on real buyer traffic.
func (s *Server) runWarmupGate(provider pool.Provider) {
	defer s.clearWarmupGate(provider.ProviderID, provider.AssignedID)
	attempts := s.cfg.Pool.DegradedMaxRetries
	if attempts <= 0 {
		attempts = config.Default().Pool.DegradedMaxRetries
	}
	delay := s.degradedBackoff()
	for attempt := 1; attempt <= attempts; attempt++ {
		if attempt > 1 {
			time.Sleep(delay)
			delay *= 2
		}
		if !s.warmupGateCurrent(provider.ProviderID, provider.AssignedID) {
			return
		}
		if s.runWarmupGateAttempt(provider, attempt) {
			// Observe-only: no state transition — the provider is already
			// `ready`. Record the positive fitness verdict for observability.
			s.log.Info().Str("provider_id", provider.ProviderID).Int("attempt", attempt).Msg("warmup probe observed token production (advisory)")
			return
		}
		s.log.Warn().Str("provider_id", provider.ProviderID).Int("attempt", attempt).Str("reason", "warmup_failed").Msg("warmup probe attempt observed no token production (advisory)")
		s.recordConnectionEvent(providerevents.Event{
			ProviderID:    provider.ProviderID,
			SessionID:     provider.AssignedID,
			Kind:          providerevents.KindWarmupFailed,
			Outcome:       providerevents.OutcomeFailure,
			FailureReason: providerevents.ReasonWarmupFailed,
			AuthStage:     providerevents.AuthStageWarmup,
			MessageFamily: providerevents.MessageFamilyNone,
			BinaryVersion: provider.BinaryVersion,
			Diagnostic:    "warmup_attempt_failed",
		})
	}
	// Fail-open: the probe never observed token production, but this is advisory
	// only — the provider stays `ready` and buyer-routable. Record the exhausted
	// verdict for telemetry; do NOT mark the provider unavailable.
	s.log.Warn().Str("provider_id", provider.ProviderID).Str("reason", "warmup_failed").Msg("warmup probe exhausted without observed token production; provider remains routable (advisory only)")
	s.recordConnectionEvent(providerevents.Event{
		ProviderID:    provider.ProviderID,
		SessionID:     provider.AssignedID,
		Kind:          providerevents.KindWarmupFailed,
		Outcome:       providerevents.OutcomeFailure,
		FailureReason: providerevents.ReasonWarmupFailed,
		AuthStage:     providerevents.AuthStageWarmup,
		MessageFamily: providerevents.MessageFamilyNone,
		BinaryVersion: provider.BinaryVersion,
		Diagnostic:    "warmup_gate_exhausted_observe_only",
	})
}

func (s *Server) runWarmupGateAttempt(provider pool.Provider, attempt int) bool {
	// #768 warm-pool candidate gate: we never warm a box we won't route to.
	// Checked here (not in the WS-only branch) so the HTTP-forwarding path is
	// covered by the same verdict.
	if s.belowModelVersionFloor(provider, "warmup_gate") {
		return false
	}
	if provider.AdmissionCeilingExcluded || provider.AdmissionEvidenceStale {
		return false
	}
	body, err := json.Marshal(map[string]any{
		"model": providerProbeModelID(provider),
		"messages": []map[string]string{{
			"role":    "user",
			"content": "Reply with ok.",
		}},
		"max_tokens": s.warmupGateMaxTokens(),
		"stream":     false,
	})
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), s.warmupGateTimeout())
	defer cancel()
	if !provider.IsWSTunneled() {
		return s.runHTTPWarmupGateAttempt(ctx, provider, body)
	}
	return s.runWSWarmupGateAttempt(ctx, provider, attempt, body)
}

func providerProbeModelID(provider pool.Provider) string {
	if modelKey := strings.TrimSpace(provider.MaxAdmittedModelKey); modelKey != "" {
		return modelKey
	}
	return provider.ModelID
}

func modelAdmissionOfferProbeContext(parent context.Context) (context.Context, context.CancelFunc) {
	if parent == nil {
		parent = context.Background()
	}
	return context.WithTimeout(context.WithoutCancel(parent), modelAdmissionSyntheticProbeTimeout+modelAdmissionRuntimeRevocationTimeout)
}

func (s *Server) maybeRunModelAdmissionSyntheticProbeForOffer(ctx context.Context, current ModelAdmissionEvent, replay bool) ModelAdmissionEvent {
	if replay {
		return current
	}
	provider, ok := s.modelAdmissionSyntheticProbeProvider(current.ProviderID)
	if !ok {
		return current
	}
	probed, err := s.runModelAdmissionSyntheticProbe(ctx, current, provider, "network_admitted_unsettled", false)
	if err != nil {
		s.log.Warn().
			Err(err).
			Str("provider_id", current.ProviderID).
			Str("candidate_id", current.CandidateID).
			Msg("model admission synthetic probe did not complete")
		if probed.CoordinatorEventID != "" {
			return probed
		}
		return current
	}
	return probed
}

func (s *Server) modelAdmissionSyntheticProbeProvider(providerID string) (pool.Provider, bool) {
	provider, ok := s.pool.Resolve(providerID, "")
	if !ok || !provider.IsWSTunneled() {
		return pool.Provider{}, false
	}
	if _, ok := s.sessionFor(provider.ProviderID, provider.AssignedID); !ok {
		return pool.Provider{}, false
	}
	return provider, true
}

func (s *Server) runModelAdmissionSyntheticProbe(ctx context.Context, current ModelAdmissionEvent, provider pool.Provider, targetState string, experimentalVisibilityAuthorized bool) (ModelAdmissionEvent, error) {
	if s.modelAdmissions == nil {
		return ModelAdmissionEvent{}, errors.New("model admission store is required")
	}
	if provider.ProviderID != current.ProviderID || !provider.IsWSTunneled() {
		return ModelAdmissionEvent{}, errors.New("model admission synthetic probe requires matching provider wire session")
	}
	// SPEC-047-R008: the probe body carries current.ServedModelRef, but the
	// bound WS session must actually be serving that model. A leftover session
	// (e.g. a warm-swapped Llama) must NOT satisfy a different candidate's
	// (e.g. Gemma) probe — otherwise a passed probe would credit token
	// evidence to the wrong served model. Bind the live session's served ref
	// (and, where both sides carry one, its reported hash) to the candidate.
	if !strings.EqualFold(strings.TrimSpace(provider.ModelID), strings.TrimSpace(current.ServedModelRef)) {
		return ModelAdmissionEvent{}, errors.New("model admission synthetic probe requires the bound session to serve the offered model ref")
	}
	if expected := strings.TrimSpace(current.ExpectedCatalogModelHash); expected != "" {
		if reported := strings.TrimSpace(provider.ModelHash); reported != "" && !strings.EqualFold(reported, expected) {
			return ModelAdmissionEvent{}, errors.New("model admission synthetic probe requires the bound session hash to match the offered candidate")
		}
	}
	switch current.State {
	case modelAdmissionOfferSubmitted:
		decision, ok := modelAdmissionSandboxProbeDecision(current, "synthetic_probe_required", s.now())
		if !ok {
			return ModelAdmissionEvent{}, errors.New("invalid model admission sandbox probe transition")
		}
		stored, err := s.appendModelAdmissionDecisionInSection(ctx, decision)
		if err != nil {
			return ModelAdmissionEvent{}, err
		}
		current = stored
	case "sandbox_probe_only":
	default:
		return ModelAdmissionEvent{}, errors.New("model admission synthetic probe requires sandbox_probe_only state")
	}

	body, err := json.Marshal(map[string]any{
		"model": current.ServedModelRef,
		"messages": []map[string]string{{
			"role":    "user",
			"content": "Reply with ok.",
		}},
		"max_tokens": 4,
		"stream":     false,
	})
	if err != nil {
		return ModelAdmissionEvent{}, err
	}
	probeCtx, cancel := context.WithTimeout(ctx, modelAdmissionSyntheticProbeTimeout)
	defer cancel()
	requestID := "model-admission-probe-" + s.newUUID()
	relay, err := s.DispatchInference(probeCtx, provider, requestID, body, false)
	if err != nil {
		return current, err
	}
	passed := false
	// completionTokens is additional INTEGER token evidence parsed from the
	// non-streaming probe response's `usage.completion_tokens`. warmupChunkHasOutput
	// stays the pass predicate; the token count is recorded alongside it. The
	// probe's completion text/choices/delta are never read here.
	completionTokens := 0
	chunks := relay.Chunks
	for {
		select {
		case chunk, ok := <-chunks:
			if !ok {
				chunks = nil
				continue
			}
			if warmupChunkHasOutput(chunk.Data) {
				passed = true
			}
			if tokens := probeCompletionTokens(chunk.Data); tokens > completionTokens {
				completionTokens = tokens
			}
		case end := <-relay.Done:
			if tokens := warmupCompletionTokens(end.Usage); tokens > completionTokens {
				completionTokens = tokens
			}
			return s.appendModelAdmissionSyntheticProbeResult(ctx, current, relay.RequestID, end.Status == "complete" && passed, targetState, experimentalVisibilityAuthorized, completionTokens)
		case <-relay.Errors:
			return s.appendModelAdmissionSyntheticProbeResult(ctx, current, relay.RequestID, false, targetState, experimentalVisibilityAuthorized, 0)
		case <-probeCtx.Done():
			return s.appendModelAdmissionSyntheticProbeResult(ctx, current, relay.RequestID, false, targetState, experimentalVisibilityAuthorized, 0)
		}
	}
}

func (s *Server) appendModelAdmissionSyntheticProbeResult(ctx context.Context, current ModelAdmissionEvent, providerWireRequestID string, passed bool, targetState string, experimentalVisibilityAuthorized bool, completionTokens int) (ModelAdmissionEvent, error) {
	reasonCode := "synthetic_probe_failed"
	if passed {
		reasonCode = "synthetic_probe_passed"
	}
	decision, ok := modelAdmissionSyntheticProbeDecision(current, modelAdmissionSyntheticProbeResult{
		ProviderWireRequestID:            providerWireRequestID,
		Passed:                           passed,
		TargetState:                      targetState,
		ExperimentalVisibilityAuthorized: experimentalVisibilityAuthorized,
		ReasonCode:                       reasonCode,
		CompletionTokens:                 completionTokens,
		CreatedAt:                        s.now(),
	})
	if !ok {
		return ModelAdmissionEvent{}, errors.New("invalid model admission synthetic probe result")
	}
	return s.appendModelAdmissionDecisionInSection(ctx, decision)
}

func (s *Server) runWSWarmupGateAttempt(ctx context.Context, provider pool.Provider, attempt int, body []byte) bool {
	if s.tier2WarmupExcluded(provider) {
		return false
	}
	requestID := "warmup-gate-" + provider.AssignedID + "-" + itoa(attempt)
	relay, err := s.DispatchInference(ctx, provider, requestID, body, false)
	if err != nil {
		return false
	}
	chunks := relay.Chunks
	observedOutput := false
	for {
		select {
		case chunk, ok := <-chunks:
			if !ok {
				chunks = nil
				continue
			}
			if warmupChunkHasOutput(chunk.Data) {
				observedOutput = true
			}
		case end := <-relay.Done:
			return warmupGatePassed(end, observedOutput)
		case <-relay.Errors:
			return false
		case <-ctx.Done():
			return false
		}
	}
}

func (s *Server) tier2WarmupExcluded(provider pool.Provider) bool {
	cfg := s.tier2Config()
	if tier2.ModelHashActive(cfg) {
		status := provider.HashStatus
		if status == "" {
			status = s.verifyModelIdentity(providerIdentityRequest(provider)).Status
		}
		if tier2.IsHashPredicateFailure(status, cfg.RequireHashVerified) {
			return true
		}
	}
	if cfg.RequireEncryptedLeg && !provider.EncryptedLeg {
		return true
	}
	if cfg.RequireAttestation && provider.AttestationStatus != pool.AttestationStatusAttested {
		return true
	}
	return false
}

func (s *Server) runHTTPWarmupGateAttempt(ctx context.Context, provider pool.Provider, body []byte) bool {
	endpoint := strings.TrimRight(strings.TrimSpace(provider.EndpointURL), "/")
	if endpoint == "" {
		return false
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint+"/v1/chat/completions", bytes.NewReader(body))
	if err != nil {
		return false
	}
	req.Header.Set("Content-Type", "application/json")
	providerhttp.SetCoordinatorOrigin(req.Header)
	resp, err := providerhttp.Client.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return false
	}
	return warmupPayloadHasOutput(raw) && warmupCompletionUsagePassed(raw)
}

func (s *Server) runCanaryLoop() {
	s.runCanarySweep()
	ticker := time.NewTicker(s.canarySweepCadence())
	defer ticker.Stop()
	for range ticker.C {
		s.runCanarySweep()
	}
}

func (s *Server) runCanarySweep() {
	// FR-CAN23: resolve any open multi-provider epochs whose FR-CAN12 window elapsed.
	s.expireCanaryCorrelationWindows()
	now := s.now()
	activeKeys := map[string]struct{}{}
	for _, provider := range shuffledProviders(s.pool.Snapshot()) {
		dueKey := provider.ProviderID
		activeKeys[dueKey] = struct{}{}
		nextDue, scheduled := s.canaryDue.Load(dueKey)
		if !scheduled {
			s.scheduleNextCanaryProbe(dueKey, now)
			continue
		}
		if due, ok := nextDue.(time.Time); ok && now.Before(due) {
			continue
		}
		// Eligibility and epoch capture are one recovery-fenced decision.
		// Once the read lock is released, any operator recovery increments the
		// epoch before this probe can apply its result.
		s.canaryRecoveryMu.RLock()
		if !s.canaryProbeEligible(provider) {
			s.canaryRecoveryMu.RUnlock()
			continue
		}
		key := sessionKey(provider.ProviderID, provider.AssignedID)
		if _, loaded := s.canaries.LoadOrStore(key, struct{}{}); loaded {
			s.canaryRecoveryMu.RUnlock()
			continue
		}
		epoch := s.canaryEpoch(provider.ProviderID).Load()
		s.canaryRecoveryMu.RUnlock()
		go func(provider pool.Provider, key, dueKey string, epoch uint64) {
			defer s.canaries.Delete(key)
			if s.runCanaryProbeAtEpoch(provider, epoch) {
				s.scheduleNextCanaryProbe(dueKey, s.now())
			}
		}(provider, key, dueKey, epoch)
	}
	s.canaryDue.Range(func(key, _ any) bool {
		typedKey, ok := key.(string)
		if !ok {
			s.canaryDue.Delete(key)
			return true
		}
		if _, active := activeKeys[typedKey]; !active {
			s.canaryDue.Delete(key)
		}
		return true
	})
}

func (s *Server) scheduleNextCanaryProbe(key string, from time.Time) {
	s.canaryDue.Store(key, from.Add(jitteredCanaryInterval(s.canaryInterval())))
}

func (s *Server) canaryProbeEligible(provider pool.Provider) bool {
	if s.pool.CanaryRecoveryEligible(provider.ProviderID, provider.AssignedID) {
		if provider.State != pool.StateDegraded {
			return false
		}
	} else if !provider.RoutingEligible() && !provider.AdmissionSandboxed {
		return false
	}
	if provider.SlotsFree <= 0 {
		return false
	}
	if s.warmupGatePending(provider.ProviderID) {
		return false
	}
	if provider.IsWSTunneled() {
		_, ok := s.sessionFor(provider.ProviderID, provider.AssignedID)
		return ok
	}
	return strings.TrimSpace(provider.EndpointURL) != ""
}

type canaryProbeOutcome string

const (
	canaryProbePass canaryProbeOutcome = "pass"
	canaryProbeFail canaryProbeOutcome = "fail"
	canaryProbeSkip canaryProbeOutcome = "skip"
)

func (s *Server) runCanaryProbe(provider pool.Provider) bool {
	return s.runCanaryProbeAtEpoch(provider, s.canaryEpoch(provider.ProviderID).Load())
}

func (s *Server) runCanaryProbeAtEpoch(provider pool.Provider, epoch uint64) bool {
	attempt := s.runCanaryProbeAttempt(provider)
	s.canaryRecoveryMu.RLock()
	defer s.canaryRecoveryMu.RUnlock()
	if s.canaryEpoch(provider.ProviderID).Load() != epoch {
		s.log.Info().
			Str("provider_id", provider.ProviderID).
			Msg("discarding canary result invalidated by operator recovery")
		return false
	}
	outcome := attempt.outcome
	// Issue #764: the canary is the coordinator's only live TTFT/TPS
	// measurement. Recording it on the pool entry is what makes /poolz able to
	// segment latency by binary_version and isolate a slow backend build.
	s.pool.RecordCanaryLatency(provider.ProviderID, provider.AssignedID, attempt.metrics.TTFTMS, attempt.metrics.SustainedTPS)
	if attempt.modelClassBank {
		pass := outcome == canaryProbePass
		s.pool.SetModelClassOPoIPass(provider.ProviderID, provider.AssignedID, &pass)
		if telemetryDrift, _ := s.telemetryDriftEvaluator(); telemetryDrift != nil {
			s.logTelemetryDriftAlerts(telemetryDrift.RecordModelClassCanary(provider, pass))
		}
	}
	if outcome == canaryProbeSkip {
		s.log.Debug().Str("provider_id", provider.ProviderID).Msg("provider canary skipped")
		return false
	}
	// Observe mode (default): a nonce-correct probe that breaches a wall-time
	// latency gate is NOT sanctioned (the non-streaming metric is unreliable),
	// but the breach is logged so operators keep the signal. TPS drift is also
	// tracked via proof_of_weights.telemetry_drift.
	if outcome == canaryProbePass && attempt.modelClassBank && !s.cfg.Pool.CanaryLatencyEnforced() &&
		challengeLatencyBreach(attempt.challenge, attempt.metrics) {
		s.log.Info().
			Str("provider_id", provider.ProviderID).
			Str("canary_latency_reason", string(latencyBreachReason(attempt.challenge, attempt.metrics))).
			Int("canary_ttft_ms", attempt.metrics.TTFTMS).
			Int("max_ttft_ms", attempt.challenge.MaxTTFTMS).
			Float64("canary_sustained_tps", attempt.metrics.SustainedTPS).
			Float64("min_sustained_tps", attempt.challenge.MinSustainedTPS).
			Msg("provider canary latency breach observed (not enforced)")
	}
	// Neutral only when the probe PASSED because of grace. LatencyGraced is set
	// on a latency breach before the correctness check, so a wrong-nonce answer
	// that is also latency-breaching would otherwise be neutralized here and
	// partially waive the correctness gate (R3 SECURITY/ARCHITECT HIGH). A
	// failing (wrong-nonce) probe must fall through and be recorded as a failure.
	if outcome == canaryProbePass && attempt.metrics.LatencyGraced {
		s.log.Info().
			Str("provider_id", provider.ProviderID).
			Int("canary_ttft_ms", attempt.metrics.TTFTMS).
			Int("max_ttft_ms", attempt.challenge.MaxTTFTMS).
			Dur("connected_age", s.now().Sub(provider.ConnectedAt)).
			Msg("provider canary TTFT gate waived during cold-start grace window")
		// A graced (correct-but-TTFT-slow) probe is NEUTRAL for the canary
		// sanction counter: it is not recorded, so it neither counts as a
		// failure nor CLEARS failures accrued on enforced probes (R2 SECURITY
		// HIGH). It also FORCES the next probe to be enforced, so a
		// chronically-slow provider cannot arrange (via reconnect / due-timing
		// churn) to only ever be probed under grace (R3 SECURITY HIGH).
		// Correctness + model-class OPoI liveness (NOT a weight-identity proof;
		// see SPEC-032 FR-PW1) were already recorded above.
		s.enforceNextCanary.Store(provider.ProviderID, struct{}{})
		return true
	}
	class := mapCanaryFailClass(outcome, attempt.metrics.FailReason)
	if s.shouldRouteThroughCorrelation(provider, class) {
		return s.applyCanaryViaCorrelation(provider, attempt, class, epoch)
	}
	// Snapshot members of an open epoch must never sanction outside resolve.
	if s.providerInOpenCorrelation(provider.ProviderID) {
		s.log.Info().
			Str("provider_id", provider.ProviderID).
			Msg("holding canary result for open FR-CAN23 epoch (no immediate apply)")
		return true
	}
	return s.applyCanaryImmediate(provider, attempt, epoch)
}

// applyCanaryImmediate records a canary result on the ordinary FR-CAN11/22 path
// (no multi-provider correlation staging).
func (s *Server) applyCanaryImmediate(provider pool.Provider, attempt canaryAttemptResult, recoveryEpoch uint64) bool {
	_ = recoveryEpoch // fencing already applied by runCanaryProbeAtEpoch
	passed := attempt.outcome == canaryProbePass
	return s.applyCanaryRecord(provider.ProviderID, provider.AssignedID, passed, attempt, false)
}

func (s *Server) saveCanarySanction(snapshot pool.CanarySanctionSnapshot) {
	if s.canarySanctions == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.canarySanctions.UpsertCanarySanction(ctx, snapshot); err != nil {
		s.log.Warn().Err(err).Str("provider_id", snapshot.ProviderID).Msg("canary sanction persistence failed")
	}
}

func (s *Server) deleteCanarySanction(providerID string) error {
	if s.canarySanctions == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.canarySanctions.DeleteCanarySanction(ctx, providerID); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("canary sanction deletion failed")
		return err
	}
	return nil
}

func (s *Server) canaryEpoch(providerID string) *atomic.Uint64 {
	epoch, _ := s.canaryEpochs.LoadOrStore(providerID, &atomic.Uint64{})
	return epoch.(*atomic.Uint64)
}

func (s *Server) runCanaryProbeAttempt(provider pool.Provider) canaryAttemptResult {
	probeModelID := providerProbeModelID(provider)
	challenges, modelClassBank := s.cfg.Pool.CanaryChallengesForModel(probeModelID)
	var probe canaryBuiltProbe
	var sharedBankGen uint64
	var shared sharedCanaryDispatch
	var hadShared bool
	if d, ok := s.takeSharedCanaryDispatch(provider.ProviderID); ok {
		// FR-CAN23: re-dispatch the same challenge fingerprint as the open epoch.
		shared = d
		hadShared = true
		probe = d.probe
		sharedBankGen = d.bankGeneration
		if probe.ModelClassBank {
			modelClassBank = true
		}
	} else {
		built, err := buildCanaryProbe(probeModelID, s.canaryMaxTokens(), challenges, modelClassBank)
		if err != nil {
			return canaryAttemptResult{outcome: canaryProbeSkip}
		}
		probe = built
	}
	ctx, cancel := context.WithTimeout(context.Background(), s.canaryTimeout())
	defer cancel()
	var outcome canaryProbeOutcome
	var metrics canaryProbeMetrics
	if !provider.IsWSTunneled() {
		outcome, metrics = s.runHTTPCanaryProbeAttempt(ctx, provider, probe)
	} else {
		outcome, metrics = s.runWSCanaryProbeAttempt(ctx, provider, probe)
	}
	if outcome == canaryProbeSkip && hadShared {
		s.requeueSharedCanaryDispatch(provider.ProviderID, shared)
	}
	if challengeHasLatencyGates(probe.Challenge) {
		metrics.LatencyGated = true
	}
	return canaryAttemptResult{
		outcome:        outcome,
		metrics:        metrics,
		modelClassBank: probe.ModelClassBank || modelClassBank,
		challenge:      probe.Challenge,
		probe:          probe,
		sharedBankGen:  sharedBankGen,
	}
}

func (s *Server) runWSCanaryProbeAttempt(ctx context.Context, provider pool.Provider, probe canaryBuiltProbe) (canaryProbeOutcome, canaryProbeMetrics) {
	if s.tier2WarmupExcluded(provider) {
		return canaryProbeSkip, canaryProbeMetrics{}
	}
	requestID := s.newUUID()
	start := time.Now()
	relay, err := s.DispatchInference(ctx, provider, requestID, probe.Body, false)
	if err != nil {
		return canaryProbeSkip, canaryProbeMetrics{}
	}
	chunks := relay.Chunks
	var output strings.Builder
	var firstTokenAt time.Time
	var rawResponse strings.Builder
	for {
		select {
		case chunk, ok := <-chunks:
			if !ok {
				chunks = nil
				continue
			}
			if firstTokenAt.IsZero() {
				firstTokenAt = time.Now()
			}
			rawResponse.WriteString(chunk.Data)
			output.WriteString(canaryChunkContent(chunk.Data))
		case end := <-relay.Done:
			completedAt := time.Now()
			metrics := canaryProbeMetrics{}
			if challengeHasLatencyGates(probe.Challenge) {
				tokens := canaryCompletionTokens([]byte(rawResponse.String()))
				if tokens == 0 {
					tokens = len(strings.Fields(output.String()))
					if tokens == 0 {
						tokens = 1
					}
				}
				metrics = canaryMetricsFromTiming(start, firstTokenAt, completedAt, tokens)
			}
			if end.Status != "complete" {
				metrics.FailReason = canaryFailIncomplete
				return canaryProbeFail, metrics
			}
			enforceLatency := s.cfg.Pool.CanaryLatencyEnforced()
			grace := enforceLatency && s.canaryColdStartActive(provider)
			if grace && challengeLatencyBreach(probe.Challenge, metrics) {
				metrics.LatencyGraced = true
			}
			outcome, reason := evaluateCanaryProbe(probe.Challenge, output.String(), probe.Expected, metrics, grace, enforceLatency)
			metrics.FailReason = reason
			return outcome, metrics
		case <-relay.Errors:
			return canaryProbeFail, canaryProbeMetrics{FailReason: canaryFailRelay}
		case <-ctx.Done():
			return canaryProbeFail, canaryProbeMetrics{FailReason: canaryFailRelay}
		}
	}
}

func (s *Server) runHTTPCanaryProbeAttempt(ctx context.Context, provider pool.Provider, probe canaryBuiltProbe) (canaryProbeOutcome, canaryProbeMetrics) {
	endpoint := strings.TrimRight(strings.TrimSpace(provider.EndpointURL), "/")
	if endpoint == "" {
		return canaryProbeSkip, canaryProbeMetrics{}
	}
	start := time.Now()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint+"/v1/chat/completions", bytes.NewReader(probe.Body))
	if err != nil {
		return canaryProbeSkip, canaryProbeMetrics{}
	}
	req.Header.Set("Content-Type", "application/json")
	providerhttp.SetCoordinatorOrigin(req.Header)
	resp, err := providerhttp.Client.Do(req)
	if err != nil {
		return canaryProbeFail, canaryProbeMetrics{FailReason: canaryFailRelay}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return canaryProbeFail, canaryProbeMetrics{FailReason: canaryFailRelay}
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return canaryProbeFail, canaryProbeMetrics{FailReason: canaryFailRelay}
	}
	completedAt := time.Now()
	output := strings.Join(canaryPayloadContents(raw), "")
	metrics := canaryProbeMetrics{}
	if challengeHasLatencyGates(probe.Challenge) {
		tokens := canaryCompletionTokens(raw)
		if tokens == 0 {
			tokens = len(strings.Fields(output))
			if tokens == 0 {
				tokens = 1
			}
		}
		metrics = canaryMetricsFromTiming(start, time.Time{}, completedAt, tokens)
	}
	enforceLatency := s.cfg.Pool.CanaryLatencyEnforced()
	grace := enforceLatency && s.canaryColdStartActive(provider)
	if grace && challengeLatencyBreach(probe.Challenge, metrics) {
		metrics.LatencyGraced = true
	}
	outcome, reason := evaluateCanaryProbe(probe.Challenge, output, probe.Expected, metrics, grace, enforceLatency)
	metrics.FailReason = reason
	return outcome, metrics
}

// canaryColdStartActive reports whether the next canary probe for this provider
// should waive the wall-time latency gates (a freshly (re)connected provider may
// still be cold-loading a large model). Grace applies only while the provider is
// within the configured window since ConnectedAt AND its NEXT probe is not
// flagged for enforcement. The nonce-correctness gate is never relaxed (see
// evaluateCanaryProbe), and a graced probe is neutral for sanctions and forces
// the following probe to be enforced (see runCanaryProbe), so a chronically-slow
// provider cannot evade the TTFT sanction via reconnect / due-timing churn — it
// still fails the interleaved enforced probes and accrues canary failures.
func (s *Server) canaryColdStartActive(provider pool.Provider) bool {
	grace := s.cfg.Pool.CanaryColdStartGraceS
	if grace <= 0 || provider.ConnectedAt.IsZero() || strings.TrimSpace(provider.ProviderID) == "" {
		return false
	}
	age := s.now().Sub(provider.ConnectedAt)
	// Only a genuinely recent, non-future connect is within the cold-start window.
	if age < 0 || age >= time.Duration(grace)*time.Second {
		return false
	}
	// A graced probe must be followed by an enforced one before grace re-arms.
	if _, mustEnforce := s.enforceNextCanary.Load(provider.ProviderID); mustEnforce {
		return false
	}
	return true
}

func buildCanaryBodyFromRandom(modelID string, maxTokens int, challenges []config.CanaryChallengeConfig, random []byte) ([]byte, string, error) {
	body, expected, _, err := buildCanaryBodyFromRandomWithChallenge(modelID, maxTokens, challenges, random)
	return body, expected, err
}

func canaryAnswerMatches(output, expected string) bool {
	return strings.TrimSpace(output) == expected
}

func jitteredCanaryInterval(base time.Duration) time.Duration {
	if base <= 0 {
		return 0
	}
	spread := int64(base)
	offset, err := randomInt64(spread)
	if err != nil {
		return base
	}
	return base/2 + time.Duration(offset)
}

func shuffledProviders(providers []pool.Provider) []pool.Provider {
	shuffled := append([]pool.Provider(nil), providers...)
	for i := len(shuffled) - 1; i > 0; i-- {
		j, err := randomInt(i + 1)
		if err != nil {
			return shuffled
		}
		shuffled[i], shuffled[j] = shuffled[j], shuffled[i]
	}
	return shuffled
}

func randomInt(max int) (int, error) {
	n, err := randomInt64(int64(max))
	return int(n), err
}

func randomInt64(max int64) (int64, error) {
	if max <= 0 {
		return 0, errors.New("random bound must be positive")
	}
	n, err := rand.Int(rand.Reader, big.NewInt(max))
	if err != nil {
		return 0, err
	}
	return n.Int64(), nil
}

func canaryChunkContent(data string) string {
	var out strings.Builder
	hasDataLines := false
	for _, line := range strings.Split(data, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		hasDataLines = true
		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "" || payload == "[DONE]" {
			continue
		}
		out.WriteString(strings.Join(canaryPayloadContents([]byte(payload)), ""))
	}
	if hasDataLines {
		return out.String()
	}
	return strings.Join(canaryPayloadContents([]byte(data)), "")
}

func canaryPayloadContents(raw []byte) []string {
	var resp struct {
		Choices []struct {
			Message struct {
				Content json.RawMessage `json:"content"`
			} `json:"message"`
			Delta struct {
				Content json.RawMessage `json:"content"`
			} `json:"delta"`
			Text json.RawMessage `json:"text"`
		} `json:"choices"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil
	}
	var out []string
	for _, choice := range resp.Choices {
		out = append(out, rawJSONTextValues(choice.Message.Content)...)
		out = append(out, rawJSONTextValues(choice.Delta.Content)...)
		out = append(out, rawJSONTextValues(choice.Text)...)
	}
	return out
}

func rawJSONTextValues(raw json.RawMessage) []string {
	if len(raw) == 0 || string(raw) == "null" {
		return nil
	}
	var value any
	if err := json.Unmarshal(raw, &value); err != nil {
		return nil
	}
	return textValues(value)
}

func textValues(value any) []string {
	switch v := value.(type) {
	case string:
		return []string{v}
	case []any:
		var out []string
		for _, item := range v {
			out = append(out, textValues(item)...)
		}
		return out
	case map[string]any:
		var out []string
		for _, key := range []string{"text", "content"} {
			out = append(out, textValues(v[key])...)
		}
		return out
	default:
		return nil
	}
}

func warmupGatePassed(end InferenceResponseEnd, observedOutput bool) bool {
	if end.Status != "complete" {
		return false
	}
	if !observedOutput {
		return false
	}
	return warmupUsagePassed(end.Usage)
}

func warmupUsagePassed(raw json.RawMessage) bool {
	if len(raw) == 0 {
		return false
	}
	var usage struct {
		CompletionTokens int `json:"completion_tokens"`
	}
	if err := json.Unmarshal(raw, &usage); err != nil {
		return false
	}
	return usage.CompletionTokens > 0
}

// warmupCompletionTokens returns the INTEGER `usage.completion_tokens` from a
// chat-completion `usage` object, or 0 when absent/negative/unparseable. It reads
// only the integer count and never touches choices/message/delta text.
func warmupCompletionTokens(raw json.RawMessage) int {
	if len(raw) == 0 {
		return 0
	}
	var usage struct {
		CompletionTokens int `json:"completion_tokens"`
	}
	if err := json.Unmarshal(raw, &usage); err != nil {
		return 0
	}
	if usage.CompletionTokens < 0 {
		return 0
	}
	return usage.CompletionTokens
}

// probeCompletionTokens extracts `usage.completion_tokens` from a synthetic probe
// response chunk. The probe is dispatched with stream:false, so the chunk carries
// the full non-streaming chat-completion JSON with a top-level `usage`; the SSE
// `data:` framing is handled defensively in case a relay wraps it. Only the
// integer token count is read — never the completion text.
func probeCompletionTokens(data string) int {
	// The probe is dispatched with stream:false, so the common case is a single
	// whole-body chat-completion JSON. Try that first so a completion whose text
	// happens to contain a `data:`-prefixed line cannot mask the real usage.
	if tokens := payloadCompletionTokens([]byte(data)); tokens > 0 {
		return tokens
	}
	// Fall back to SSE `data:` framing in case a relay wraps the response.
	best := 0
	for _, line := range strings.Split(data, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "" || payload == "[DONE]" {
			continue
		}
		if tokens := payloadCompletionTokens([]byte(payload)); tokens > best {
			best = tokens
		}
	}
	return best
}

func payloadCompletionTokens(raw []byte) int {
	var resp struct {
		Usage json.RawMessage `json:"usage"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return 0
	}
	return warmupCompletionTokens(resp.Usage)
}

func warmupCompletionUsagePassed(raw []byte) bool {
	var resp struct {
		Usage json.RawMessage `json:"usage"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return false
	}
	return warmupUsagePassed(resp.Usage)
}

func warmupChunkHasOutput(data string) bool {
	hasDataLines := false
	for _, line := range strings.Split(data, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		hasDataLines = true
		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "" || payload == "[DONE]" {
			continue
		}
		if warmupPayloadHasOutput([]byte(payload)) {
			return true
		}
	}
	if hasDataLines {
		return false
	}
	return warmupPayloadHasOutput([]byte(data))
}

func warmupPayloadHasOutput(raw []byte) bool {
	var resp struct {
		Choices []struct {
			Message struct {
				Content json.RawMessage `json:"content"`
			} `json:"message"`
			Delta struct {
				Content json.RawMessage `json:"content"`
			} `json:"delta"`
			Text json.RawMessage `json:"text"`
		} `json:"choices"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return false
	}
	for _, choice := range resp.Choices {
		if rawJSONHasText(choice.Message.Content) || rawJSONHasText(choice.Delta.Content) || rawJSONHasText(choice.Text) {
			return true
		}
	}
	return false
}

func rawJSONHasText(raw json.RawMessage) bool {
	if len(raw) == 0 || string(raw) == "null" {
		return false
	}
	var value any
	if err := json.Unmarshal(raw, &value); err != nil {
		return false
	}
	return valueHasText(value)
}

func valueHasText(value any) bool {
	switch v := value.(type) {
	case string:
		return strings.TrimSpace(v) != ""
	case []any:
		for _, item := range v {
			if valueHasText(item) {
				return true
			}
		}
	case map[string]any:
		for _, key := range []string{"text", "content"} {
			if valueHasText(v[key]) {
				return true
			}
		}
	}
	return false
}

func (s *Server) warmupGateCurrent(providerID, assignedID string) bool {
	value, ok := s.warmups.Load(providerID)
	return ok && value.(string) == assignedID
}

func (s *Server) warmupGatePending(providerID string) bool {
	_, ok := s.warmups.Load(providerID)
	return ok
}

func (s *Server) clearWarmupGate(providerID, assignedID string) {
	value, ok := s.warmups.Load(providerID)
	if ok && value.(string) == assignedID {
		s.warmups.Delete(providerID)
	}
}

func (s *Server) DrainAll(reason string) {
	for _, provider := range s.pool.Snapshot() {
		session, ok := s.sessionFor(provider.ProviderID, provider.AssignedID)
		if !ok {
			continue
		}
		if err := session.send([]byte(`{"type":"drain"}`)); err != nil {
			s.log.Warn().Err(err).Str("provider_id", provider.ProviderID).Str("reason", reason).Msg("drain write failed")
			continue
		}
		s.pool.MarkState(provider.ProviderID, provider.AssignedID, pool.StateDraining)
		s.log.Info().Str("provider_id", provider.ProviderID).Str("reason", reason).Msg("provider drain sent")
	}
}

// CloseAllProviderSessions tears down hijacked provider sockets so final
// disconnect events can still enqueue before FlushConnectionEvents.
func (s *Server) CloseAllProviderSessions(reason string) {
	if s == nil {
		return
	}
	s.sessions.Range(func(key, value any) bool {
		session, ok := value.(*providerSession)
		if !ok || session == nil {
			return true
		}
		s.dropPrivacyPosture(session.providerID, session.assignedID)
		s.log.Info().
			Str("provider_id", session.providerID).
			Str("reason", reason).
			Msg("closing provider session for shutdown")
		_ = s.takeCloseEvent(session.conn)
		session.close()
		s.sessions.Delete(key)
		if session.conn != nil {
			_ = session.conn.Close()
		}
		return true
	})
}

// WaitProviderConnections blocks until in-flight provider WS handlers exit or
// the timeout elapses. Used before journal flush on shutdown.
func (s *Server) WaitProviderConnections(timeout time.Duration) {
	if s == nil {
		return
	}
	done := make(chan struct{})
	go func() {
		s.providerConnWG.Wait()
		close(done)
	}()
	if timeout <= 0 {
		timeout = 2 * time.Second
	}
	select {
	case <-done:
	case <-time.After(timeout):
		s.log.Warn().Msg("provider websocket handlers did not quiesce before journal flush")
	}
}

func (s *Server) handlePreflightAck(providerID, assignedID string, payload []byte) {
	ack, field, err := ParsePreflightAck(payload)
	if err != nil {
		s.log.Warn().Err(err).Str("field", field).Str("provider_id", providerID).Msg("invalid preflight_ack")
		return
	}
	if pending, ok := s.pending.Load(ack.RequestID); ok {
		pf := pending.(pendingPreflight)
		if pf.providerID != providerID || pf.assignedID != assignedID {
			s.log.Warn().Str("provider_id", providerID).Str("expected_provider_id", pf.providerID).Str("request_id", ack.RequestID).Msg("preflight_ack from wrong provider")
			return
		}
		if _, ok := s.sessionFor(providerID, assignedID); !ok {
			s.log.Warn().Str("provider_id", providerID).Str("assigned_id", assignedID).Str("request_id", ack.RequestID).Msg("preflight_ack from stale provider session")
			return
		}
		select {
		case pf.ch <- ack:
		default:
		}
		return
	}
	s.log.Warn().Str("provider_id", providerID).Str("request_id", ack.RequestID).Msg("unexpected preflight_ack")
}

// maxConcurrencyCeiling is the operator cap on provider-reported concurrency.
// 0 (or negative, which Validate rejects) disables the clamp.
func (s *Server) maxConcurrencyCeiling() int {
	return s.cfg.Pool.MaxConcurrencyCeiling
}

// clampProviderCapacity applies the ceiling to one provider-reported triple.
// Every provider-controlled capacity ingest point MUST route through this.
func (s *Server) clampProviderCapacity(maxConcurrency, slotsTotal, slotsFree int) pool.ClampedCapacity {
	return pool.ClampCapacity(maxConcurrency, slotsTotal, slotsFree, s.maxConcurrencyCeiling())
}

// recordCapacityOverClaim fires the permanent tripwire. It is called once per
// offending frame and never decrements; the counter is monotonic for the
// process lifetime by construction (prometheus.Counter).
func (s *Server) recordCapacityOverClaim(phase string) {
	if s.capacityOverClaimMetrics != nil {
		s.capacityOverClaimMetrics.IncCapacityOverClaim(phase)
	}
}

// applyBenchmarkQuarantine translates the issue-#765 verdict into the pool's
// fail-suspect flag. BenchmarkVerdictUnknown (gate off, evaluator off, or an
// evidence-store error) deliberately leaves the flag untouched.
func (s *Server) applyBenchmarkQuarantine(providerID, assignedID, modelID string, verdict pow.BenchmarkVerdict, telemetryGeneration uint64) {
	var quarantined bool
	switch verdict {
	case pow.BenchmarkVerdictMissing:
		quarantined = true
	case pow.BenchmarkVerdictVerified:
		quarantined = false
	default:
		return
	}
	s.telemetryDriftMu.RLock()
	defer s.telemetryDriftMu.RUnlock()
	if s.telemetryDriftGeneration != telemetryGeneration {
		return
	}
	if !s.pool.SetBenchmarkQuarantine(providerID, assignedID, quarantined) {
		return
	}
	s.log.Warn().
		Str("event", EventProviderBenchmarkQuarantine).
		Str("provider_id", providerID).
		Str("assigned_id", assignedID).
		Str("model_id", modelID).
		Bool("quarantined", quarantined).
		Msg("provider verified-benchmark quarantine state changed")
}

// logHandshakeWarmModelsDropped logs a hello or auth_request whose malformed
// warm_models was dropped; the session proceeds as legacy (SPEC-002-R011).
func (s *Server) logHandshakeWarmModelsDropped(providerID, message string, err error) {
	if err == nil {
		return
	}
	s.log.Warn().
		Err(err).
		Str("event", "handshake_warm_models_dropped").
		Str("field", warmModelsField).
		Str("message_type", message).
		Str("provider_id", providerID).
		Msg("handshake warm_models dropped; session proceeds without a warm set")
}

func (s *Server) handleHeartbeat(conn net.Conn, providerID, assignedID string, payload []byte) {
	hb, presence, field, err := ParseHeartbeat(payload)
	// SPEC-002-R011: a malformed warm_models on a heartbeat drops only the
	// warm-set update; the previous member list stays and the rest of the
	// heartbeat applies, so the session never goes stale over it.
	var warmModelsErr error
	if err != nil && field == warmModelsField {
		if rest, ok := withoutWarmModels(payload); ok {
			if restHB, restPresence, _, restErr := ParseHeartbeat(rest); restErr == nil {
				warmModelsErr = err
				hb, presence, field, err = restHB, restPresence, "", nil
			}
		}
	}
	if err != nil {
		s.log.Warn().Err(err).Str("field", field).Str("provider_id", providerID).Msg("invalid heartbeat")
		if field == "model_hash" || field == "model_hash_algorithm" {
			s.fenceInvalidModelIdentity(conn, providerID, assignedID)
		}
		return
	}
	if hb.WarmModels != nil {
		// A warm set outside the session's supported_models is malformed.
		var supported []string
		if current, ok := s.pool.Resolve(providerID, assignedID); ok {
			supported = current.SupportedModels
		}
		if err := validateWarmModelsSupported(hb.WarmModels, supported, hb.ModelID); err != nil {
			warmModelsErr = err
			hb.WarmModels = nil
		} else if err := s.warmModelsSameCatalogRow(hb.WarmModels, supported); err != nil {
			warmModelsErr = err
			hb.WarmModels = nil
		}
	}
	if warmModelsErr != nil {
		var suppressed uint64
		allow := true
		if session, ok := s.storedSessionFor(providerID, assignedID); ok {
			suppressed, allow = session.allowWarmModelsRejectedLog(s.now())
		}
		if allow {
			s.log.Warn().
				Err(warmModelsErr).
				Str("event", "heartbeat_warm_models_rejected").
				Str("field", warmModelsField).
				Str("provider_id", providerID).
				Str("assigned_id", assignedID).
				Uint64("suppressed_since_last", suppressed).
				Msg("heartbeat warm_models rejected; previous warm set kept, rest of the heartbeat applied")
		}
	}
	state := pool.State(hb.Status)
	if !validState(state) {
		s.log.Warn().Str("state", hb.Status).Str("provider_id", providerID).Msg("invalid heartbeat state")
		return
	}
	s.acceptRelayBlindKeyRecords(providerID, assignedID, hb.RelayBlindKeyRecords)
	// #1354 / SPEC-002 v1.6.0: the warm-up probe is observe-only and fail-open,
	// so a heartbeat `ready` is no longer clamped to `degraded` while a probe is
	// in flight — that clamp was part of the blocking gate that deadlocked
	// onboarding. Trust/identity gates still constrain routing independently.
	if hb.SafetyTelemetry != nil && hb.SafetyTelemetry.ProviderID != providerID {
		s.log.Warn().Str("provider_id", providerID).Msg("heartbeat safety telemetry provider_id mismatch")
		return
	}
	if hb.SafetyTelemetry != nil && hb.SafetyTelemetry.SchemaVersion == 2 &&
		hb.SafetyTelemetry.CoordinatorSessionID != assignedID {
		s.log.Warn().Str("provider_id", providerID).Msg("heartbeat safety telemetry coordinator session mismatch")
		return
	}
	expectedModelHash := s.expectedProviderModelHash(providerID, assignedID, hb.ModelID)
	if tier2.ModelHashActive(s.tier2Config()) {
		request := pool.ModelIdentityRequest{
			ModelID:           hb.ModelID,
			ExpectedHash:      expectedModelHash,
			ReportedHash:      hb.ModelHash,
			ReportedAlgorithm: hb.ModelHashAlgorithm,
		}
		if current, ok := s.pool.Resolve(providerID, assignedID); ok {
			request.CandidateCatalogSHA256 = current.CandidateCatalogSHA256
			request.CatalogAdmissionMode = current.CatalogAdmissionMode
			request.CatalogModelKey = current.ModelAdmissionCatalogModelKey
		}
		status := s.verifyModelIdentity(request).Status
		if status == pool.HashStatusInvalid {
			s.fenceInvalidModelIdentity(conn, providerID, assignedID)
			return
		}
	}
	// Issue #764: clamp before ApplyHeartbeat, which assigns MaxConcurrency /
	// SlotsTotal / SlotsFree onto the pool entry verbatim. Clamping here (rather
	// than inside the registry) keeps the ceiling a single ingest-side concern
	// and covers the relay's admission check, which reads
	// provider.MaxConcurrency straight off the pool entry.
	capacity := s.clampProviderCapacity(hb.MaxConcurrency, hb.SlotsTotal, hb.SlotsFree)
	if capacity.OverClaimed {
		s.recordCapacityOverClaim(capacityPhaseHeartbeat)
		s.log.Warn().
			Str("event", EventProviderCapacityOverClaim).
			Str("provider_id", providerID).
			Str("phase", capacityPhaseHeartbeat).
			Int("reported_max_concurrency", capacity.ReportedMax).
			Int("reported_slots_total", hb.SlotsTotal).
			Int("ceiling", s.maxConcurrencyCeiling()).
			Int("effective_max_concurrency", capacity.MaxConcurrency).
			Int("effective_slots_total", capacity.SlotsTotal).
			Msg("provider capacity claim exceeds the operator ceiling; clamped")
	}
	warmModels := s.warmModelsForPool(hb.WarmModels, func(modelID string) string {
		return s.expectedProviderModelHash(providerID, assignedID, modelID)
	})
	// SPEC-047-R006(a)/(d): the registry mutation and the drift evaluation of
	// the bound candidate are one linearization point under the provider's
	// section (section → registry), so no decision or binding refresh
	// observes the changed identity before it was evaluated.
	var heartbeatResult pool.HeartbeatResult
	s.withProviderSection(providerID, func(section *providerSection) {
		var (
			priorBinding    pool.ModelAdmissionBinding
			hadPriorBinding bool
		)
		if before, ok := s.pool.Resolve(providerID, assignedID); ok {
			priorBinding, hadPriorBinding = before.ModelAdmissionBinding()
		}
		heartbeatResult = s.pool.ApplyHeartbeatDetailed(providerID, assignedID, pool.HeartbeatUpdate{
			Status: state,

			ToolSelectionCapabilities: hb.ToolSelectionCapabilities,
			VisionRuntimeCapabilities: hb.VisionRuntimeCapabilities,
			ProbedCapabilities:        hb.ProbedCapabilities,
			ProbedCapabilitiesPresent: hb.ProbedCapabilitiesPresent,
			VerificationTier:          hb.VerificationTier,

			ModelID:                   hb.ModelID,
			ModelParamsB:              hb.ModelParamsB,
			RAMGB:                     hb.RAMGB,
			MaxContextTokens:          hb.MaxContextTokens,
			MaxConcurrency:            capacity.MaxConcurrency,
			SlotsFree:                 capacity.SlotsFree,
			SlotsTotal:                capacity.SlotsTotal,
			ThroughputTPSEstimate:     hb.ThroughputTPSEstimate,
			RequestsServedSinceLast:   hb.RequestsServedSinceLast,
			ThroughputTPSSinceLast:    hb.ThroughputTPSSinceLast,
			ModelHash:                 hb.ModelHash,
			ModelHashPresent:          presence.ModelHash,
			ModelHashAlgorithm:        hb.ModelHashAlgorithm,
			ModelHashAlgorithmPresent: presence.ModelHashAlgorithm,
			WeightsManifestSHA256:     hb.WeightsManifestSHA256,
			WeightsHashAlgorithm:      hb.WeightsHashAlgorithm,
			ExpectedModelHash:         expectedModelHash,
			Loading:                   hb.Loading,
			LoadingPresent:            presence.Loading,
			LastAutoupdateEvent:       hb.LastAutoupdateEvent,
			HardwareCapacity:          poolHardwareCapacity(hb.HardwareSummary),
			SafetyTelemetry:           hb.SafetyTelemetry,
			ConversationCache:         hb.ConversationCache,
			WarmModels:                warmModels,
			KeepWarmModels:            warmModelsErr != nil,
			At:                        s.now(),
		})
		if heartbeatResult.OK {
			s.pool.SetCBSelfCheck(providerID, hb.CBSelfCheck)
			s.pool.SetEngineProfile(providerID, hb.EngineProfile)
			s.heartbeatSessionEvaluationLocked(*heartbeatResult.Provider, priorBinding, hadPriorBinding, section)
		}
	})
	entry, gap, ok := heartbeatResult.Provider, heartbeatResult.Gap, heartbeatResult.OK
	if !ok {
		s.log.Warn().Str("provider_id", providerID).Msg("heartbeat for unknown provider")
		return
	}
	if heartbeatResult.ModelIDChanged {
		s.observeAdmissionCeilingDrift(*entry, heartbeatResult.PriorModelID)
		s.revokeSettlementAdmissionForHeartbeatModelDrift(*entry, heartbeatResult.PriorModelID)
	}
	s.applyAdmissionCeilingRouteExclusion(entry, "heartbeat")
	s.rememberProviderSnapshotCoalesced(*entry)
	s.refreshHardwareProfileHeartbeatAsync(providerID, entry.BinaryVersion, s.now())
	s.recordAutoupdateOutcomeIfChanged(providerID, hb.LastAutoupdateEvent, s.now())
	s.recordSupervisorEventIfChanged(providerID, hb.LastSupervisorEvent, hb.ServiceInstanceID, entry.ServingCapable(), s.now())
	if s.admission != nil {
		s.admission.RefreshTelemetry(providerID, entry.Hostname, entry.ModelID, entry.BinaryVersion)
	}
	threshold := s.cfg.HeartbeatInterval() + s.cfg.HeartbeatInterval()/2
	if gap > threshold {
		s.log.Warn().Str("provider_id", providerID).Dur("gap", gap).Dur("threshold", threshold).Msg("provider heartbeat stale")
		s.recordConnectionEvent(providerevents.Event{
			ProviderID:    providerID,
			SessionID:     assignedID,
			Kind:          providerevents.KindHeartbeatStale,
			Outcome:       providerevents.OutcomeFailure,
			FailureReason: providerevents.ReasonHeartbeatStale,
			AuthStage:     providerevents.AuthStageLiveness,
			MessageFamily: providerevents.MessageFamilyNone,
			BinaryVersion: entry.BinaryVersion,
			Diagnostic:    "heartbeat_gap",
		})
	}
	// #1354 / SPEC-002 v1.6.0: the admission warm-up probe is now observe-only and
	// never blocks routing, so it must not suppress the independent wake-from-sleep
	// (FR-P8) fallback. Previously `!warmupGatePending` deferred wake handling to the
	// blocking admission gate; with fail-open there is no gate to defer to, and
	// leaving the guard here would route a cold first request to a provider that
	// woke mid-probe. Wake detection now runs independently of the admission probe.
	if gap > s.wakeGapThreshold() {
		s.log.Info().Str("provider_id", providerID).Dur("gap", gap).Msg("provider wake detected")
		s.markDegradedForWarmup(providerID, assignedID)
		session, ok := s.sessionFor(providerID, assignedID)
		if !ok {
			return
		}
		if err := session.send([]byte(`{"type":"warm_up"}`)); err != nil {
			s.log.Warn().Err(err).Str("provider_id", providerID).Msg("warm_up write failed")
		}
	} else {
		s.log.Debug().
			Str("provider_id", providerID).
			Str("state", string(entry.State)).
			Int("slots_free", entry.SlotsFree).
			Int("slots_total", entry.SlotsTotal).
			Msg("provider heartbeat")
	}
	if telemetryDrift, telemetryGeneration := s.telemetryDriftEvaluator(); telemetryDrift != nil {
		alerts, verdict := telemetryDrift.EvaluateHeartbeatWithVerdict(context.Background(), *entry)
		s.logTelemetryDriftAlerts(alerts)
		// Issue #765: absence of a verified benchmark is fail-suspect, not
		// fail-open. Dormant unless BOTH telemetry_drift.enabled and
		// telemetry_drift.quarantine_missing_benchmark are set, in which case
		// the verdict is Unknown and routing is untouched.
		s.applyBenchmarkQuarantine(providerID, assignedID, entry.ModelID, verdict, telemetryGeneration)
	}
}

func (s *Server) acceptRelayBlindKeyRecords(providerID, assignedID string, records []relayblind.KeyRecord) {
	if s.relayBlindKeys == nil || records == nil {
		return
	}
	if err := s.relayBlindKeys.AcceptProviderKeys(context.Background(), providerID, assignedID, records, s.now()); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Str("assigned_id", assignedID).Msg("relay-blind key advertisement rejected")
	}
}

func (s *Server) revokeSettlementAdmissionForHeartbeatModelDrift(provider pool.Provider, priorModelID string) {
	if s == nil || s.modelAdmissions == nil {
		return
	}
	priorModelID = strings.TrimSpace(priorModelID)
	currentModelID := strings.TrimSpace(provider.ModelID)
	if priorModelID == "" || currentModelID == "" || strings.EqualFold(priorModelID, currentModelID) {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), modelAdmissionRuntimeRevocationTimeout)
	defer cancel()
	currentAdmissions, err := s.modelAdmissions.SettlementCapableModelAdmissionStatusesForServedModel(ctx, provider.ProviderID, priorModelID)
	if err != nil {
		s.log.Warn().
			Err(err).
			Str("provider_id", provider.ProviderID).
			Str("prior_model_id", priorModelID).
			Msg("model admission runtime-drift lookup failed")
		return
	}
	for _, current := range currentAdmissions {
		revocation, drifted := ModelAdmissionRevocationForRuntimeDrift(current, ModelAdmissionPaidRoutingPredicate{
			ProviderID:                        current.ProviderID,
			CandidateID:                       current.CandidateID,
			ServedModelRef:                    currentModelID,
			CatalogModelKey:                   current.CatalogModelKey,
			DiscoveryDigestSHA256:             current.DiscoveryDigestSHA256,
			EvaluationDigestSHA256:            current.EvaluationDigestSHA256,
			CatalogID:                         current.CatalogID,
			CatalogBodyDigest:                 current.CatalogBodyDigest,
			CatalogSignatureKeyID:             current.CatalogSignatureKeyID,
			CatalogSignaturePubkeyFingerprint: current.CatalogSignaturePubkeyFingerprint,
			ExpectedCatalogModelHash:          current.ExpectedCatalogModelHash,
			ExpectedCatalogModelHashAlgorithm: current.ExpectedCatalogModelHashAlgorithm,
		}, "runtime_identity_drift", s.now())
		if !drifted {
			continue
		}
		if _, err := s.appendModelAdmissionDecisionInSection(ctx, revocation); err != nil {
			s.log.Warn().
				Err(err).
				Str("provider_id", provider.ProviderID).
				Str("candidate_id", current.CandidateID).
				Str("prior_model_id", priorModelID).
				Str("current_model_id", currentModelID).
				Msg("model admission runtime-drift revocation failed")
			continue
		}
		s.log.Warn().
			Str("provider_id", provider.ProviderID).
			Str("candidate_id", current.CandidateID).
			Str("prior_model_id", priorModelID).
			Str("current_model_id", currentModelID).
			Msg("model admission revoked after heartbeat model drift")
	}
}

func (s *Server) observeAdmissionCeilingDrift(provider pool.Provider, priorModelID string) {
	if provider.MaxAdmittedMinRAMGB <= 0 {
		s.recordAdmissionCeilingEvent(provider, priorModelID, 0, providerevents.KindMissingAdmissionCap)
		return
	}
	verdict := s.admissionCeilingRouteVerdict(provider)
	if !verdict.excluded {
		return
	}
	s.recordAdmissionCeilingEvent(provider, priorModelID, verdict.claimedMinRAMGB, providerevents.KindModelCeilingDrift)
}

func (s *Server) catalogMinRAMForProviderModel(provider pool.Provider, modelID string) (int, bool) {
	resolved, current, isCurrent, ok := s.resolveProviderCatalog(provider)
	if !ok || resolved == nil {
		return 0, false
	}
	if !isCurrent {
		// Provider is on a compatible previous release (either admitted there at
		// hello, or moved there by a catalog swap). Admit its ceiling only while
		// the selected row is identity- and policy-equivalent to the active
		// release, so a stale previous catalog cannot lift the ceiling.
		if current == nil {
			return 0, false
		}
		previousCatalog := resolved
		previousKey, _, ok := previousCatalog.HighestClaimedTier(modelID)
		if !ok {
			return 0, false
		}
		activeKey, activeRow, ok := current.HighestClaimedTier(modelID)
		if !ok {
			return 0, false
		}
		previousIdentity, ok := previousCatalog.RowIdentity(previousKey)
		if !ok {
			return 0, false
		}
		activeIdentity, ok := current.RowIdentity(activeKey)
		if !ok || !strings.EqualFold(previousIdentity, activeIdentity) {
			return 0, false
		}
		if !previousCatalog.PolicyEquivalent(previousKey, current, activeKey) {
			return 0, false
		}
		return activeRow.MinRAMGB, true
	}
	_, row, ok := resolved.HighestClaimedTier(modelID)
	if !ok {
		return 0, false
	}
	return row.MinRAMGB, true
}

func (s *Server) autotuneCatalogForProvider(provider pool.Provider) *autotune.Catalog {
	resolved, _, _, _ := s.resolveProviderCatalog(provider)
	return resolved
}

type admissionCeilingRouteVerdict struct {
	excluded        bool
	reason          string
	claimedMinRAMGB int
}

func (s *Server) admissionCeilingRouteVerdict(provider pool.Provider) admissionCeilingRouteVerdict {
	if provider.MaxAdmittedMinRAMGB <= 0 {
		return admissionCeilingRouteVerdict{reason: "admission_cap_missing"}
	}
	claimedMinRAMGB, ok := s.catalogMinRAMForProviderModel(provider, provider.ModelID)
	if !ok {
		return admissionCeilingRouteVerdict{excluded: true, reason: "autotune_model_uncatalogued"}
	}
	if claimedMinRAMGB > provider.MaxAdmittedMinRAMGB {
		return admissionCeilingRouteVerdict{excluded: true, reason: "autotune_model_cap_exceeded", claimedMinRAMGB: claimedMinRAMGB}
	}
	return admissionCeilingRouteVerdict{reason: "admission_ceiling_valid", claimedMinRAMGB: claimedMinRAMGB}
}

func (s *Server) applyAdmissionCeilingRouteExclusion(provider *pool.Provider, actor string) {
	if provider == nil {
		return
	}
	if !s.proofOfWeightsConfig().RequireAutotuneHelloGate {
		if s.pool.SetAdmissionCeilingExcluded(provider.ProviderID, provider.AssignedID, false) {
			provider.AdmissionCeilingExcluded = false
		}
		return
	}
	verdict := s.admissionCeilingRouteVerdict(*provider)
	if !s.pool.SetAdmissionCeilingExcluded(provider.ProviderID, provider.AssignedID, verdict.excluded) {
		provider.AdmissionCeilingExcluded = verdict.excluded
		return
	}
	provider.AdmissionCeilingExcluded = verdict.excluded
	logger := s.log.Info()
	message := "provider admission ceiling route exclusion cleared"
	if verdict.excluded {
		logger = s.log.Warn()
		message = "provider route-excluded by admission ceiling"
	}
	logger.
		Str("event", EventProviderAdmissionCeilingExclusion).
		Str("provider_id", provider.ProviderID).
		Str("assigned_id", provider.AssignedID).
		Str("actor", actor).
		Str("model_id", provider.ModelID).
		Str("reason", verdict.reason).
		Bool("excluded", verdict.excluded).
		Int("claimed_min_ram_gb", verdict.claimedMinRAMGB).
		Int("max_admitted_min_ram_gb", provider.MaxAdmittedMinRAMGB).
		Msg(message)
}

func (s *Server) recordAdmissionCeilingEvent(provider pool.Provider, priorModelID string, claimedMinRAMGB int, kind string) {
	suppressed, ok := s.reserveAdmissionCeilingEvent(provider.ProviderID, kind)
	if !ok {
		return
	}
	logger := s.log.Warn().
		Str("event", kind).
		Str("provider_id", provider.ProviderID).
		Str("assigned_id", provider.AssignedID).
		Str("from_model_id", priorModelID).
		Str("to_model_id", provider.ModelID).
		Int("claimed_min_ram_gb", claimedMinRAMGB).
		Int("max_admitted_min_ram_gb", provider.MaxAdmittedMinRAMGB)
	if provider.MaxAdmittedModelID != "" {
		logger = logger.Str("max_admitted_model_id", provider.MaxAdmittedModelID)
	}
	if suppressed > 0 {
		logger = logger.Uint64("suppressed_events", suppressed)
	}
	if kind == providerevents.KindMissingAdmissionCap {
		logger.Msg("provider heartbeat changed model without an observed admission cap")
	} else if claimedMinRAMGB == 0 {
		logger.Msg("provider heartbeat model is uncatalogued under observed admission cap")
	} else {
		logger.Msg("provider heartbeat model exceeds observed admission cap")
	}
	s.recordConnectionEvent(providerevents.Event{
		ProviderID:    provider.ProviderID,
		SessionID:     provider.AssignedID,
		Kind:          kind,
		Outcome:       providerevents.OutcomeFailure,
		FailureReason: providerevents.ReasonOther,
		AuthStage:     providerevents.AuthStageLiveness,
		MessageFamily: providerevents.MessageFamilyNone,
		BinaryVersion: provider.BinaryVersion,
		Diagnostic:    admissionCeilingDiagnostic(priorModelID, provider.ModelID, claimedMinRAMGB, provider.MaxAdmittedMinRAMGB, suppressed),
	})
}

func (s *Server) reserveAdmissionCeilingEvent(providerID, kind string) (uint64, bool) {
	now := s.now().UTC()
	key := providerID + "\x00" + kind
	s.admissionCeilingEventMu.Lock()
	defer s.admissionCeilingEventMu.Unlock()
	if s.admissionCeilingEvents == nil {
		s.admissionCeilingEvents = make(map[string]admissionCeilingEventRateState)
	}
	if len(s.admissionCeilingEvents) >= admissionCeilingEventStateMaxKeys {
		s.pruneAdmissionCeilingEventsLocked(now)
	}
	state := s.admissionCeilingEvents[key]
	if now.Before(state.last) {
		state = admissionCeilingEventRateState{}
	}
	if !state.last.IsZero() && now.Sub(state.last) < admissionCeilingEventCooldown {
		state.suppressed++
		s.admissionCeilingEvents[key] = state
		return 0, false
	}
	suppressed := state.suppressed
	s.admissionCeilingEvents[key] = admissionCeilingEventRateState{last: now}
	return suppressed, true
}

func (s *Server) pruneAdmissionCeilingEventsLocked(now time.Time) {
	for key, state := range s.admissionCeilingEvents {
		if state.last.IsZero() || now.Before(state.last) || now.Sub(state.last) > admissionCeilingEventStateTTL {
			delete(s.admissionCeilingEvents, key)
		}
	}
	for len(s.admissionCeilingEvents) >= admissionCeilingEventStateMaxKeys {
		var oldestKey string
		var oldest time.Time
		for key, state := range s.admissionCeilingEvents {
			if oldestKey == "" || state.last.Before(oldest) {
				oldestKey = key
				oldest = state.last
			}
		}
		if oldestKey == "" {
			return
		}
		delete(s.admissionCeilingEvents, oldestKey)
	}
}

func admissionCeilingDiagnostic(fromModelID, toModelID string, claimedMinRAMGB, maxAdmittedMinRAMGB int, suppressed uint64) string {
	diagnostic := "from_model_id=" + compactDiagnosticValue(fromModelID, admissionCeilingDiagnosticValueRune) +
		" to_model_id=" + compactDiagnosticValue(toModelID, admissionCeilingDiagnosticValueRune) +
		" claimed_min_ram_gb=" + strconv.Itoa(claimedMinRAMGB) +
		" max_admitted_min_ram_gb=" + strconv.Itoa(maxAdmittedMinRAMGB)
	if suppressed > 0 {
		diagnostic += " suppressed_events=" + strconv.FormatUint(suppressed, 10)
	}
	return diagnostic
}

func compactDiagnosticValue(value string, maxRunes int) string {
	value = strings.TrimSpace(value)
	if maxRunes <= 0 || len([]rune(value)) <= maxRunes {
		return value
	}
	runes := []rune(value)
	return string(runes[:maxRunes])
}

func (s *Server) fenceInvalidModelIdentity(conn net.Conn, providerID, assignedID string) {
	s.pool.MarkHashStatusIfSession(providerID, assignedID, pool.HashStatusInvalid)
	if session, ok := s.storedSessionFor(providerID, assignedID); ok {
		s.closeSession(session, CloseInvalidHello, "invalid_model_hash_identity")
		return
	}
	_ = conn.Close()
}

func (s *Server) logTelemetryDriftAlerts(alerts []pow.Alert) {
	for _, alert := range alerts {
		event := s.log.Warn().
			Str("event", pow.EventTelemetryDriftDetected).
			Str("signal", alert.Signal).
			Str("provider_id", alert.ProviderID).
			Str("assigned_id", alert.AssignedID).
			Str("model_id", alert.ModelID)
		if alert.LiveTPS > 0 || alert.BaselineTPS > 0 {
			event = event.
				Float64("live_tps", alert.LiveTPS).
				Float64("baseline_tps", alert.BaselineTPS).
				Float64("tps_threshold", alert.TPSThreshold)
		}
		if alert.HashStatus != "" {
			event = event.Str("hash_status", string(alert.HashStatus))
		}
		if alert.LiveModelHash != "" {
			event = event.Str("live_model_hash_prefix", prefixHex(alert.LiveModelHash, 8))
		}
		if alert.ExpectedArtifactHash != "" {
			event = event.Str("expected_artifact_hash_prefix", prefixHex(alert.ExpectedArtifactHash, 8))
		}
		if alert.OPoIPassRateWindow > 0 {
			event = event.
				Float64("opoi_pass_rate", alert.OPoIPassRate).
				Int("opoi_pass_rate_window", alert.OPoIPassRateWindow).
				Int("opoi_pass_count", alert.OPoIPassCount)
		}
		if alert.SwapDetected {
			event = event.Bool("swap_detected", true)
		}
		event.Msg("proof-of-weights telemetry drift detected")
	}
}

func prefixHex(value string, n int) string {
	value = strings.TrimSpace(value)
	if n <= 0 || len(value) <= n {
		return value
	}
	return value[:n]
}

func poolHardwareCapacity(summary *HardwareSummary) *pool.ProviderHardwareCapacity {
	if summary == nil {
		return nil
	}
	return &pool.ProviderHardwareCapacity{
		Chip:              summary.Chip,
		BandwidthGBPerSec: summary.BandwidthGBPerSec,
		NetworkPowerKW:    summary.NetworkPowerKW,
		GPUCoresTotal:     summary.GPUCoresTotal,
		CPUCoresTotal:     summary.CPUCoresTotal,
	}
}

func admitProvisionalLoopbackHTTP(allow bool, raw string) (string, bool) {
	if !allow {
		return "", false
	}
	return provisionalLoopbackHTTPEndpoint(raw)
}

func provisionalLoopbackHTTPEndpoint(raw string) (string, bool) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Scheme != "http" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return "", false
	}
	if u.Port() == "" || (u.Path != "" && u.Path != "/") {
		return "", false
	}
	host := strings.ToLower(u.Hostname())
	if host != "localhost" {
		addr, err := netip.ParseAddr(host)
		if err != nil || !addr.IsLoopback() {
			return "", false
		}
	}
	return "http://" + u.Host, true
}

// clampStateUpdateSlots applies the capacity ceiling to a state_update's
// optional slot pair and returns the max_concurrency it implies. state_update
// carries no max_concurrency, so the reference is the provider's LIVE
// (already ingest-clamped) cap. A slots_total above it is a raise (a CB
// self-check grant moving 1 row to 4, #2530 5.7): it is bounded by the
// operator ceiling, exactly what a heartbeat's own max_concurrency may claim,
// and raiseMax lifts the live cap with it, so slots_total never exceeds the
// MaxConcurrency the relay's admission check enforces (#764 audit R1). Absent
// (nil) fields stay absent — the clamp never materializes a value the
// provider did not send.
func (s *Server) clampStateUpdateSlots(providerID string, slotsTotal, slotsFree *int) (outTotal, outFree *int, raiseMax int) {
	ceiling := s.maxConcurrencyCeiling()
	if slotsTotal == nil && slotsFree == nil {
		return slotsTotal, slotsFree, 0
	}
	live, liveOK := s.pool.CurrentMaxConcurrency(providerID)
	if ceiling <= 0 {
		if slotsTotal != nil && liveOK && *slotsTotal > live {
			raiseMax = *slotsTotal
		}
		return slotsTotal, slotsFree, raiseMax
	}
	reference := ceiling
	if liveOK && live > 0 && live < reference {
		reference = live
	}
	if slotsTotal != nil && *slotsTotal > reference && reference < ceiling {
		reference = min(*slotsTotal, ceiling)
		raiseMax = reference
	}
	total, free := reference, reference
	if slotsTotal != nil {
		total = *slotsTotal
	}
	if slotsFree != nil {
		free = *slotsFree
	}
	clamped := pool.ClampCapacity(reference, total, free, reference)
	if clamped.SlotsTotal == total && clamped.SlotsFree == free {
		return slotsTotal, slotsFree, raiseMax
	}
	s.recordCapacityOverClaim(capacityPhaseStateUpdate)
	s.log.Warn().
		Str("event", EventProviderCapacityOverClaim).
		Str("provider_id", providerID).
		Str("phase", capacityPhaseStateUpdate).
		Int("reported_slots_total", total).
		Int("reported_slots_free", free).
		Int("ceiling", ceiling).
		Int("effective_slots_total", clamped.SlotsTotal).
		Int("effective_slots_free", clamped.SlotsFree).
		Msg("provider capacity claim exceeds the operator ceiling; clamped")
	outTotal, outFree = slotsTotal, slotsFree
	if slotsTotal != nil {
		v := clamped.SlotsTotal
		outTotal = &v
	}
	if slotsFree != nil {
		v := clamped.SlotsFree
		outFree = &v
	}
	return outTotal, outFree, raiseMax
}

func (s *Server) handleStateUpdate(providerID, assignedID string, payload []byte) {
	update, field, err := ParseStateUpdate(payload)
	if err != nil {
		s.log.Warn().Err(err).Str("field", field).Str("provider_id", providerID).Msg("invalid state_update")
		return
	}
	state := pool.State(update.State)
	if !validState(state) {
		s.log.Warn().Str("state", update.State).Str("provider_id", providerID).Msg("invalid provider state")
		return
	}
	// #1354 / SPEC-002 v1.6.0: observe-only warm-up probe — a state_update
	// `ready` is no longer clamped to `degraded` while a probe is in flight.
	// Trust/identity gates still constrain routing independently.
	// Issue #764: state_update is the THIRD provider-controlled capacity ingest
	// (after hello and heartbeat) — it writes SlotsFree/SlotsTotal straight onto
	// the pool entry. Leaving it unclamped would let a provider restore an
	// inflated free-slot count immediately after a clamped heartbeat, so the
	// ceiling applies here too.
	slotsTotal, slotsFree, raiseMax := s.clampStateUpdateSlots(providerID, update.MetricsSnapshot.SlotsTotal, update.MetricsSnapshot.SlotsFree)
	entry, ok := s.pool.ApplyStateUpdate(providerID, assignedID, pool.StateUpdate{
		State:               state,
		Reason:              update.Reason,
		SlotsFree:           slotsFree,
		SlotsTotal:          slotsTotal,
		RaiseMaxConcurrency: raiseMax,
		LastAutoupdateEvent: update.LastAutoupdateEvent,
		At:                  s.now(),
	})
	if !ok {
		s.log.Warn().Str("provider_id", providerID).Msg("state_update for unknown provider")
		return
	}
	s.recordAutoupdateOutcomeIfChanged(providerID, update.LastAutoupdateEvent, s.now())
	s.recordSupervisorEventIfChanged(providerID, update.LastSupervisorEvent, update.ServiceInstanceID,
		entry.ServingCapable(), s.now())
	if state == pool.StateReady {
		if timer, ok := s.timers.LoadAndDelete(providerID); ok {
			timer.(*time.Timer).Stop()
		}
	}
	s.log.Info().
		Str("provider_id", providerID).
		Str("state", string(entry.State)).
		Str("reason", update.Reason).
		Str("since", update.Since).
		Msg("provider state transition")
}

func (s *Server) markDegradedForWarmup(providerID, assignedID string) {
	s.pool.MarkState(providerID, assignedID, pool.StateDegraded)
	if timer, ok := s.timers.LoadAndDelete(providerID); ok {
		timer.(*time.Timer).Stop()
	}
	timer := time.AfterFunc(s.warmupFallback(), func() {
		// #1354 / SPEC-002 v1.6.0: the wake fallback promotes independently of the
		// admission observe-probe. The former `warmupGatePending` early-return here
		// deferred promotion to the (now-removed) blocking admission gate; keeping it
		// would strand a wake-degraded provider in `degraded` whenever an observe
		// probe was still in flight when the fallback fired.
		if s.pool.MarkState(providerID, assignedID, pool.StateReady) {
			s.log.Warn().Str("provider_id", providerID).Dur("timeout", s.warmupFallback()).Msg("warm_up timed out; allowing routing")
		}
		s.timers.Delete(providerID)
	})
	s.timers.Store(providerID, timer)
}

func (s *Server) handleDisconnect(providerID, assignedID string) {
	// SPEC-051-R015: a head or member session loss makes its group
	// unavailable before the next reservation.
	defer s.shardGroupSessionChanged(providerID)
	s.dropPrivacyPosture(providerID, assignedID)
	s.clearModelAdmissionBindingOnDisconnect(providerID, assignedID)
	s.clearWarmupGate(providerID, assignedID)
	s.clearRewardsTrustLookupFailure(providerID, assignedID)
	s.resetSupervisorDwellOnDisconnect(providerID)
	s.pruneIdlePrewarmLimits(s.now())
	binaryVersion := ""
	var conn net.Conn
	if session, ok := s.storedSessionFor(providerID, assignedID); ok {
		conn = session.conn
	}
	if provider, ok := s.pool.Resolve(providerID, assignedID); ok {
		provider.State = pool.StateUnavailable
		binaryVersion = provider.BinaryVersion
		s.rememberProviderSnapshot(provider)
	}
	if conn != nil {
		_ = s.takeCloseEvent(conn)
	}
	s.recordConnectionEvent(providerevents.Event{
		ProviderID:    providerID,
		SessionID:     assignedID,
		Kind:          providerevents.KindDisconnect,
		Outcome:       providerevents.OutcomeFailure,
		FailureReason: providerevents.ReasonProviderWebsocketDisconnected,
		AuthStage:     providerevents.AuthStagePostAuth,
		MessageFamily: providerevents.MessageFamilyNone,
		BinaryVersion: binaryVersion,
	})
	if session, ok := s.storedSessionFor(providerID, assignedID); ok {
		session.close()
		s.sessions.Delete(sessionKey(providerID, assignedID))
	}
	if s.pool.RemoveIfSessionState(providerID, assignedID, pool.StateDraining) {
		s.log.Info().Str("provider_id", providerID).Msg("draining provider removed after websocket close")
		return
	}
	if !s.pool.MarkState(providerID, assignedID, pool.StateUnavailable) {
		return
	}
	grace := s.disconnectGracePeriod()
	s.log.Warn().Str("provider_id", providerID).Dur("grace", grace).Msg("provider websocket disconnected")
	time.AfterFunc(grace, func() {
		if s.pool.RemoveIfSession(providerID, assignedID) {
			s.log.Warn().Str("provider_id", providerID).Msg("provider removed after disconnect grace period")
		}
	})
}

func (s *Server) handleProviderWriteFailure(session *providerSession, err error) {
	if session == nil {
		return
	}
	s.dropPrivacyPosture(session.providerID, session.assignedID)
	session.rekeyMu.Lock()
	exchange := session.rekey
	session.rekeyMu.Unlock()
	if exchange != nil && s.failTier2Rekey(session, session.providerID, session.assignedID, exchange, "write_failed", ErrRelayClosed) {
		return
	}
	s.clearWarmupGate(session.providerID, session.assignedID)
	_ = session.conn.Close()
	session.close()
	s.sessions.Delete(sessionKey(session.providerID, session.assignedID))
	if s.pool.MarkState(session.providerID, session.assignedID, pool.StateUnavailable) {
		s.log.Warn().
			Err(err).
			Str("provider_id", session.providerID).
			Str("assigned_id", session.assignedID).
			Msg("provider websocket write failed; marked unavailable")
	}
}

func (s *Server) monitorHeartbeat(providerID, assignedID string, conn net.Conn) {
	tick := s.cfg.FailoverTimeout() / 2
	if tick <= 0 {
		tick = time.Second
	}
	if tick > time.Second {
		tick = time.Second
	}
	ticker := time.NewTicker(tick)
	defer ticker.Stop()
	for range ticker.C {
		provider, ok := s.pool.Resolve(providerID, assignedID)
		if !ok {
			return
		}
		// Liveness is measured from the last inbound frame of ANY type, not
		// just heartbeats: a provider streaming a long inference response is
		// demonstrably alive even though it cannot emit heartbeats while its
		// single slot is busy. Fall back to LastHeartbeatAt for safety if a
		// provider predates activity tracking.
		last := provider.LastActivityAt
		if last.IsZero() {
			last = provider.LastHeartbeatAt
		}
		threshold := s.providerLivenessThreshold(provider)
		if s.now().Sub(last) <= threshold {
			continue
		}
		if s.providerHasActiveRelay(providerID, assignedID) {
			continue
		}
		s.log.Warn().
			Str("provider_id", providerID).
			Dur("gap", s.now().Sub(last)).
			Dur("threshold", threshold).
			Msg("provider inactive past threshold; closing websocket")
		s.recordConnectionEvent(providerevents.Event{
			ProviderID:    providerID,
			SessionID:     assignedID,
			Kind:          providerevents.KindHeartbeatStale,
			Outcome:       providerevents.OutcomeFailure,
			FailureReason: providerevents.ReasonHeartbeatStale,
			AuthStage:     providerevents.AuthStageLiveness,
			MessageFamily: providerevents.MessageFamilyNone,
			BinaryVersion: provider.BinaryVersion,
			Diagnostic:    "liveness_threshold_exceeded",
		})
		_ = conn.Close()
		return
	}
}

func (s *Server) providerReadTimeout(providerID, assignedID string) time.Duration {
	provider, ok := s.pool.Resolve(providerID, assignedID)
	if !ok {
		return s.cfg.HeartbeatMissThreshold()
	}
	if s.providerHasActiveRelay(providerID, assignedID) {
		return s.activeRelayReadTimeout(provider)
	}
	return s.providerLivenessThreshold(provider)
}

func (s *Server) extendProviderReadDeadlineForActive(provider pool.Provider) {
	session, ok := s.storedSessionFor(provider.ProviderID, provider.AssignedID)
	if !ok || !session.hasActive() {
		return
	}
	s.setReadDeadline(session.conn, s.activeRelayReadTimeout(provider))
}

func (s *Server) providerHasActiveRelay(providerID, assignedID string) bool {
	session, ok := s.storedSessionFor(providerID, assignedID)
	return ok && session.hasActive()
}

func (s *Server) activeRelayReadTimeout(provider pool.Provider) time.Duration {
	threshold := s.providerLivenessThreshold(provider)
	requestTimeout := time.Duration(s.cfg.Routing.RequestTimeoutS) * time.Second
	if requestTimeout > threshold {
		return requestTimeout
	}
	return threshold
}

// providerLivenessThreshold is the idle-socket reap bound. Every CLI honors
// pool.heartbeat_miss_threshold_s (SPEC-002 F-4). Dispatch write-probes stay
// the fail-fast path for dead sockets at buyer-hit time; this threshold only
// reaps silent half-open connections.
func (s *Server) providerLivenessThreshold(_ pool.Provider) time.Duration {
	return s.cfg.HeartbeatMissThreshold()
}

func validState(state pool.State) bool {
	switch state {
	case pool.StateReady, pool.StateBusy, pool.StateDegraded, pool.StateDraining, pool.StateUnavailable:
		return true
	default:
		return false
	}
}

func (s *Server) wakeGapThreshold() time.Duration {
	if ms := s.cfg.Pool.WakeGapThresholdMs; ms > 0 {
		return time.Duration(ms) * time.Millisecond
	}
	seconds := s.cfg.Pool.WakeGapThresholdS
	if seconds <= 0 {
		seconds = config.Default().Pool.WakeGapThresholdS
	}
	return time.Duration(seconds) * time.Second
}

func (s *Server) warmupFallback() time.Duration {
	seconds := s.cfg.Pool.WarmupFallbackS
	if seconds <= 0 {
		seconds = config.Default().Pool.WarmupFallbackS
	}
	return time.Duration(seconds) * time.Second
}

func (s *Server) disconnectGracePeriod() time.Duration {
	seconds := s.cfg.Pool.DisconnectGracePeriodS
	if seconds <= 0 {
		seconds = config.Default().Pool.DisconnectGracePeriodS
	}
	return time.Duration(seconds) * time.Second
}

func (s *Server) warmupGateTimeout() time.Duration {
	seconds := s.cfg.Pool.WarmupGateTimeoutS
	if seconds <= 0 {
		seconds = config.Default().Pool.WarmupGateTimeoutS
	}
	return time.Duration(seconds) * time.Second
}

func (s *Server) warmupGateMaxTokens() int {
	tokens := s.cfg.Pool.WarmupGateMaxTokens
	if tokens <= 0 {
		tokens = config.Default().Pool.WarmupGateMaxTokens
	}
	return tokens
}

func (s *Server) degradedBackoff() time.Duration {
	seconds := s.cfg.Pool.DegradedBackoffS
	if seconds <= 0 {
		seconds = config.Default().Pool.DegradedBackoffS
	}
	return time.Duration(seconds) * time.Second
}

func (s *Server) canaryInterval() time.Duration {
	seconds := s.cfg.Pool.CanaryIntervalS
	if seconds <= 0 {
		seconds = config.Default().Pool.CanaryIntervalS
	}
	return time.Duration(seconds) * time.Second
}

func (s *Server) canarySweepCadence() time.Duration {
	cadence := s.canaryInterval() / 10
	if cadence < time.Second {
		return time.Second
	}
	if cadence > 30*time.Second {
		return 30 * time.Second
	}
	return cadence
}

func (s *Server) canaryTimeout() time.Duration {
	seconds := s.cfg.Pool.CanaryTimeoutS
	if seconds <= 0 {
		seconds = config.Default().Pool.CanaryTimeoutS
	}
	return time.Duration(seconds) * time.Second
}

func (s *Server) canaryMaxTokens() int {
	tokens := s.cfg.Pool.CanaryMaxTokens
	if tokens <= 0 {
		tokens = config.Default().Pool.CanaryMaxTokens
	}
	return tokens
}

func (s *Server) canaryFailureThreshold() int {
	threshold := s.cfg.Pool.CanaryFailureThreshold
	if threshold <= 0 {
		threshold = config.Default().Pool.CanaryFailureThreshold
	}
	return threshold
}

func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	// HEAD returns the same status/headers as GET with no body (Go's server
	// discards the body for HEAD), so probes using curl -I / k8s / UptimeRobot
	// are not rejected with 405.
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", http.MethodGet+", "+http.MethodHead)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	providers := s.pool.Snapshot()
	compatibilityPolicy := s.compatibilitySetPolicy()
	compatibilityPolicyMode := compatibilityPolicyMode(compatibilityPolicy)
	compatibilityPolicyRevokedIDs := append([]string{}, compatibilityPolicy.RevokedIDs...)
	resp := struct {
		Status                   string `json:"status"`
		UptimeS                  int64  `json:"uptime_s"`
		PoolSize                 int    `json:"pool_size"`
		PoolReady                int    `json:"pool_ready"`
		PoolBusy                 int    `json:"pool_busy"`
		PoolDegraded             int    `json:"pool_degraded"`
		PoolDraining             int    `json:"pool_draining"`
		PoolUnavailable          int    `json:"pool_unavailable"`
		PoolPolicyReady          int    `json:"pool_policy_ready"`
		RequestsTotal            int    `json:"requests_total"`
		RequestsActive           int    `json:"requests_active"`
		Version                  string `json:"version"`
		RecommendedBinaryVersion string `json:"recommended_binary_version"`
		// RequiredBinaryVersion mirrors the hard admission floor so
		// `macprovider-cli doctor` can tell an operator WHY a build is being
		// closed with 4004 without inventing a new coordinator endpoint
		// (#767). Empty when no floor is configured. Like the recommendation
		// above it is NOT capability-gated. A floor is a rejection reason,
		// never an update target.
		RequiredBinaryVersion string `json:"required_binary_version,omitempty"`
		// TrustAuthorityDegraded is true when the hardware-trust revalidation
		// sweep has failed to read the trust store for trustSweepDegradedThreshold
		// consecutive ticks (issue #582 FIX C). It signals operators that active
		// gated sessions are being quarantined because trust can no longer be
		// verified — the bound on the sweep's fail-open. Always false when the
		// hardware-trust hello gate (and thus the sweep) is not enabled.
		TrustAuthorityDegraded        bool     `json:"trust_authority_degraded"`
		CompatibilityPolicyMode       string   `json:"compatibility_policy_mode"`
		CompatibilityPolicyTargetID   string   `json:"compatibility_policy_target_id,omitempty"`
		CompatibilityPolicyRevokedIDs []string `json:"compatibility_policy_revoked_ids"`
		// CompatibilityPolicyRevokedSignal tells release tooling this runtime
		// sends compatibility_set_revoked to exactly revoked sessions, so a
		// rollback (recommend older + revoke) moves them down (SPEC-020-R007).
		CompatibilityPolicyRevokedSignal bool `json:"compatibility_policy_revoked_signal,omitempty"`
		// NativeMTPCanaryBankReloads tells activation tooling that this
		// runtime moves the native-MTP canary challenge bank with a SIGHUP
		// release reload (SPEC-031-R033 v0.3.9), so an activation needs no
		// coordinator restart. NativeMTPCanaryBankReleaseID is the release of
		// the bank the canary holds; empty when the canary is off or has none.
		NativeMTPCanaryBankReloads   bool   `json:"native_mtp_canary_bank_reloads"`
		NativeMTPCanaryBankReleaseID string `json:"native_mtp_canary_bank_release_id,omitempty"`
		// NativeMTPCanaryBankSHA256 is the SHA-256 of the current bank's
		// exact bytes; activation tooling requires it to equal the served
		// /v1/native-mtp-selftest-bank bytes, so a stale bank under the same
		// release id never reports done.
		NativeMTPCanaryBankSHA256 string `json:"native_mtp_canary_bank_sha256,omitempty"`
		// BuyerUXConformanceReloads tells activation tooling that this
		// runtime applies routing.buyer_ux_conformance_path on SIGHUP
		// (SPEC-023 §16.11), so installing a record file needs no restart.
		// BuyerUXConformanceSHA256 is the SHA-256 of the record file in
		// force (empty when none is); BuyerUXConformanceRecords counts the
		// models it records.
		BuyerUXConformanceReloads bool   `json:"buyer_ux_conformance_reloads"`
		BuyerUXConformanceSHA256  string `json:"buyer_ux_conformance_sha256,omitempty"`
		BuyerUXConformanceRecords int    `json:"buyer_ux_conformance_records"`
	}{
		Status:   "ok",
		UptimeS:  int64(s.now().Sub(s.started).Seconds()),
		PoolSize: len(providers),
		Version:  s.version,
		// S-H1: NOT capability-gated, and it must stay that way. Legacy CLIs
		// (v1.8.30 sources) never read /healthz to drive an update; their
		// autoupdater is fed by the gated WebSocket hello_ack / auth_response
		// field above. Since #1737 this field is also the release a Mac
		// without GitHub installs (install.sh, SPEC-003-R003) or manually
		// updates to (SPEC-020-R006), so gating, renaming, or authenticating
		// it strands those Macs (SPEC-003-R004). Those CLIs still accept the
		// bytes only through the signed release checks.
		RecommendedBinaryVersion:      s.liveRecommendedBinaryVersion(),
		RequiredBinaryVersion:         strings.TrimSpace(s.cfg.CoordinatorAdvertisedVersion.RequiredBinaryVersion),
		TrustAuthorityDegraded:        s.trustAuthorityDegraded.Load(),
		CompatibilityPolicyMode:       compatibilityPolicyMode,
		CompatibilityPolicyTargetID:   compatibilityPolicy.TargetID,
		CompatibilityPolicyRevokedIDs: compatibilityPolicyRevokedIDs,
		// Repository mode is the only mode that revokes.
		CompatibilityPolicyRevokedSignal: compatibilityPolicyMode == "repository",
		NativeMTPCanaryBankReloads:       true,
		BuyerUXConformanceReloads:        true,
	}
	if status := s.buyerUXConformanceStatus.Load(); status != nil {
		resp.BuyerUXConformanceSHA256, resp.BuyerUXConformanceRecords = (*status)()
	}
	if s.cfg.Pool.NativeMTPCanary.Enabled {
		if bank := s.currentNativeMTPCanaryBank(); bank != nil {
			resp.NativeMTPCanaryBankReleaseID = bank.ReleaseID
			resp.NativeMTPCanaryBankSHA256 = bank.RawSHA256
		}
	}
	for _, p := range providers {
		switch p.State {
		case pool.StateReady:
			if providerPublishedReady(p) {
				resp.PoolReady++
			}
			if s.providerTier2PolicyEligible(p, s.tier2Config()) {
				resp.PoolPolicyReady++
			}
		case pool.StateBusy:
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
	_ = json.NewEncoder(w).Encode(resp)
}

func (s *Server) handlePoolz(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !s.authorizedOperator(r) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":{"message":"unauthorized","code":"invalid_operator_token"}}`))
		return
	}

	providers := s.pool.Snapshot()
	// SPEC-002-R011: one pool row per (provider, model) entry; a provider
	// without warm_models is one row, exactly its Snapshot value.
	entries := make([]pool.Provider, 0, len(providers))
	for _, p := range providers {
		entries = append(entries, pool.EntryViews(p)...)
	}
	for _, list := range [][]pool.Provider{providers, entries} {
		if !tier2.ModelHashActive(s.tier2Config()) {
			for i := range list {
				list[i].ModelHash = ""
				list[i].HashStatus = ""
			}
		} else {
			for i := range list {
				list[i].HashStatus = list[i].PinnedVerdict(s.verifyModelIdentity(providerIdentityRequest(list[i]))).Status
			}
		}
	}
	modelSet := map[string]struct{}{}
	summary := struct {
		TotalProviders int      `json:"total_providers"`
		Ready          int      `json:"ready"`
		InService      int      `json:"in_service"`
		PolicyReady    int      `json:"policy_ready"`
		TotalSlots     int      `json:"total_slots"`
		FreeSlots      int      `json:"free_slots"`
		Models         []string `json:"models"`
		// Issue #764 — additive per-binary_version TTFT/TPS + capacity
		// breakdown. New key only; the six fields above keep their shapes.
		ByBinaryVersion map[string]poolzVersionSegment `json:"by_binary_version"`
	}{TotalProviders: len(providers), ByBinaryVersion: poolzVersionSegments(providers, s.perf, s.now())}
	cfg := s.tier2Config()
	// The summary counts provider sessions; slot totals are the session's
	// own (the primary entry's), since entry slots are not additive
	// (SPEC-002-R011). Every entry's model is a served model.
	for _, p := range entries {
		if _, ok := modelSet[p.ModelID]; !ok {
			modelSet[p.ModelID] = struct{}{}
			summary.Models = append(summary.Models, p.ModelID)
		}
	}
	for _, p := range providers {
		// SPEC-015 §7 / TestProviderAuthV2ReceiptRotationCandidateWithout
		// StateUpdateDoesNotPublish: FreeSlots aggregates buyer-usable
		// capacity only, gated by providerPublishedReady, so a pending
		// rotation does NOT contribute. TotalSlots stays top-level because
		// it represents absolute fleet capacity for capacity planning.
		// The two summary fields have intentionally different semantics.
		if providerPublishedReady(p) {
			summary.Ready++
			summary.FreeSlots += p.SlotsFree
		}
		if s.publicInService(p) {
			summary.InService++
		}
		if s.providerTier2PolicyEligible(p, cfg) {
			summary.PolicyReady++
		}
		summary.TotalSlots += p.SlotsTotal
	}

	w.Header().Set("Content-Type", "application/json")
	type poolzReceiptPubkeyPrev struct {
		Pubkey    string `json:"pubkey"`
		RotatedAt int64  `json:"rotated_at"`
		ExpiresAt int64  `json:"expires_at"`
	}
	type poolzProvider struct {
		pool.Provider
		RoutingEligible   bool                    `json:"routing_eligible"`
		ServingEligible   bool                    `json:"serving_eligible"`
		InService         bool                    `json:"in_service"`
		CanaryFailCount   int                     `json:"canary_fail_count"`
		ReceiptPubkey     *string                 `json:"receipt_pubkey"`
		ReceiptPubkeyPrev *poolzReceiptPubkeyPrev `json:"receipt_pubkey_prev"`
		// SPEC-002 FR-O2 v1.6.31 measured-throughput fields.
		routing.ThroughputView
		// SPEC-002-R011 entry fields, present only on a provider that sent
		// warm_models.
		ServedModel string `json:"served_model,omitempty"`
		Primary     *bool  `json:"primary,omitempty"`
		WarmState   string `json:"warm_state,omitempty"`
	}
	now := s.now()
	poolz := make([]poolzProvider, 0, len(entries))
	for _, provider := range entries {
		var receiptPubkey *string
		if len(provider.ReceiptPubkey) > 0 {
			encoded := base64.StdEncoding.EncodeToString(provider.ReceiptPubkey)
			receiptPubkey = &encoded
		}
		var receiptPubkeyPrev *poolzReceiptPubkeyPrev
		if provider.ReceiptPubkeyPrev != nil && now.Before(provider.ReceiptPubkeyPrev.ExpiresAt) {
			receiptPubkeyPrev = &poolzReceiptPubkeyPrev{
				Pubkey:    base64.StdEncoding.EncodeToString(provider.ReceiptPubkeyPrev.Pubkey),
				RotatedAt: provider.ReceiptPubkeyPrev.RotatedAt.Unix(),
				ExpiresAt: provider.ReceiptPubkeyPrev.ExpiresAt.Unix(),
			}
		}
		poolz = append(poolz, poolzProvider{
			Provider:          provider,
			RoutingEligible:   s.publicRoutingEligible(provider),
			ServingEligible:   s.publicServingEligible(provider),
			InService:         s.publicInService(provider),
			CanaryFailCount:   provider.CanaryFailCount,
			ReceiptPubkey:     receiptPubkey,
			ReceiptPubkeyPrev: receiptPubkeyPrev,
			ThroughputView:    routing.ProviderThroughput(provider, s.perf, now),
		})
		if member, ok := provider.EntryMember(); ok {
			row := &poolz[len(poolz)-1]
			row.ServedModel = member.ModelID
			primary := member.Primary
			row.Primary = &primary
			row.WarmState = string(member.State)
		}
	}
	// SPEC-015 §M.4 — SPEC-002 v1.6 candidate annotation. The three
	// `catalog_*` fields are present iff the catalog is effectively
	// active: (a) Tier2Config.CatalogPath is configured, (b) the
	// catalog parsed cleanly, (c) its signature verified. The
	// `s.catalogRef().Active()` predicate captures all three.
	type poolzResponse struct {
		Pool             []poolzProvider `json:"pool"`
		Summary          any             `json:"summary"`
		CatalogID        *string         `json:"catalog_id,omitempty"`
		CatalogURL       *string         `json:"catalog_url,omitempty"`
		CatalogPubkeyURL *string         `json:"catalog_pubkey_url,omitempty"`
	}
	resp := poolzResponse{Pool: poolz, Summary: summary}
	if s.catalogRef().Active() {
		catalogID := s.catalogRef().CatalogID()
		if catalogID != "" {
			resp.CatalogID = &catalogID
			base := strings.TrimSpace(cfg.PublicCatalogBaseURL)
			if base == "" {
				// Fallback: derive from the inbound request host so a
				// verifier reading `/poolz` from the same coordinator
				// can resolve the URLs even when the operator hasn't
				// pinned a public base.
				if r.Host != "" {
					scheme := "https"
					if r.TLS == nil {
						scheme = "http"
					}
					base = scheme + "://" + r.Host
				}
			} else {
				base = strings.TrimRight(base, "/")
			}
			if base != "" {
				catalogURL := base + "/catalog/" + catalogID
				pubkeyURL := base + "/catalog/pubkey"
				resp.CatalogURL = &catalogURL
				resp.CatalogPubkeyURL = &pubkeyURL
			}
		}
	}
	_ = json.NewEncoder(w).Encode(resp)
}

func providerPublishedReady(p pool.Provider) bool {
	return p.State == pool.StateReady && p.CapacityEligible()
}

func (s *Server) providerTier2PolicyEligible(p pool.Provider, cfg config.Tier2Config) bool {
	if !providerPublishedReady(p) {
		return false
	}
	if !tier2.ConfigActive(cfg) {
		return true
	}
	if tier2.ModelHashActive(cfg) && tier2.IsHashPredicateFailure(p.PinnedVerdict(s.verifyModelIdentity(providerIdentityRequest(p))).Status, cfg.RequireHashVerified) {
		return false
	}
	if cfg.RequireEncryptedLeg && !p.EncryptedLeg {
		return false
	}
	if cfg.RequireAttestation && p.AttestationStatus != pool.AttestationStatusAttested {
		return false
	}
	return true
}

func (s *Server) handleBlacklist(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !s.authorizedOperator(r) {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": map[string]any{"message": "unauthorized", "code": "invalid_operator_token"}})
		return
	}
	var req struct {
		ProviderID string `json:"provider_id"`
		AssignedID string `json:"assigned_id"`
		Reason     string `json:"reason"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": map[string]any{"message": "invalid json", "code": "invalid_request"}})
		return
	}
	provider, ok := s.pool.Resolve(req.ProviderID, req.AssignedID)
	if !ok {
		id := req.ProviderID
		if id == "" {
			id = req.AssignedID
		}
		writeJSON(w, http.StatusNotFound, map[string]any{"error": map[string]any{"message": "provider " + id + " not in pool", "code": "provider_not_found"}})
		return
	}
	session, ok := s.sessionFor(provider.ProviderID, provider.AssignedID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": map[string]any{"message": "provider " + provider.ProviderID + " not in pool", "code": "provider_not_found"}})
		return
	}
	drainSent := true
	if err := session.send([]byte(`{"type":"drain"}`)); err != nil {
		drainSent = false
		s.log.Warn().Err(err).Str("provider_id", provider.ProviderID).Msg("drain write failed during blacklist")
	}
	s.pool.MarkState(provider.ProviderID, provider.AssignedID, pool.StateDraining)
	time.AfterFunc(time.Minute, func() {
		_ = session.conn.Close()
	})
	s.log.Warn().Str("provider_id", provider.ProviderID).Str("assigned_id", provider.AssignedID).Str("reason", req.Reason).Msg("provider blacklisted")
	writeJSON(w, http.StatusOK, map[string]any{
		"status":      "draining",
		"provider_id": provider.ProviderID,
		"assigned_id": provider.AssignedID,
		"drain_sent":  drainSent,
	})
}

// authorizedOperator returns true when the request's Bearer token
// matches the configured operator key. This guards HUMAN-ADMIN
// endpoints (`/poolz`, `/admin/blacklist`, `/admin/promote`,
// `/admin/reject`, `/admin/provisional`) and intentionally does NOT
// accept gateway_service_token: the codex security audit on PR #73
// (HIGH-1) flagged that admin endpoints accepting the service-token
// silently grant human-admin power to the gateway once the operator
// rotates the legacy operator_key. Operator-class endpoints are
// reachable only from a human operator's machine, so the legacy single
// credential is sufficient and the dual-credential bridge stays scoped
// to the `/internal/*` paths the gateway actually calls.
//
// Empty operator_key still means DENY (M1-5 / SECU-5 preserved). The
// service-to-service `/internal/*` paths under buyer.Server use the
// auth.GatewayInternalBearerMatches helper instead, which accepts the
// gateway_service_token ONLY after PR #87 item 3. Operator-only endpoints
// here keep the operator_key.
func (s *Server) authorizedOperator(r *http.Request) bool {
	if !auth.OperatorOnlyBearerMatches(r.Header, s.cfg.Auth.OperatorKey) {
		return false
	}
	s.log.Info().
		Str("event", "internal_bearer_accepted").
		Str("key", "operator_key").
		Str("path", r.URL.Path).
		Str("remote_addr", r.RemoteAddr).
		Msg("internal bearer accepted")
	return true
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	neg := n < 0
	if neg {
		n = -n
	}
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	if neg {
		i--
		b[i] = '-'
	}
	return string(b[i:])
}
