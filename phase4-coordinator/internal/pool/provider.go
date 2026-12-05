package pool

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"github.com/augstar/macprovider-coordinator/internal/artifactidentity"
	"log/slog"
	"math"
	"net"
	"strings"
	"sync"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/config"
)

type State string
type Tier string
type InferencePath string
type RecoveryReason string
type HashStatus string
type AttestationStatus string

// AuthState records HOW a provider session was admitted. The zero value
// (empty string) is intentionally "no special marking" so pre-FR-C9 providers
// and pinned-tier admissions don't need to set it explicitly. Bearer-validated
// sessions are trusted for routing. Self-minted sessions remain visible but are
// not money-path eligible until they return with a credential proof.
type AuthState string

const (
	StateReady       State = "ready"
	StateBusy        State = "busy"
	StateDegraded    State = "degraded"
	StateDraining    State = "draining"
	StateUnavailable State = "unavailable"

	TierPinned      Tier = "pinned"
	TierTrusted     Tier = "trusted"
	TierProvisional Tier = "provisional"
	TierRejected    Tier = "rejected"

	InferencePathHTTPForwarding InferencePath = "http_forwarding"
	InferencePathWSTunneled     InferencePath = "ws_tunneled"

	RecoveryReasonBreaker         RecoveryReason = "breaker"
	RecoveryReasonProviderFailure RecoveryReason = "provider_failure"
	RecoveryReasonCanary          RecoveryReason = "canary"
	RecoveryReasonOperatorClear   RecoveryReason = "operator_clear"

	HashStatusVerified           HashStatus = "hash_verified"
	HashStatusMismatch           HashStatus = "hash_mismatch"
	HashStatusInvalid            HashStatus = "hash_invalid"
	HashStatusUncatalogued       HashStatus = "uncatalogued"
	HashStatusCatalogUnavailable HashStatus = "catalog_unavailable"

	AttestationStatusAttested    AttestationStatus = "attested"
	AttestationStatusFailed      AttestationStatus = "attestation_failed"
	AttestationStatusStale       AttestationStatus = "attestation_stale"
	AttestationStatusUnsupported AttestationStatus = "unsupported"
	AttestationStatusNotRequired AttestationStatus = "not_required"

	// AttestationTier values (see Provider.AttestationTier). A self-signed SE
	// key proves key custody, not hardware-rooted attestation — only
	// AttestationTierHardware may be surfaced as hardware-attested.
	AttestationTierSelfSigned = "self_signed"
	AttestationTierHardware   = "hardware"

	// AuthBearerValidated — connect arrived with a Bearer header that
	// auth.Store.ValidateToken matched. Post-flag-flip this is the
	// only admitted state.
	AuthBearerValidated AuthState = "bearer_validated"
	// AuthSelfMinted — connect arrived tokenless and the coordinator minted a
	// fresh provider_tokens row + returned the cleartext in the ack frame.
	// Provider can persist it and reconnect authenticated next time. The
	// current tokenless session is not routing or payout eligible.
	AuthSelfMinted AuthState = "self_minted"
	// AuthSelfMintedVerified is reserved for explicit proof-of-ownership
	// challenge completion. Today, the production path reaches equivalent
	// trust by reconnecting with the minted Bearer and becoming
	// AuthBearerValidated.
	AuthSelfMintedVerified AuthState = "self_minted_verified"
	// AuthBearerlessDuplicate — connect arrived tokenless for a
	// provider_id that already has an unrevoked token row in
	// provider_tokens (FR-C9.4 v0.8.3). The connection is admitted
	// (the v0.8.2 hard-reject was a deploy brick — see Entry 66) but
	// excluded from routing + billing + cannot evict an existing
	// session for the same provider_id. Operator MUST revoke the
	// stale row before the legitimate provider can reconnect cleanly.
	AuthBearerlessDuplicate AuthState = "bearerless_duplicate"
	// AuthMintFailed — FR-C9.1 mint attempted but a non-constraint DB
	// error occurred (transient infrastructure failure, not race-loss).
	// SPEC-003 v0.8.4 (fix-pass-5) marks the session distinctly from
	// the pre-FR-C9 / no-issuer empty state so /poolz observers can
	// distinguish "FR-C9 wanted to mint but the DB failed" from
	// "FR-C9 isn't enabled here." The wire treatment is fail-closed
	// (RejectTOFU) because admitting an empty-AuthState session as
	// fully routable would amplify a DB-error storm into a routing
	// admission DoS. See codex security audit MAJOR-1 on PR #69
	// fix-pass-4 + architect Recommended Followup 4.
	AuthMintFailed AuthState = "mint_failed"
)

// ToolSelectionCapability binds guarantees to the session's exact loaded model
// and adapter. It is a provider assertion; the buyer boundary also checks output.
type ToolSelectionCapability struct {
	ModelID    string   `json:"model_id"`
	Runtime    string   `json:"runtime"`
	Modes      []string `json:"modes"`
	Validation string   `json:"validation"`
	// SchemaProfiles names the parameters-schema classes the provider accepts
	// for guaranteed modes beyond the strict validator subset (SPEC-018 §3.11
	// v0.3.3). Absent means the strict subset only.
	SchemaProfiles []string `json:"schema_profiles,omitempty"`
}

// VisionRuntimeCapability is a provider assertion for a loaded vision runtime.
// Buyer routing additionally compares it with the operator qualification list;
// a model name or parser alone never authorizes image dispatch.
type VisionRuntimeCapability struct {
	ModelID               string `json:"model_id"`
	ModelHash             string `json:"model_hash"`
	ModelHashAlgorithm    string `json:"model_hash_algorithm"`
	WeightsManifestSHA256 string `json:"weights_manifest_sha256"`
	ProcessorDigest       string `json:"processor_digest"`
	Runtime               string `json:"runtime"`
	RuntimeRevision       string `json:"runtime_revision"`
	MediaProfile          string `json:"media_profile"`
}

type Provider struct {
	ToolSelectionCapabilities  []ToolSelectionCapability `json:"tool_selection_capabilities,omitempty"`
	VisionRuntimeCapabilities  []VisionRuntimeCapability `json:"vision_runtime_capabilities,omitempty"`
	ProbedCapabilities         []ProbedCapability        `json:"probed_capabilities,omitempty"`
	ProbedCapabilitiesReported bool                      `json:"-"`
	VerificationTier           string                    `json:"verification_tier,omitempty"`

	ProviderID              string  `json:"provider_id"`
	AssignedID              string  `json:"assigned_id"`
	Hostname                string  `json:"hostname"`
	ModelID                 string  `json:"model_id"`
	RuntimeSource           string  `json:"runtime_source,omitempty"` // SPEC-047 v0.1.6 hello adapter (mlx_cache/ollama_loopback); provider assertion, never dereferenced
	FleetCacheProtocol      int     `json:"fleet_cache_protocol,omitempty"`
	ModelParamsB            float64 `json:"model_params_b"`
	RAMGB                   int     `json:"ram_gb"`
	MaxContextTokens        int     `json:"max_context_tokens"`
	MaxConcurrency          int     `json:"max_concurrency"`
	SlotsFree               int     `json:"slots_free"`
	SlotsTotal              int     `json:"slots_total"`
	ThroughputTPSEstimate   float64 `json:"throughput_tps_estimate"`
	RequestsServedSinceLast int     `json:"-"`
	ThroughputTPSSinceLast  float64 `json:"-"`
	ModelLoadTimeMs         int64   `json:"model_load_time_ms,omitempty"`
	EndpointURL             string  `json:"endpoint_url"`
	Tier                    Tier    `json:"tier"`
	// AuthState records how the connect was admitted. Empty string
	// preserves pre-v0.8.3 behavior (routable, billable). Set to
	// AuthBearerlessDuplicate by the duplicate-tokenless admit path
	// in resolveProvisionalToken; set to AuthSelfMinted on a fresh
	// FR-C9.1 mint; set to AuthBearerValidated when the connect
	// carried a Bearer header that matched a stored token. The
	// Registry uses this to refuse evicting a routable session in
	// favor of a bearer-less duplicate; buyer routing + billing use
	// it to exclude bearer-less duplicates from money paths.
	AuthState AuthState `json:"auth_state,omitempty"`
	// AdmittedTokenHash is the SHA-256 hex of the provider token this
	// session was admitted on (the validated bearer, or the token minted
	// for it during admission). The token custody sweep closes the session
	// once that row is revoked (SPEC-003 FR-C9.4(f)). Never serialized.
	AdmittedTokenHash string `json:"-"`
	// DurableAdmissionIdentityVerified is true only when this session proved
	// custody of the pre-existing durable admission identity key. Generic
	// migration exemptions and first-time key enrollment do not set it.
	DurableAdmissionIdentityVerified bool          `json:"-"`
	InferencePath                    InferencePath `json:"inference_path"`
	AdmittedAt                       time.Time     `json:"admitted_at"`
	HTTPForwardingOnly               bool          `json:"http_forwarding_only,omitempty"`
	State                            State         `json:"state"`
	LastHeartbeatAt                  time.Time     `json:"last_heartbeat_at"`
	// LastActivityAt is the timestamp of the most recent inbound frame of any
	// kind (heartbeat OR in-flight inference response). The liveness monitor
	// uses this — not LastHeartbeatAt — so a provider actively streaming a
	// long generation is not closed for "missing" heartbeats it cannot send
	// while its single inference slot is busy.
	LastActivityAt time.Time `json:"last_activity_at"`
	// WS frames are stamped at receipt, so a restored seat remains
	// coordinator-owned until the Mac confirms ready with free seats.
	awaitingReadyOccupancy bool
	// ignoredLowerReadyReport records that one ready report lower than the
	// coordinator-owned count was already ignored while awaiting occupancy.
	// The next consecutive lower report is accepted, so a genuine capacity
	// drop is never ignored for more than one report.
	ignoredLowerReadyReport bool
	// Explicit thermal and queue-full signals block routing through restores.
	capacitySafetyHold bool
	// queueFullHold marks a capacitySafetyHold raised by a provider
	// error_queue_full refusal rather than thermal pressure. It clears on the
	// next forwarded completion: the Mac sends a chat's end frame before it
	// retires the chat, so the refusal means a seat is about to free, not that
	// the node is down (#1906).
	queueFullHold bool
	// forwardedInFlight is ConsumeForwardedSlot minus RestoreForwardedSlot.
	// While it is >0 the coordinator owns occupancy; a Mac slots_free=0 from
	// the still-running wave must not wipe a seat that just opened.
	forwardedInFlight     int
	ConnectedAt           time.Time  `json:"connected_at"`
	BinaryVersion         string     `json:"binary_version"`
	CompatibilitySetID    string     `json:"compatibility_set_id,omitempty"`
	ModelHash             string     `json:"model_hash,omitempty"`
	ModelHashAlgorithm    string     `json:"model_hash_algorithm,omitempty"`
	WeightsManifestSHA256 string     `json:"weights_manifest_sha256,omitempty"`
	WeightsHashAlgorithm  string     `json:"weights_manifest_algorithm,omitempty"`
	ExpectedModelHash     string     `json:"-"`
	HashStatus            HashStatus `json:"hash_status,omitempty"`
	// ArtifactIdentity is set only when the provider's named pair resolved
	// through the release-bound SPEC-023 §3.7 artifact feed (SPEC-010 v1.7
	// R007); it carries the matched member and the feed provenance the route
	// snapshot binds. Nil on the primary-row path and whenever the pair is
	// unverified. Session state, never wire-exported.
	ArtifactIdentity *artifactidentity.Binding `json:"-"`
	// IdentityPin is SPEC-010-R007(b)(c) session authority: the identity the
	// session FIRST verified for its model — the row's primary pair, or one
	// feed member — kept across every later verdict (mismatch, missing hash,
	// stale feed) and reset only when the model changes (warm swap, R006) or
	// the session is re-registered. Distinct from ArtifactIdentity, which is
	// the CURRENT verdict's binding. Session state, never wire-exported.
	IdentityPin  *IdentityPin `json:"-"`
	EncryptedLeg bool         `json:"encrypted_leg,omitempty"`
	// TrustedPoolV1 is the provider-side half of SPEC-042-R010 positive
	// pool-capability negotiation. Pool-selected traffic may route only to a
	// member whose current session advertised this capability; global traffic
	// remains unaffected.
	TrustedPoolV1 bool `json:"trusted_pool_v1,omitempty"`
	// CatalogMaterialHoldV1 records that this session's CLI advertised
	// tier2_capabilities.catalog_material_hold_v1: it holds its accepted
	// session through buyer_serving_hold=catalog_material_missing instead of
	// reconnecting (SPEC-001 v1.9.21, SPEC-022-R002 R-2.7).
	CatalogMaterialHoldV1 bool `json:"catalog_material_hold_v1,omitempty"`
	// RelayBlindSettlementReceiptV1 records that this session's initial-stage
	// auth_request advertised tier2_capabilities.relay_blind_settlement_receipt_v1
	// (SPEC-001-R005). Under SPEC-022 enforce only such a session is eligible
	// for relay-blind work (R-14.2).
	RelayBlindSettlementReceiptV1 bool `json:"relay_blind_settlement_receipt_v1,omitempty"`
	// ComputeScoreV1 records that this session advertised
	// tier2_capabilities.compute_score_v1: it runs SPEC-036 FR-21 scoring
	// jobs. Sessions without it are never chosen as scorers.
	ComputeScoreV1 bool `json:"compute_score_v1,omitempty"`
	// ComputeScoreReference records that this session advertised
	// tier2_capabilities.compute_score_reference: a scorer-only session
	// (SPEC-036 FR-26). It is never routable for buyer traffic and is
	// chosen as a reference scorer only when its operator is configured.
	ComputeScoreReference bool `json:"compute_score_reference,omitempty"`
	// ShardGroupHeadV1 records that this session advertised
	// tier2_capabilities.shard_group_head_v1: it is a SPEC-051 group head
	// and routes only while ShardGroupAvailable (SPEC-051-R015/R016).
	ShardGroupHeadV1 bool `json:"shard_group_head_v1,omitempty"`
	// ShardMemberV1 records that this session advertised
	// tier2_capabilities.shard_member_v1: a SPEC-051 member session, never
	// routable on its own (SPEC-051-R016).
	ShardMemberV1 bool `json:"shard_member_v1,omitempty"`
	// WSMaxMessageBytes is the advertised SPEC-001-R012 coordinator-to-provider
	// message limit (0 = not advertised: the legacy 1 MiB default applies).
	WSMaxMessageBytes int64 `json:"ws_max_message_bytes,omitempty"`
	// ShardGroupAvailable, ShardGroupEpoch, ShardGroupPoolModelID and
	// ShardGroupMembers are the coordinator-derived availability of this head
	// session's group, its latest accepted epoch, the pool model that epoch's
	// record names (SPEC-051-R016: the head routes only for it), and the
	// group's non-head members and spares (SPEC-051-R015). They are reset on
	// every session registration and never wire-exported.
	ShardGroupAvailable   bool                   `json:"-"`
	ShardGroupEpoch       uint64                 `json:"-"`
	ShardGroupPoolModelID string                 `json:"-"`
	ShardGroupMembers     []ShardGroupMemberView `json:"-"`
	// ComputeIntegritySuspended is set while the SPEC-036 FR-23 key for this
	// provider and its served model is failed. The registry recomputes it from
	// the suspension set on registration, model change and every set change.
	ComputeIntegritySuspended bool `json:"compute_integrity_suspended,omitempty"`
	// ComputeIntegrityPassing is set while the SPEC-036 key for this
	// provider and its served model currently has a passing verification
	// (SPEC-022 R-16.2a); recomputed with ComputeIntegritySuspended. Never
	// set while compute scoring is not running.
	ComputeIntegrityPassing bool `json:"-"`
	// Catalog admission captures the exact signed recommendation envelope that
	// was accepted for this live session. Deployment canaries use these fields
	// to distinguish a current catalog-aware provider from a legacy bridge
	// connection or a bounded previous-release admission.
	CatalogAdmissionMode   string `json:"catalog_admission_mode,omitempty"`
	CatalogReleaseID       string `json:"catalog_release_id,omitempty"`
	CatalogPolicyVersion   string `json:"catalog_policy_version,omitempty"`
	CandidateCatalogSHA256 string `json:"catalog_candidate_sha256,omitempty"`
	CatalogSignerKeyID     string `json:"catalog_signer_key_id,omitempty"`
	CandidateRowIdentity   string `json:"catalog_row_identity,omitempty"`
	// BYOM model-admission binding. These fields are coordinator-authored
	// settlement inputs for provider-supplied models; provider-reported model
	// names/catalog keys remain non-authoritative without a current admission
	// event that matches this tuple.
	ModelAdmissionCandidateID            string `json:"model_admission_candidate_id,omitempty"`
	ModelAdmissionCoordinatorEventID     string `json:"model_admission_coordinator_event_id,omitempty"`
	ModelAdmissionServedModelRef         string `json:"model_admission_served_model_ref,omitempty"`
	ModelAdmissionCatalogModelKey        string `json:"model_admission_catalog_model_key,omitempty"`
	ModelAdmissionDiscoveryDigestSHA256  string `json:"model_admission_discovery_digest_sha256,omitempty"`
	ModelAdmissionEvaluationDigestSHA256 string `json:"model_admission_evaluation_digest_sha256,omitempty"`
	// SPEC-047-R003 v0.1.5 coordinator-derived session-to-candidate binding
	// facts (never provider-asserted, never wire-exported): the bound row's
	// current `runtime_status`, the release generation the binding was last
	// validated under (route time requires it to equal the published one),
	// and the provider's binding generation at the last mutation.
	ModelAdmissionCatalogRowStatus           string `json:"-"`
	ModelAdmissionValidatedReleaseGeneration uint64 `json:"-"`
	ModelAdmissionBindingGeneration          uint64 `json:"-"`
	// ModelAdmissionPoolID and ModelAdmissionPoolModelID name the pool and
	// SPEC-042-R015 entry of a SPEC-047-R011 pool-scoped binding ("" for a
	// global binding). They are coordinator-derived and never wire-exported.
	ModelAdmissionPoolID      string `json:"-"`
	ModelAdmissionPoolModelID string `json:"-"`
	// ModelAdmissionSessionEpoch is a per-provider monotonic counter the
	// registry advances on every session replacement and on every change of
	// the session's identity facts (model id, reported pair, verdict, pin,
	// artifact binding, receipt key): a route attempt captures it at
	// evaluation and the coordinator's compare-and-insert requires it
	// unchanged, so identity drift that the drift path has not yet appended
	// still fails the attempt closed.
	ModelAdmissionSessionEpoch uint64 `json:"-"`
	// SPEC-015 v0.1.3 / SPEC-001 v1.6 — raw ed25519 public key bytes
	// populated from auth_request.provider_receipt_public_key when present.
	ReceiptPubkey []byte `json:"-"`
	// Previous receipt pubkey retained during the SPEC-015 rotation grace
	// window. /poolz owns the public JSON projection.
	ReceiptPubkeyPrev *ReceiptPubkeyPrevious `json:"-"`
	// PendingReceiptPubkey is a changed receipt key accepted during v2 auth but
	// not yet published to /poolz. The provider publishes it only after its
	// post-auth state_update, which the provider sends after local Keychain
	// commit.
	PendingReceiptPubkey []byte `json:"-"`
	// AttestationStatus is informational unless tier2.require_attestation is
	// enabled. The zero value represents a legacy provider with no claim.
	AttestationStatus AttestationStatus `json:"attestation_status,omitempty"`
	// CanaryFailCount is the current consecutive nonce-echo canary failure
	// count for this live session. Zero is omitted from generic Provider JSON
	// to preserve L-1 default wire compatibility; /poolz adds the field
	// explicitly for every provider.
	CanaryFailCount     int        `json:"canary_fail_count,omitempty"`
	CanaryLastCheckedAt *time.Time `json:"canary_last_checked_at,omitempty"`
	CanaryLastFailedAt  *time.Time `json:"canary_last_failed_at,omitempty"`
	// CanaryLastTTFTMS / CanaryLastSustainedTPS are the wall-time latency
	// metrics of the most recent completed canary probe. They are the only
	// coordinator-measured live TTFT/TPS signal (buyer relays are not timed
	// into the pool), so /poolz uses them for the per-binary_version
	// segmentation that isolates a slow backend build. Zero = never probed.
	CanaryLastTTFTMS       int     `json:"canary_last_ttft_ms,omitempty"`
	CanaryLastSustainedTPS float64 `json:"canary_last_sustained_tps,omitempty"`
	// BenchmarkQuarantined marks a provider that has no verified autotune
	// benchmark while the telemetry-drift quarantine gate is enabled. Absence
	// of a benchmark is a DISTINCT suspect bucket (issue #765): it is not proof
	// of misbehaviour, so the session stays admitted and operator-visible, but
	// it is fail-suspect rather than fail-open and receives no buyer traffic
	// until a benchmark exists. Always false when the gate is off.
	BenchmarkQuarantined bool `json:"benchmark_quarantined,omitempty"`
	// LastBuyerSuccessAt is the most recent coordinator-observed successful
	// buyer relay for this provider (HTTP 2xx / completed stream). Used by
	// FR-CAN23 observed-serving residual so a peer that never served buyers
	// cannot lift the last-provider floor. Omitted from wire JSON.
	LastBuyerSuccessAt  *time.Time      `json:"-"`
	LastAutoupdateEvent json.RawMessage `json:"last_autoupdate_event,omitempty"`
	// HardwareCapacity is live, provider-reported capacity metadata carried on
	// heartbeats for public aggregate stats. It is deliberately separate from
	// AttestationStatus and from verified stats hardware inventory: it can make
	// cores/bandwidth visible without claiming hardware attestation.
	HardwareCapacity *ProviderHardwareCapacity `json:"hardware_capacity,omitempty"`
	// SafetyTelemetry is the latest versioned provider-health observation
	// accepted on this session's heartbeat. /poolz exposes it to authenticated
	// operators so remote canaries can enforce queue, memory, thermal, restart,
	// and runtime invariants without a provider-local network route.
	SafetyTelemetry *ProviderSafetyTelemetry `json:"safety_telemetry,omitempty"`
	// Operator-only cache observations; never serialize on buyer surfaces.
	conversationCache        *ConversationCacheObservation
	conversationCacheHistory []ConversationCacheObservation
	// CBSelfCheck is the provider's latest SPEC-038 v0.3.15 on-device
	// continuous-batching self-check state, reported on heartbeats. It is
	// observability for operators and release canaries; routing still uses
	// the advertised slots and the pool concurrency ceiling.
	CBSelfCheck *ProviderCBSelfCheck `json:"cb_self_check,omitempty"`
	// EngineProfile is the provider's latest SPEC-001-R006 self-reported
	// engine profile; nil when absent or malformed. A routing prior only:
	// it never feeds admission, trust tier or settlement.
	// Not serialized with the provider; the admin provider listing exposes it.
	EngineProfile *EngineProfile `json:"-"`
	// Proof of Weights W2 — coordinator-side autotune admission cap derived
	// from latest verified hardware-evidence benchmarks. Empty/zero when
	// evidence observation is not wired or provider admitted before W2 rollout.
	MaxAdmittedModelKey string `json:"max_admitted_model_class,omitempty"`
	MaxAdmittedModelID  string `json:"max_admitted_model_id,omitempty"`
	MaxAdmittedMinRAMGB int    `json:"max_admitted_min_ram_gb,omitempty"`
	// AdmissionCeilingExcluded marks a live session whose mutable heartbeat
	// model_id is no longer within the autotune admission ceiling captured at
	// hello. The session stays operator-visible, but buyer routing and serving
	// capacity fail closed until the model/evidence revalidates.
	AdmissionCeilingExcluded bool `json:"admission_ceiling_excluded,omitempty"`
	// AdmissionEvidenceStale marks a live session whose admitted autotune
	// evidence could not be revalidated within the configured TTL. Kept
	// separate from AdmissionCeilingExcluded so a heartbeat that returns to an
	// in-ceiling model cannot clear a stale-evidence fail-closed verdict.
	AdmissionEvidenceStale bool `json:"admission_evidence_stale,omitempty"`
	// AdmissionSandboxed marks a strict hello-gate session that connected
	// without verified hardware evidence. The session remains visible and may
	// receive coordinator-owned probes, but it never receives buyer traffic or
	// counts as buyer-serving capacity until proof-of-weights re-gating clears
	// this flag from verified evidence.
	AdmissionSandboxed bool `json:"admission_sandboxed,omitempty"`
	// CatalogRecheckPending holds a just-registered catalog-bound session out
	// of routing until the coordinator re-checks its catalog row against the
	// active release (SPEC-023-R010). It never touches State, so drain,
	// blacklist, and trust fences keep their own semantics.
	CatalogRecheckPending bool `json:"-"`
	// HandshakeAckPending holds a just-registered session out of routing
	// until its hello_ack / auth_response v2 is enqueued. The provider
	// aborts a handshake whose next frame is anything other than the ack.
	HandshakeAckPending bool `json:"-"`
	// AdmissionSandboxCredentialBypassed is set only for sessions that entered
	// as sandbox-only and therefore did not receive newly minted durable
	// provider credentials. Gate-disable reloads must not auto-promote these
	// sessions; they need a reconnect or verified re-gating path before they can
	// become buyer-routable.
	AdmissionSandboxCredentialBypassed bool `json:"-"`
	// Admitted hardware-trust tuple (issue #582 FIX B). Captured at the hello
	// gate from the exact verified evidence that authorized this session, so the
	// bounded trust-revalidation sweep can re-check the SAME hardware tuple that
	// admitted the session — not merely "any active trust root for this
	// provider_id". This closes the gap where a second Mac (different
	// hardware_identity_hash, same provider_id) with an active root kept a
	// session alive after the root that actually admitted it was revoked/expired.
	// Empty when the hello gate is disabled (no trust checker wired).
	AdmittedHardwareIdentityHash string `json:"admitted_hardware_identity_hash,omitempty"`
	AdmittedChipNormalized       string `json:"admitted_chip_normalized,omitempty"`
	AdmittedUnifiedMemoryGB      int    `json:"admitted_unified_memory_gb,omitempty"`
	// Proof of Weights W3 — latest model-class OPoI probe outcome when a
	// per-model challenge bank with optional latency gates was used.
	// Omitted when only the global canary bank applies.
	ModelClassOPoIPass *bool `json:"model_class_opoi_pass,omitempty"`

	// SE attestation fields (Phase 1).
	// SEPublicKey holds the raw P-256 public key (64 bytes: 32 X || 32 Y) verified
	// during macprovider-se-p256-v1 auth. Nil when no SE attestation was presented.
	// Not exported in public JSON to avoid leaking key material; set by P1-B verifier.
	SEPublicKey []byte `json:"-"`
	// AttestationTier records the verified attestation strength.
	// Values: "" (legacy/none), "self_signed" (SE P-256 verified), "hardware" (MDA, Phase 3+).
	AttestationTier string `json:"attestation_tier,omitempty"`
	// LastSELivenessAt is the coordinator clock of the most recent successful SE liveness response.
	LastSELivenessAt *time.Time `json:"last_se_liveness_at,omitempty"`
	// SELivenessFailCount is the current consecutive SE liveness failure count.
	// Internal only — not serialised to JSON.
	SELivenessFailCount int `json:"-"`

	// Phase 3 — Live MDA proof cache.
	// MDACertChain holds the raw DER bytes of the Apple MDA certificate chain
	// (leaf first) obtained via MDM DeviceInformation attestation. Nil until
	// a live MDA round-trip completes.
	MDACertChain [][]byte `json:"-"`
	// MDAVerifiedAt is the coordinator clock at the last successful MDA
	// chain verification. Zero if no MDA proof is cached.
	MDAVerifiedAt time.Time `json:"-"`
	// MDABoundSEKeyHash is SHA256 of the SE public key used as the MDM
	// DeviceAttestationNonce when the cached MDA proof was obtained.
	// When the provider's SE key changes, this mismatch triggers a
	// proof refresh.
	MDABoundSEKeyHash []byte `json:"-"`
	// MDASerial is the hardware serial carried with the cached proof
	// (from the MDA leaf extension and/or durable mda_proofs.serial).
	// Used to re-check the current device binding before publishing
	// hardware tier from cache (R5-M2).
	MDASerial string `json:"-"`

	// SPEC-002 v1.3.5 §3.X.1 — populated from v2 auth_request initial-stage
	// supported_models[] per SPEC-010 v1.5 R-3.3.1; nil for the L-1 baseline.
	SupportedModels []string `json:"supported_models,omitempty"`
	// SPEC-002 v1.3.5 §3.X.2 — populated from publishes_supported_models per
	// SPEC-010 v1.5 R-3.3.2; gates /v1/status echo per §7.4 R-7.4.1.
	PublishesSupportedModels bool `json:"publishes_supported_models,omitempty"`
	// SPEC-002 v1.3.5 §3.X.4 — sticky last-heartbeat loading flag for the
	// §7.1 R-7.1.6 / §7.10 R-7.10.8 exactly-once operator_model_swap gate.
	LastLoadingState bool `json:"-"`
	// SPEC-002 v1.3.5 §7.10.2 R-7.10.6 — coordinator clock at the first
	// observed loading:true heartbeat; loading_window_ms is computed at
	// swap-completion emission.
	LoadingStartedAt time.Time `json:"-"`

	NativeMTPCanary *NativeMTPCanaryDiagnostics `json:"native_mtp_canary,omitempty"`

	// WarmModels is the session's SPEC-001-R016 warm set, primary first, as
	// the latest handshake or heartbeat reported it (SPEC-002-R011); nil for a
	// provider without one. The top-level model fields describe the primary.
	WarmModels []WarmModel `json:"-"`
	// ServedModelID is set only on a per-entry view (EntrySnapshot,
	// ResolveEntry) of a session with a warm set: the member that view
	// describes and that a dispatch to it names as served_model_id.
	ServedModelID string `json:"-"`
	// legacyDispatchModel and legacyDispatchOpen are the drain record: the
	// dispatches made with no served model while legacyDispatchModel was the
	// session's model, after a heartbeat made another model primary. Until
	// legacyDispatchOpen of them have ended, an empty-served ending names
	// legacyDispatchModel.
	legacyDispatchModel string
	legacyDispatchOpen  int
	// emptyServedOpen counts the session's own open dispatches consumed with
	// no served model; it seeds the drain record (drainEmptyServedLocked).
	emptyServedOpen int
	// notLoadedStrikes are the SPEC-002-R011 model_not_loaded strikes of the
	// session's warm-set entries per SanctionKey (RecordEntryNotLoaded).
	notLoadedStrikes map[string][]time.Time
	// warmPins are the further members' identity pins by SanctionKey
	// (WarmModel.identityPin), kept while a member stays declared.
	warmPins map[string]*IdentityPin
	// warmModelsRejected counts consecutive heartbeats whose warm_models was
	// rejected (keepWarmModelsLocked).
	warmModelsRejected int

	Tier2Session *Tier2Session `json:"-"`

	conn net.Conn
}

type NativeMTPCanaryDiagnostics struct {
	Offered                       bool      `json:"offered"`
	Status                        string    `json:"status,omitempty"`
	LastOutcome                   string    `json:"last_outcome,omitempty"`
	LastReason                    string    `json:"last_reason,omitempty"`
	TargetGeneration              uint64    `json:"target_generation,omitempty"`
	ProviderRevision              string    `json:"provider_revision,omitempty"`
	RuntimeRevision               string    `json:"runtime_revision,omitempty"`
	NativeMTPAdmissionTupleSHA256 string    `json:"native_mtp_admission_tuple_sha256,omitempty"`
	ServedSnapshotID              string    `json:"served_snapshot_id,omitempty"`
	NativeMTPRuntimeTupleSHA256   string    `json:"native_mtp_runtime_tuple_sha256,omitempty"`
	ChallengeBankSHA256           string    `json:"challenge_bank_sha256,omitempty"`
	ChallengeBankReleaseID        string    `json:"challenge_bank_release_id,omitempty"`
	ChallengeCorpusSHA256         string    `json:"challenge_corpus_sha256,omitempty"`
	ModelID                       string    `json:"model_id,omitempty"`
	ModelHash                     string    `json:"model_hash,omitempty"`
	ModelHashAlgorithm            string    `json:"model_hash_algorithm,omitempty"`
	TokenizerDigest               string    `json:"tokenizer_digest,omitempty"`
	ArtifactDigest                string    `json:"artifact_digest,omitempty"`
	ManifestDigest                string    `json:"manifest_digest,omitempty"`
	SidecarDigest                 string    `json:"sidecar_digest,omitempty"`
	ProviderBinarySHA256          string    `json:"provider_binary_sha256,omitempty"`
	RuntimeCDHash                 string    `json:"runtime_cdhash,omitempty"`
	CacheNamespace                string    `json:"cache_namespace,omitempty"`
	StateDigest                   string    `json:"state_digest,omitempty"`
	ProposalDepth                 int       `json:"proposal_depth,omitempty"`
	OfferedAt                     time.Time `json:"offered_at,omitempty"`
	LastCheckedAt                 time.Time `json:"last_checked_at,omitempty"`
	FreshUntil                    time.Time `json:"fresh_until,omitempty"`
	NextDueAt                     time.Time `json:"next_due_at,omitempty"`
	DisabledAt                    time.Time `json:"disabled_at,omitempty"`
	DisabledReason                string    `json:"disabled_reason,omitempty"`
	TupleDisableSentAt            time.Time `json:"tuple_disable_sent_at,omitempty"`
}

type NativeMTPTupleOfferUpdate struct {
	TargetGeneration              uint64
	ProviderRevision              string
	RuntimeRevision               string
	NativeMTPAdmissionTupleSHA256 string
	ServedSnapshotID              string
	NativeMTPRuntimeTupleSHA256   string
	ChallengeBankSHA256           string
	ChallengeBankReleaseID        string
	ChallengeCorpusSHA256         string
	ModelID                       string
	ModelHash                     string
	ModelHashAlgorithm            string
	TokenizerDigest               string
	ArtifactDigest                string
	ManifestDigest                string
	SidecarDigest                 string
	ProviderBinarySHA256          string
	RuntimeCDHash                 string
	CacheNamespace                string
	StateDigest                   string
	ProposalDepth                 int
	OfferedAt                     time.Time
}

type NativeMTPCanaryStatusUpdate struct {
	Status         string
	LastOutcome    string
	LastReason     string
	LastCheckedAt  time.Time
	FreshUntil     time.Time
	NextDueAt      time.Time
	DisabledAt     time.Time
	DisabledReason string
}

type AdmissionGateFlags struct {
	AdmissionCeilingExcluded bool
	AdmissionEvidenceStale   bool
	AdmissionSandboxed       bool
}

// ProviderCBSelfCheck mirrors the provider's `cb_self_check` heartbeat object.
type ProviderCBSelfCheck struct {
	Decision         string  `json:"decision"`
	ServedSlots      int     `json:"served_slots"`
	VerifiedK        int     `json:"verified_k"`
	Deferrals        int     `json:"deferrals"`
	ModelSHA256      *string `json:"model_sha256"`
	MetallibSHA256   *string `json:"metallib_sha256"`
	KernelIdentifier *string `json:"kernel_identifier"`
	HardwareClass    *string `json:"hardware_class"`
	OSBuild          *string `json:"os_build"`
	RuntimeBuild     *string `json:"runtime_build,omitempty"`
}

// SetCBSelfCheck records the self-check state carried on the heartbeat just
// applied for this provider session. Nil clears it.
func (r *Registry) SetCBSelfCheck(providerID string, selfCheck *ProviderCBSelfCheck) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if p, ok := r.providers[providerID]; ok {
		p.CBSelfCheck = cloneProviderCBSelfCheck(selfCheck)
	}
}

// EngineProfile mirrors the closed SPEC-001-R006 `engine_profile` heartbeat
// object (engine-profile-v1).
type EngineProfile struct {
	Version                string `json:"version"`
	EngineFamily           string `json:"engine_family"`
	CBGrantedSlots         int    `json:"cb_granted_slots"`
	NativeMTPActive        bool   `json:"native_mtp_active"`
	ChipClass              string `json:"chip_class"`
	RAMClassGB             int    `json:"ram_class_gb"`
	MaxStableContextTokens int    `json:"max_stable_context_tokens"`
}

// SetEngineProfile records the engine profile carried on the heartbeat just
// applied for this provider session. Nil clears it.
func (r *Registry) SetEngineProfile(providerID string, profile *EngineProfile) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if p, ok := r.providers[providerID]; ok {
		p.EngineProfile = cloneEngineProfile(profile)
	}
}

func cloneEngineProfile(in *EngineProfile) *EngineProfile {
	if in == nil {
		return nil
	}
	out := *in
	return &out
}

func cloneProviderCBSelfCheck(in *ProviderCBSelfCheck) *ProviderCBSelfCheck {
	if in == nil {
		return nil
	}
	out := *in
	for _, field := range []**string{&out.ModelSHA256, &out.MetallibSHA256, &out.KernelIdentifier, &out.HardwareClass, &out.OSBuild, &out.RuntimeBuild} {
		if *field != nil {
			value := **field
			*field = &value
		}
	}
	return &out
}

type ProviderSafetyTelemetry struct {
	SchemaVersion         int      `json:"schema_version"`
	ProviderID            string   `json:"provider_id"`
	ModelID               string   `json:"model_id"`
	ModelLoaded           bool     `json:"model_loaded"`
	RuntimeState          string   `json:"runtime_state"`
	HardwareTier          string   `json:"hardware_tier"`
	RequestsInFlight      int      `json:"requests_in_flight"`
	RequestsQueued        int      `json:"requests_queued"`
	MemoryRSSMB           int      `json:"memory_rss_mb"`
	MemoryCapacityMB      int      `json:"memory_capacity_mb"`
	MemoryPressure        string   `json:"memory_pressure"`
	ThermalState          string   `json:"thermal_state"`
	ThermallyThrottled    bool     `json:"thermally_throttled"`
	RestartCount          int      `json:"restart_count"`
	UptimeS               int      `json:"uptime_s"`
	CoordinatorConnected  bool     `json:"coordinator_connected"`
	CoordinatorSessionID  string   `json:"coordinator_session_id,omitempty"`
	CPUUtilizationPct     *float64 `json:"cpu_utilization_pct"`
	GPUUtilizationPct     *float64 `json:"gpu_utilization_pct"`
	GPUUtilizationScope   string   `json:"gpu_utilization_scope,omitempty"`
	PowerSource           string   `json:"power_source,omitempty"`
	BinaryVersion         string   `json:"binary_version,omitempty"`
	CompatibilitySetID    string   `json:"compatibility_set_id,omitempty"`
	ModelHash             string   `json:"model_hash,omitempty"`
	ModelHashAlgorithm    string   `json:"model_hash_algorithm,omitempty"`
	WeightsManifestSHA256 string   `json:"weights_manifest_sha256,omitempty"`
	WeightsHashAlgorithm  string   `json:"weights_manifest_algorithm,omitempty"`
	ObservationID         string   `json:"observation_id"`
	ObservedAt            string   `json:"observed_at"`
	ValidForMS            int      `json:"valid_for_ms"`
}

func cloneProviderSafetyTelemetry(in *ProviderSafetyTelemetry) *ProviderSafetyTelemetry {
	if in == nil {
		return nil
	}
	out := *in
	return &out
}

type ProviderHardwareCapacity struct {
	Chip              string  `json:"chip,omitempty"`
	BandwidthGBPerSec int64   `json:"bandwidth_gb_per_s,omitempty"`
	NetworkPowerKW    float64 `json:"network_power_kw,omitempty"`
	GPUCoresTotal     int     `json:"gpu_cores_total,omitempty"`
	CPUCoresTotal     int     `json:"cpu_cores_total,omitempty"`
}

const (
	MaxProviderHardwareChipBytes         = 120
	MaxProviderHardwareBandwidthGBPerSec = int64(10_000)
	MaxProviderHardwareNetworkPowerKW    = 10.0
	MaxProviderHardwareGPUCoresTotal     = 4_096
	MaxProviderHardwareCPUCoresTotal     = 1_024
)

func cloneProviderHardwareCapacity(in *ProviderHardwareCapacity) *ProviderHardwareCapacity {
	if in == nil {
		return nil
	}
	out := *in
	return sanitizeProviderHardwareCapacity(&out)
}

func sanitizeProviderHardwareCapacity(in *ProviderHardwareCapacity) *ProviderHardwareCapacity {
	if in == nil {
		return nil
	}
	out := *in
	out.Chip = strings.TrimSpace(out.Chip)
	if len([]byte(out.Chip)) > MaxProviderHardwareChipBytes {
		out.Chip = truncateUTF8Bytes(out.Chip, MaxProviderHardwareChipBytes)
	}
	if out.BandwidthGBPerSec < 0 {
		out.BandwidthGBPerSec = 0
	} else if out.BandwidthGBPerSec > MaxProviderHardwareBandwidthGBPerSec {
		out.BandwidthGBPerSec = MaxProviderHardwareBandwidthGBPerSec
	}
	if out.NetworkPowerKW < 0 || math.IsNaN(out.NetworkPowerKW) || math.IsInf(out.NetworkPowerKW, 0) {
		out.NetworkPowerKW = 0
	} else if out.NetworkPowerKW > MaxProviderHardwareNetworkPowerKW {
		out.NetworkPowerKW = MaxProviderHardwareNetworkPowerKW
	}
	if out.GPUCoresTotal < 0 {
		out.GPUCoresTotal = 0
	} else if out.GPUCoresTotal > MaxProviderHardwareGPUCoresTotal {
		out.GPUCoresTotal = MaxProviderHardwareGPUCoresTotal
	}
	if out.CPUCoresTotal < 0 {
		out.CPUCoresTotal = 0
	} else if out.CPUCoresTotal > MaxProviderHardwareCPUCoresTotal {
		out.CPUCoresTotal = MaxProviderHardwareCPUCoresTotal
	}
	if out.Chip == "" && out.BandwidthGBPerSec == 0 && out.NetworkPowerKW == 0 &&
		out.GPUCoresTotal == 0 && out.CPUCoresTotal == 0 {
		return nil
	}
	return &out
}

func cloneNativeMTPCanaryDiagnostics(in *NativeMTPCanaryDiagnostics) *NativeMTPCanaryDiagnostics {
	if in == nil {
		return nil
	}
	out := *in
	return &out
}

func truncateUTF8Bytes(s string, maxBytes int) string {
	if maxBytes <= 0 || len([]byte(s)) <= maxBytes {
		return s
	}
	last := 0
	for i := range s {
		if i > maxBytes {
			break
		}
		last = i
	}
	if last == 0 {
		return ""
	}
	return s[:last]
}

type Tier2Session struct {
	AEADSuite                      string
	ResponseChunkPlaintextEnvelope bool
	InBandAEADRekeyV1              bool
	C2PKey                         []byte
	P2CKey                         []byte
	C2PNonceBase                   []byte
	P2CNonceBase                   []byte
	C2PCounter                     uint64
	P2CCounter                     uint64
	P2CSeen                        map[uint64]struct{}
	RequestsDispatched             uint64
	KeyID                          string
	StartedAt                      time.Time
}

// ReplaceTier2Session atomically advances the encrypted-leg epoch for the
// currently registered assigned session. It cannot mutate a replacement
// connection or a stale rekey attempt because both the assigned ID and prior
// key ID must still match.
func (r *Registry) ReplaceTier2Session(providerID, assignedID, expectedKID string, next *Tier2Session) bool {
	if next == nil || next.KeyID == "" || next.KeyID == expectedKID || len(next.C2PKey) != 32 || len(next.P2CKey) != 32 || len(next.C2PNonceBase) != 4 || len(next.P2CNonceBase) != 4 {
		return false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID || r.sessions[assignedID] != p || p.Tier2Session == nil || p.Tier2Session.KeyID != expectedKID {
		return false
	}
	p.Tier2Session = next
	return true
}

type ReceiptPubkeyPrevious struct {
	Pubkey    []byte
	RotatedAt time.Time
	ExpiresAt time.Time
}

// RoutingEligible is the single authority on whether a session may receive
// buyer traffic and serve as a billing identity. It captures credential trust
// (was this session admitted with a credential we trust?) and slot
// availability — NOT Tier-2 hash enforcement, which is operator-configurable
// and lives in Tier-2-aware buyer code.
//
// SPEC-003 v0.8.3 FR-C9.4 — bearer-less duplicate sessions are registered in
// the pool (so they're operator-visible in /poolz) but excluded from routing.
// The provider on the other end thinks they're admitted but receives no buyer
// traffic and accrues no billing identity under the claimed provider_id. The
// legitimate holder of the token row remains routable.
//
// HashStatus filtering used to live here as a defense-in-depth gate. Fix-pass-4
// removed it: when Tier-2 hash enforcement is disabled, hash-mismatched
// providers must still route, and a non-config-aware predicate cannot model
// that. Buyer routing (chat completions, hard-pin) calls RoutingEligible()
// alongside tier2ProviderExcludedStatus to enforce hash policy. Catalog-aware
// deployments also keep metadata-free legacy bridge sessions operator-visible
// and temporarily routable only during the explicitly bounded migration
// window. Once strict admission is enabled or that deadline expires, those
// sessions become legacy and are excluded here. Catalog and health surfaces
// separately exclude pending receipt-key publication while preserving ready
// providers that are temporarily out of free slots. When the strict autotune
// hello gate is enabled, a heartbeat model outside the verified hello cap is an
// integrity violation and is excluded here even when it is the sole provider for
// that model.
func (p Provider) RoutingEligible() bool {
	return p.ListingEligible() && p.SlotsFree > 0
}

// ListingEligible is RoutingEligible without the free-slot term: every
// admission, trust, catalog, quarantine, safety-hold and SPEC-051 session
// gate, but not momentary saturation (all slots in flight). GET /v1/models
// lists a model while one of its providers passes it (SPEC-002 FR-B1), so a
// model whose providers are all busy stays discoverable; the request itself
// still gets the ordinary capacity answer from routing.
func (p Provider) ListingEligible() bool {
	// SPEC-051-R016: a member session is never routable on its own, and a
	// head session only while its group is available.
	if p.ShardMemberV1 || (p.ShardGroupHeadV1 && !p.ShardGroupAvailable) {
		return false
	}
	// SPEC-036 FR-26: a scorer-only session serves no buyer path.
	if p.ComputeScoreReference {
		return false
	}
	return p.shardMemberAdmissible()
}

// AtCapacity reports a provider that is not RoutingEligible only because of
// capacity: every slot is in flight, or a capacity hold (thermal pressure or an
// error_queue_full refusal, #1906) blocks routing while it keeps streaming its
// in-flight work. Every other routing gate still applies, so compute-integrity
// suspension, a pending catalog recheck or handshake ack, or an unavailable
// shard group is not at capacity. A provider with no slots is never full.
func (p Provider) AtCapacity() bool {
	if p.SlotsTotal <= 0 || p.RoutingEligible() {
		return false
	}
	p.SlotsFree = p.SlotsTotal
	p.capacitySafetyHold = false
	p.queueFullHold = false
	return p.RoutingEligible()
}

// ShardMemberInService reports a SPEC-051 member session that passes every
// member gate apart from capacity, as AtCapacity does for a routable session:
// a thermal or queue-full hold does not make a member unhealthy.
func (p Provider) ShardMemberInService() bool {
	if !p.ShardMemberV1 {
		return false
	}
	p.capacitySafetyHold = false
	p.queueFullHold = false
	return p.shardMemberAdmissible()
}

// InService is the one definition of a provider serving buyers for public
// health surfaces (#2371): routable now, or at capacity. A busy provider is in
// service; free capacity is reported separately. Buyer routing keeps
// RoutingEligible.
func (p Provider) InService() bool {
	return p.RoutingEligible() || p.AtCapacity()
}

// ShardGroupMemberView is one non-head member or spare of an available
// SPEC-051 group, as the routing gates of SPEC-051-R028 read it.
type ShardGroupMemberView struct {
	ProviderID string
	// AssignedID is the member session the evaluation saw; empty for a spare
	// without a live member session.
	AssignedID    string
	BinaryVersion string
	// Spare marks a spare: it must be a pool member (it may replace a stage)
	// but its binary floor is checked when a new epoch makes it active.
	Spare bool
}

// ShardMemberAdmissible is RoutingEligible without the SPEC-051 session
// exclusions and without free-slot capacity: every routing-state gate a single
// provider must pass, applied to a group member or head when the coordinator
// evaluates group availability (SPEC-051-R015 condition 4).
func (p Provider) ShardMemberAdmissible() bool {
	return p.shardMemberAdmissible()
}

func (p Provider) shardMemberAdmissible() bool {
	if p.AuthState == AuthBearerlessDuplicate || p.AuthState == AuthSelfMinted {
		return false
	}
	if p.CatalogAdmissionMode == "legacy" || p.CatalogAdmissionMode == "update_bridge" {
		return false
	}
	if len(p.PendingReceiptPubkey) > 0 {
		return false
	}
	if p.BenchmarkQuarantined {
		return false
	}
	// SPEC-036 FR-25: a confirmed compute-integrity failure removes this
	// provider from routing for the model it serves.
	if p.ComputeIntegritySuspended {
		return false
	}
	// SPEC-036 FR-26: a scorer-only session is never a group member or head.
	if p.ComputeScoreReference {
		return false
	}
	if p.AdmissionCeilingExcluded || p.AdmissionEvidenceStale || p.AdmissionSandboxed || p.CatalogRecheckPending || p.HandshakeAckPending {
		return false
	}
	return (p.State == StateReady || p.State == StateBusy) && !p.capacitySafetyHold
}

// PoolExternalRuntimeRoutingEligible is RoutingEligible without the SPEC-032
// FR-HG8 admission_sandboxed term. It is the separate pool-scoped predicate of
// SPEC-042-R005 site (2) / SPEC-032-R004: only a SPEC-042 pool route that has
// already established the SPEC-042-R004 runtime-allowlist predicate may use
// it, and the sandbox flag itself stays set. RoutingEligible keeps its global
// answer for every other caller.
func (p Provider) PoolExternalRuntimeRoutingEligible() bool {
	p.AdmissionSandboxed = false
	return p.RoutingEligible()
}

// ServingCapable reports whether an admitted provider is still part of the
// network's buyer-serving capacity. Unlike RoutingEligible it deliberately
// ignores transient free-slot availability: a busy provider remains serving
// capable while finishing buyer work, but cannot receive another route until
// a slot becomes free. Trust, catalog admission, rotation, health, Tier-2, and
// quota gates still apply at their respective call sites.
func (p Provider) ServingCapable() bool {
	if p.AuthState == AuthBearerlessDuplicate || p.AuthState == AuthSelfMinted {
		return false
	}
	if p.CatalogAdmissionMode == "legacy" || p.CatalogAdmissionMode == "update_bridge" {
		return false
	}
	if len(p.PendingReceiptPubkey) > 0 {
		return false
	}
	if p.BenchmarkQuarantined {
		return false
	}
	if p.AdmissionCeilingExcluded || p.AdmissionEvidenceStale || p.AdmissionSandboxed {
		return false
	}
	return p.State == StateReady || p.State == StateBusy
}

// CapacityEligible is retained for existing capacity/statistics call sites.
// New buyer-serving verdicts should use ServingCapable so they do not imply
// that a currently busy provider is immediately RoutingEligible.
func (p Provider) CapacityEligible() bool {
	// SPEC-036 FR-26: a scorer-only session is no buyer-serving capacity.
	return p.ServingCapable() && !p.ComputeScoreReference
}

// SlotQueueEligible reports a serving provider that may regain a seat while
// buyers wait. A safety hold prevents routing, not waiting for recovery.
func (p Provider) SlotQueueEligible() bool {
	// SPEC-036 FR-25: a suspended model serves no buyer path, including the
	// slot queue; nor does a scorer-only session (FR-26).
	if p.ComputeIntegritySuspended || p.ComputeScoreReference {
		return false
	}
	return p.ServingCapable() && p.SlotsTotal > 0 && (p.SlotsFree == 0 || p.capacitySafetyHold)
}

func (p Provider) IsWSTunneled() bool {
	return p.InferencePath == InferencePathWSTunneled && !p.HTTPForwardingOnly
}

// SortKey returns the stable per-provider identity string used by
// the routing pipeline as a map key (e.g. for `excluded` sets, per-
// candidate score maps, and faulted-route tracking). The format is
// `<ProviderID>/<AssignedID>` so two providers that share a model+
// endpoint but were issued different AssignedIDs by the session
// manager remain distinct.
//
// Centralised here in #266 T3a — pre-T3a both `buyer.routeKey` and
// `routing.providerSortKey` derived the same string in parallel,
// and `startRecoveryProbe` had its own inline concat. A single
// pool method eliminates the divergence trap (R1 ARCH-L1 audit
// finding on PR #273).
//
// PRECONDITION: ProviderID MUST NOT contain "/", otherwise the
// delimiter is ambiguous and two different (ProviderID, AssignedID)
// pairs could collide on the same key. The invariant is enforced at
// every registration site by `config.ValidateProviderID` (issue
// #274). AssignedID is a coordinator-issued UUID and similarly may
// not contain "/"; if the AssignedID format ever changes, this
// docstring AND the key encoding must be revisited.
//
// A per-entry view of a warm-set session (SPEC-002-R011) appends
// `#<case-folded ServedModelID>`, so each (provider, model) entry is its own
// routing candidate. The provider-ID grammar and the UUID AssignedID both
// exclude "#", so the first "#" always starts the model.
func (p Provider) SortKey() string {
	key := p.ProviderID + "/" + p.AssignedID
	if p.ServedModelID != "" {
		key += "#" + warmModelKey(p.ServedModelID)
	}
	return key
}

type Registry struct {
	conversationCaches map[string]retainedConversationCache
	mu                 sync.RWMutex
	providers          map[string]*Provider
	sessions           map[string]*Provider
	endpoints          map[string]config.ProviderConfig
	// buyerServing, when set, decides whether a provider passes the coordinator's
	// REQUEST-INDEPENDENT buyer-routability gates (RoutingEligible + transport-
	// reachable + positive context window + not Tier-2-excluded) for the FR-CAN22
	// last-provider floor and the redundancy count. Injected by the ws layer via
	// SetBuyerServingPredicate because the transport (session) and Tier-2 gates need
	// state/config outside the pool package. Request-dependent context/quota are NOT
	// evaluated (deferred to FR-CAN23 — see canaryBuyerServing). Nil falls back to
	// RoutingEligible + positive context (omitting the ws-only transport/Tier-2
	// gates) — used only in registry unit tests; production injects the full
	// predicate so a busy, negative-slot, transport-unreachable, or Tier-2-excluded
	// peer cannot falsely lift the floor and empty the real routable pool.
	buyerServing func(Provider) bool
	// seenModelsByProvider tracks the model IDs ever reported by each
	// currently-connected provider. M2-5 / PERF-5: previously a single
	// registry-wide `seenModels map[string]struct{}` accumulated forever
	// (no cleanup on provider removal); per the 2026-06-10 audit it could
	// outgrow the pool unboundedly. Now keyed by providerID and dropped
	// on RemoveIfSession / RemoveIfSessionState, with a per-provider cap
	// to bound a single provider's contribution.
	seenModelsByProvider map[string]map[string]struct{}
	// sessionEpochs is the per-provider session identity epoch (see
	// Provider.ModelAdmissionSessionEpoch); it survives session replacement.
	sessionEpochs map[string]uint64
	// seenModelsLifetime is the SPEC-002 v1.4.1 § 7.2 pool-lifetime
	// model history: any model id ever advertised during this coordinator
	// process lifetime, retained even after the advertising provider
	// disconnects. Issue #185: the M2-5 cleanup of seenModelsByProvider
	// on provider disconnect inadvertently shrank `ModelKnown`'s answer
	// to "currently-connected only", which made cold-start races (only
	// provider for a model disconnects, buyer asks for that model)
	// return 404 model_not_found instead of the spec-mandated 503
	// no_provider_available. seenModelsLifetime is append-only within a
	// hard cap (maxSeenModelsLifetime) so the PERF-5 memory bound
	// still holds — beyond cap, further model ids are silently dropped,
	// which degrades cold-start races to the legacy 404 behavior for
	// rare/transient models without crashing.
	seenModelsLifetime map[string]struct{}
	// lifetimeContribByProvider tracks how many DISTINCT model ids a
	// given provider_id has contributed to seenModelsLifetime over
	// the entire coordinator process lifetime — NOT reset on session
	// replacement or disconnect. This bounds churn-via-reconnect: a
	// malicious provider cannot consume the lifetime cap by repeatedly
	// disconnecting and reconnecting with new model ids. Capped per
	// provider at maxLifetimeContribPerProvider (4x the per-session
	// budget). ISS-185 R2 security-lane MAJOR.
	lifetimeContribByProvider map[string]int
	// lifetimeCapWarnedOnce gates the warn-log so the operator gets
	// one signal at first cap exhaustion, not per-heartbeat spam.
	lifetimeCapWarnedOnce bool
	// lifetimeCapDroppedCount counts model-id inserts that were
	// dropped because seenModelsLifetime was at cap. Exposed via
	// LifetimeCapStats() so explorer / metrics can scrape it; nonzero
	// = either runaway provider churn or a legitimate catalog larger
	// than expected.
	lifetimeCapDroppedCount uint64
	breakerFaults           map[string][]time.Time
	recoveryHolds           map[string]recoveryHold
	canarySanctions         map[string]canarySanction
	lastBreakerRecoveries   map[string]time.Time
	hashVerifier            HeartbeatHashVerifier
	modelIdentityVerifier   ModelIdentityVerifier
	modelIdentityResolver   ModelIdentityResolver
	sanctionResolver        SanctionResolver
	swapEmitter             SwapEventEmitter
	receiptRotationEmitter  ReceiptRotationEventEmitter

	// computeIntegritySuspended is the SPEC-036 FR-25 set of failed
	// (provider_id, SanctionKey) keys.
	computeIntegritySuspended map[string]map[string]struct{}
	// computeIntegrityPassing is the set of (provider_id, SanctionKey) keys
	// whose verification is currently passing.
	computeIntegrityPassing map[string]map[string]struct{}
}

// maxSeenModelsPerProvider caps the seenModelsByProvider inner set so a
// single misbehaving provider can't blow up memory. 32 is several orders
// of magnitude above legitimate use (a real provider serves 1-2 models
// at a time); reaching this cap silently drops further model IDs.
// M2-5 / PERF-5.
const maxSeenModelsPerProvider = 32

// maxSeenModelsLifetime caps the pool-lifetime model-id accumulator that
// implements SPEC-002 § 7.2's 404-vs-503 distinction. 4096 is several
// orders of magnitude above any realistic mac-provider catalog — most
// deployments serve 5-50 distinct model ids — so reaching the cap means
// a buggy provider is churning model ids. At the cap further inserts
// are dropped (logged via warn-once + counter), which degrades cold-
// start races to the legacy 404 behavior for the dropped ids without
// unbounded growth. Issue #185 / SPEC-002 § 7.2 + PERF-5 / 2026-06-10
// audit reconciliation.
const maxSeenModelsLifetime = 4096

// maxModelIDByteLen bounds the size of a single model_id string that
// gets persisted into the lifetime / per-provider seen-model maps.
// ISS-185 R1 security-lane CRITICAL: without this bound a provider
// could advertise very-large model_id strings and force the
// coordinator to retain them in seenModelsLifetime for the process
// lifetime, since `requireString` in
// phase4-coordinator/internal/ws/messages.go does not byte-cap the
// raw string. 256 bytes aligns with the existing `supported_models`
// byte cap precedent and is several KB above realistic model ids
// (e.g. "mlx-community/Qwen3-32B-4bit" is 28 bytes). Oversize ids
// are not persisted; routing requests for them fall through to the
// "never seen" 404 path.
const maxModelIDByteLen = 256

// maxLifetimeContribPerProvider bounds how many DISTINCT model ids
// a single provider_id can contribute to seenModelsLifetime over
// the entire coordinator process lifetime, surviving disconnect and
// session replacement. This bounds churn-via-reconnect by a
// malicious provider while keeping the per-session attribution map
// (seenModelsByProvider, capped at maxSeenModelsPerProvider = 32)
// free to fill independently each session. 128 is 4x the per-session
// cap — generous enough that a legitimate provider rebooting many
// times across the process lifetime won't be capped, but tight
// enough that one malicious provider cannot consume more than
// 128/4096 ≈ 3% of total lifetime budget. ISS-185 R2 security-lane
// MAJOR (per-provider gating must survive reconnect).
const maxLifetimeContribPerProvider = 128

// ReceiptRotationGrace is the SPEC-015 overlap window during which buyers may
// validate receipts signed by the previous provider receipt key.
const ReceiptRotationGrace = 7 * 24 * time.Hour

type recoveryHold struct {
	assignedID string
	reason     RecoveryReason
}

type canarySanction struct {
	failCount     int
	lastCheckedAt *time.Time
	lastFailedAt  *time.Time
}

type CanarySanctionSnapshot struct {
	ProviderID    string
	FailCount     int
	LastCheckedAt *time.Time
	LastFailedAt  *time.Time
}

func NewRegistry(providers []config.ProviderConfig, opts ...RegistryOption) *Registry {
	endpoints := make(map[string]config.ProviderConfig, len(providers))
	for _, p := range providers {
		endpoints[p.ProviderID] = p
	}
	r := &Registry{
		providers:                 map[string]*Provider{},
		sessions:                  map[string]*Provider{},
		endpoints:                 endpoints,
		seenModelsByProvider:      map[string]map[string]struct{}{},
		sessionEpochs:             map[string]uint64{},
		seenModelsLifetime:        map[string]struct{}{},
		lifetimeContribByProvider: map[string]int{},
		breakerFaults:             map[string][]time.Time{},
		recoveryHolds:             map[string]recoveryHold{},
		canarySanctions:           map[string]canarySanction{},
		lastBreakerRecoveries:     map[string]time.Time{},
		computeIntegritySuspended: map[string]map[string]struct{}{},
	}
	for _, opt := range opts {
		opt(r)
	}
	return r
}

func (r *Registry) LoadCanarySanctions(snapshots []CanarySanctionSnapshot) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, snapshot := range snapshots {
		if strings.TrimSpace(snapshot.ProviderID) == "" || snapshot.FailCount <= 0 {
			continue
		}
		r.canarySanctions[snapshot.ProviderID] = canarySanction{
			failCount:     snapshot.FailCount,
			lastCheckedAt: cloneTimePtr(snapshot.LastCheckedAt),
			lastFailedAt:  cloneTimePtr(snapshot.LastFailedAt),
		}
	}
}

func (r *Registry) CanarySanctions() []CanarySanctionSnapshot {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]CanarySanctionSnapshot, 0, len(r.canarySanctions))
	for providerID, sanction := range r.canarySanctions {
		out = append(out, CanarySanctionSnapshot{
			ProviderID:    providerID,
			FailCount:     sanction.failCount,
			LastCheckedAt: cloneTimePtr(sanction.lastCheckedAt),
			LastFailedAt:  cloneTimePtr(sanction.lastFailedAt),
		})
	}
	return out
}

// ClearCanarySanction removes coordinator-owned canary failure state for a
// provider after an authenticated operator recovery action. A live session is
// deliberately left in its current state; a fresh reconnect + warmup must
// prove it routable again.
func (r *Registry) ClearCanarySanction(providerID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()

	_, hadPersistedSanction := r.canarySanctions[providerID]
	delete(r.canarySanctions, providerID)

	hadRuntimeState := false
	p := r.providers[providerID]
	if p != nil {
		hadRuntimeState = p.CanaryFailCount > 0 || p.CanaryLastFailedAt != nil
		p.CanaryFailCount = 0
		p.CanaryLastFailedAt = nil
	}
	if hold, held := r.recoveryHolds[providerID]; held && hold.reason == RecoveryReasonCanary {
		hadRuntimeState = true
		if p != nil && p.AssignedID == hold.assignedID && p.State == StateDegraded {
			// Keep this exact session unroutable until reconnect + warmup proves
			// it healthy. Converting the reason also makes repeated operator
			// clears idempotent.
			r.recoveryHolds[providerID] = recoveryHold{
				assignedID: hold.assignedID,
				reason:     RecoveryReasonOperatorClear,
			}
		} else {
			delete(r.recoveryHolds, providerID)
		}
	}
	return hadPersistedSanction || hadRuntimeState
}

func cloneTimePtr(t *time.Time) *time.Time {
	if t == nil {
		return nil
	}
	cloned := *t
	return &cloned
}

func (r *Registry) Endpoint(providerID string) (config.ProviderConfig, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	p, ok := r.endpoints[providerID]
	return p, ok
}

// Register installs a provider session, replacing any prior session
// for the same provider_id. Returns (oldConn, registered):
//
//   - registered==true: session installed; oldConn is the displaced
//     connection (nil if no prior session existed) and the caller
//     SHOULD close it after the new ack frame is written.
//
//   - registered==false: registration was REFUSED. Caller MUST NOT
//     proceed and MUST close `conn` with CloseInvalidToken /
//     "invalid_token". This branch fires on three SPEC-003 v0.8.4 FR-C9.4
//     defense layers:
//
//     1. **Bearer-less duplicate rule (fix-pass-3):** an incoming
//     AuthBearerlessDuplicate is refused whenever a session already
//     exists for the same provider_id — no incoming bearer-less
//     connection may displace any other session.
//
//     2. **Proven-session protection (fix-pass-5):** an incoming
//     non-Bearer-validated session (AuthSelfMinted / AuthMintFailed /
//     empty) is refused whenever the existing session is a routing-
//     eligible AuthBearerValidated session. Without this rule, a
//     tokenless admission racing a proven session could register as
//     AuthSelfMinted, last-writer-wins evicting the victim's
//     validated session.
//     Bearer-validated incoming connects always succeed because
//     their proof-of-bearer is independently strong.
//
//     3. **Sandbox credential-bypass protection (SPEC-032 B5):** an
//     incoming strict hello-gate sandbox session that bypassed credential
//     proof is refused whenever the existing session is credential-bearing
//     (Bearer-validated, self-minted, or self-minted-verified).
//
// The DB partial unique index alone prevents the attacker from minting
// a parallel bearer, but does NOT prevent these pool-slot capture
// shapes. These checks close them at the registry layer.
func (r *Registry) Register(p *Provider, conn net.Conn) (old net.Conn, registered bool) {
	return r.RegisterAt(p, conn, time.Now().UTC())
}

// RegisterAt is Register with an injected coordinator clock for tests and
// server-level time control.
func (r *Registry) RegisterAt(p *Provider, conn net.Conn, now time.Time) (old net.Conn, registered bool) {
	old, registered, _ = r.RegisterAtDetailed(p, conn, now)
	return old, registered
}

type RegisterRefusal string

const (
	RegisterRefusalNone                       RegisterRefusal = ""
	RegisterRefusalBearerlessDuplicate        RegisterRefusal = "bearerless_duplicate"
	RegisterRefusalBearerDowngrade            RegisterRefusal = "bearer_downgrade"
	RegisterRefusalSandboxCredentialBypass    RegisterRefusal = "sandbox_credential_bypass"
	RegisterRefusalReceiptRotationGraceActive RegisterRefusal = "receipt_rotation_grace_active"
)

func (r *Registry) RegisterAtDetailed(p *Provider, conn net.Conn, now time.Time) (old net.Conn, registered bool, refusal RegisterRefusal) {
	r.mu.Lock()
	defer r.mu.Unlock()
	existing := r.providers[p.ProviderID]
	if existing != nil {
		// SPEC-003 v0.8.4 FR-C9.4 — refuse to evict ANY existing
		// session in favor of a bearer-less duplicate. This closes the
		// pool-slot capture vector from the PR #69 codex security audit
		// MAJOR-1. A legitimate reconnect after a NAT blip will find
		// the existing session already reaped (readProviderLoop
		// cleanup); only an attacker racing while the legitimate
		// provider is still in the pool would hit this branch.
		if p.AuthState == AuthBearerlessDuplicate {
			return nil, false, RegisterRefusalBearerlessDuplicate
		}
		// A strict hello-gate sandbox admitted without credential proof must
		// not replace a session that already proved or just minted credential
		// custody. This closes the mint-to-registration race where a tokenless
		// sandbox observes no active token, a concurrent admission mints one,
		// and the sandbox then evicts the self-minted session before the
		// cleartext token reaches the legitimate provider.
		if p.AdmissionSandboxCredentialBypassed && p.AuthState != AuthBearerValidated && providerCredentialBearing(existing.AuthState) {
			return nil, false, RegisterRefusalSandboxCredentialBypass
		}
		// Protect proven (Bearer-validated, routing-eligible) sessions
		// from non-Bearer-validated replacement. Without this check, a
		// tokenless admission could last-writer-wins evict the
		// legitimate Bearer-validated session. A legitimate provider
		// reconnect with a valid Bearer always wins because their
		// AuthState is AuthBearerValidated.
		// A proven session still waiting for its handshake ack is protected
		// too; the ack hold is transient and must not open an eviction window.
		settled := *existing
		settled.HandshakeAckPending = false
		if existing.AuthState == AuthBearerValidated &&
			settled.RoutingEligible() &&
			p.AuthState != AuthBearerValidated {
			return nil, false, RegisterRefusalBearerDowngrade
		}
		if r.stageReceiptPublicationLocked(existing, p, now) == RegisterRefusalReceiptRotationGraceActive {
			return nil, false, RegisterRefusalReceiptRotationGraceActive
		}
		old = existing.conn
		delete(r.sessions, existing.AssignedID)
		// M2-5: this is a session replacement (same provider_id, new
		// assigned_id). Drop the prior session's per-provider model-id
		// attribution so per-provider explorer / debug queries reflect
		// only the current session. RemoveIfSession{,State} only fire
		// on clean disconnect, not on this direct replacement path.
		// (Codex code-audit 2026-06-11 #47.)
		//
		// ISS-185: the obsolete pre-185 form of this comment said the
		// delete was required to keep `ModelKnown` from over-reporting.
		// That is no longer true: ModelKnown reads from
		// `seenModelsLifetime`, which is the SPEC-002 § 7.2 pool-
		// lifetime accumulator (append-only) and SHOULD retain
		// prior-session model ids so cold-start races route to 503
		// `no_provider_available` instead of 404 `model_not_found`.
		// The invariant this delete still preserves is per-provider
		// attribution only.
		delete(r.seenModelsByProvider, p.ProviderID)
		p.conversationCache = existing.conversationCache
		p.conversationCacheHistory = existing.conversationCacheHistory
		// Phase 3 CODE-M1 / ARCH-M1: preserve verified MDA proof across
		// reconnect when the SE key still matches the bound hash.
		MigrateMDAProofFrom(existing, p)
	} else {
		if r.stageReceiptPublicationLocked(nil, p, now) == RegisterRefusalReceiptRotationGraceActive {
			return nil, false, RegisterRefusalReceiptRotationGraceActive
		}
	}
	if retained, ok := r.conversationCaches[p.ProviderID]; ok && retained.latest != nil && now.Sub(retained.latest.ObservedAt) <= 24*time.Hour {
		p.conversationCache = retained.latest
		p.conversationCacheHistory = retained.history
	}
	p.conn = conn
	if p.Tier == "" {
		p.Tier = TierPinned
	}
	if p.InferencePath == "" {
		if p.EndpointURL != "" {
			p.InferencePath = InferencePathHTTPForwarding
		} else {
			p.InferencePath = InferencePathWSTunneled
		}
	}
	// SPEC-002-R011: the handshake's warm set, each further member verified
	// for its own model when the session's own model was.
	r.applyWarmModelsLocked(p, p.WarmModels, map[string]int{}, nil, p.HashStatus != "", false)
	// SPEC-010-R007(b)(c): the identity verified at admission (hello) is the
	// session's authority from its first heartbeat on, not from the first
	// heartbeat that happens to verify.
	p.IdentityPin = pinIdentity(nil, ModelIdentityVerdict{Status: p.HashStatus, Artifact: p.ArtifactIdentity})
	r.bumpSessionEpochLocked(p)
	r.providers[p.ProviderID] = p
	r.sessions[p.AssignedID] = p
	// SPEC-010 v1.5 R-3.3.4: seed the seen-model index with the union of
	// the served model_id AND every declared supported_models entry.
	r.recordSeenModelsUnionLocked(p.ProviderID, p.ModelID, p.SupportedModels)
	delete(r.breakerFaults, p.ProviderID)
	delete(r.recoveryHolds, p.ProviderID)
	delete(r.lastBreakerRecoveries, p.ProviderID)
	r.applyCanarySanctionLocked(p)
	r.applyComputeIntegritySuspensionLocked(p)
	return old, true, RegisterRefusalNone
}

func providerCredentialBearing(auth AuthState) bool {
	switch auth {
	case AuthBearerValidated, AuthSelfMinted, AuthSelfMintedVerified:
		return true
	default:
		return false
	}
}

func (r *Registry) stageReceiptPublicationLocked(existing, incoming *Provider, now time.Time) RegisterRefusal {
	now = now.UTC()
	incomingKey := cloneBytes(incoming.ReceiptPubkey)
	incomingPrev := activeReceiptPubkeyPrev(incoming, now)
	incoming.ReceiptPubkey = nil
	incoming.PendingReceiptPubkey = nil
	incoming.ReceiptPubkeyPrev = nil
	if existing == nil {
		if incomingPrev != nil {
			incoming.ReceiptPubkey = cloneBytes(incomingKey)
			incoming.ReceiptPubkeyPrev = cloneReceiptPubkeyPrevious(incomingPrev)
			return RegisterRefusalNone
		}
		incoming.PendingReceiptPubkey = cloneBytes(incomingKey)
		return RegisterRefusalNone
	}
	activePrev := activeReceiptPubkeyPrev(existing, now)
	if len(incomingKey) == 0 {
		return RegisterRefusalNone
	}
	if len(existing.ReceiptPubkey) == 0 {
		if len(existing.PendingReceiptPubkey) > 0 {
			if bytes.Equal(existing.PendingReceiptPubkey, incomingKey) {
				incoming.PendingReceiptPubkey = cloneBytes(existing.PendingReceiptPubkey)
				return RegisterRefusalNone
			}
			return RegisterRefusalReceiptRotationGraceActive
		}
		incoming.PendingReceiptPubkey = cloneBytes(incomingKey)
		return RegisterRefusalNone
	}
	if bytes.Equal(existing.ReceiptPubkey, incomingKey) {
		incoming.ReceiptPubkey = cloneBytes(existing.ReceiptPubkey)
		incoming.ReceiptPubkeyPrev = cloneReceiptPubkeyPrevious(activePrev)
		return RegisterRefusalNone
	}
	if len(existing.PendingReceiptPubkey) > 0 {
		if bytes.Equal(existing.PendingReceiptPubkey, incomingKey) {
			incoming.ReceiptPubkey = cloneBytes(existing.ReceiptPubkey)
			incoming.ReceiptPubkeyPrev = cloneReceiptPubkeyPrevious(activePrev)
			incoming.PendingReceiptPubkey = cloneBytes(existing.PendingReceiptPubkey)
			return RegisterRefusalNone
		}
		return RegisterRefusalReceiptRotationGraceActive
	}
	if activePrev != nil {
		return RegisterRefusalReceiptRotationGraceActive
	}
	incoming.PendingReceiptPubkey = cloneBytes(incomingKey)
	incoming.ReceiptPubkey = cloneBytes(existing.ReceiptPubkey)
	return RegisterRefusalNone
}

func activeReceiptPubkeyPrev(p *Provider, now time.Time) *ReceiptPubkeyPrevious {
	if p == nil || p.ReceiptPubkeyPrev == nil || !now.Before(p.ReceiptPubkeyPrev.ExpiresAt) {
		return nil
	}
	return p.ReceiptPubkeyPrev
}

func (r *Registry) commitPendingReceiptPubkeyLocked(p *Provider, now time.Time) *ReceiptRotationEvent {
	now = now.UTC()
	if p.ReceiptPubkeyPrev != nil && !now.Before(p.ReceiptPubkeyPrev.ExpiresAt) {
		p.ReceiptPubkeyPrev = nil
	}
	if len(p.PendingReceiptPubkey) == 0 {
		return nil
	}
	var event *ReceiptRotationEvent
	if len(p.ReceiptPubkey) > 0 && !bytes.Equal(p.ReceiptPubkey, p.PendingReceiptPubkey) {
		oldPubkey := cloneBytes(p.ReceiptPubkey)
		newPubkey := cloneBytes(p.PendingReceiptPubkey)
		p.ReceiptPubkeyPrev = &ReceiptPubkeyPrevious{
			Pubkey:    oldPubkey,
			RotatedAt: now,
			ExpiresAt: now.Add(ReceiptRotationGrace),
		}
		event = &ReceiptRotationEvent{
			ProviderID: p.ProviderID,
			OldPubkey:  cloneBytes(oldPubkey),
			NewPubkey:  newPubkey,
			RotatedAt:  now,
		}
	}
	p.ReceiptPubkey = cloneBytes(p.PendingReceiptPubkey)
	p.PendingReceiptPubkey = nil
	return event
}

func cloneReceiptPubkeyPrevious(prev *ReceiptPubkeyPrevious) *ReceiptPubkeyPrevious {
	if prev == nil {
		return nil
	}
	return &ReceiptPubkeyPrevious{
		Pubkey:    cloneBytes(prev.Pubkey),
		RotatedAt: prev.RotatedAt,
		ExpiresAt: prev.ExpiresAt,
	}
}

func cloneBytes(in []byte) []byte {
	if len(in) == 0 {
		return nil
	}
	out := make([]byte, len(in))
	copy(out, in)
	return out
}

// recordSeenModelLocked records a model id under a provider's set
// AND in the pool-lifetime accumulator. Caller must hold r.mu in
// WRITE mode.
//
// The two maps are gated INDEPENDENTLY (ISS-185 R2 architect/code/
// security-lane MAJORs):
//
//   - seenModelsByProvider[provider_id] holds the current session's
//     attribution, capped per session at maxSeenModelsPerProvider
//     and cleared on RemoveIfSession / session-replacement.
//   - seenModelsLifetime is the SPEC-002 § 7.2 pool-lifetime model
//     history, capped overall at maxSeenModelsLifetime and per-
//     provider at maxLifetimeContribPerProvider (the latter counter
//     SURVIVES disconnect/session-replacement, so churn-via-
//     reconnect cannot consume more lifetime than that per-provider
//     budget).
//
// seenModelsLifetime keys are the lowercase canonical form of the
// model id; ModelKnown's lookup is then O(1).
func (r *Registry) recordSeenModelLocked(providerID, modelID string) {
	if providerID == "" || modelID == "" {
		return
	}
	// ISS-185 R1 security-lane CRITICAL: bound the persisted byte
	// size. `requireString` in internal/ws/messages.go does not cap
	// model_id length.
	if len(modelID) > maxModelIDByteLen {
		return
	}

	// 1. Per-session attribution map (M2-5 / audit #47 invariant).
	set, ok := r.seenModelsByProvider[providerID]
	if !ok {
		set = map[string]struct{}{}
		r.seenModelsByProvider[providerID] = set
	}
	if _, already := set[modelID]; !already && len(set) < maxSeenModelsPerProvider {
		set[modelID] = struct{}{}
	}

	// 2. Pool-lifetime accumulator (SPEC-002 § 7.2).
	canonical := ModelKey(modelID)
	if _, already := r.seenModelsLifetime[canonical]; already {
		return
	}
	// 2a. Per-provider lifetime contribution budget (survives
	// disconnect/replacement so reconnects can't fill the cap).
	if r.lifetimeContribByProvider[providerID] >= maxLifetimeContribPerProvider {
		r.lifetimeCapDroppedCount++
		return
	}
	// 2b. Global lifetime cap (PERF-5 bound).
	if len(r.seenModelsLifetime) >= maxSeenModelsLifetime {
		r.lifetimeCapDroppedCount++
		if !r.lifetimeCapWarnedOnce {
			r.lifetimeCapWarnedOnce = true
			slog.Warn("pool: seenModelsLifetime cap reached; further model_ids will be silently dropped, degrading SPEC-002 § 7.2 cold-start race recovery to legacy 404 for the dropped ids",
				"cap", maxSeenModelsLifetime,
				"provider_id", providerID,
				"dropped_model_id", modelID,
			)
		}
		return
	}
	r.seenModelsLifetime[canonical] = struct{}{}
	r.lifetimeContribByProvider[providerID]++
}

// recordSeenModelsUnionLocked records the SPEC-010 v1.5 R-3.3.4 union of
// the currently-served modelID and every entry the provider declared in
// supportedModels into the seen-model indexes. It makes ModelKnown()
// return true for a model that some provider DECLARES supporting but is
// not currently serving (cold), so a buyer request for such a model falls
// through to the existing 503 no_provider_available (transient/retryable)
// path instead of 404 model_not_found (see buyer/server.go's ModelKnown
// gate).
//
// Each entry flows through recordSeenModelLocked, so:
//   - supported-model entries share EXACTLY the same normalization
//     (ModelKey canonical key for the lifetime accumulator, raw
//     id for the per-session attribution set) as the served model_id;
//   - they share the same lifecycle: dropped from seenModelsByProvider
//     on disconnect / session-replacement (M2-5 / PERF-5), and retained
//     append-only in seenModelsLifetime for the coordinator process
//     lifetime (SPEC-002 § 7.2 cold-start-race survival). No separate
//     removal path is introduced — a declared-cold model ages exactly as
//     the served model_id does.
//
// Per R-3.1.5 a legacy provider carries supportedModels == [modelID]
// (synthesized in ws/server.go), so the union collapses to {modelID} and
// this is byte-identical to pre-SPEC-010 for any provider that did not
// declare models beyond its served one (R-4.1 / R-3.5.1 guarantee).
func (r *Registry) recordSeenModelsUnionLocked(providerID, modelID string, supportedModels []string) {
	r.recordSeenModelLocked(providerID, modelID)
	for _, supported := range supportedModels {
		r.recordSeenModelLocked(providerID, supported)
	}
}

// LifetimeCapStats returns the current size of the pool-lifetime
// model-id accumulator and the cumulative number of model_id
// inserts dropped because either the global or per-provider lifetime
// cap was at the limit. Operators can scrape these via explorer /
// metrics surfaces — nonzero `dropped` is the security-relevant
// signal of either runaway provider churn or a catalog larger than
// the configured budget. ISS-185 R2 code/security-lane MINOR
// (observability).
func (r *Registry) LifetimeCapStats() (size int, dropped uint64) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return len(r.seenModelsLifetime), r.lifetimeCapDroppedCount
}

func (r *Registry) SetTier(providerID string, tier Tier) (Provider, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil {
		return Provider{}, false
	}
	p.Tier = tier
	r.applyCanarySanctionLocked(p)
	cp := *p
	cp.conn = nil
	return cp, true
}

func (r *Registry) SetEarnedTrustTier(providerID string, tier Tier) (Provider, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil {
		return Provider{}, false
	}
	if p.Tier == TierPinned {
		cp := *p
		cp.conn = nil
		return cp, true
	}
	switch tier {
	case TierTrusted, TierProvisional:
	default:
		return Provider{}, false
	}
	if tier == TierTrusted && p.AuthState != AuthBearerValidated {
		return Provider{}, false
	}
	p.Tier = tier
	r.applyCanarySanctionLocked(p)
	cp := *p
	cp.conn = nil
	return cp, true
}

func (r *Registry) UpdateHashStatuses(statusFor func(Provider) HashStatus) int {
	return r.UpdateModelIdentities(func(p Provider) ModelIdentityVerdict {
		return ModelIdentityVerdict{Status: statusFor(p), Artifact: p.ArtifactIdentity}
	})
}

// UpdateModelIdentities re-evaluates every session's SPEC-010 verdict —
// hash status AND the v1.7 artifact-feed binding — under one lock, so a
// catalog swap that changes the expected identity set cannot leave a stale
// binding beside a fresh status.
func (r *Registry) UpdateModelIdentities(verdictFor func(Provider) ModelIdentityVerdict) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	updated := 0
	for _, p := range r.providers {
		cp := *p
		cp.conn = nil
		prior := sessionIdentityFingerprint(p)
		next := pinArtifactSession(p.IdentityPin, verdictFor(cp))
		p.IdentityPin = pinIdentity(p.IdentityPin, next)
		if p.HashStatus != next.Status {
			updated++
		}
		p.HashStatus = next.Status
		p.ArtifactIdentity = next.Artifact
		r.refreshWarmModelIdentitiesLocked(p, verdictFor)
		// A refresh that changes the session's identity facts is a session
		// identity change like any other: in-flight route attempts that
		// captured the old identity fail closed at compare-and-insert.
		if sessionIdentityFingerprint(p) != prior {
			r.bumpSessionEpochLocked(p)
		}
	}
	return updated
}

// ModelAdmissionBinding is the SPEC-047-R003 v0.1.5 coordinator-derived
// session-to-candidate binding: the candidate, its resolved catalog key, its
// current head event, and the bound row's status.
type ModelAdmissionBinding struct {
	CandidateID                string
	CoordinatorEventID         string
	ServedModelRef             string
	CatalogModelKey            string
	CatalogRowStatus           string
	ValidatedReleaseGeneration uint64
	// PoolID and PoolModelID are set only for a SPEC-047-R011 pool binding.
	PoolID      string
	PoolModelID string
}

// ModelAdmissionBinding returns the session's current binding, if any.
func (p Provider) ModelAdmissionBinding() (ModelAdmissionBinding, bool) {
	if strings.TrimSpace(p.ModelAdmissionCandidateID) == "" {
		return ModelAdmissionBinding{}, false
	}
	return ModelAdmissionBinding{
		CandidateID:                p.ModelAdmissionCandidateID,
		CoordinatorEventID:         p.ModelAdmissionCoordinatorEventID,
		ServedModelRef:             p.ModelAdmissionServedModelRef,
		CatalogModelKey:            p.ModelAdmissionCatalogModelKey,
		CatalogRowStatus:           p.ModelAdmissionCatalogRowStatus,
		ValidatedReleaseGeneration: p.ModelAdmissionValidatedReleaseGeneration,
		PoolID:                     p.ModelAdmissionPoolID,
		PoolModelID:                p.ModelAdmissionPoolModelID,
	}, true
}

// sessionIdentityFingerprint is the tuple whose change advances the session
// identity epoch.
func sessionIdentityFingerprint(p *Provider) string {
	parts := []string{p.ModelID, p.ModelHash, p.ModelHashAlgorithm, string(p.HashStatus), string(p.ReceiptPubkey), string(p.PendingReceiptPubkey)}
	if p.ArtifactIdentity != nil {
		m := p.ArtifactIdentity.Member
		parts = append(parts, "artifact", m.ModelKey, m.ArtifactID, m.HashAlgorithm, m.Hash)
	}
	if p.IdentityPin != nil {
		parts = append(parts, "pin", fmt.Sprint(p.IdentityPin.Primary), p.IdentityPin.Member.ArtifactID, p.IdentityPin.Member.Hash)
	}
	return strings.Join(parts, "\x00")
}

// bumpSessionEpochLocked advances the provider's session identity epoch and
// stamps it on p (caller holds r.mu).
func (r *Registry) bumpSessionEpochLocked(p *Provider) {
	if r.sessionEpochs == nil {
		r.sessionEpochs = map[string]uint64{}
	}
	r.sessionEpochs[p.ProviderID]++
	p.ModelAdmissionSessionEpoch = r.sessionEpochs[p.ProviderID]
}

func clearModelAdmissionBinding(p *Provider) {
	p.ModelAdmissionCandidateID = ""
	p.ModelAdmissionCoordinatorEventID = ""
	p.ModelAdmissionServedModelRef = ""
	p.ModelAdmissionCatalogModelKey = ""
	p.ModelAdmissionDiscoveryDigestSHA256 = ""
	p.ModelAdmissionEvaluationDigestSHA256 = ""
	p.ModelAdmissionCatalogRowStatus = ""
	p.ModelAdmissionValidatedReleaseGeneration = 0
	p.ModelAdmissionPoolID = ""
	p.ModelAdmissionPoolModelID = ""
}

// SetModelAdmissionBinding installs (or, with a nil binding, clears) the
// provider's session-to-candidate binding and stamps the provider's binding
// generation. The caller holds the provider's decision critical section
// (lock order: section, then registry). Returns false when the provider has
// no session.
func (r *Registry) SetModelAdmissionBinding(providerID string, binding *ModelAdmissionBinding, bindingGeneration uint64) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil {
		return false
	}
	clearModelAdmissionBinding(p)
	if binding != nil {
		p.ModelAdmissionCandidateID = binding.CandidateID
		p.ModelAdmissionCoordinatorEventID = binding.CoordinatorEventID
		p.ModelAdmissionServedModelRef = binding.ServedModelRef
		p.ModelAdmissionCatalogModelKey = binding.CatalogModelKey
		p.ModelAdmissionCatalogRowStatus = binding.CatalogRowStatus
		p.ModelAdmissionValidatedReleaseGeneration = binding.ValidatedReleaseGeneration
		p.ModelAdmissionPoolID = binding.PoolID
		p.ModelAdmissionPoolModelID = binding.PoolModelID
	}
	p.ModelAdmissionBindingGeneration = bindingGeneration
	return true
}

// IdentityPin is the identity a session first verified for its model:
// the row's primary pair (Primary) or exactly one feed member (Member).
type IdentityPin struct {
	Primary bool
	Member  artifactidentity.Member
}

// pinIdentity records the FIRST verified identity of a session as its pin;
// an existing pin is never replaced (only a model change clears it).
func pinIdentity(pin *IdentityPin, verdict ModelIdentityVerdict) *IdentityPin {
	if pin != nil || verdict.Status != HashStatusVerified {
		return pin
	}
	if verdict.Artifact == nil {
		return &IdentityPin{Primary: true}
	}
	return &IdentityPin{Member: verdict.Artifact.Member}
}

// PinnedVerdict applies the session's identity pin to a verdict computed
// outside the registry (operator projections such as /poolz and the policy
// readiness view), so they show the session's verdict, not an unpinned one.
func (p Provider) PinnedVerdict(verdict ModelIdentityVerdict) ModelIdentityVerdict {
	return pinArtifactSession(p.IdentityPin, verdict)
}

// pinArtifactSession is SPEC-010-R007(b)(c): the verified identity is
// SESSION authority. Once pinned, a later report for the same model that
// verifies as a DIFFERENT identity — another member, or the primary pair
// for a member-pinned session, or a member for a primary-pinned session —
// is a mismatch, exactly as a changed row digest is. The pin survives every
// non-verified verdict in between; a model change (warm swap, R006) resets
// it and starts a new binding.
func pinArtifactSession(pin *IdentityPin, verdict ModelIdentityVerdict) ModelIdentityVerdict {
	if pin == nil || verdict.Status != HashStatusVerified {
		return verdict
	}
	switch {
	case pin.Primary && verdict.Artifact == nil:
		return verdict
	case !pin.Primary && verdict.Artifact != nil && verdict.Artifact.Member == pin.Member:
		return verdict
	}
	return ModelIdentityVerdict{Status: HashStatusMismatch}
}

// ExpireLegacyBridgeAdmissions atomically removes every metadata-free bridge
// session from buyer routing/capacity without disconnecting it from operator
// visibility. The WS server calls this at the configured absolute deadline.
func (r *Registry) ExpireLegacyBridgeAdmissions() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	updated := 0
	for _, p := range r.providers {
		if p.CatalogAdmissionMode == "legacy_bridge" {
			p.CatalogAdmissionMode = "legacy"
			updated++
		}
	}
	return updated
}

// ExpireLegacyModelHashAdmissions atomically fences every connected session
// that still lacks the named canonical model-identity algorithm. The caller
// closes the returned sessions after routing is already disabled.
func (r *Registry) ExpireLegacyModelHashAdmissions() []Provider {
	r.mu.Lock()
	defer r.mu.Unlock()
	var expired []Provider
	for _, p := range r.providers {
		if strings.TrimSpace(p.ModelHashAlgorithm) != "" {
			continue
		}
		cp := *p
		cp.conn = nil
		expired = append(expired, cp)
		p.HashStatus = HashStatusInvalid
	}
	return expired
}

func (r *Registry) MarkHashStatusIfSession(providerID, assignedID string, status HashStatus) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	p.HashStatus = status
	return true
}

func (r *Registry) MarkHTTPForwardingOnly(providerID, assignedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	p.HTTPForwardingOnly = true
	return true
}

func (r *Registry) MarkState(providerID, assignedID string, state State) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	if !r.canSetCoordinatorStateLocked(p, state) {
		return false
	}
	r.setStateLocked(p, state)
	return true
}

// MarkCompatibilityUpdateOnly converts a live session to the update-only
// admission a fresh connect of an exactly revoked release already receives.
// The WebSocket stays open and State is unchanged. update_bridge is not
// buyer-routable, so the session stops serving without a disconnect.
func (r *Registry) MarkCompatibilityUpdateOnly(providerID, assignedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	p.CatalogAdmissionMode = "update_bridge"
	return true
}

// FenceCompatibilityPolicy makes a policy-rejected session immediately
// unroutable. HandshakeAckPending is reused as the registry route hold: for a
// pending handshake it preserves credential delivery, and for an already-acked
// session it prevents provider-originated Busy/Ready updates from reviving buyer
// routing during the WebSocket close grace window. Exact revocations do not
// use this path; they stay connected via MarkCompatibilityUpdateOnly.
func (r *Registry) FenceCompatibilityPolicy(providerID, assignedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	p.HandshakeAckPending = true
	r.setStateLocked(p, StateUnavailable)
	return true
}

// ConsumeForwardedSlot decrements advertised slots_free when a reserved
// request is accepted by the provider. Heartbeat/state_update remains the
// later occupancy writer; this only closes the race between accept-release
// and the next provider capacity update.
func (r *Registry) ConsumeForwardedSlot(providerID, assignedID string) bool {
	ok, _ := r.ConsumeForwardedSlotDetailed(providerID, assignedID)
	return ok
}

// ConsumeForwardedSlotDetailed is ConsumeForwardedSlot that also reports
// whether the seat was taken against coordinator-owned occupancy the Mac has
// not yet confirmed: other forwarded chats were open, or a seat was restored
// with no ready report since. The Mac retires a chat only after its end frame,
// so an error_queue_full answer to such a dispatch is that lag, not a full
// node, even once every other chat has finished (#1906).
func (r *Registry) ConsumeForwardedSlotDetailed(providerID, assignedID string) (ok, unconfirmed bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false, false
	}
	return r.consumeForwardedSlotLocked(p)
}

func (r *Registry) consumeForwardedSlotLocked(p *Provider) (ok, unconfirmed bool) {
	unconfirmed = p.forwardedInFlight > 0 || p.awaitingReadyOccupancy
	p.forwardedInFlight++
	if p.SlotsFree > 0 {
		p.SlotsFree--
	}
	if p.SlotsFree == 0 && p.ServingCapable() {
		r.setStateLocked(p, StateBusy)
	}
	return true, unconfirmed
}

// ForwardedInFlight reports how many accepted forwarded chats the coordinator
// still has open on this session. A queue-full hold clears on the next one to
// finish, so with none open a refused request has nothing to wait for.
func (r *Registry) ForwardedInFlight(providerID, assignedID string) int {
	r.mu.RLock()
	defer r.mu.RUnlock()
	p := r.providers[providerID]
	if p == nil || (assignedID != "" && p.AssignedID != assignedID) {
		return 0
	}
	return p.forwardedInFlight
}

// RoutableSlotsFree reports the live seat count routing may reserve against:
// slots_free, or 0 while a capacity safety hold is up. Selection snapshots go
// stale between read and reservation; reserving against this live value keeps
// a seat restored after the snapshot from reading as overflow (#1906).
func (r *Registry) RoutableSlotsFree(providerID, assignedID string) (int, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	p := r.providers[providerID]
	if p == nil || (assignedID != "" && p.AssignedID != assignedID) {
		return 0, false
	}
	if p.capacitySafetyHold || p.SlotsFree < 0 {
		return 0, true
	}
	return p.SlotsFree, true
}

// RestoreForwardedSlot returns one consumed accept-slot after the attempt
// ends (success, cancel, disconnect, or failover). It increments by one
// and never republishes a route-time slots_free snapshot. If a later
// heartbeat already raised occupancy to SlotsTotal, this is a no-op on
// the count. Provider occupancy is ignored while forwarded chats are still
// in flight, and after the last restore until a ready/free Mac report.
func (r *Registry) RestoreForwardedSlot(providerID, assignedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	return r.restoreForwardedSlotLocked(p)
}

func (r *Registry) restoreForwardedSlotLocked(p *Provider) bool {
	if p.SlotsTotal <= 0 {
		return false
	}
	if p.forwardedInFlight > 0 {
		p.forwardedInFlight--
	}
	if p.queueFullHold {
		p.capacitySafetyHold = false
		p.queueFullHold = false
	}
	if !p.capacitySafetyHold && p.SlotsFree < p.SlotsTotal {
		p.SlotsFree++
	}
	p.awaitingReadyOccupancy = true
	p.ignoredLowerReadyReport = false
	if !p.capacitySafetyHold && p.SlotsFree > 0 && p.ServingCapable() {
		r.setStateLocked(p, StateReady)
	}
	return true
}

// DropForwardedInFlight decrements the in-flight occupancy ignore counter
// without restoring SlotsFree. Queue-full / still-busy terminals keep the
// consumed seat because the Mac is full, but must not leak the ignore lock
// so a later ready or thermal heartbeat can apply.
func (r *Registry) DropForwardedInFlight(providerID, assignedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	if p.forwardedInFlight > 0 {
		p.forwardedInFlight--
	}
	return true
}

// MarkForwardedSlotFull records a WS queue-full rejection atomically.
//
// The refused attempt never ran, so when it consumed a seat on accept
// (refusedSeatConsumed) that seat goes back to the count: coordinator-owned
// slots_free stays SlotsTotal minus the chats actually in flight. Routing then
// holds until the next forwarded completion, or a ready/free report when
// nothing is in flight. Holding until the whole in-flight set drained and a
// heartbeat landed turned one lagging seat into a full-node shed (#1906).
func (r *Registry) MarkForwardedSlotFull(providerID, assignedID string, refusedSeatConsumed bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	return r.markForwardedSlotFullLocked(p, refusedSeatConsumed)
}

func (r *Registry) markForwardedSlotFullLocked(p *Provider, refusedSeatConsumed bool) bool {
	thermalHold := p.capacitySafetyHold && !p.queueFullHold
	if refusedSeatConsumed {
		if p.forwardedInFlight > 0 {
			p.forwardedInFlight--
		}
		if !thermalHold && p.SlotsFree < p.SlotsTotal {
			p.SlotsFree++
		}
	}
	if !thermalHold {
		p.queueFullHold = true
	}
	p.capacitySafetyHold = true
	p.awaitingReadyOccupancy = true
	// The refusal already proved the coordinator-owned count too high, so the
	// Mac's next ready report applies as-is instead of being ignored once as
	// a possibly stale lower report.
	p.ignoredLowerReadyReport = true
	if p.State == StateReady || p.State == StateBusy {
		r.setStateLocked(p, StateBusy)
	}
	return true
}

func (r *Registry) MarkForwardedSlotAvailable(providerID, assignedID string, slotsFreeHint int) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	// This is a coordinator-local compatibility hint after a completed
	// reserved route, not a provider-origin state_update. Keep all serving
	// trust gates intact and avoid receipt-publication side effects.
	if !p.ServingCapable() || p.SlotsTotal <= 0 || p.capacitySafetyHold {
		return false
	}
	slotsFree := p.SlotsFree
	if slotsFree < slotsFreeHint {
		slotsFree = slotsFreeHint
	}
	if slotsFree <= 0 {
		slotsFree = 1
	}
	if slotsFree > p.SlotsTotal {
		slotsFree = p.SlotsTotal
	}
	r.setStateLocked(p, StateReady)
	p.SlotsFree = slotsFree
	return true
}

func (r *Registry) MarkDegradedForRecovery(providerID, assignedID string, reason RecoveryReason) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	if hold, held := r.recoveryHolds[providerID]; held && hold.assignedID == assignedID && hold.reason == RecoveryReasonCanary {
		return false
	}
	r.setStateLocked(p, StateDegraded)
	r.recoveryHolds[providerID] = recoveryHold{assignedID: assignedID, reason: reason}
	return true
}

func (r *Registry) MarkRecovered(providerID, assignedID string, at time.Time) bool {
	if at.IsZero() {
		at = time.Now().UTC()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	hold, held := r.recoveryHolds[providerID]
	if !held || hold.assignedID != assignedID {
		return false
	}
	if hold.reason == RecoveryReasonCanary {
		return false
	}
	r.setStateLocked(p, StateReady)
	delete(r.breakerFaults, providerID)
	delete(r.recoveryHolds, providerID)
	if hold.reason == RecoveryReasonBreaker {
		r.lastBreakerRecoveries[providerID] = at
	}
	return true
}

func (r *Registry) CanaryRecoveryEligible(providerID, assignedID string) bool {
	r.mu.RLock()
	defer r.mu.RUnlock()
	hold, held := r.recoveryHolds[providerID]
	return held && hold.assignedID == assignedID && hold.reason == RecoveryReasonCanary
}

type BreakerTripState string

const (
	BreakerTripNone        BreakerTripState = ""
	BreakerTripDegraded    BreakerTripState = "degraded"
	BreakerTripUnavailable BreakerTripState = "unavailable"
)

type BreakerFaultResult struct {
	Count     int
	Threshold int
	Tripped   BreakerTripState
}

type CanaryTripState string

const (
	CanaryTripNone        CanaryTripState = ""
	CanaryTripDegraded    CanaryTripState = "degraded"
	CanaryTripUnavailable CanaryTripState = "unavailable"
	// CanaryTripFloorHeld means the provider reached the failure threshold but was
	// spared because it is the sole buyer-serving provider for its model
	// (SPEC-031 FR-CAN22 last-provider floor). It stays routable and keeps
	// accruing CanaryFailCount; the caller MUST emit an operator alert.
	CanaryTripFloorHeld CanaryTripState = "floor_held"
)

type CanaryResult struct {
	Current         bool
	Passed          bool
	Count           int
	Threshold       int
	Tier            Tier
	Tripped         CanaryTripState
	SanctionCleared bool
}

func (r *Registry) RecordCanaryResult(providerID, assignedID string, passed bool, at time.Time, threshold int) CanaryResult {
	return r.recordCanaryResult(providerID, assignedID, passed, at, threshold, false)
}

// RecordCanaryResultForceFloorHeld accrues a canary failure (or pass) like
// RecordCanaryResult, but when the failure reaches threshold it ALWAYS returns
// CanaryTripFloorHeld without degrading/banning — used by FR-CAN23 when
// canarycorr residual says no observed-serving peer capacity remains even if
// request-independent BuyerServing peers would lift the FR-CAN22 floor.
func (r *Registry) RecordCanaryResultForceFloorHeld(providerID, assignedID string, passed bool, at time.Time, threshold int) CanaryResult {
	return r.recordCanaryResult(providerID, assignedID, passed, at, threshold, true)
}

func (r *Registry) recordCanaryResult(providerID, assignedID string, passed bool, at time.Time, threshold int, forceFloorHeld bool) CanaryResult {
	if threshold <= 0 {
		threshold = 3
	}
	if at.IsZero() {
		at = time.Now().UTC()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return CanaryResult{Threshold: threshold}
	}
	if p.State == StateDraining || p.State == StateUnavailable {
		return CanaryResult{Current: true, Passed: passed, Threshold: threshold, Tier: p.Tier}
	}
	if hold, held := r.recoveryHolds[providerID]; held && hold.assignedID == assignedID && hold.reason == RecoveryReasonCanary && p.State != StateDegraded {
		return CanaryResult{Current: true, Passed: passed, Threshold: threshold, Tier: p.Tier}
	}
	checkedAt := at
	p.CanaryLastCheckedAt = &checkedAt
	result := CanaryResult{
		Current:   true,
		Passed:    passed,
		Threshold: threshold,
		Tier:      p.Tier,
	}
	if passed {
		p.CanaryFailCount = 0
		if _, held := r.canarySanctions[providerID]; held {
			result.SanctionCleared = true
		}
		delete(r.canarySanctions, providerID)
		if hold, held := r.recoveryHolds[providerID]; held && hold.assignedID == assignedID && hold.reason == RecoveryReasonCanary {
			result.SanctionCleared = true
			delete(r.recoveryHolds, providerID)
			r.setStateLocked(p, StateReady)
		}
		result.Count = 0
		return result
	}
	p.CanaryFailCount++
	failedAt := at
	p.CanaryLastFailedAt = &failedAt
	result.Count = p.CanaryFailCount
	if result.Count < threshold {
		return result
	}
	// FR-CAN22 (SPEC-031 §10) last-provider floor: a canary-only signal MUST NOT
	// remove the sole buyer-serving provider for a model. A canary probe is a
	// fingerprintable synthetic request, so a failed echo does not prove ordinary
	// buyer traffic is failing; removing the last provider on it is the
	// self-inflicted total outage of incidents #1/#2 (2026-07-09/10). The provider
	// keeps accruing CanaryFailCount and stays routable; the caller emits an
	// operator alert (CanaryTripFloorHeld). Removing a sole provider requires
	// evidence independent of the canary — the FR-P11a buyer-path breaker, a
	// confirmed transport death, or item-9 weight evidence — none of which flow
	// through this canary path. Applies to both tiers (provisional ban and pinned
	// degrade), since it precedes the tier branch. "Sole" is keyed on the ACTIVE
	// buyer-routing model (providerServesActiveModel, not declared SupportedModels)
	// AND the injected request-independent buyer-serving predicate (RoutingEligible
	// + transport + context + not Tier-2-excluded); request-dependent context/quota
	// residual is closed by FR-CAN23 forceFloorHeld when no observed-serving peer
	// capacity remains (ghost BuyerServing peers must not lift the floor).
	if forceFloorHeld || (r.isBuyerServingLocked(p) && !r.hasOtherBuyerServingForModelLocked(providerID, p.ModelID)) {
		result.Tripped = CanaryTripFloorHeld
		return result
	}
	if p.Tier == TierProvisional {
		r.setStateLocked(p, StateUnavailable)
		result.Tripped = CanaryTripUnavailable
		return result
	}
	r.setStateLocked(p, StateDegraded)
	r.recoveryHolds[providerID] = recoveryHold{assignedID: assignedID, reason: RecoveryReasonCanary}
	r.canarySanctions[providerID] = canarySanction{
		failCount:     p.CanaryFailCount,
		lastCheckedAt: p.CanaryLastCheckedAt,
		lastFailedAt:  p.CanaryLastFailedAt,
	}
	result.Tripped = CanaryTripDegraded
	return result
}

// providerServesActiveModel reports whether p's ACTIVE loaded model is modelID
// under exact case-folded identity. Unlike buyer routing's modelIDEqual
// (billing.ModelsEquivalent after #900), this stays EqualFold-only: canary
// sole-provider floor and redundancy telemetry compare provider-to-provider
// served ModelIDs (HF form), and deliberately treat quantization / catalog
// aliases as distinct so the floor stays conservative. It does NOT consult
// `SupportedModels`: a declared-but-cold model is buyer-unroutable (SPEC-031 §9 /
// SPEC-010 R-3.3.4 — "known but temporarily unavailable", it 503s), so counting
// it as live capacity would let a peer serving a different model falsely lift the
// last-provider floor and empty the model's real pool. Pure; no locking. Model
// classes are not resolved here (the registry has no class config), so for a
// class-routed model the floor is conservatively over-protective (a same-class
// peer with a different ModelID is not counted) — the safe direction.
func providerServesActiveModel(p *Provider, modelID string) bool {
	return p != nil && strings.EqualFold(p.ModelID, modelID)
}

// SetBuyerServingPredicate injects the request-independent buyer-serving predicate
// (RoutingEligible + transport-reachable [live open WS session, else endpoint] +
// positive context window + not Tier-2-excluded; request-dependent context/quota
// omitted) used by the FR-CAN22 floor and the redundancy count. The ws layer wires
// this at construction; nil restores the RoutingEligible+context fallback (which
// omits the ws-only transport/Tier-2 gates). It never mutates
// routing/admission — the predicate
// is read-only w.r.t. the sanction decision.
func (r *Registry) SetBuyerServingPredicate(fn func(Provider) bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.buyerServing = fn
}

// isBuyerServingLocked applies the injected buyer-serving predicate, or a
// routability-based fallback, to p. Caller MUST hold r.mu (read or write). The
// fallback (used only when no ws predicate is injected — i.e. registry unit tests)
// mirrors the request-independent core of `canaryBuyerServing`: RoutingEligible (ready +
// free slots) AND a positive context window, so a busy, degraded, negative-slot,
// zero-free-slot, or zero-context peer never lifts the floor. It omits the transport + Tier-2
// gate, which requires ws config the pool package cannot see.
func (r *Registry) isBuyerServingLocked(p *Provider) bool {
	if r.buyerServing != nil {
		return r.buyerServing(*p)
	}
	return p.RoutingEligible() && p.MaxContextTokens > 0
}

// hasOtherBuyerServingForModelLocked reports whether some provider other than
// excludeID is buyer-serving and actively serves modelID. Caller MUST hold r.mu.
// Backs the FR-CAN22 last-provider floor in RecordCanaryResult: when this returns
// false, callers must still verify the excluded provider is itself buyer-serving
// before treating it as the sole buyer-serving provider for the model. Uses the
// injected request-independent predicate (RoutingEligible + positive context +
// not Tier-2-excluded) so a
// busy, degraded, negative-slot, transport-unreachable, or Tier-2-excluded peer
// does not falsely lift the floor (transport + Tier-2 are ws-only gates).
func (r *Registry) hasOtherBuyerServingForModelLocked(excludeID, modelID string) bool {
	for id, p := range r.providers {
		if id == excludeID {
			continue
		}
		if providerServesActiveModel(p, modelID) && r.isBuyerServingLocked(p) {
			return true
		}
	}
	return false
}

// BuyerServingCountForModel returns the number of buyer-serving providers actively
// serving modelID. Backs the redundancy telemetry on the hello-gate rejection and
// canary floor-held paths (below-two operator visibility); it never affects
// admission or routing. This is a raw structural count, NOT the full SPEC-032
// FR-HG5 below-two alert (which additionally requires catalogued-demand filtering +
// episode dedup/cooldown across all gate actions — still a Gap).
func (r *Registry) BuyerServingCountForModel(modelID string) int {
	r.mu.RLock()
	defer r.mu.RUnlock()
	n := 0
	for _, p := range r.providers {
		if providerServesActiveModel(p, modelID) && r.isBuyerServingLocked(p) {
			n++
		}
	}
	return n
}

// BuyerServingProviderIDsForModel returns the provider IDs that currently pass
// the injected buyer-serving predicate for modelID. Used to freeze FR-CAN23
// pre-sweep snapshots. Order is not stable.
func (r *Registry) BuyerServingProviderIDsForModel(modelID string) []string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	ids := make([]string, 0)
	for id, p := range r.providers {
		if providerServesActiveModel(p, modelID) && r.isBuyerServingLocked(p) {
			ids = append(ids, id)
		}
	}
	return ids
}

// NoteBuyerSuccess records a coordinator-observed successful buyer relay for
// FR-CAN23 observed-serving residual. No-op when the provider is unknown.
func (r *Registry) NoteBuyerSuccess(providerID string, at time.Time) {
	if r == nil || strings.TrimSpace(providerID) == "" {
		return
	}
	if at.IsZero() {
		at = time.Now().UTC()
	} else {
		at = at.UTC()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil {
		return
	}
	t := at
	p.LastBuyerSuccessAt = &t
}

// LastBuyerSuccessAt returns a copy of the provider's last buyer-success stamp.
func (r *Registry) LastBuyerSuccessAt(providerID string) time.Time {
	if r == nil {
		return time.Time{}
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	p := r.providers[providerID]
	if p == nil || p.LastBuyerSuccessAt == nil {
		return time.Time{}
	}
	return *p.LastBuyerSuccessAt
}

// SELivenessResult is returned by RecordSELivenessResult.
type SELivenessResult struct {
	// Current is false when the provider session no longer exists in the registry.
	Current bool
	Passed  bool
	// FailCount is the consecutive failure count after this result.
	FailCount int
	// Stale is true when FailCount reached maxFailures and AttestationStatus was set to stale.
	Stale bool
}

// RecordSELivenessResult records a SE liveness challenge outcome and updates
// the provider's SELivenessFailCount and AttestationStatus.
// On pass: resets fail count, updates LastSELivenessAt.
// On fail: increments fail count; at maxFailures sets AttestationStatusStale.
func (r *Registry) RecordSELivenessResult(providerID, assignedID string, passed bool, at time.Time, maxFailures int) SELivenessResult {
	if maxFailures <= 0 {
		maxFailures = 3
	}
	if at.IsZero() {
		at = time.Now().UTC()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return SELivenessResult{}
	}
	result := SELivenessResult{Current: true, Passed: passed}
	if passed {
		p.SELivenessFailCount = 0
		ts := at
		p.LastSELivenessAt = &ts
		return result
	}
	p.SELivenessFailCount++
	result.FailCount = p.SELivenessFailCount
	if p.SELivenessFailCount >= maxFailures {
		p.AttestationStatus = AttestationStatusStale
		result.Stale = true
	}
	return result
}

// SetSEPublicKey stores the SE public key and attestation tier on a live provider
// session. Called by P1-B coordinator verifier after a successful
// macprovider-se-p256-v1 attestation verification.
func (r *Registry) SetSEPublicKey(providerID, assignedID string, pubkey []byte, tier string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	p.SEPublicKey = append([]byte(nil), pubkey...)
	p.AttestationTier = tier
	return true
}

// ProviderSEPublicKey returns the currently stored SE public key for the given
// providerID, or nil if the provider is not live or has no SE key recorded.
// Safe to call concurrently.
func (r *Registry) ProviderSEPublicKey(providerID string) []byte {
	r.mu.RLock()
	defer r.mu.RUnlock()
	p := r.providers[providerID]
	if p == nil || len(p.SEPublicKey) == 0 {
		return nil
	}
	return append([]byte(nil), p.SEPublicKey...)
}

// SetMDAProof stores a verified MDA certificate chain and the SE key hash that
// was used as the MDM DeviceAttestationNonce for the freshness binding.
// The caller must have already verified the chain. Clears stale proof if the
// SE key changed. Publishes AttestationTierHardware (live MDA lifecycle only).
// serial is the proof/device serial carried for later binding re-checks (R5-M2).
func (r *Registry) SetMDAProof(providerID, assignedID string, certChain [][]byte, seKeyHash []byte, verifiedAt time.Time, serial string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	chain := make([][]byte, len(certChain))
	for i, c := range certChain {
		chain[i] = append([]byte(nil), c...)
	}
	p.MDACertChain = chain
	p.MDAVerifiedAt = verifiedAt
	p.MDABoundSEKeyHash = append([]byte(nil), seKeyHash...)
	p.MDASerial = strings.TrimSpace(serial)
	p.AttestationTier = AttestationTierHardware
	return true
}

// LoadMDAProofCache copies durable/migrated MDA proof bytes onto the live
// provider without publishing AttestationTierHardware (R2-M1 / R3-M2).
// Callers must re-verify via tryUpgradeFromCache before hardware is public.
// serial is optional durable proof serial for binding re-checks (R5-M2).
func (r *Registry) LoadMDAProofCache(providerID, assignedID string, certChain [][]byte, seKeyHash []byte, verifiedAt time.Time, serial string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	if len(certChain) == 0 || len(seKeyHash) == 0 {
		return false
	}
	chain := make([][]byte, len(certChain))
	for i, c := range certChain {
		chain[i] = append([]byte(nil), c...)
	}
	p.MDACertChain = chain
	p.MDAVerifiedAt = verifiedAt
	p.MDABoundSEKeyHash = append([]byte(nil), seKeyHash...)
	p.MDASerial = strings.TrimSpace(serial)
	return true
}

// MigrateMDAProofFrom copies MDA proof bytes/hash/timestamp from an existing
// provider record onto a replacement session when the SE key still matches.
// Called during RegisterAtDetailed reconnect/replace so the 7-day cache
// survives session replacement.
//
// R2-M1: does NOT publish AttestationTierHardware here. Tier stays at the
// replacement's current non-hardware value (typically self_signed) until
// tryUpgradeFromCache / verifyAndUpgrade succeeds. No-op when there is
// nothing to migrate or the SE key does not match.
func MigrateMDAProofFrom(existing, replacement *Provider) {
	if existing == nil || replacement == nil {
		return
	}
	if len(existing.MDACertChain) == 0 || len(existing.MDABoundSEKeyHash) == 0 {
		return
	}
	seMatch := false
	if len(replacement.SEPublicKey) > 0 {
		h := sha256.Sum256(replacement.SEPublicKey)
		if subtle.ConstantTimeCompare(h[:], existing.MDABoundSEKeyHash) == 1 {
			seMatch = true
		}
	}
	if !seMatch && len(replacement.SEPublicKey) > 0 && len(existing.SEPublicKey) > 0 {
		if subtle.ConstantTimeCompare(replacement.SEPublicKey, existing.SEPublicKey) == 1 {
			seMatch = true
		}
	}
	if !seMatch {
		return
	}
	chain := make([][]byte, len(existing.MDACertChain))
	for i, c := range existing.MDACertChain {
		chain[i] = append([]byte(nil), c...)
	}
	replacement.MDACertChain = chain
	replacement.MDAVerifiedAt = existing.MDAVerifiedAt
	replacement.MDABoundSEKeyHash = append([]byte(nil), existing.MDABoundSEKeyHash...)
	replacement.MDASerial = existing.MDASerial
	// Intentionally do not set AttestationTierHardware — freshness must be
	// re-verified before publishing hardware (R2-M1).
}

// ClearMDAProof removes any cached MDA proof from the provider record. Called
// when the SE key rotates or a cached proof expires/fails re-verify so the
// hardware tier is not retained without a valid proof. Downgrades
// AttestationTierHardware → AttestationTierSelfSigned.
func (r *Registry) ClearMDAProof(providerID, assignedID string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return
	}
	p.MDACertChain = nil
	p.MDAVerifiedAt = time.Time{}
	p.MDABoundSEKeyHash = nil
	p.MDASerial = ""
	if p.AttestationTier == AttestationTierHardware {
		p.AttestationTier = AttestationTierSelfSigned
	}
}

// MDAProof returns the cached MDA proof fields for the given provider.
// Returns (nil, zero, nil, "", false) if no proof is cached.
// Safe to call concurrently.
func (r *Registry) MDAProof(providerID string) (certChain [][]byte, verifiedAt time.Time, seKeyHash []byte, serial string, ok bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	p := r.providers[providerID]
	if p == nil || len(p.MDACertChain) == 0 {
		return nil, time.Time{}, nil, "", false
	}
	chain := make([][]byte, len(p.MDACertChain))
	for i, c := range p.MDACertChain {
		chain[i] = append([]byte(nil), c...)
	}
	return chain, p.MDAVerifiedAt, append([]byte(nil), p.MDABoundSEKeyHash...), p.MDASerial, true
}

func (r *Registry) SetModelClassOPoIPass(providerID, assignedID string, pass *bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return
	}
	p.ModelClassOPoIPass = pass
}

// RecordCanaryLatency stores the wall-time metrics of a completed canary probe
// so /poolz can segment live TTFT/TPS by binary_version. Non-positive values
// are ignored (a skipped or transport-failed probe measured nothing), which
// keeps the last real observation rather than zeroing it.
func (r *Registry) RecordCanaryLatency(providerID, assignedID string, ttftMS int, sustainedTPS float64) {
	if ttftMS <= 0 {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return
	}
	p.CanaryLastTTFTMS = ttftMS
	if sustainedTPS > 0 && !math.IsNaN(sustainedTPS) && !math.IsInf(sustainedTPS, 0) {
		p.CanaryLastSustainedTPS = sustainedTPS
	}
}

// SetBenchmarkQuarantine flips the issue-#765 fail-suspect bucket for a live
// session. Returns true when the flag CHANGED, so the caller can log the
// transition once instead of on every heartbeat.
func (r *Registry) SetBenchmarkQuarantine(providerID, assignedID string, quarantined bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	if p.BenchmarkQuarantined == quarantined {
		return false
	}
	p.BenchmarkQuarantined = quarantined
	return true
}

// SetShardGroupState records the coordinator-derived SPEC-051-R015
// availability of a head session's group. It applies only to the live session
// named by assignedID that advertised shard_group_head_v1, and returns true
// when any recorded value changed.
func (r *Registry) SetShardGroupState(providerID, assignedID string, available bool, epoch uint64, poolModelID string, members []ShardGroupMemberView) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID || !p.ShardGroupHeadV1 {
		return false
	}
	if !available {
		members = nil
	}
	changed := p.ShardGroupAvailable != available || p.ShardGroupEpoch != epoch || p.ShardGroupPoolModelID != poolModelID ||
		!shardGroupMembersEqual(p.ShardGroupMembers, members)
	p.ShardGroupAvailable = available
	p.ShardGroupEpoch = epoch
	p.ShardGroupPoolModelID = poolModelID
	p.ShardGroupMembers = append([]ShardGroupMemberView(nil), members...)
	return changed
}

func shardGroupMembersEqual(a, b []ShardGroupMemberView) bool {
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

// SetAdmissionCeilingExcluded flips the SPEC-032 FR-HG7 route-exclusion bucket
// for a live session. Returns true only when the flag changed so callers can log
// the transition once while still revalidating on every heartbeat/sweep.
func (r *Registry) SetAdmissionCeilingExcluded(providerID, assignedID string, excluded bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	if p.AdmissionCeilingExcluded == excluded {
		return false
	}
	p.AdmissionCeilingExcluded = excluded
	return true
}

// ClearCatalogRecheckPending releases a registered session into routing after
// its catalog re-check passed. Returns true only when the flag changed.
func (r *Registry) ClearCatalogRecheckPending(providerID, assignedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID || !p.CatalogRecheckPending {
		return false
	}
	p.CatalogRecheckPending = false
	return true
}

// ClearHandshakeAckPending releases a registered session into routing after
// its handshake ack was enqueued. Returns true only when the flag changed.
func (r *Registry) ClearHandshakeAckPending(providerID, assignedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID || !p.HandshakeAckPending {
		return false
	}
	p.HandshakeAckPending = false
	return true
}

// SetAdmissionEvidenceStale flips the session-time autotune evidence TTL gate
// for a live session. Returns true only when the flag changed.
func (r *Registry) SetAdmissionEvidenceStale(providerID, assignedID string, stale bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	if p.AdmissionEvidenceStale == stale {
		return false
	}
	p.AdmissionEvidenceStale = stale
	return true
}

// SetAdmissionSandboxed flips the strict hello-gate sandbox bucket for a live
// session. Returns true only when the flag changed.
func (r *Registry) SetAdmissionSandboxed(providerID, assignedID string, sandboxed bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	if p.AdmissionSandboxed == sandboxed {
		return false
	}
	p.AdmissionSandboxed = sandboxed
	if !sandboxed {
		p.AdmissionSandboxCredentialBypassed = false
	}
	return true
}

// SetAdmissionGateFlags atomically publishes every proof-of-weights route
// exclusion flag for one live session. It prevents routing from observing an
// intermediate all-clear state while a strict-gate revalidation moves a
// provider between stale, sandboxed, and ceiling-excluded states.
func (r *Registry) SetAdmissionGateFlags(providerID, assignedID string, flags AdmissionGateFlags) (AdmissionGateFlags, bool, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return AdmissionGateFlags{}, false, false
	}
	prior := AdmissionGateFlags{
		AdmissionCeilingExcluded: p.AdmissionCeilingExcluded,
		AdmissionEvidenceStale:   p.AdmissionEvidenceStale,
		AdmissionSandboxed:       p.AdmissionSandboxed,
	}
	changed := prior != flags
	p.AdmissionCeilingExcluded = flags.AdmissionCeilingExcluded
	p.AdmissionEvidenceStale = flags.AdmissionEvidenceStale
	p.AdmissionSandboxed = flags.AdmissionSandboxed
	if !flags.AdmissionSandboxed {
		p.AdmissionSandboxCredentialBypassed = false
	}
	return prior, changed, true
}

// ClearAdmittedTupleForCanary removes only the admitted hardware tuple for a
// live session so an isolated SPEC-032 canary can prove the missing-tuple
// revalidation path against a physical provider. It intentionally does not
// change model, ceiling, health, or routing flags.
func (r *Registry) ClearAdmittedTupleForCanary(providerID, assignedID string) (before Provider, after Provider, ok bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || assignedID == "" || p.AssignedID != assignedID {
		return Provider{}, Provider{}, false
	}
	before = *p
	p.AdmittedHardwareIdentityHash = ""
	p.AdmittedChipNormalized = ""
	p.AdmittedUnifiedMemoryGB = 0
	after = *p
	before.conn = nil
	after.conn = nil
	return before, after, true
}

// QuarantineForProofOfWeightsReload marks every live session fail-closed before
// a proof_of_weights hot reload is published. The post-publish revalidation pass
// clears sessions that prove under the new generation.
func (r *Registry) QuarantineForProofOfWeightsReload() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	updated := 0
	for _, p := range r.providers {
		if !p.AdmissionEvidenceStale {
			p.AdmissionEvidenceStale = true
			updated++
		}
	}
	return updated
}

// ClearBenchmarkQuarantines clears telemetry-drift benchmark quarantines when
// that enforcement surface is disabled or reloaded into observe-only mode.
func (r *Registry) ClearBenchmarkQuarantines() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	updated := 0
	for _, p := range r.providers {
		if p.BenchmarkQuarantined {
			p.BenchmarkQuarantined = false
			updated++
		}
	}
	return updated
}

// applyComputeIntegritySuspensionLocked resolves the SPEC-036 FR-25
// suspension per (provider, SanctionKey): the session's flag is its
// primary model's, and each further warm member carries its own, so a
// suspended model stays out of routing whichever member serves it and a
// suspended primary never closes a healthy member.
//
// It also resolves the passing verification of the same keys
// (ComputeIntegrityPassing), which narrows a held credit to its served model
// (SPEC-022 R-16.2a).
func (r *Registry) applyComputeIntegritySuspensionLocked(p *Provider) {
	models := r.computeIntegritySuspended[p.ProviderID]
	passing := r.computeIntegrityPassing[p.ProviderID]
	_, suspended := models[r.SanctionKey(p.ModelID)]
	_, passed := passing[r.SanctionKey(p.ModelID)]
	p.ComputeIntegritySuspended = suspended
	p.ComputeIntegrityPassing = passed
	if p.WarmModels == nil {
		return
	}
	p.WarmModels = cloneWarmModels(p.WarmModels)
	for i := range p.WarmModels {
		key := r.SanctionKey(p.WarmModels[i].ModelID)
		_, memberSuspended := models[key]
		_, memberPassing := passing[key]
		p.WarmModels[i].computeIntegritySuspended = memberSuspended
		p.WarmModels[i].computeIntegrityPassing = memberPassing
	}
}

// SetComputeIntegritySuspended adds or removes a SPEC-036 FR-25 routing
// suspension for one (provider_id, model_id) and applies it to the live
// session when it serves that model. It returns true when the set changed.
func (r *Registry) SetComputeIntegritySuspended(providerID, modelID string, suspended bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.computeIntegritySuspended == nil {
		r.computeIntegritySuspended = map[string]map[string]struct{}{}
	}
	return r.setComputeIntegrityKeyLocked(r.computeIntegritySuspended, providerID, modelID, suspended)
}

// SetComputeIntegrityPassing records whether one (provider_id, model_id)
// key currently has a passing SPEC-036 verification and applies it to the
// live session. It returns true when the set changed.
func (r *Registry) SetComputeIntegrityPassing(providerID, modelID string, passing bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.computeIntegrityPassing == nil {
		r.computeIntegrityPassing = map[string]map[string]struct{}{}
	}
	return r.setComputeIntegrityKeyLocked(r.computeIntegrityPassing, providerID, modelID, passing)
}

func (r *Registry) setComputeIntegrityKeyLocked(set map[string]map[string]struct{}, providerID, modelID string, on bool) bool {
	modelID = r.SanctionKey(modelID)
	models := set[providerID]
	_, had := models[modelID]
	if had == on {
		return false
	}
	if on {
		if models == nil {
			models = map[string]struct{}{}
			set[providerID] = models
		}
		models[modelID] = struct{}{}
	} else {
		delete(models, modelID)
		if len(models) == 0 {
			delete(set, providerID)
		}
	}
	if p := r.providers[providerID]; p != nil {
		r.applyComputeIntegritySuspensionLocked(p)
	}
	return true
}

func (r *Registry) applyCanarySanctionLocked(p *Provider) {
	sanction, ok := r.canarySanctions[p.ProviderID]
	if !ok {
		return
	}
	p.CanaryFailCount = sanction.failCount
	p.CanaryLastCheckedAt = sanction.lastCheckedAt
	p.CanaryLastFailedAt = sanction.lastFailedAt
	r.setStateLocked(p, StateDegraded)
	r.recoveryHolds[p.ProviderID] = recoveryHold{assignedID: p.AssignedID, reason: RecoveryReasonCanary}
}

func (r *Registry) RecordBreakerFault(providerID, assignedID string, at time.Time, threshold int, window time.Duration) BreakerFaultResult {
	if threshold <= 0 {
		threshold = 2
	}
	if window <= 0 {
		window = 120 * time.Second
	}
	if at.IsZero() {
		at = time.Now().UTC()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return BreakerFaultResult{Threshold: threshold}
	}
	if p.State != StateReady && p.State != StateBusy {
		return BreakerFaultResult{Threshold: threshold}
	}
	cutoff := at.Add(-window)
	faults := r.breakerFaults[providerID]
	kept := faults[:0]
	for _, faultAt := range faults {
		if !faultAt.Before(cutoff) {
			kept = append(kept, faultAt)
		}
	}
	kept = append(kept, at)
	r.breakerFaults[providerID] = kept
	result := BreakerFaultResult{Count: len(kept), Threshold: threshold}
	if result.Count < threshold {
		return result
	}
	if recoveredAt := r.lastBreakerRecoveries[providerID]; !recoveredAt.IsZero() && at.Sub(recoveredAt) <= window {
		r.setStateLocked(p, StateUnavailable)
		result.Tripped = BreakerTripUnavailable
		return result
	}
	r.setStateLocked(p, StateDegraded)
	r.recoveryHolds[providerID] = recoveryHold{assignedID: assignedID, reason: RecoveryReasonBreaker}
	result.Tripped = BreakerTripDegraded
	return result
}

// canSetCoordinatorStateLocked guards COORDINATOR-initiated state changes
// (admin drain/blacklist, warm-up, recovery). It is deliberately more
// permissive than canApplyProviderStateLocked: the coordinator is trusted to
// drain a held provider (the provider is then leaving the pool), so only the
// `ready` promotion is gated by an active hold. Keep these two guards separate
// — the provider-path one must stay strict (see canApplyProviderStateLocked).
func (r *Registry) canSetCoordinatorStateLocked(p *Provider, next State) bool {
	if next != StateReady {
		return true
	}
	if hold, ok := r.recoveryHolds[p.ProviderID]; ok && hold.assignedID == p.AssignedID {
		return false
	}
	return p.State != StateUnavailable
}

// canApplyProviderStateLocked guards PROVIDER-originated state changes
// (heartbeat status + state_update). It is intentionally STRICTER than the
// coordinator-path guard (canSetCoordinatorStateLocked): while a
// coordinator-owned recovery/breaker hold is live for this session, the
// provider's own telemetry may ONLY re-affirm `degraded`. It must not be able
// to launder itself back to routable by self-reporting an intermediate state.
// Specifically, without this a faulting, breaker-held provider could escape
// degradation by reporting `draining` and then `ready`. A hold is cleared only
// by a fresh session (Register), a coordinator recovery (MarkRecovered), or the
// provider becoming terminally `unavailable` / removed — never by a reversible
// provider-reported transition such as `draining`. (drain_status routes through
// the coordinator MarkState path; applyStateCleanupLocked no longer clears a
// hold on `draining`, so that vector is closed at the cleanup boundary too.)
func (r *Registry) canApplyProviderStateLocked(p *Provider, next State) bool {
	if hold, ok := r.recoveryHolds[p.ProviderID]; ok && hold.assignedID == p.AssignedID {
		return next == StateDegraded
	}
	if next != StateReady {
		return true
	}
	return p.State != StateUnavailable
}

func (r *Registry) setStateLocked(p *Provider, next State) {
	p.State = next
	r.applyStateCleanupLocked(p.ProviderID, next)
}

func (r *Registry) applyStateCleanupLocked(providerID string, next State) {
	// Only a TERMINAL transition clears a coordinator-owned breaker/recovery
	// hold. `draining` is deliberately NOT included: it is reversible and
	// reachable from provider-controlled messages (state_update, heartbeat, and
	// — via the coordinator path — drain_status), so clearing a hold on
	// `draining` would let a faulting, held provider launder itself back to
	// routable (draining clears the hold, then `ready`). A held provider that
	// genuinely shuts down does so by disconnecting, which removes it (and its
	// hold) via RemoveIfSession / RemoveIfSessionState below.
	if next == StateUnavailable {
		r.clearBreakerStateLocked(providerID)
	}
}

func (r *Registry) clearBreakerStateLocked(providerID string) {
	delete(r.breakerFaults, providerID)
	delete(r.recoveryHolds, providerID)
	delete(r.lastBreakerRecoveries, providerID)
}

func (r *Registry) Count() int {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return len(r.providers)
}

// HeartbeatHashVerifier verifies a (model_id, reported_hash) pair against
// the SPEC-008 v0.3 §5.5 five-state enum. Injected into Registry via
// WithHeartbeatHashVerifier so the pool package stays decoupled from the
// tier2 catalog package; post-M3-8d DI, the production wiring at
// internal/ws/server.go binds the server's *tier2.Catalog
// (default: tier2.Default()) so SIGHUP reload through
// tier2.ConfigureDefaultStrict swaps the underlying state atomically.
type HeartbeatHashVerifier func(modelID, reportedHash string) HashStatus

// ModelIdentityVerifier is the algorithm-aware production verifier. The
// legacy two-argument verifier remains available only to preserve focused
// package tests and old embedders while the wire migration is bounded.
// ModelIdentityRequest is everything a SPEC-010 identity verdict needs about
// one provider report: the named pair, the row identity admission selected
// (R001/R004), and — for the v1.7 R007 artifact-feed path — the candidate
// catalog the provider was admitted against and the catalog key its session
// is admitted for.
type ModelIdentityRequest struct {
	ModelID                string
	ExpectedHash           string
	ReportedHash           string
	ReportedAlgorithm      string
	CandidateCatalogSHA256 string
	// CatalogAdmissionMode is how the session's catalog envelope was
	// admitted ("current", "previous", "update_bridge", "legacy", ...): only
	// a validated envelope may bind artifact identity to a release.
	CatalogAdmissionMode string
	CatalogModelKey      string
}

// ModelIdentityVerdict is the verifier's answer: the SPEC-008 hash status and,
// when the pair resolved through the release-bound artifact feed, the R007
// binding the route snapshot must carry (nil on the primary-row path).
type ModelIdentityVerdict struct {
	Status   HashStatus
	Artifact *artifactidentity.Binding
}

// ModelIdentityVerifier is the v1.6 primary-row verdict callback (kept for
// legacy wiring and the SPEC-010-R003/R005 conformance mappings).
type ModelIdentityVerifier func(modelID, expectedHash, reportedHash, reportedAlgorithm string) HashStatus

// ModelIdentityResolver is the v1.7 verdict callback: it receives the whole
// request (including the admitted catalog digest and key) and may bind an
// artifact-feed member. When set it takes precedence over ModelIdentityVerifier.
type ModelIdentityResolver func(req ModelIdentityRequest) ModelIdentityVerdict

// SwapEvent carries the per-swap data needed for the operator_model_swap audit
// event per SPEC-002 v1.3.5 §7.10. Phase 2C only populates and emits this
// event; Phase 2E adds the SQLite write + payload schema + F-1.5 invariants.
type SwapEvent struct {
	ProviderID             string
	AssignedID             string
	FromModelID            string
	FromModelHash          string
	ToModelID              string
	ToModelHash            string
	HashVerificationResult HashStatus
	LoadingStartedAt       time.Time
	CompletedAt            time.Time
}

// SwapEventEmitter is called from ApplyHeartbeat when a SPEC-011 PATH
// heartbeat completes a swap (prior heartbeat had loading:true; current
// heartbeat has loading:false AND carries model_hash AND reports a new
// model_id). Default nil = no-op. Phase 2E registers the SQLite emitter
// via WithSwapEmitter.
//
// CONCURRENCY CONTRACT (M2-2 / ARCH-2): the emitter is invoked AFTER
// ApplyHeartbeat releases Registry.mu. Implementations MAY:
//   - call back into Registry methods (no longer deadlocks the global
//     lock the way the pre-M2-2 design did).
//
// Implementations that block in the emitter callback DO pay that
// latency on the calling goroutine — usually the WS heartbeat handler.
// The pool contract makes that safe in the sense that no other
// heartbeat is stalled, but it is NOT the same as a non-blocking
// emitter: the calling goroutine itself waits. For true non-blocking
// semantics the implementation MUST dispatch off the call path, e.g.
// via a buffered channel + dedicated drain goroutine like the
// cmd/coordinator wiring does (the production path). A naive
// synchronous SQLite write here will still delay this provider's next
// heartbeat ack by up to busy_timeout seconds.
//
// Per SPEC-002 v1.3.5 §7.10 R-7.10.8, audit-write failures are
// best-effort and MUST NOT block heartbeat processing or drop the
// provider; a panic still propagates and crashes the heartbeat
// handler, matching the v1.3.4 default failure mode.
type SwapEventEmitter func(event SwapEvent)

// ReceiptRotationEvent carries the coordinator-side audit fields emitted when
// a provider reconnect publishes a different receipt pubkey and that pending
// key commits on state_update. Pubkeys are public trust roots and are included
// per SPEC-015 §11; receipt bodies, hashes, and signatures are never present.
type ReceiptRotationEvent struct {
	ProviderID string
	OldPubkey  []byte
	NewPubkey  []byte
	RotatedAt  time.Time
}

// ReceiptRotationEventEmitter is invoked after Registry.mu is released.
type ReceiptRotationEventEmitter func(event ReceiptRotationEvent)

type HeartbeatUpdate struct {
	ToolSelectionCapabilities []ToolSelectionCapability
	VisionRuntimeCapabilities []VisionRuntimeCapability
	ProbedCapabilities        []ProbedCapability
	ProbedCapabilitiesPresent bool
	VerificationTier          string

	Status                  State
	ModelID                 string
	ModelParamsB            float64
	RAMGB                   int
	MaxContextTokens        int
	MaxConcurrency          int
	SlotsFree               int
	SlotsTotal              int
	ThroughputTPSEstimate   float64
	RequestsServedSinceLast int
	ThroughputTPSSinceLast  float64
	// ModelHash is the raw lowercase hex hash from the heartbeat when
	// ModelHashPresent is true; ignored otherwise. Populated from the SPEC-011
	// v0.5 optional heartbeat field per SPEC-002 v1.3.5 §7.1 R-7.1.4.
	ModelHash                 string
	ModelHashPresent          bool
	ModelHashAlgorithm        string
	ModelHashAlgorithmPresent bool
	WeightsManifestSHA256     string
	WeightsHashAlgorithm      string
	ExpectedModelHash         string
	// Loading is the value of the heartbeat's optional `loading` field; absent
	// on the wire (= LoadingPresent false) is equivalent to false per SPEC-011
	// v0.5 R-3.3.4.
	Loading             bool
	LoadingPresent      bool
	LastAutoupdateEvent json.RawMessage
	HardwareCapacity    *ProviderHardwareCapacity
	SafetyTelemetry     *ProviderSafetyTelemetry
	ConversationCache   *ConversationCacheTelemetry
	// WarmModels is the heartbeat's SPEC-001-R016 warm set, already validated
	// (nil: the provider reports none). Each further member carries its own
	// ExpectedModelHash.
	WarmModels []WarmModel
	// KeepWarmModels marks a heartbeat whose warm_models was rejected: the
	// session keeps its previous member list (SPEC-002-R011), unless the
	// top-level model no longer is that list's primary.
	KeepWarmModels bool
	At             time.Time
}

func (r *Registry) ApplyHeartbeat(providerID, assignedID string, hb HeartbeatUpdate) (*Provider, time.Duration, bool) {
	result := r.ApplyHeartbeatDetailed(providerID, assignedID, hb)
	return result.Provider, result.Gap, result.OK
}

type HeartbeatResult struct {
	Provider       *Provider
	Gap            time.Duration
	OK             bool
	ModelIDChanged bool
	PriorModelID   string
}

func (p *Provider) ignoreProviderOccupancy(state State, slotsFree int, thermal bool) bool {
	if thermal {
		p.capacitySafetyHold = true
		p.queueFullHold = false
		p.SlotsFree = 0
		return true
	}
	if p.forwardedInFlight == 0 && state == StateReady && slotsFree > 0 {
		p.capacitySafetyHold = false
		p.queueFullHold = false
		// The Mac retires a chat only after its end frame, so a report built
		// in between still counts chats the coordinator has seen finish.
		// While the coordinator owns occupancy its restored count is at least
		// as fresh: a lower ready report must not strand those seats until
		// the in-flight set next drains to zero (#1906). Explicit refusal and
		// thermal reports are what lower capacity.
		// One stale report is the most a single end-frame/retire gap can
		// produce; a second consecutive lower report is the Mac's real count.
		if p.awaitingReadyOccupancy && slotsFree < p.SlotsFree && !p.ignoredLowerReadyReport {
			p.ignoredLowerReadyReport = true
			return true
		}
		p.awaitingReadyOccupancy = false
		p.ignoredLowerReadyReport = false
		return false
	}
	if p.queueFullHold && state == StateReady && slotsFree > 0 {
		// The refusal and this report share the Mac's ordered stream, so a
		// free seat here opened after the refusal: typically a chat cut before
		// its first token that the Mac retired after the coordinator restored
		// its seat. Waiting for the next forwarded completion instead shed
		// every retry until a long decode finished (#2192). Coordinator
		// ownership stays; the lower of the two counts applies.
		p.capacitySafetyHold = false
		p.queueFullHold = false
		if slotsFree < p.SlotsFree {
			p.SlotsFree = slotsFree
		}
	} else if p.capacitySafetyHold && state == StateReady && slotsFree > 0 {
		// A clean ready/free report clears a thermal hold (SPEC-002 v1.6.2)
		// even while other chats are forwarded. The hold zeroed the count and
		// restores skipped it, so the coordinator count is no fresher than
		// this report: take the report, and clampFreeToForwarded keeps it
		// within slots_total minus the chats still forwarded. Waiting for the
		// in-flight set to drain left free seats unroutable (#2530 5.1).
		p.capacitySafetyHold = false
		p.SlotsFree = slotsFree
	}
	return p.forwardedInFlight > 0 || p.awaitingReadyOccupancy || p.capacitySafetyHold
}

// applyOccupancyStateAfterHoldClearLocked moves a ready/busy provider to the
// state its coordinator-owned count gives once a capacity hold that was up
// before this report has cleared (or a slot raise opened seats). The report
// itself is ignored while chats are forwarded, so without this a provider
// with free seats stayed busy, out of the ready-only surfaces, until the next
// restore (#2530 5.1).
func (r *Registry) applyOccupancyStateAfterHoldClearLocked(p *Provider, heldBefore bool) {
	if !heldBefore || p.capacitySafetyHold || (p.State != StateReady && p.State != StateBusy) {
		return
	}
	if next := p.coordinatorOccupancyState(); next != p.State && r.canApplyProviderStateLocked(p, next) {
		r.setStateLocked(p, next)
	}
}

// clampFreeToForwarded keeps free seats within slots_total minus the chats the
// coordinator still has forwarded. A smaller slots_total reported while chats
// are forwarded otherwise left more free seats than the provider has.
func (p *Provider) clampFreeToForwarded() {
	if p.forwardedInFlight <= 0 || p.SlotsTotal <= 0 {
		return
	}
	if limit := max(p.SlotsTotal-p.forwardedInFlight, 0); p.SlotsFree > limit {
		p.SlotsFree = limit
	}
}

// coordinatorOccupancyState is the routable state the coordinator-owned seat
// count gives. While that count is authoritative a provider's ready or busy
// state_update says only that it is healthy again: a provider leaving
// degraded with chats still forwarded to it returns as busy or ready from this
// count, not from its report, so it never gains seats it does not have
// (#2399). The explicit state_update does this, and so does a heartbeat that
// clears a capacity hold (applyOccupancyStateAfterHoldClearLocked). Any other
// heartbeat's ready does not, and that helper acts only on ready or busy, so
// wake warm-up (SPEC-002 FR-P8) still waits for the provider's
// warm_up-complete state_update or the fallback while chats are forwarded.
// Draining is never left this way; the coordinator may have imposed it.
func (p *Provider) coordinatorOccupancyState() State {
	if p.SlotsFree > 0 && !p.capacitySafetyHold {
		return StateReady
	}
	return StateBusy
}

func (r *Registry) ApplyHeartbeatDetailed(providerID, assignedID string, hb HeartbeatUpdate) HeartbeatResult {
	cp, gap, ok, modelIDChanged, priorModelID, swap, hasSwap := r.applyHeartbeatLocked(providerID, assignedID, hb)
	// M2-2 / ARCH-2: emit AFTER releasing r.mu. The audit SQLite write
	// can stall on busy_timeout; running it under the global pool lock
	// stalled all routing/liveness. The emitter contract is now relaxed
	// — see SwapEventEmitter doc — and cmd/coordinator dispatches onto
	// a buffered channel drained by a dedicated goroutine.
	if hasSwap && r.swapEmitter != nil {
		r.swapEmitter(swap)
	}
	return HeartbeatResult{
		Provider:       cp,
		Gap:            gap,
		OK:             ok,
		ModelIDChanged: modelIDChanged,
		PriorModelID:   priorModelID,
	}
}

func (r *Registry) applyHeartbeatLocked(providerID, assignedID string, hb HeartbeatUpdate) (*Provider, time.Duration, bool, bool, string, SwapEvent, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return nil, 0, false, false, "", SwapEvent{}, false
	}
	prev := p.LastHeartbeatAt
	priorModelID := p.ModelID
	priorModelHash := p.ModelHash
	priorIdentity := sessionIdentityFingerprint(p)
	priorLoadingState := p.LastLoadingState
	priorLoadingStartedAt := p.LoadingStartedAt
	warmInFlight := warmInFlightLocked(p)
	var demoted *WarmModel
	if !hb.KeepWarmModels {
		demoted = promoteWarmPrimaryLocked(p, hb.WarmModels, warmInFlight)
	}
	p.LastHeartbeatAt = hb.At
	p.recordConversationCache(hb.ConversationCache, hb.At)
	if hb.ConversationCache.Valid() {
		r.retainConversationCacheLocked(p, hb.At)
	}
	// Absence withdraws guarantees, including after a runtime/model change.
	p.ToolSelectionCapabilities = hb.ToolSelectionCapabilities
	p.VisionRuntimeCapabilities = hb.VisionRuntimeCapabilities
	normalizedProbed := NormalizeProbedCapabilities(hb.ProbedCapabilities)
	if hb.ProbedCapabilitiesPresent || len(normalizedProbed) > 0 || len(p.ProbedCapabilities) > 0 {
		p.ProbedCapabilitiesReported = true
	}
	p.ProbedCapabilities = normalizedProbed
	// Related: #2560 Track 1 — a provider may downgrade itself to custom, but
	// a client heartbeat can NEVER self-promote a custom provider to verified.
	if strings.EqualFold(strings.TrimSpace(hb.VerificationTier), VerificationTierCustom) {
		p.VerificationTier = VerificationTierCustom
	}

	modelIDChanged := !strings.EqualFold(priorModelID, hb.ModelID)
	if r.SanctionKey(priorModelID) != r.SanctionKey(hb.ModelID) {
		// A model change (warm swap, R006) ends the previous session
		// authority whether or not this report carries a hash. Another
		// name of the same catalog row is no model change for the pin.
		p.IdentityPin = nil
	}
	if modelIDChanged {
		// SPEC-047-R003 v0.1.5: the session-to-candidate binding is cleared
		// on model change; the ws drift path revokes the bound candidate
		// before re-deriving.
		clearModelAdmissionBinding(p)
	}
	if !hb.ModelHashPresent {
		p.ModelHash = ""
		p.ModelHashAlgorithm = ""
		p.WeightsManifestSHA256 = ""
		p.WeightsHashAlgorithm = ""
		p.HashStatus = HashStatusUncatalogued
		p.ArtifactIdentity = nil
	} else {
		p.ModelHash = hb.ModelHash
		p.ModelHashAlgorithm = hb.ModelHashAlgorithm
		p.WeightsManifestSHA256 = hb.WeightsManifestSHA256
		p.WeightsHashAlgorithm = hb.WeightsHashAlgorithm
		if r.modelIdentityResolver != nil {
			verdict := r.modelIdentityResolver(ModelIdentityRequest{
				ModelID:                hb.ModelID,
				ExpectedHash:           hb.ExpectedModelHash,
				ReportedHash:           hb.ModelHash,
				ReportedAlgorithm:      hb.ModelHashAlgorithm,
				CandidateCatalogSHA256: p.CandidateCatalogSHA256,
				CatalogAdmissionMode:   p.CatalogAdmissionMode,
				CatalogModelKey:        p.ModelAdmissionCatalogModelKey,
			})
			verdict = pinArtifactSession(p.IdentityPin, verdict)
			p.IdentityPin = pinIdentity(p.IdentityPin, verdict)
			p.HashStatus = verdict.Status
			p.ArtifactIdentity = verdict.Artifact
		} else if r.modelIdentityVerifier != nil {
			p.HashStatus = r.modelIdentityVerifier(hb.ModelID, hb.ExpectedModelHash, hb.ModelHash, hb.ModelHashAlgorithm)
			p.ArtifactIdentity = nil
		} else if r.hashVerifier != nil {
			p.HashStatus = r.hashVerifier(hb.ModelID, hb.ModelHash)
		} else {
			p.HashStatus = HashStatusUncatalogued
		}
	}
	if hb.WeightsManifestSHA256 != "" {
		p.WeightsManifestSHA256 = hb.WeightsManifestSHA256
		p.WeightsHashAlgorithm = hb.WeightsHashAlgorithm
	}
	p.ExpectedModelHash = hb.ExpectedModelHash

	p.ModelID = hb.ModelID
	r.applyComputeIntegritySuspensionLocked(p)
	if sessionIdentityFingerprint(p) != priorIdentity {
		r.bumpSessionEpochLocked(p)
	}
	p.ModelParamsB = hb.ModelParamsB
	p.RAMGB = hb.RAMGB
	p.MaxContextTokens = hb.MaxContextTokens
	p.MaxConcurrency = hb.MaxConcurrency
	thermal := hb.SafetyTelemetry != nil && hb.SafetyTelemetry.ThermallyThrottled
	heldBefore := p.capacitySafetyHold
	ignoreOccupancy := p.ignoreProviderOccupancy(hb.Status, hb.SlotsFree, thermal)
	if !ignoreOccupancy {
		p.SlotsFree = hb.SlotsFree
	}
	p.SlotsTotal = hb.SlotsTotal
	if p.SlotsTotal > 0 && p.SlotsFree > p.SlotsTotal {
		p.SlotsFree = p.SlotsTotal
	}
	p.clampFreeToForwarded()
	p.ThroughputTPSEstimate = hb.ThroughputTPSEstimate
	p.RequestsServedSinceLast = hb.RequestsServedSinceLast
	p.ThroughputTPSSinceLast = hb.ThroughputTPSSinceLast
	if hb.KeepWarmModels {
		r.keepWarmModelsLocked(p)
	} else {
		p.warmModelsRejected = 0
		r.applyWarmModelsLocked(p, hb.WarmModels, warmInFlight, demoted, true, hb.Status == StateReady || hb.Status == StateBusy)
	}
	if len(hb.LastAutoupdateEvent) > 0 {
		p.LastAutoupdateEvent = append(p.LastAutoupdateEvent[:0], hb.LastAutoupdateEvent...)
	}
	if hb.HardwareCapacity != nil {
		p.HardwareCapacity = sanitizeProviderHardwareCapacity(hb.HardwareCapacity)
	}
	if hb.SafetyTelemetry == nil {
		p.SafetyTelemetry = nil
	} else {
		telemetry := *hb.SafetyTelemetry
		// Coordinator receipt time is authoritative for freshness. Provider
		// clocks are not trusted to make stale observations look current.
		telemetry.ObservedAt = hb.At.UTC().Format(time.RFC3339Nano)
		p.SafetyTelemetry = &telemetry
	}
	// SPEC-010 v1.5 R-3.3.4: union the heartbeat's served model_id with
	// the provider's declared supported_models. Heartbeat frames do not
	// carry supported_models, so p.SupportedModels (populated at
	// registration) is the authoritative declared set.
	r.recordSeenModelsUnionLocked(p.ProviderID, hb.ModelID, p.SupportedModels)
	if hb.Status != "" && hb.Status != StateReady && hb.Status != StateBusy && hb.Status != p.State && r.canApplyProviderStateLocked(p, hb.Status) {
		r.setStateLocked(p, hb.Status)
	} else if thermal && (p.State == StateReady || p.State == StateBusy) && r.canApplyProviderStateLocked(p, StateBusy) {
		r.setStateLocked(p, StateBusy)
	} else if !thermal && hb.Status != "" && hb.Status != p.State {
		staleBusy := ignoreOccupancy && (hb.Status == StateReady || hb.Status == StateBusy)
		if !staleBusy && r.canApplyProviderStateLocked(p, hb.Status) {
			r.setStateLocked(p, hb.Status)
		}
	}
	r.applyOccupancyStateAfterHoldClearLocked(p, heldBefore)
	if hb.LoadingPresent {
		if !priorLoadingState && hb.Loading {
			p.LoadingStartedAt = hb.At
		}
		p.LastLoadingState = hb.Loading
	}
	// SPEC-002 v1.3.5 §7.1 R-7.1.6 + §7.10 R-7.10.6 gate the audit
	// emission on "the FIRST observed heartbeat with loading:false
	// carrying the NEW model_id" — i.e. the post-swap heartbeat
	// MUST report a model_id different from the prior heartbeat's.
	// Without the modelIDChanged guard, a malicious provider could
	// send loading:true → loading:false on the same model_id and
	// forge spurious operator_model_swap events.
	swapCompleted := hb.ModelHashPresent &&
		priorLoadingState &&
		hb.LoadingPresent && !hb.Loading &&
		modelIDChanged
	var swap SwapEvent
	if swapCompleted {
		swap = SwapEvent{
			ProviderID:             p.ProviderID,
			AssignedID:             p.AssignedID,
			FromModelID:            priorModelID,
			FromModelHash:          priorModelHash,
			ToModelID:              p.ModelID,
			ToModelHash:            p.ModelHash,
			HashVerificationResult: p.HashStatus,
			LoadingStartedAt:       priorLoadingStartedAt,
			CompletedAt:            hb.At,
		}
	}
	cp := *p
	var gap time.Duration
	if !prev.IsZero() {
		gap = hb.At.Sub(prev)
	}
	return &cp, gap, true, modelIDChanged, priorModelID, swap, swapCompleted
}

// Touch records that an inbound frame was received from the provider,
// resetting its liveness clock. Called for every frame (any type) so that
// in-flight inference response chunks keep an otherwise-heartbeat-silent
// provider alive. Safe to call for an unregistered provider (no-op).
func (r *Registry) Touch(providerID, assignedID string, at time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	var p *Provider
	if providerID != "" {
		p = r.providers[providerID]
	} else if assignedID != "" {
		p = r.sessions[assignedID]
	}
	if p != nil && (assignedID == "" || p.AssignedID == assignedID) {
		p.LastActivityAt = at
	}
}

// ModelKnown implements SPEC-002 § 7.2's pool-lifetime "has the
// coordinator ever seen this model id" check that drives the 404 vs
// 503 distinction on the buyer port. Returns true iff the model id has
// been advertised by ANY provider at ANY point during this coordinator
// process lifetime (within the maxSeenModelsLifetime cap), whether or
// not the advertising provider is still connected.
//
// Issue #185: a previous implementation iterated seenModelsByProvider
// only, which the M2-5 / PERF-5 audit had wired up to drop on
// provider disconnect. Cold-start races (only provider for a model
// disconnects, buyer asks for that model ~200ms later) returned 404
// model_not_found instead of 503 no_provider_available, leading
// OpenAI-compatible clients to abandon the model as misconfigured
// instead of backing off and retrying. The lifetime accumulator added
// in #185 is append-only with a hard cap, so PERF-5's memory bound
// still holds while SPEC § 7.2's behavior is restored.
func (r *Registry) ModelKnown(modelID string) bool {
	if modelID == "" {
		return false
	}
	// ISS-185 R3 code-lane MAJOR: strings.ToLower is NOT equivalent to
	// strings.EqualFold for Turkish/Greek edges (e.g.
	// EqualFold("Σ","ς")==true but ToLower differs;
	// EqualFold("İ","i")==false but ToLower agrees). Preserve the
	// existing EqualFold contract by:
	// 1. Fast O(1) hit on the ModelKey canonical key (covers the
	//    ASCII/Latin common case, ~all realistic model ids).
	// 2. On miss, EqualFold scan the lifetime accumulator before
	//    falling through to the live/per-session paths.
	//
	// Issue #900: also accept rate-card / catalog keys that normalize
	// to the same catalog identity as a seen or live HF model id
	// (openai/gpt-oss-20b ↔ mlx-community/gpt-oss-20b-MXFP4-Q8).
	canonical := ModelKey(modelID)
	// Hoist query normalization once; fallback scans only normalize
	// stored ids (issue #900 audit: avoid re-allocating on the buyer
	// string inside every EqualFold-miss iteration under RLock).
	normalizedQuery := billing.NormalizeModelKey(modelID)
	r.mu.RLock()
	defer r.mu.RUnlock()
	if _, ok := r.seenModelsLifetime[canonical]; ok {
		return true
	}
	// Non-ASCII / case-folding-edge fallback: EqualFold scan of
	// lifetime keys. Bounded by maxSeenModelsLifetime = 4096; only
	// pays the cost on the never-recorded path (i.e., the 404
	// candidate). Catalog-key equivalence uses the same bound.
	for stored := range r.seenModelsLifetime {
		if modelKnownMatch(stored, modelID, normalizedQuery) {
			return true
		}
	}
	// Fallback paths cover the case where lifetime was at one of its
	// caps (global maxSeenModelsLifetime or per-provider
	// maxLifetimeContribPerProvider) when the model was first
	// advertised, so it was dropped from lifetime even though the
	// provider that advertised it may still be connected.
	//
	// 1. Live providers' current ModelID field.
	for _, p := range r.providers {
		if modelKnownMatch(p.ModelID, modelID, normalizedQuery) {
			return true
		}
	}
	// 1b. SPEC-010 v1.5 R-3.3.4 correctness core: live providers'
	// declared SupportedModels. recordSeenModelsUnionLocked's seen-index
	// union (per-session cap maxSeenModelsPerProvider=32, per-provider
	// lifetime cap maxLifetimeContribPerProvider=128, global lifetime
	// cap maxSeenModelsLifetime=4096) is a best-effort accumulator that
	// can silently drop a declared model under cap pressure — e.g. a
	// provider with a catalog wider than 32 entries. Without this scan,
	// a model beyond those caps would 404 forever even though a
	// CURRENTLY-CONNECTED provider is declaring it right now. A served
	// ModelID never has this gap (step 1 above always covers it
	// regardless of cap state); declared-but-cold models need the same
	// unconditional guarantee while the declaring provider is live.
	for _, p := range r.providers {
		for _, supported := range p.SupportedModels {
			if modelKnownMatch(supported, modelID, normalizedQuery) {
				return true
			}
		}
	}
	// 2. Per-session attribution map. ISS-185 R2 code-lane MAJOR: a
	// provider may have previously advertised this model id via
	// heartbeat (it's in their per-session set) while their CURRENT
	// ModelID is something else. Without this iteration, ModelKnown
	// would return false → 404 even though a connected provider has
	// the model id in its session history.
	for _, set := range r.seenModelsByProvider {
		if _, ok := set[modelID]; ok {
			return true
		}
		for stored := range set {
			if modelKnownMatch(stored, modelID, normalizedQuery) {
				return true
			}
		}
	}
	return false
}

func modelKnownMatch(stored, modelID, normalizedQuery string) bool {
	if strings.EqualFold(stored, modelID) {
		return true
	}
	return billing.MatchesNormalizedKey(stored, normalizedQuery)
}

type StateUpdate struct {
	State      State
	Reason     string
	SlotsFree  *int
	SlotsTotal *int
	// RaiseMaxConcurrency, when above the live MaxConcurrency, lifts it with
	// a slots_total raise the ingest already bounded by the operator ceiling
	// (#2530 5.7). It never lowers the cap; the next heartbeat sets it.
	RaiseMaxConcurrency int
	LastAutoupdateEvent json.RawMessage
	At                  time.Time
}

func (r *Registry) ApplyStateUpdate(providerID, assignedID string, update StateUpdate) (*Provider, bool) {
	r.mu.Lock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		r.mu.Unlock()
		return nil, false
	}
	slotsFree := 0
	if update.SlotsFree != nil {
		slotsFree = *update.SlotsFree
	}
	thermal := update.Reason == "thermal_throttled"
	heldBefore := p.capacitySafetyHold
	staleCapacity := p.ignoreProviderOccupancy(update.State, slotsFree, thermal)
	returnsFromDegraded := false
	if r.canApplyProviderStateLocked(p, update.State) {
		if update.State != "" && update.State != StateReady && update.State != StateBusy {
			r.setStateLocked(p, update.State)
		} else if thermal && (p.State == StateReady || p.State == StateBusy) {
			r.setStateLocked(p, StateBusy)
		} else if !thermal && !staleCapacity {
			r.setStateLocked(p, update.State)
		} else if !thermal && p.State == StateDegraded && (update.State == StateReady || update.State == StateBusy) {
			returnsFromDegraded = true
		}
	}
	if update.SlotsFree != nil && !staleCapacity {
		p.SlotsFree = *update.SlotsFree
	}
	if update.RaiseMaxConcurrency > p.MaxConcurrency {
		p.MaxConcurrency = update.RaiseMaxConcurrency
	}
	seatsRaised := false
	if update.SlotsTotal != nil {
		// While the coordinator owns occupancy the reported free count is
		// ignored, so seats a raise adds (a CB grant moving 1 row to 4,
		// #2530 5.7) are added here. The added seats never exceed the free
		// count the same report gives, so rows the Mac says local work holds
		// stay closed; clampFreeToForwarded keeps the count within
		// slots_total minus the chats still forwarded.
		if staleCapacity && !thermal && !p.capacitySafetyHold && *update.SlotsTotal > p.SlotsTotal && p.SlotsTotal >= 0 {
			raised := p.SlotsFree + *update.SlotsTotal - p.SlotsTotal
			if update.SlotsFree != nil {
				raised = min(raised, max(p.SlotsFree, *update.SlotsFree))
			}
			seatsRaised = raised > p.SlotsFree
			p.SlotsFree = raised
		}
		p.SlotsTotal = *update.SlotsTotal
		if p.SlotsTotal > 0 && p.SlotsFree > p.SlotsTotal {
			p.SlotsFree = p.SlotsTotal
		}
	}
	p.clampFreeToForwarded()
	if returnsFromDegraded {
		r.setStateLocked(p, p.coordinatorOccupancyState())
	}
	if seatsRaised {
		heldBefore = true
	}
	r.applyOccupancyStateAfterHoldClearLocked(p, heldBefore)
	if len(update.LastAutoupdateEvent) > 0 {
		p.LastAutoupdateEvent = append(p.LastAutoupdateEvent[:0], update.LastAutoupdateEvent...)
	}
	at := update.At
	if at.IsZero() {
		at = time.Now().UTC()
	}
	priorReceipt := string(p.ReceiptPubkey) + "\x00" + string(p.PendingReceiptPubkey)
	rotationEvent := r.commitPendingReceiptPubkeyLocked(p, at)
	if string(p.ReceiptPubkey)+"\x00"+string(p.PendingReceiptPubkey) != priorReceipt {
		r.bumpSessionEpochLocked(p)
	}
	cp := *p
	emitter := r.receiptRotationEmitter
	r.mu.Unlock()
	if rotationEvent != nil && emitter != nil {
		emitter(*rotationEvent)
	}
	return &cp, true
}

func (r *Registry) SetNativeMTPTupleOffer(providerID, assignedID string, update NativeMTPTupleOfferUpdate) (Provider, bool) {
	return r.SetNativeMTPTupleOfferGuarded(providerID, assignedID, update, func(store func()) { store() })
}

// SetNativeMTPTupleOfferGuarded is SetNativeMTPTupleOffer whose store runs
// inside guard, under the registry lock: guard calls store only when the
// offer may still be admitted, so the admission check and the store are one
// step against a concurrent release publication. False when the session is
// not active or guard did not store.
func (r *Registry) SetNativeMTPTupleOfferGuarded(providerID, assignedID string, update NativeMTPTupleOfferUpdate, guard func(store func())) (Provider, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return Provider{}, false
	}
	stored := false
	guard(func() {
		r.storeNativeMTPTupleOfferLocked(p, update)
		stored = true
	})
	if !stored {
		return Provider{}, false
	}
	cp := *p
	cp.conn = nil
	cp.NativeMTPCanary = cloneNativeMTPCanaryDiagnostics(p.NativeMTPCanary)
	return cp, true
}

func (r *Registry) storeNativeMTPTupleOfferLocked(p *Provider, update NativeMTPTupleOfferUpdate) {
	at := update.OfferedAt
	if at.IsZero() {
		at = time.Now().UTC()
	}
	p.NativeMTPCanary = &NativeMTPCanaryDiagnostics{
		Offered:                       true,
		Status:                        "unknown",
		TargetGeneration:              update.TargetGeneration,
		ProviderRevision:              update.ProviderRevision,
		RuntimeRevision:               update.RuntimeRevision,
		NativeMTPAdmissionTupleSHA256: update.NativeMTPAdmissionTupleSHA256,
		ServedSnapshotID:              update.ServedSnapshotID,
		NativeMTPRuntimeTupleSHA256:   update.NativeMTPRuntimeTupleSHA256,
		ChallengeBankSHA256:           update.ChallengeBankSHA256,
		ChallengeBankReleaseID:        update.ChallengeBankReleaseID,
		ChallengeCorpusSHA256:         update.ChallengeCorpusSHA256,
		ModelID:                       update.ModelID,
		ModelHash:                     update.ModelHash,
		ModelHashAlgorithm:            update.ModelHashAlgorithm,
		TokenizerDigest:               update.TokenizerDigest,
		ArtifactDigest:                update.ArtifactDigest,
		ManifestDigest:                update.ManifestDigest,
		SidecarDigest:                 update.SidecarDigest,
		ProviderBinarySHA256:          update.ProviderBinarySHA256,
		RuntimeCDHash:                 update.RuntimeCDHash,
		CacheNamespace:                update.CacheNamespace,
		StateDigest:                   update.StateDigest,
		ProposalDepth:                 update.ProposalDepth,
		OfferedAt:                     at.UTC(),
	}
}

func (r *Registry) UpdateNativeMTPCanaryStatus(providerID, assignedID, runtimeTupleSHA256 string, update NativeMTPCanaryStatusUpdate) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID || p.NativeMTPCanary == nil ||
		p.NativeMTPCanary.NativeMTPRuntimeTupleSHA256 != runtimeTupleSHA256 {
		return false
	}
	p.NativeMTPCanary.Status = update.Status
	p.NativeMTPCanary.LastOutcome = update.LastOutcome
	p.NativeMTPCanary.LastReason = update.LastReason
	p.NativeMTPCanary.LastCheckedAt = update.LastCheckedAt.UTC()
	p.NativeMTPCanary.FreshUntil = update.FreshUntil.UTC()
	p.NativeMTPCanary.NextDueAt = update.NextDueAt.UTC()
	p.NativeMTPCanary.DisabledAt = update.DisabledAt.UTC()
	p.NativeMTPCanary.DisabledReason = update.DisabledReason
	return true
}

func (r *Registry) MarkNativeMTPTupleDisableSent(providerID, assignedID, runtimeTupleSHA256 string, at time.Time) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID || p.NativeMTPCanary == nil ||
		p.NativeMTPCanary.NativeMTPRuntimeTupleSHA256 != runtimeTupleSHA256 ||
		!p.NativeMTPCanary.TupleDisableSentAt.IsZero() {
		return false
	}
	if at.IsZero() {
		at = time.Now().UTC()
	}
	p.NativeMTPCanary.TupleDisableSentAt = at.UTC()
	return true
}

func (r *Registry) RemoveIfSession(providerID, assignedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID {
		return false
	}
	delete(r.providers, providerID)
	delete(r.sessions, assignedID)
	delete(r.seenModelsByProvider, providerID)
	r.clearBreakerStateLocked(providerID)
	return true
}

func (r *Registry) RemoveIfSessionState(providerID, assignedID string, state State) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID || p.State != state {
		return false
	}
	delete(r.providers, providerID)
	delete(r.sessions, assignedID)
	delete(r.seenModelsByProvider, providerID)
	r.clearBreakerStateLocked(providerID)
	return true
}

func (r *Registry) Resolve(providerID, assignedID string) (Provider, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	var p *Provider
	if providerID != "" {
		p = r.providers[providerID]
	} else if assignedID != "" {
		p = r.sessions[assignedID]
	}
	if p == nil || (assignedID != "" && p.AssignedID != assignedID) {
		return Provider{}, false
	}
	cp := *p
	cp.conn = nil
	cp.NativeMTPCanary = cloneNativeMTPCanaryDiagnostics(p.NativeMTPCanary)
	return cp, true
}

func (r *Registry) Conn(providerID, assignedID string) (net.Conn, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	p := r.providers[providerID]
	if p == nil || p.AssignedID != assignedID || p.conn == nil {
		return nil, fmt.Errorf("provider session not connected")
	}
	return p.conn, nil
}

// CurrentMaxConcurrency returns the live (already ingest-clamped) concurrency
// cap for a registered provider. Used by the state_update slot clamp so a
// provider cannot report slot counts above its own admitted capacity (#764
// audit R1, security lane).
func (r *Registry) CurrentMaxConcurrency(providerID string) (int, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	p := r.providers[providerID]
	if p == nil {
		return 0, false
	}
	return p.MaxConcurrency, true
}

func (r *Registry) Snapshot() []Provider {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]Provider, 0, len(r.providers))
	for _, p := range r.providers {
		out = append(out, snapshotProviderLocked(p))
	}
	return out
}

func snapshotProviderLocked(p *Provider) Provider {
	cp := *p
	cp.conn = nil
	cp.HardwareCapacity = cloneProviderHardwareCapacity(p.HardwareCapacity)
	cp.SafetyTelemetry = cloneProviderSafetyTelemetry(p.SafetyTelemetry)
	cp.CBSelfCheck = cloneProviderCBSelfCheck(p.CBSelfCheck)
	cp.EngineProfile = cloneEngineProfile(p.EngineProfile)
	cp.NativeMTPCanary = cloneNativeMTPCanaryDiagnostics(p.NativeMTPCanary)
	cp.WarmModels = cloneWarmModels(p.WarmModels)
	return cp
}

type RegistryOption func(*Registry)

// WithHeartbeatHashVerifier injects the SPEC-008 v0.3 Pillar A verifier used
// by the SPEC-011 PATH of ApplyHeartbeat per SPEC-002 v1.3.5 §7.1 R-7.1.5.
// If never set, the SPEC-011 PATH defaults to HashStatusUncatalogued (the
// conservative fallback for an un-injected Registry — tests typically either
// inject a stub or never exercise the SPEC-011 PATH).
func WithHeartbeatHashVerifier(fn HeartbeatHashVerifier) RegistryOption {
	return func(r *Registry) { r.hashVerifier = fn }
}

func WithModelIdentityVerifier(fn ModelIdentityVerifier) RegistryOption {
	return func(r *Registry) { r.modelIdentityVerifier = fn }
}

// WithModelIdentityResolver installs the SPEC-010 v1.7 request-based verdict
// callback; it takes precedence over WithModelIdentityVerifier.
func WithModelIdentityResolver(fn ModelIdentityResolver) RegistryOption {
	return func(r *Registry) { r.modelIdentityResolver = fn }
}

// SanctionResolver maps a canonical model id (ModelKey) to the identity of
// the signed catalog row it names; ok is false for an id no row carries.
type SanctionResolver func(modelKey string) (string, bool)

// WithSanctionResolver installs the catalog lookup SanctionKey uses. Unset,
// every id is its own sanction key (ModelKey).
func WithSanctionResolver(fn SanctionResolver) RegistryOption {
	return func(r *Registry) { r.sanctionResolver = fn }
}

// SanctionKey is the one identity every per-model sanction and its lookups
// key on (SPEC-036 FR-25, SPEC-002-R011): a signed catalog row is reachable
// under more than one name (its row key and its model_id), and every name of
// one row maps to that row's identity, so a provider cannot leave a
// suspension, scoring schedule, strike or identity pin behind by declaring
// the model under its other name. An id that names no catalog row keeps its
// ModelKey.
func (r *Registry) SanctionKey(modelID string) string {
	key := ModelKey(modelID)
	if r == nil || r.sanctionResolver == nil {
		return key
	}
	if row, ok := r.sanctionResolver(key); ok && row != "" {
		return ModelKey(row)
	}
	return key
}

// WithSwapEmitter injects the operator_model_swap callback per SPEC-002
// v1.3.5 §7.10. Default nil = no-op (Phase 2C ships the detection logic; Phase
// 2E ships the SQLite writer).
func WithSwapEmitter(fn SwapEventEmitter) RegistryOption {
	return func(r *Registry) { r.swapEmitter = fn }
}

// WithReceiptRotationEmitter injects the SPEC-015 receipt_rotation_detected
// audit callback. Default nil = no-op.
func WithReceiptRotationEmitter(fn ReceiptRotationEventEmitter) RegistryOption {
	return func(r *Registry) { r.receiptRotationEmitter = fn }
}
