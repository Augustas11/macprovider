package ws

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/modelidentity"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/relayblind"
	"github.com/augstar/macprovider-coordinator/internal/tier2"
)

type Hello struct {
	ToolSelectionCapabilities []pool.ToolSelectionCapability `json:"tool_selection_capabilities,omitempty"`
	VisionRuntimeCapabilities []pool.VisionRuntimeCapability `json:"vision_runtime_capabilities,omitempty"`
	ProbedCapabilities        []pool.ProbedCapability        `json:"probed_capabilities,omitempty"`
	ProbedCapabilitiesPresent bool                           `json:"-"`
	VerificationTier          string                         `json:"verification_tier,omitempty"`

	Type                   string                             `json:"type"`
	Version                int                                `json:"version"`
	Tier                   int                                `json:"tier"`
	ProviderID             string                             `json:"provider_id"`
	Hostname               string                             `json:"hostname"`
	ModelID                string                             `json:"model_id"`
	RuntimeSource          string                             `json:"runtime_source,omitempty"`
	FleetCacheProtocol     int                                `json:"fleet_cache_protocol,omitempty"`
	ModelHash              string                             `json:"model_hash,omitempty"`
	ModelHashAlgorithm     string                             `json:"model_hash_algorithm,omitempty"`
	WeightsManifestSHA256  string                             `json:"weights_manifest_sha256,omitempty"`
	WeightsHashAlgorithm   string                             `json:"weights_manifest_algorithm,omitempty"`
	ModelParamsB           float64                            `json:"model_params_b"`
	RAMGB                  int                                `json:"ram_gb"`
	MaxContextTokens       int                                `json:"max_context_tokens"`
	MaxConcurrency         int                                `json:"max_concurrency"`
	ThroughputTPSEstimate  float64                            `json:"throughput_tps_estimate"`
	ModelLoadTimeMs        int64                              `json:"model_load_time_ms,omitempty"`
	BinaryVersion          string                             `json:"binary_version"`
	Attestation            json.RawMessage                    `json:"attestation"`
	EndpointURL            *string                            `json:"endpoint_url,omitempty"`
	CatalogReleaseID       string                             `json:"catalog_release_id,omitempty"`
	CatalogPolicyVersion   string                             `json:"catalog_policy_version,omitempty"`
	CandidateCatalogSHA256 string                             `json:"catalog_candidate_sha256,omitempty"`
	CatalogSignerKeyID     string                             `json:"catalog_signer_key_id,omitempty"`
	CandidateRowIdentity   string                             `json:"catalog_row_identity,omitempty"`
	CompatibilitySetID     string                             `json:"compatibility_set_id,omitempty"`
	CredentialBootstrap    bool                               `json:"credential_bootstrap,omitempty"`
	ReferralCode           string                             `json:"referral_code,omitempty"`
	RelayBlindKeyRecords   []relayblind.KeyRecord             `json:"relay_blind_key_records,omitempty"`
	PrivacyKeyRecords      []relayblind.PrivacyKeyRecord      `json:"privacy_key_records,omitempty"`
	PrivacyEnrollment      *relayblind.PrivacyEnrollmentClaim `json:"privacy_enrollment,omitempty"`
	// WarmModels is the SPEC-001-R016 warm set, primary first; nil for a
	// provider without one (SPEC-002-R011).
	WarmModels []pool.WarmModel `json:"warm_models,omitempty"`
	// WarmModelsErr is why a malformed warm_models was dropped: the session
	// proceeds as legacy (SPEC-002-R011).
	WarmModelsErr error `json:"-"`
}

const (
	maxHandshakeHostnameBytes      = 253
	maxHandshakeModelIDBytes       = 256
	maxHandshakeBinaryVersionBytes = 32
	maxHandshakeMetadataBytes      = 1024
	maxReferralCodeBytes           = 256
)

type HelloAck struct {
	Type                      string `json:"type"`
	CoordinatorVersion        int    `json:"coordinator_version"`
	AssignedID                string `json:"assigned_id"`
	HeartbeatIntervalS        int    `json:"heartbeat_interval_s"`
	Tier                      string `json:"tier,omitempty"`
	RecommendedBinaryVersion  string `json:"recommended_binary_version,omitempty"`
	RequiredBinaryVersion     string `json:"required_binary_version,omitempty"`
	AutoupdateDrainExtensions bool   `json:"autoupdate_drain_extensions,omitempty"`
	// SPEC-003 v0.8 FR-C9.2 — populated only when a tokenless provisional
	// provider was just self-minted on this connect. Binary persists to
	// the top-level `provider_token` YAML key (FR-C9.3) so the next
	// reconnect carries Bearer. Note: top-level, NOT nested under
	// `auth:` — codex audit on PR #44 caught the prior spec/code drift.
	AssignedProviderToken string `json:"assigned_provider_token,omitempty"`
	PairOT                string `json:"pair_ot,omitempty"`
	ClaimURL              string `json:"claim_url,omitempty"`
	// The coordinator's admission verdict on this ACCEPT ack — one of
	// bearer_validated / self_minted / bearerless_duplicate (pool.AuthState).
	// mint_failed and the reject paths CLOSE the connection, so they never ride
	// an ack. Emission owner: SPEC-003 FR-C9.2a; field shape: SPEC-001 §6.5.1;
	// autoupdate interpretation: SPEC-020 v0.1.7 (runbook item 23). Propagated so
	// the provider enforces the SPEC-020 trust floor client-side (a
	// bearerless_duplicate race-loser stays notify-only) instead of inferring it.
	// Omitted (empty) by a coordinator with no token issuer → client falls back
	// to its inference.
	AuthState                     string `json:"auth_state,omitempty"`
	CatalogCompatible             bool   `json:"catalog_compatible,omitempty"`
	CatalogReleaseID              string `json:"catalog_release_id,omitempty"`
	CatalogPolicyVersion          string `json:"catalog_policy_version,omitempty"`
	CandidateCatalogSHA256        string `json:"catalog_candidate_sha256,omitempty"`
	CatalogSignerKeyID            string `json:"catalog_signer_key_id,omitempty"`
	CompatibilityPolicy           string `json:"compatibility_policy,omitempty"`
	AcceptedCompatibilitySetID    string `json:"accepted_compatibility_set_id,omitempty"`
	RecommendedCompatibilitySetID string `json:"recommended_compatibility_set_id,omitempty"`
	// CompatibilitySetRevoked is true only when AcceptedCompatibilitySetID is
	// exactly revoked (an update-only session, SPEC-002-R004). It is the one
	// signal that lets the provider move down to the recommendation
	// (SPEC-020-R007). Omitted otherwise, so older providers see no change.
	CompatibilitySetRevoked bool `json:"compatibility_set_revoked,omitempty"`
}

type AuthRequest struct {
	ToolSelectionCapabilities []pool.ToolSelectionCapability `json:"tool_selection_capabilities,omitempty"`
	VisionRuntimeCapabilities []pool.VisionRuntimeCapability `json:"vision_runtime_capabilities,omitempty"`
	ProbedCapabilities        []pool.ProbedCapability        `json:"probed_capabilities,omitempty"`
	ProbedCapabilitiesPresent bool                           `json:"-"`
	VerificationTier          string                         `json:"verification_tier,omitempty"`

	Type                           string                             `json:"type"`
	Version                        int                                `json:"version"`
	Stage                          string                             `json:"stage"`
	AuthAttemptID                  string                             `json:"auth_attempt_id,omitempty"`
	ProviderID                     string                             `json:"provider_id"`
	Hostname                       string                             `json:"hostname,omitempty"`
	ModelID                        string                             `json:"model_id,omitempty"`
	RuntimeSource                  string                             `json:"runtime_source,omitempty"`
	FleetCacheProtocol             int                                `json:"fleet_cache_protocol,omitempty"`
	ModelHash                      string                             `json:"model_hash,omitempty"`
	ModelHashAlgorithm             string                             `json:"model_hash_algorithm,omitempty"`
	WeightsManifestSHA256          string                             `json:"weights_manifest_sha256,omitempty"`
	WeightsHashAlgorithm           string                             `json:"weights_manifest_algorithm,omitempty"`
	ModelParamsB                   float64                            `json:"model_params_b,omitempty"`
	RAMGB                          int                                `json:"ram_gb,omitempty"`
	MaxContextTokens               int                                `json:"max_context_tokens,omitempty"`
	MaxConcurrency                 int                                `json:"max_concurrency,omitempty"`
	ThroughputTPSEstimate          float64                            `json:"throughput_tps_estimate,omitempty"`
	ModelLoadTimeMs                int64                              `json:"model_load_time_ms,omitempty"`
	BinaryVersion                  string                             `json:"binary_version,omitempty"`
	EndpointURL                    *string                            `json:"endpoint_url,omitempty"`
	ProviderECDHPublicKey          string                             `json:"provider_ecdh_public_key,omitempty"`
	ProviderReceiptPublicKey       string                             `json:"provider_receipt_public_key,omitempty"`
	ProviderReceiptPubkey          []byte                             `json:"-"`
	ProviderAdmissionPublicKey     string                             `json:"provider_admission_public_key,omitempty"`
	ProviderAdmissionPubkey        []byte                             `json:"-"`
	ProviderAdmissionNextPublicKey string                             `json:"provider_admission_next_public_key,omitempty"`
	ProviderAdmissionNextPubkey    []byte                             `json:"-"`
	ProviderAdmissionRecovery      bool                               `json:"provider_admission_recovery,omitempty"`
	Tier2Capabilities              Tier2Caps                          `json:"tier2_capabilities,omitempty"`
	AttestationToken               json.RawMessage                    `json:"attestation_token,omitempty"`
	IdentitySignature              string                             `json:"identity_signature,omitempty"`
	IdentityTranscriptSHA256       string                             `json:"identity_signature_transcript_sha256,omitempty"`
	SupportedModels                []string                           `json:"supported_models,omitempty"`
	PublishesSupportedModels       bool                               `json:"publishes_supported_models,omitempty"`
	CatalogReleaseID               string                             `json:"catalog_release_id,omitempty"`
	CatalogPolicyVersion           string                             `json:"catalog_policy_version,omitempty"`
	CandidateCatalogSHA256         string                             `json:"catalog_candidate_sha256,omitempty"`
	CatalogSignerKeyID             string                             `json:"catalog_signer_key_id,omitempty"`
	CandidateRowIdentity           string                             `json:"catalog_row_identity,omitempty"`
	CompatibilitySetID             string                             `json:"compatibility_set_id,omitempty"`
	CredentialBootstrap            bool                               `json:"credential_bootstrap,omitempty"`
	ReferralCode                   string                             `json:"referral_code,omitempty"`
	RelayBlindKeyRecords           []relayblind.KeyRecord             `json:"relay_blind_key_records,omitempty"`
	PrivacyKeyRecords              []relayblind.PrivacyKeyRecord      `json:"privacy_key_records,omitempty"`
	PrivacyEnrollment              *relayblind.PrivacyEnrollmentClaim `json:"privacy_enrollment,omitempty"`
	// WarmModels: see Hello.WarmModels. Initial stage only.
	WarmModels []pool.WarmModel `json:"warm_models,omitempty"`
	// WarmModelsErr: see Hello.WarmModelsErr.
	WarmModelsErr error `json:"-"`
}

type Spec010Presence struct {
	SupportedModels          bool
	PublishesSupportedModels bool
}

type Tier2Caps struct {
	EncryptedLeg                   bool     `json:"encrypted_leg"`
	Attestation                    bool     `json:"attestation"`
	AEADSuites                     []string `json:"aead_suites"`
	ResponseChunkPlaintextEnvelope bool     `json:"response_chunk_plaintext_envelope,omitempty"`
	InBandAEADRekeyV1              bool     `json:"in_band_aead_rekey_v1,omitempty"`
	TrustedPoolV1                  bool     `json:"trusted_pool_v1,omitempty"`
	CatalogMaterialHoldV1          bool     `json:"catalog_material_hold_v1,omitempty"`
	// RelayBlindSettlementReceiptV1 is the SPEC-001-R005 advertise-only
	// capability for the SPEC-015 §N.13 relay-blind settlement receipt.
	RelayBlindSettlementReceiptV1 bool `json:"relay_blind_settlement_receipt_v1,omitempty"`
	// ComputeScoreV1 is the SPEC-036 FR-21 scorer capability.
	ComputeScoreV1 bool `json:"compute_score_v1,omitempty"`
	// ComputeScoreReference is the SPEC-036 FR-26 scorer-only session
	// capability: the session is never routed buyer traffic.
	ComputeScoreReference bool `json:"compute_score_reference,omitempty"`
	// ShardGroupHeadV1 and ShardMemberV1 are the SPEC-051-R029 shard group
	// head and member session capabilities.
	ShardGroupHeadV1 bool `json:"shard_group_head_v1,omitempty"`
	ShardMemberV1    bool `json:"shard_member_v1,omitempty"`
	// WSMaxMessageBytes is the SPEC-001-R012 largest coordinator-to-provider
	// text message the provider's WebSocket accepts. Absent means the legacy
	// 1 MiB Foundation default.
	WSMaxMessageBytes WSMessageLimit `json:"ws_max_message_bytes,omitempty"`
}

// WSMessageLimit is the optional SPEC-001-R012 capability value. Any value that
// is not a JSON integer representable as int64 decodes as 0 (not advertised:
// the legacy 1 MiB limit) instead of failing the whole auth_request.
type WSMessageLimit int64

func (l *WSMessageLimit) UnmarshalJSON(data []byte) error {
	*l = 0
	n, err := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
	if err == nil {
		*l = WSMessageLimit(n)
	}
	return nil
}

type AuthChallenge struct {
	Type                        string   `json:"type"`
	Version                     int      `json:"version"`
	AuthAttemptID               string   `json:"auth_attempt_id"`
	AssignedID                  string   `json:"assigned_id"`
	AttestationChallenge        string   `json:"attestation_challenge"`
	AttestationFormats          []string `json:"attestation_formats"`
	CoordinatorECDHPublicKey    string   `json:"coordinator_ecdh_public_key"`
	SelectedAEADSuite           string   `json:"selected_aead_suite"`
	SelectedAEAD                string   `json:"selected_aead,omitempty"`
	KeyID                       string   `json:"key_id,omitempty"`
	ExpiresAt                   string   `json:"expires_at"`
	BootstrapIdentityPubkey     string   `json:"bootstrap_identity_public_key,omitempty"`
	AdmissionIdentityPubkey     string   `json:"admission_identity_public_key,omitempty"`
	AdmissionIdentityGeneration int      `json:"admission_identity_generation,omitempty"`
}

type AuthResponse struct {
	Type                      string             `json:"type"`
	Version                   int                `json:"version"`
	Status                    string             `json:"status"`
	AssignedID                string             `json:"assigned_id,omitempty"`
	HeartbeatIntervalS        int                `json:"heartbeat_interval_s,omitempty"`
	Tier                      string             `json:"tier,omitempty"`
	RecommendedBinaryVersion  string             `json:"recommended_binary_version,omitempty"`
	RequiredBinaryVersion     string             `json:"required_binary_version,omitempty"`
	AutoupdateDrainExtensions bool               `json:"autoupdate_drain_extensions,omitempty"`
	Tier2Session              *AuthTier2Session  `json:"tier2_session,omitempty"`
	Error                     *AuthResponseError `json:"error,omitempty"`
	// SPEC-003 v0.8 FR-C9.2 — populated only on proof-stage acceptance
	// when a tokenless provisional provider was just self-minted on this
	// connect. Never present on rejection-shaped responses.
	AssignedProviderToken string `json:"assigned_provider_token,omitempty"`
	PairOT                string `json:"pair_ot,omitempty"`
	ClaimURL              string `json:"claim_url,omitempty"`
	// Coordinator admission verdict on this ACCEPT ack; see the
	// HelloAck.AuthState note (emission SPEC-003 FR-C9.2a, shape SPEC-001 §6.5.1,
	// interpretation SPEC-020 v0.1.7). mint_failed / rejects close the
	// connection and never ride an ack.
	AuthState                           string `json:"auth_state,omitempty"`
	CatalogCompatible                   bool   `json:"catalog_compatible,omitempty"`
	CatalogReleaseID                    string `json:"catalog_release_id,omitempty"`
	CatalogPolicyVersion                string `json:"catalog_policy_version,omitempty"`
	CandidateCatalogSHA256              string `json:"catalog_candidate_sha256,omitempty"`
	CatalogSignerKeyID                  string `json:"catalog_signer_key_id,omitempty"`
	IdentityAdmissionMode               string `json:"identity_admission_mode,omitempty"`
	IdentityAdmissionKeyRole            string `json:"identity_admission_key_role,omitempty"`
	IdentityGeneration                  int    `json:"identity_generation,omitempty"`
	AdmissionIdentityPubkey             string `json:"admission_identity_public_key,omitempty"`
	AdmissionIdentityPreviousValidUntil string `json:"admission_identity_previous_valid_until,omitempty"`
	CompatibilityPolicy                 string `json:"compatibility_policy,omitempty"`
	AcceptedCompatibilitySetID          string `json:"accepted_compatibility_set_id,omitempty"`
	RecommendedCompatibilitySetID       string `json:"recommended_compatibility_set_id,omitempty"`
	TokenScope                          string `json:"token_scope,omitempty"`
	// See HelloAck.CompatibilitySetRevoked.
	CompatibilitySetRevoked bool `json:"compatibility_set_revoked,omitempty"`
}

type OwnershipEvent struct {
	Type        string `json:"type"`
	ProviderID  string `json:"provider_id"`
	GitHubLogin string `json:"github_login"`
	Event       string `json:"event"`
}

type AuthResponseError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

type AuthTier2Session struct {
	EncryptedLeg AuthEncryptedLegSession `json:"encrypted_leg"`
	Attestation  AuthAttestationSession  `json:"attestation"`
	ModelHash    AuthModelHashSession    `json:"model_hash"`
}

type AuthEncryptedLegSession struct {
	Enabled                        bool   `json:"enabled"`
	Alg                            string `json:"alg"`
	KID                            string `json:"kid"`
	RekeyAfterRequests             int    `json:"rekey_after_requests"`
	RekeyAfterSeconds              int    `json:"rekey_after_seconds"`
	ResponseChunkPlaintextEnvelope bool   `json:"response_chunk_plaintext_envelope,omitempty"`
	InBandAEADRekeyV1              bool   `json:"in_band_aead_rekey_v1,omitempty"`
}

// AEADRekeyRequest starts an in-band Tier-2 key rotation on an already
// authenticated provider WebSocket. The stable provider and assigned session
// identities do not change; only the encrypted-leg epoch is replaced.
type AEADRekeyRequest struct {
	Type                           string `json:"type"`
	Version                        int    `json:"version"`
	RekeyID                        string `json:"rekey_id"`
	AssignedID                     string `json:"assigned_id"`
	Reason                         string `json:"reason"`
	OldKID                         string `json:"old_kid"`
	CoordinatorECDHPublicKey       string `json:"coordinator_ecdh_public_key"`
	SelectedAEAD                   string `json:"selected_aead"`
	ExpiresAt                      string `json:"expires_at"`
	ResponseChunkPlaintextEnvelope bool   `json:"response_chunk_plaintext_envelope"`
}

type AEADRekeyResponse struct {
	Type                  string `json:"type"`
	Version               int    `json:"version"`
	RekeyID               string `json:"rekey_id"`
	AssignedID            string `json:"assigned_id"`
	OldKID                string `json:"old_kid"`
	NewKID                string `json:"new_kid"`
	ProviderECDHPublicKey string `json:"provider_ecdh_public_key"`
}

// AEADRekeyConfirmation is used for both commit directions. The outer binding
// is intentionally duplicated inside the encrypted proof so neither side can
// acknowledge a pending epoch without possessing its freshly derived key.
type AEADRekeyConfirmation struct {
	Type       string                 `json:"type"`
	Version    int                    `json:"version"`
	RekeyID    string                 `json:"rekey_id"`
	AssignedID string                 `json:"assigned_id"`
	OldKID     string                 `json:"old_kid"`
	NewKID     string                 `json:"new_kid"`
	Encrypted  bool                   `json:"encrypted"`
	Enc        tier2.AEADEnvelopeBody `json:"enc"`
}

type AEADRekeyProof struct {
	Type                     string `json:"type"`
	Version                  int    `json:"version"`
	RekeyID                  string `json:"rekey_id"`
	ProviderID               string `json:"provider_id"`
	AssignedID               string `json:"assigned_id"`
	OldKID                   string `json:"old_kid"`
	NewKID                   string `json:"new_kid"`
	ProviderECDHPublicKey    string `json:"provider_ecdh_public_key"`
	CoordinatorECDHPublicKey string `json:"coordinator_ecdh_public_key"`
	SelectedAEAD             string `json:"selected_aead"`
	ExpiresAt                string `json:"expires_at"`
}

type AuthAttestationSession struct {
	Status          string `json:"status"`
	Format          string `json:"format,omitempty"`
	RAMTierAttested bool   `json:"ram_tier_attested"`
}

type AuthModelHashSession struct {
	Status string `json:"status,omitempty"`
}

type Heartbeat struct {
	ConversationCache         *pool.ConversationCacheTelemetry `json:"conversation_cache,omitempty"`
	ToolSelectionCapabilities []pool.ToolSelectionCapability   `json:"tool_selection_capabilities,omitempty"`
	VisionRuntimeCapabilities []pool.VisionRuntimeCapability   `json:"vision_runtime_capabilities,omitempty"`
	ProbedCapabilities        []pool.ProbedCapability          `json:"probed_capabilities,omitempty"`
	ProbedCapabilitiesPresent bool                             `json:"-"`
	VerificationTier          string                           `json:"verification_tier,omitempty"`

	Type                    string                             `json:"type"`
	Status                  string                             `json:"status"`
	ModelID                 string                             `json:"model_id"`
	ModelParamsB            float64                            `json:"model_params_b"`
	RAMGB                   int                                `json:"ram_gb"`
	MaxContextTokens        int                                `json:"max_context_tokens"`
	MaxConcurrency          int                                `json:"max_concurrency"`
	SlotsFree               int                                `json:"slots_free"`
	SlotsTotal              int                                `json:"slots_total"`
	ThroughputTPSEstimate   float64                            `json:"throughput_tps_estimate"`
	RequestsServedSinceLast int                                `json:"requests_served_since_last"`
	AvgLatencyMSSinceLast   float64                            `json:"avg_latency_ms_since_last"`
	ThroughputTPSSinceLast  float64                            `json:"throughput_tps_since_last"`
	ModelHash               string                             `json:"model_hash,omitempty"`
	ModelHashAlgorithm      string                             `json:"model_hash_algorithm,omitempty"`
	WeightsManifestSHA256   string                             `json:"weights_manifest_sha256,omitempty"`
	WeightsHashAlgorithm    string                             `json:"weights_manifest_algorithm,omitempty"`
	Loading                 bool                               `json:"loading,omitempty"`
	LastAutoupdateEvent     json.RawMessage                    `json:"last_autoupdate_event,omitempty"`
	LastSupervisorEvent     json.RawMessage                    `json:"last_supervisor_event,omitempty"`
	ServiceInstanceID       string                             `json:"service_instance_id,omitempty"`
	HardwareSummary         *HardwareSummary                   `json:"hardware_summary,omitempty"`
	SafetyTelemetry         *pool.ProviderSafetyTelemetry      `json:"safety_telemetry,omitempty"`
	CBSelfCheck             *pool.ProviderCBSelfCheck          `json:"cb_self_check,omitempty"`
	EngineProfile           *pool.EngineProfile                `json:"engine_profile,omitempty"`
	RelayBlindKeyRecords    []relayblind.KeyRecord             `json:"relay_blind_key_records,omitempty"`
	PrivacyKeyRecords       []relayblind.PrivacyKeyRecord      `json:"privacy_key_records,omitempty"`
	PrivacyEnrollment       *relayblind.PrivacyEnrollmentClaim `json:"privacy_enrollment,omitempty"`
	// WarmModels: see Hello.WarmModels.
	WarmModels []pool.WarmModel `json:"warm_models,omitempty"`
}

type HeartbeatPresence struct {
	ModelHash             bool
	ModelHashAlgorithm    bool
	WeightsManifestSHA256 bool
	WeightsHashAlgorithm  bool
	Loading               bool
}

type DiagnosticStatus struct {
	Type                  string          `json:"type"`
	SchemaVersion         int             `json:"schema_version"`
	Reason                string          `json:"reason,omitempty"`
	ObservedAt            string          `json:"observed_at,omitempty"`
	ProviderID            string          `json:"provider_id"`
	AssignedID            string          `json:"assigned_id,omitempty"`
	BinaryVersion         string          `json:"binary_version,omitempty"`
	Status                string          `json:"status"`
	ModelID               string          `json:"model_id"`
	ModelLoaded           bool            `json:"model_loaded"`
	ModelHash             string          `json:"model_hash,omitempty"`
	ModelHashAlgorithm    string          `json:"model_hash_algorithm,omitempty"`
	UptimeS               int             `json:"uptime_s,omitempty"`
	RequestsTotal         int             `json:"requests_total,omitempty"`
	RequestsInFlight      int             `json:"requests_in_flight,omitempty"`
	ErrorsTotal           int             `json:"errors_total,omitempty"`
	RestartCount          int             `json:"restart_count,omitempty"`
	MemoryRSSMB           int             `json:"memory_rss_mb,omitempty"`
	MemoryPressure        string          `json:"memory_pressure,omitempty"`
	ThermalState          string          `json:"thermal_state,omitempty"`
	ThermallyThrottled    bool            `json:"thermally_throttled,omitempty"`
	LastConnectionFailure json.RawMessage `json:"last_connection_failure,omitempty"`
}

type IdlePrewarmEvent struct {
	Type   string `json:"type"`
	Event  string `json:"event"`
	Reason string `json:"reason,omitempty"`
}

type HardwareSummary struct {
	Chip              string  `json:"chip,omitempty"`
	BandwidthGBPerSec int64   `json:"bandwidth_gb_per_s,omitempty"`
	NetworkPowerKW    float64 `json:"network_power_kw,omitempty"`
	GPUCoresTotal     int     `json:"gpu_cores_total,omitempty"`
	CPUCoresTotal     int     `json:"cpu_cores_total,omitempty"`
}

type StateUpdate struct {
	Type                string          `json:"type"`
	State               string          `json:"state"`
	Reason              string          `json:"reason"`
	Since               string          `json:"since"`
	MetricsSnapshot     MetricsSnapshot `json:"metrics_snapshot"`
	LastAutoupdateEvent json.RawMessage `json:"last_autoupdate_event,omitempty"`
	LastSupervisorEvent json.RawMessage `json:"last_supervisor_event,omitempty"`
	ServiceInstanceID   string          `json:"service_instance_id,omitempty"`
}

type PreflightAck struct {
	Type             string `json:"type"`
	RequestID        string `json:"request_id"`
	Accepted         bool   `json:"accepted"`
	EstimatedWaitMS  int    `json:"estimated_wait_ms"`
	Reason           string `json:"reason"`
	MaxContextTokens int    `json:"max_context_tokens"`
}

type DrainStatus struct {
	Type                  string `json:"type"`
	Phase                 string `json:"phase"`
	InflightRequests      int    `json:"inflight_requests"`
	EstimatedDrainSeconds int    `json:"estimated_drain_seconds"`
}

type InferenceRequest struct {
	Type      string `json:"type"`
	RequestID string `json:"request_id"`
	Stream    bool   `json:"stream"`
	// ServedModelID names the warm-set entry the coordinator chose
	// (SPEC-001-R016 Request routing). It is set only for a provider that
	// reported warm_models, so a provider without one gets the same bytes as
	// before.
	ServedModelID   string                     `json:"served_model_id,omitempty"`
	Body            string                     `json:"body"`
	MaxOutputTokens *int                       `json:"max_output_tokens,omitempty"`
	Settlement      *SettlementReceiptMetadata `json:"settlement,omitempty"`
	ConversationKey string                     `json:"conversation_key,omitempty"`
	FleetCache      *FleetCacheGrant           `json:"fleet_cache,omitempty"`
	// ConversationCacheOnly marks ConversationKey as a cache-only SPEC-006-R012
	// auto-prefix key (SPEC-004 FR-SR-2, SPEC-048-R009). Never sent without a key.
	ConversationCacheOnly bool                       `json:"conversation_cache_only,omitempty"`
	BodyEncoding          string                     `json:"body_encoding,omitempty"`
	RelayBlindContext     *RelayBlindDispatchContext `json:"relay_blind_context,omitempty"`
	PrivacyClass          string                     `json:"privacy_class,omitempty"`
	// RelayBlindSettlement is the SPEC-001-R005 closed metadata object. It
	// rides only on a relay-blind dispatch that has a SPEC-022 R-14 route
	// snapshot; under SPEC-008 it is inside the encrypted plaintext instead.
	RelayBlindSettlement *RelayBlindSettlementMetadata `json:"relay_blind_settlement,omitempty"`
}

type FleetCacheGrant struct {
	ConversationKey string `json:"conversation_key"`
	Generation      int64  `json:"generation"`
}

// RelayBlindSettlementMetadata is the SPEC-001-R005 relay_blind_settlement
// object: exactly these sixteen members, all required and non-null.
type RelayBlindSettlementMetadata struct {
	AccountScope               string `json:"account_scope"`
	RequestID                  string `json:"request_id"`
	AttemptN                   int64  `json:"attempt_n"`
	ProviderID                 string `json:"provider_id"`
	ProviderReceiptKeyID       string `json:"provider_receipt_key_id"`
	ModelID                    string `json:"model_id"`
	ExpectedCatalogModelHash   string `json:"expected_catalog_model_hash"`
	CatalogID                  string `json:"catalog_id"`
	CatalogBodyDigest          string `json:"catalog_body_digest"`
	RouteSnapshotDigest        string `json:"route_snapshot_digest"`
	RouteSnapshotPolicyVersion string `json:"route_snapshot_policy_version"`
	RouteSnapshotMode          string `json:"route_snapshot_mode"`
	PendingDeadlineSeconds     int64  `json:"pending_deadline_seconds"`
	PaidEntrypoint             string `json:"paid_entrypoint"`
	PromptHashBasis            string `json:"prompt_hash_basis"`
	RelayBlindEnvelopeDigest   string `json:"relay_blind_envelope_digest"`
}

type RelayBlindDispatchContext struct {
	ExecutionAuthDigest   string `json:"execution_auth_digest"`
	EnvelopeDigest        string `json:"envelope_digest"`
	KID                   string `json:"kid"`
	ProviderBindingDigest string `json:"provider_binding_digest"`
	BuyerBindingDigest    string `json:"buyer_binding_digest"`
	AssignedSession       string `json:"assigned_session"`
	RequestID             string `json:"request_id"`
	InputTokenUpperBound  int64  `json:"input_token_upper_bound"`
	MaxOutputTokens       int64  `json:"max_output_tokens"`
	PrivacyClass          string `json:"privacy_class,omitempty"`
	// Settlement is not part of relay_blind_context. The dispatcher places it
	// in the frame's relay_blind_settlement member (SPEC-001-R005).
	Settlement *RelayBlindSettlementMetadata `json:"-"`
}

type RelayBlindValidation struct {
	ExecutionAuthDigest   string `json:"execution_auth_digest"`
	EnvelopeDigest        string `json:"envelope_digest"`
	KID                   string `json:"kid"`
	ProviderBindingDigest string `json:"provider_binding_digest"`
	BuyerBindingDigest    string `json:"buyer_binding_digest"`
	AssignedSession       string `json:"assigned_session"`
	RequestID             string `json:"request_id"`
	State                 string `json:"state"`
	InputTokens           int64  `json:"input_tokens"`
	InputTokenUpperBound  int64  `json:"input_token_upper_bound"`
	MaxOutputTokens       int64  `json:"max_output_tokens"`
	ErrorCode             string `json:"error_code,omitempty"`
}

type InferenceResponseValidation struct {
	Type                 string               `json:"type"`
	RequestID            string               `json:"request_id"`
	RelayBlindValidation RelayBlindValidation `json:"relay_blind_validation"`
}

type SettlementReceiptMetadata struct {
	AccountScope         string `json:"account_scope"`
	RequestID            string `json:"request_id"`
	AttemptN             int64  `json:"attempt_n"`
	ProviderID           string `json:"provider_id"`
	ProviderReceiptKeyID string `json:"provider_receipt_key_id"`
	ModelID              string `json:"model_id"`
	// ExecutionModelID is the provider-local served label the relayed body
	// names when it differs from the receipt identity model_id: a SPEC-022-R013
	// pool_manifest attempt signs model_id = pool_model_id while the runtime
	// is asked for its own label. Absent on every other frame.
	ExecutionModelID           string `json:"execution_model_id,omitempty"`
	ExpectedCatalogModelHash   string `json:"expected_catalog_model_hash"`
	CatalogID                  string `json:"catalog_id"`
	CatalogBodyDigest          string `json:"catalog_body_digest"`
	RouteSnapshotDigest        string `json:"route_snapshot_digest"`
	RouteSnapshotPolicyVersion string `json:"route_snapshot_policy_version"`
	RouteSnapshotMode          string `json:"route_snapshot_mode"`
	PromptHash                 string `json:"prompt_hash"`
	OutputPrefixStartByte      int64  `json:"output_prefix_start_byte"`
	PendingDeadlineSeconds     int64  `json:"pending_deadline_seconds"`
	// PoolRuntimeAuthorization is the SPEC-015 §N.12 per-request authorization
	// for a runtime that is not settlement eligible (a SPEC-046 loopback
	// runtime) to sign one v0.4 receipt. The coordinator attaches it only for a
	// SPEC-022-R012 pool attempt; it is absent from every other frame.
	PoolRuntimeAuthorization *PoolRuntimeAuthorization `json:"pool_runtime_authorization,omitempty"`
}

// PoolRuntimeAuthorization is the closed SPEC-015 §N.12 member. Its values
// equal the route snapshot's digested pool_id, manifest_core_digest, and
// runtime_source, and bind it to one request attempt, provider, and route
// snapshot digest. It is request metadata, never a receipt field.
type PoolRuntimeAuthorization struct {
	PoolID              string `json:"pool_id"`
	ManifestCoreDigest  string `json:"manifest_core_digest"`
	RuntimeSource       string `json:"runtime_source"`
	RequestID           string `json:"request_id"`
	AttemptN            int64  `json:"attempt_n"`
	ProviderID          string `json:"provider_id"`
	RouteSnapshotDigest string `json:"route_snapshot_digest"`
}

type InferenceResponseChunk struct {
	Type      string `json:"type"`
	RequestID string `json:"request_id"`
	Seq       int    `json:"seq"`
	Data      string `json:"data"`
}

type InferenceResponseEnd struct {
	Type                          string          `json:"type"`
	RequestID                     string          `json:"request_id"`
	Status                        string          `json:"status"`
	ChunksSent                    int             `json:"chunks_sent"`
	Usage                         json.RawMessage `json:"usage,omitempty"`
	Error                         string          `json:"error,omitempty"`
	Retryable                     *bool           `json:"retryable,omitempty"`
	TerminalStateTSUnixMS         int64           `json:"terminal_state_ts_unix_ms,omitempty"`
	ReceiptPendingDeadlineSeconds int64           `json:"receipt_pending_deadline_seconds,omitempty"`
	LateReceiptSettlement         string          `json:"late_receipt_settlement,omitempty"`
	// SPEC-015 v0.1.x: WS-tunneled non-streaming inference carries the
	// X-MacProvider-Receipt header value as a field on the
	// inference_response_end frame. Coordinator stamps it as the
	// response header when forwarding to the buyer, subject to the
	// same provider receipt-eligibility gate used on the HTTP-direct
	// path.
	Receipt              string                `json:"receipt,omitempty"`
	RelayBlindValidation *RelayBlindValidation `json:"relay_blind_validation,omitempty"`
	// RelayBlindSettlementReceipt is the one SPEC-015 §N.13 envelope on the
	// terminal frame of a dispatch that carried relay_blind_settlement
	// (SPEC-001-R005). It is internal: never copied to a buyer surface.
	RelayBlindSettlementReceipt string `json:"relay_blind_settlement_receipt,omitempty"`
	// GroupAttestation is the SPEC-051-R019 group attestation a shard group
	// head sends with its receipt. The coordinator verifies and stores it
	// and clears it before the frame reaches the buyer path.
	GroupAttestation json.RawMessage `json:"group_attestation,omitempty"`
	// ServedPath is the provider's SPEC-002-R007 served-path report. The
	// buyer path decodes and checks it strictly; it is a telemetry label
	// only and never reaches the buyer, routing, billing or settlement.
	ServedPath json.RawMessage `json:"served_path,omitempty"`
	// ShardGroupAttestationVerified is set by the coordinator, never decoded
	// from the wire: the SPEC-051-R019 group attestation on this frame
	// verified and was stored.
	ShardGroupAttestationVerified bool `json:"-"`
}

// SELivenessChallenge is sent by the coordinator to a provider that completed
// SE attestation (macprovider-se-p256-v1). The provider MUST sign the
// nonce+timestamp and echo both fields back in an SELivenessResponse.
// Distinct from auth attestation_challenge (Pillar-C token freshness).
type SELivenessChallenge struct {
	Type      string `json:"type"`
	Version   int    `json:"version"`
	Nonce     string `json:"nonce"`
	Timestamp string `json:"timestamp"`
}

// SELivenessResponse is sent by the provider in reply to an SELivenessChallenge.
// Coordinator verifies nonce+timestamp echo and ES256 signature over
// UTF-8(nonce+timestamp) using the stored SE public key.
type SELivenessResponse struct {
	Type      string `json:"type"`
	Version   int    `json:"version"`
	Nonce     string `json:"nonce"`
	Timestamp string `json:"timestamp"`
	PublicKey string `json:"public_key"`
	Signature string `json:"signature"`
}

// PrivacyPostureChallenge is the SPEC-049 challenge. Nonce is canonical
// unpadded base64url of 32 random bytes.
type PrivacyPostureChallenge struct {
	Type         string `json:"type"`
	Version      int    `json:"version"`
	Nonce        string `json:"nonce"`
	IssuedAtUnix int64  `json:"issued_at_unix"`
}

// PrivacyPostureResponse carries the signed posture statement. The coordinator
// recomputes framing from Statement; it does not trust a separate framing field.
type PrivacyPostureResponse struct {
	Type              string          `json:"type"`
	Version           int             `json:"version"`
	Statement         json.RawMessage `json:"statement"`
	SESignature       string          `json:"se_signature"`
	IdentitySignature string          `json:"identity_signature"`
}

type NativeMTPRuntimeTuple struct {
	ModelID              string `json:"model_id"`
	ModelHash            string `json:"model_hash"`
	ModelHashAlgorithm   string `json:"model_hash_algorithm"`
	ProviderRevision     string `json:"provider_revision"`
	RuntimeRevision      string `json:"runtime_revision"`
	TokenizerDigest      string `json:"tokenizer_digest"`
	ArtifactDigest       string `json:"artifact_digest"`
	ManifestDigest       string `json:"manifest_digest"`
	SidecarDigest        string `json:"sidecar_digest"`
	ProviderBinarySHA256 string `json:"provider_binary_sha256"`
	RuntimeCDHash        string `json:"runtime_cdhash"`
	CacheNamespace       string `json:"cache_namespace"`
	StateDigest          string `json:"state_digest"`
	ProposalDepth        int    `json:"proposal_depth"`
}

type NativeMTPCanaryRequest struct {
	Type                          string                  `json:"type"`
	Version                       int                     `json:"version"`
	RequestID                     string                  `json:"request_id"`
	ProviderID                    string                  `json:"provider_id"`
	AssignedID                    string                  `json:"assigned_id"`
	ModelID                       string                  `json:"model_id"`
	ModelHash                     string                  `json:"model_hash"`
	ModelHashAlgorithm            string                  `json:"model_hash_algorithm"`
	ProviderRevision              string                  `json:"provider_revision"`
	RuntimeRevision               string                  `json:"runtime_revision"`
	TargetGeneration              uint64                  `json:"target_generation"`
	TokenizerDigest               string                  `json:"tokenizer_digest"`
	ArtifactDigest                string                  `json:"artifact_digest"`
	ManifestDigest                string                  `json:"manifest_digest"`
	SidecarDigest                 string                  `json:"sidecar_digest"`
	ProviderBinarySHA256          string                  `json:"provider_binary_sha256"`
	RuntimeCDHash                 string                  `json:"runtime_cdhash"`
	CacheNamespace                string                  `json:"cache_namespace"`
	StateDigest                   string                  `json:"state_digest"`
	RuntimeTuple                  NativeMTPRuntimeTuple   `json:"runtime_tuple"`
	ChallengeID                   string                  `json:"challenge_id"`
	ChallengeCorpusSHA256         string                  `json:"challenge_corpus_sha256"`
	ChallengeBankSHA256           string                  `json:"challenge_bank_sha256"`
	NativeMTPAdmissionTupleSHA256 string                  `json:"native_mtp_admission_tuple_sha256"`
	ServedSnapshotID              string                  `json:"served_snapshot_id"`
	NativeMTPRuntimeTupleSHA256   string                  `json:"native_mtp_runtime_tuple_sha256"`
	ExpectedTokenIDSHA256         string                  `json:"expected_token_id_sha256"`
	ExpectedTerminalReason        string                  `json:"expected_terminal_reason"`
	ExpectedCounters              NativeMTPCanaryCounters `json:"expected_counters"`
	ExpectedCommittedStateSHA256  string                  `json:"expected_committed_state_sha256"`
	Nonce                         string                  `json:"nonce"`
	RequestDigest                 string                  `json:"request_digest"`
	IssuedAt                      string                  `json:"issued_at"`
	ExpiresAt                     string                  `json:"expires_at"`
	PromptTokenIDs                []int                   `json:"prompt_token_ids"`
	MaxCompletionTokens           int                     `json:"max_completion_tokens"`
	ProposalDepth                 int                     `json:"proposal_depth"`
}

type NativeMTPCanaryCounters struct {
	Accepted  uint64 `json:"accepted"`
	Rejected  uint64 `json:"rejected"`
	Bonus     uint64 `json:"bonus"`
	Committed uint64 `json:"committed"`
}

type NativeMTPCanaryResult struct {
	Type                        string                  `json:"type"`
	Version                     int                     `json:"version"`
	RequestID                   string                  `json:"request_id"`
	ProviderID                  string                  `json:"provider_id"`
	AssignedID                  string                  `json:"assigned_id"`
	RequestDigest               string                  `json:"request_digest"`
	ResultDigest                string                  `json:"result_digest"`
	TargetGeneration            uint64                  `json:"target_generation"`
	ProviderRevision            string                  `json:"provider_revision"`
	RuntimeRevision             string                  `json:"runtime_revision"`
	ChallengeID                 string                  `json:"challenge_id"`
	ChallengeBankSHA256         string                  `json:"challenge_bank_sha256"`
	Nonce                       string                  `json:"nonce"`
	NativeMTPRuntimeTupleSHA256 string                  `json:"native_mtp_runtime_tuple_sha256"`
	ExpectedTokenIDSHA256       string                  `json:"expected_token_id_sha256"`
	ActualTokenIDSHA256         string                  `json:"actual_token_id_sha256"`
	TerminalReason              string                  `json:"terminal_reason"`
	Counters                    NativeMTPCanaryCounters `json:"counters"`
	CommittedStateSHA256        string                  `json:"committed_state_sha256"`
	ActualDecodePath            string                  `json:"actual_decode_path"`
	FallbackUsed                bool                    `json:"fallback_used"`
	RuntimeTuple                NativeMTPRuntimeTuple   `json:"runtime_tuple"`
	Diagnostic                  string                  `json:"diagnostic,omitempty"`
}

type NativeMTPTupleOffer struct {
	Type                          string                `json:"type"`
	Version                       int                   `json:"version"`
	ProviderID                    string                `json:"provider_id"`
	AssignedID                    string                `json:"assigned_id"`
	TargetGeneration              uint64                `json:"target_generation"`
	ProviderRevision              string                `json:"provider_revision"`
	RuntimeRevision               string                `json:"runtime_revision"`
	RuntimeTuple                  NativeMTPRuntimeTuple `json:"runtime_tuple"`
	NativeMTPAdmissionTupleSHA256 string                `json:"native_mtp_admission_tuple_sha256"`
	ServedSnapshotID              string                `json:"served_snapshot_id"`
	NativeMTPRuntimeTupleSHA256   string                `json:"native_mtp_runtime_tuple_sha256"`
	SidecarDigest                 string                `json:"sidecar_digest"`
	ChallengeBankReleaseID        string                `json:"challenge_bank_release_id"`
	ChallengeBankSHA256           string                `json:"challenge_bank_sha256"`
	ChallengeCorpusSHA256         string                `json:"challenge_corpus_sha256"`
	SelftestProfile               string                `json:"selftest_profile"`
	SelftestPassDigest            string                `json:"selftest_pass_digest"`
	SelftestObservedAt            string                `json:"selftest_observed_at"`
}

type NativeMTPTupleDisable struct {
	Type                          string `json:"type"`
	Version                       int    `json:"version"`
	ProviderID                    string `json:"provider_id"`
	AssignedID                    string `json:"assigned_id"`
	TargetGeneration              uint64 `json:"target_generation"`
	NativeMTPAdmissionTupleSHA256 string `json:"native_mtp_admission_tuple_sha256"`
	ServedSnapshotID              string `json:"served_snapshot_id"`
	NativeMTPRuntimeTupleSHA256   string `json:"native_mtp_runtime_tuple_sha256"`
	Reason                        string `json:"reason"`
	Nonce                         string `json:"nonce"`
	IssuedAt                      string `json:"issued_at"`
	RequestDigest                 string `json:"request_digest"`
}

type CancelRequest struct {
	Type      string `json:"type"`
	RequestID string `json:"request_id"`
	Reason    string `json:"reason"`
	// DeliveredOutputBytes is the canonical delivered output byte count the
	// buyer received when a buyer_disconnected cancel retired the request
	// (SPEC-001 §6.6, SPEC-015 §N.7). Omitted when unknown.
	DeliveredOutputBytes *int64 `json:"delivered_output_bytes,omitempty"`
}

type NakError struct {
	Code    string                 `json:"code"`
	Message string                 `json:"message,omitempty"`
	Details map[string]interface{} `json:"details,omitempty"`
}

type Nak struct {
	Type      string   `json:"type"`
	InReplyTo string   `json:"in_reply_to"`
	Error     NakError `json:"error"`
}

// PreflightRejection is a typed preflight_ack rejection reason.
type PreflightRejection string

const (
	PreflightRejectionContextExceedsCapacity PreflightRejection = "context_exceeds_capacity"
	PreflightRejectionQueueFull              PreflightRejection = "queue_full"
	PreflightRejectionDraining               PreflightRejection = "draining"
	// PreflightRejectionModelNotLoaded is also the SPEC-001-R016 answer when
	// served_model_id names no warm entry: retryable on another entry.
	PreflightRejectionModelNotLoaded PreflightRejection = "model_not_loaded"
	PreflightRejectionUnhealthy      PreflightRejection = "unhealthy"
	PreflightRejectionTierMismatch   PreflightRejection = "tier_mismatch"
)

var preflightRejectionReasons = map[string]struct{}{
	string(PreflightRejectionContextExceedsCapacity): {},
	string(PreflightRejectionQueueFull):              {},
	string(PreflightRejectionDraining):               {},
	string(PreflightRejectionModelNotLoaded):         {},
	string(PreflightRejectionUnhealthy):              {},
	string(PreflightRejectionTierMismatch):           {},
}

// Rejection is the typed reason of a rejecting ack; empty when accepted.
// ParsePreflightAck admits only the reasons above.
func (a PreflightAck) Rejection() PreflightRejection {
	if a.Accepted {
		return ""
	}
	return PreflightRejection(a.Reason)
}

type MetricsSnapshot struct {
	SlotsFree  *int `json:"slots_free"`
	SlotsTotal *int `json:"slots_total"`
}

func ParseHello(payload []byte) (Hello, string, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return Hello{}, "json", err
	}

	var h Hello
	if v, ok := raw["tool_selection_capabilities"]; ok {
		if err := json.Unmarshal(v, &h.ToolSelectionCapabilities); err != nil {
			return Hello{}, "tool_selection_capabilities", err
		}
	}
	if v, ok := raw["vision_runtime_capabilities"]; ok {
		if err := json.Unmarshal(v, &h.VisionRuntimeCapabilities); err != nil {
			return Hello{}, "vision_runtime_capabilities", err
		}
	}
	if v, ok := raw["probed_capabilities"]; ok {
		h.ProbedCapabilitiesPresent = true
		if err := json.Unmarshal(v, &h.ProbedCapabilities); err != nil {
			return Hello{}, "probed_capabilities", err
		}
		h.ProbedCapabilities = pool.NormalizeProbedCapabilities(h.ProbedCapabilities)
	}
	if v, ok := raw["verification_tier"]; ok {
		if err := json.Unmarshal(v, &h.VerificationTier); err != nil {
			return Hello{}, "verification_tier", err
		}
		h.VerificationTier = pool.NormalizeVerificationTier(h.VerificationTier)
	}
	if err := requireString(raw, "type", &h.Type); err != nil {
		return Hello{}, err.Field, err
	}
	if h.Type != "hello" {
		return Hello{}, "type", fmt.Errorf("expected hello, got %q", h.Type)
	}
	if err := requireInt(raw, "version", &h.Version); err != nil {
		return Hello{}, err.Field, err
	}
	if err := requireInt(raw, "tier", &h.Tier); err != nil {
		return Hello{}, err.Field, err
	}
	if err := requireString(raw, "provider_id", &h.ProviderID); err != nil {
		return Hello{}, err.Field, err
	}
	// Issue #274: gate WS self-serve registration on the same
	// providerIDPattern that pinned-provider config validation enforces, so
	// the "/" delimiter inside pool.Provider.SortKey stays unambiguous.
	if err := config.ValidateProviderID(h.ProviderID); err != nil {
		return Hello{}, "provider_id", err
	}
	if err := requireString(raw, "hostname", &h.Hostname); err != nil {
		return Hello{}, err.Field, err
	}
	if len([]byte(h.Hostname)) > maxHandshakeHostnameBytes {
		return Hello{}, "hostname", fmt.Errorf("hostname exceeds %d bytes", maxHandshakeHostnameBytes)
	}
	if err := requireModelID(raw, "model_id", &h.ModelID); err != nil {
		return Hello{}, err.Field, err
	}
	if len([]byte(h.ModelID)) > maxHandshakeModelIDBytes {
		return Hello{}, "model_id", fmt.Errorf("model_id exceeds %d bytes", maxHandshakeModelIDBytes)
	}
	if field, err := parseOptionalRuntimeSource(raw, &h.RuntimeSource); err != nil {
		return Hello{}, field, err
	}
	if field, err := parseFleetCacheProtocol(raw, &h.FleetCacheProtocol); err != nil {
		return Hello{}, field, err
	}
	if v, ok := raw["model_hash"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &h.ModelHash); err != nil {
			return Hello{}, "model_hash", err
		}
		if containsControlChar(h.ModelHash) {
			return Hello{}, "model_hash", fieldError{Field: "model_hash"}
		}
	}
	if field, err := parseModelIdentityMetadata(
		raw,
		h.ModelHash,
		&h.ModelHashAlgorithm,
		&h.WeightsManifestSHA256,
		&h.WeightsHashAlgorithm,
	); err != nil {
		return Hello{}, field, err
	}
	if err := requireFloat(raw, "model_params_b", &h.ModelParamsB); err != nil {
		return Hello{}, err.Field, err
	}
	if err := requireInt(raw, "ram_gb", &h.RAMGB); err != nil {
		return Hello{}, err.Field, err
	}
	if err := requireInt(raw, "max_context_tokens", &h.MaxContextTokens); err != nil {
		return Hello{}, err.Field, err
	}
	if err := requireInt(raw, "max_concurrency", &h.MaxConcurrency); err != nil {
		return Hello{}, err.Field, err
	}
	if err := requireFloat(raw, "throughput_tps_estimate", &h.ThroughputTPSEstimate); err != nil {
		return Hello{}, err.Field, err
	}
	if v, ok := raw["model_load_time_ms"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &h.ModelLoadTimeMs); err != nil {
			return Hello{}, "model_load_time_ms", err
		}
	}
	if err := requireString(raw, "binary_version", &h.BinaryVersion); err != nil {
		return Hello{}, err.Field, err
	}
	if len([]byte(h.BinaryVersion)) > maxHandshakeBinaryVersionBytes {
		return Hello{}, "binary_version", fmt.Errorf("binary_version exceeds %d bytes", maxHandshakeBinaryVersionBytes)
	}
	attestation, ok := raw["attestation"]
	if ok {
		if len(attestation) > maxHandshakeMetadataBytes {
			return Hello{}, "attestation", fmt.Errorf("attestation exceeds %d bytes", maxHandshakeMetadataBytes)
		}
		h.Attestation = attestation
	}
	if v, ok := raw["endpoint_url"]; ok && string(v) != "null" {
		var endpoint string
		if err := json.Unmarshal(v, &endpoint); err != nil {
			return Hello{}, "endpoint_url", err
		}
		if containsControlChar(endpoint) {
			return Hello{}, "endpoint_url", fieldError{Field: "endpoint_url"}
		}
		h.EndpointURL = &endpoint
	}
	if v, ok := raw["credential_bootstrap"]; ok {
		if string(v) == "null" || json.Unmarshal(v, &h.CredentialBootstrap) != nil {
			return Hello{}, "credential_bootstrap", fmt.Errorf("credential_bootstrap must be a bool")
		}
	}
	if v, ok := raw["referral_code"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &h.ReferralCode); err != nil || len([]byte(h.ReferralCode)) > maxReferralCodeBytes || containsControlChar(h.ReferralCode) {
			return Hello{}, "referral_code", fmt.Errorf("referral_code must be a string of at most %d bytes", maxReferralCodeBytes)
		}
	}
	if field, err := parseCatalogAdmissionMetadata(raw, &h.CatalogReleaseID, &h.CatalogPolicyVersion, &h.CandidateCatalogSHA256, &h.CatalogSignerKeyID, &h.CandidateRowIdentity); err != nil {
		return Hello{}, field, err
	}
	parseOptionalCompatibilitySetID(raw, &h.CompatibilitySetID)
	if field, err := parseRelayBlindKeyRecords(raw, &h.RelayBlindKeyRecords); err != nil {
		return Hello{}, field, err
	}
	if field, err := parsePrivacyKeyRecords(raw, &h.PrivacyKeyRecords); err != nil {
		return Hello{}, field, err
	}
	if field, err := parsePrivacyEnrollment(raw, &h.PrivacyEnrollment); err != nil {
		return Hello{}, field, err
	}
	warmModels, err := parseWarmModels(raw, warmModelsTopLevel{ramGB: h.RAMGB})
	if err == nil {
		// A hello carries no supported_models: its warm set is its model.
		err = validateWarmModelsSupported(warmModels, nil, h.ModelID)
	}
	if err != nil {
		h.WarmModelsErr = err
		return h, "", nil
	}
	h.WarmModels = warmModels
	return h, "", nil
}

func ParseFirstAuthMessage(payload []byte) (string, int, error) {
	typ, version, _, err := parseFirstAuthMessageWithField(payload)
	return typ, version, err
}

func parseFirstAuthMessageWithField(payload []byte) (string, int, string, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return "", 0, "json", err
	}
	var typ string
	if err := requireString(raw, "type", &typ); err != nil {
		return "", 0, err.Field, err
	}
	var version int
	if err := requireAuthVersion(raw, &version); err != nil {
		return typ, 0, err.Field, err
	}
	return typ, version, "", nil
}

func ParseAuthRequest(payload []byte) (AuthRequest, Spec010Presence, string, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return AuthRequest{}, Spec010Presence{}, "json", err
	}
	var req AuthRequest
	if v, ok := raw["tool_selection_capabilities"]; ok {
		if err := json.Unmarshal(v, &req.ToolSelectionCapabilities); err != nil {
			return AuthRequest{}, Spec010Presence{}, "tool_selection_capabilities", err
		}
	}
	if v, ok := raw["vision_runtime_capabilities"]; ok {
		if err := json.Unmarshal(v, &req.VisionRuntimeCapabilities); err != nil {
			return AuthRequest{}, Spec010Presence{}, "vision_runtime_capabilities", err
		}
	}
	if v, ok := raw["probed_capabilities"]; ok {
		req.ProbedCapabilitiesPresent = true
		if err := json.Unmarshal(v, &req.ProbedCapabilities); err != nil {
			return AuthRequest{}, Spec010Presence{}, "probed_capabilities", err
		}
		req.ProbedCapabilities = pool.NormalizeProbedCapabilities(req.ProbedCapabilities)
	}
	if v, ok := raw["verification_tier"]; ok {
		if err := json.Unmarshal(v, &req.VerificationTier); err != nil {
			return AuthRequest{}, Spec010Presence{}, "verification_tier", err
		}
		req.VerificationTier = pool.NormalizeVerificationTier(req.VerificationTier)
	}
	if err := requireString(raw, "type", &req.Type); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if req.Type != "auth_request" {
		return AuthRequest{}, Spec010Presence{}, "type", fmt.Errorf("expected auth_request, got %q", req.Type)
	}
	if err := requireAuthVersion(raw, &req.Version); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if req.Version != 2 {
		return AuthRequest{}, Spec010Presence{}, "version", fmt.Errorf("unsupported auth_request version %d", req.Version)
	}
	if err := requireString(raw, "stage", &req.Stage); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	switch req.Stage {
	case "initial":
		return parseAuthInitial(raw, req)
	case "proof":
		return parseAuthProof(raw, req)
	default:
		return AuthRequest{}, Spec010Presence{}, "stage", fmt.Errorf("unsupported auth_request stage %q", req.Stage)
	}
}

func parseAuthInitial(raw map[string]json.RawMessage, req AuthRequest) (AuthRequest, Spec010Presence, string, error) {
	if err := requireString(raw, "provider_id", &req.ProviderID); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	// Issue #274: see ParseHello comment — same canonical validator.
	if err := config.ValidateProviderID(req.ProviderID); err != nil {
		return AuthRequest{}, Spec010Presence{}, "provider_id", err
	}
	if err := requireString(raw, "hostname", &req.Hostname); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if len([]byte(req.Hostname)) > maxHandshakeHostnameBytes {
		return AuthRequest{}, Spec010Presence{}, "hostname", fmt.Errorf("hostname exceeds %d bytes", maxHandshakeHostnameBytes)
	}
	if err := requireModelID(raw, "model_id", &req.ModelID); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if len([]byte(req.ModelID)) > maxHandshakeModelIDBytes {
		return AuthRequest{}, Spec010Presence{}, "model_id", fmt.Errorf("model_id exceeds %d bytes", maxHandshakeModelIDBytes)
	}
	if field, err := parseOptionalRuntimeSource(raw, &req.RuntimeSource); err != nil {
		return AuthRequest{}, Spec010Presence{}, field, err
	}
	if field, err := parseFleetCacheProtocol(raw, &req.FleetCacheProtocol); err != nil {
		return AuthRequest{}, Spec010Presence{}, field, err
	}
	if v, ok := raw["model_hash"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.ModelHash); err != nil {
			return AuthRequest{}, Spec010Presence{}, "model_hash", err
		}
		if containsControlChar(req.ModelHash) {
			return AuthRequest{}, Spec010Presence{}, "model_hash", fieldError{Field: "model_hash"}
		}
	}
	if field, err := parseModelIdentityMetadata(
		raw,
		req.ModelHash,
		&req.ModelHashAlgorithm,
		&req.WeightsManifestSHA256,
		&req.WeightsHashAlgorithm,
	); err != nil {
		return AuthRequest{}, Spec010Presence{}, field, err
	}
	if err := requireFloat(raw, "model_params_b", &req.ModelParamsB); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if err := requireInt(raw, "ram_gb", &req.RAMGB); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if err := requireInt(raw, "max_context_tokens", &req.MaxContextTokens); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if err := requireInt(raw, "max_concurrency", &req.MaxConcurrency); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if err := requireFloat(raw, "throughput_tps_estimate", &req.ThroughputTPSEstimate); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if v, ok := raw["model_load_time_ms"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.ModelLoadTimeMs); err != nil {
			return AuthRequest{}, Spec010Presence{}, "model_load_time_ms", err
		}
	}
	if err := requireString(raw, "binary_version", &req.BinaryVersion); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if len([]byte(req.BinaryVersion)) > maxHandshakeBinaryVersionBytes {
		return AuthRequest{}, Spec010Presence{}, "binary_version", fmt.Errorf("binary_version exceeds %d bytes", maxHandshakeBinaryVersionBytes)
	}
	if v, ok := raw["endpoint_url"]; ok && string(v) != "null" {
		var endpoint string
		if err := json.Unmarshal(v, &endpoint); err != nil {
			return AuthRequest{}, Spec010Presence{}, "endpoint_url", err
		}
		if containsControlChar(endpoint) {
			return AuthRequest{}, Spec010Presence{}, "endpoint_url", fieldError{Field: "endpoint_url"}
		}
		req.EndpointURL = &endpoint
	}
	if v, ok := raw["credential_bootstrap"]; ok {
		if string(v) == "null" || json.Unmarshal(v, &req.CredentialBootstrap) != nil {
			return AuthRequest{}, Spec010Presence{}, "credential_bootstrap", fmt.Errorf("credential_bootstrap must be a bool")
		}
	}
	if v, ok := raw["provider_admission_recovery"]; ok {
		if string(v) == "null" || json.Unmarshal(v, &req.ProviderAdmissionRecovery) != nil {
			return AuthRequest{}, Spec010Presence{}, "provider_admission_recovery", fmt.Errorf("provider_admission_recovery must be a bool")
		}
	}
	if v, ok := raw["referral_code"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.ReferralCode); err != nil || len([]byte(req.ReferralCode)) > maxReferralCodeBytes || containsControlChar(req.ReferralCode) {
			return AuthRequest{}, Spec010Presence{}, "referral_code", fmt.Errorf("referral_code must be a string of at most %d bytes", maxReferralCodeBytes)
		}
	}
	if err := requireString(raw, "provider_ecdh_public_key", &req.ProviderECDHPublicKey); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if v, ok := raw["provider_receipt_public_key"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.ProviderReceiptPublicKey); err != nil {
			return AuthRequest{}, Spec010Presence{}, "provider_receipt_public_key", err
		}
		pubkey, err := base64.StdEncoding.DecodeString(req.ProviderReceiptPublicKey)
		if err != nil {
			return AuthRequest{}, Spec010Presence{}, "provider_receipt_public_key", err
		}
		if len(pubkey) != 32 {
			return AuthRequest{}, Spec010Presence{}, "provider_receipt_public_key", fmt.Errorf("provider_receipt_public_key must decode to 32 bytes")
		}
		req.ProviderReceiptPubkey = append([]byte(nil), pubkey...)
	}
	if v, ok := raw["provider_admission_public_key"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.ProviderAdmissionPublicKey); err != nil {
			return AuthRequest{}, Spec010Presence{}, "provider_admission_public_key", err
		}
		pubkey, err := base64.StdEncoding.DecodeString(req.ProviderAdmissionPublicKey)
		if err != nil {
			return AuthRequest{}, Spec010Presence{}, "provider_admission_public_key", err
		}
		if len(pubkey) != ed25519.PublicKeySize {
			return AuthRequest{}, Spec010Presence{}, "provider_admission_public_key", fmt.Errorf("provider_admission_public_key must decode to %d bytes", ed25519.PublicKeySize)
		}
		req.ProviderAdmissionPubkey = append([]byte(nil), pubkey...)
	}
	if v, ok := raw["provider_admission_next_public_key"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.ProviderAdmissionNextPublicKey); err != nil {
			return AuthRequest{}, Spec010Presence{}, "provider_admission_next_public_key", err
		}
		pubkey, err := base64.StdEncoding.DecodeString(req.ProviderAdmissionNextPublicKey)
		if err != nil {
			return AuthRequest{}, Spec010Presence{}, "provider_admission_next_public_key", err
		}
		if len(pubkey) != ed25519.PublicKeySize {
			return AuthRequest{}, Spec010Presence{}, "provider_admission_next_public_key", fmt.Errorf("provider_admission_next_public_key must decode to %d bytes", ed25519.PublicKeySize)
		}
		req.ProviderAdmissionNextPubkey = append([]byte(nil), pubkey...)
	}
	capsRaw, ok := raw["tier2_capabilities"]
	if !ok {
		return AuthRequest{}, Spec010Presence{}, "missing tier2_capabilities", fieldError{Field: "missing tier2_capabilities"}
	}
	if err := json.Unmarshal(capsRaw, &req.Tier2Capabilities); err != nil {
		return AuthRequest{}, Spec010Presence{}, "tier2_capabilities", err
	}
	// SPEC-010 v1.5 R-3.1.9 mandates the LOCKED reason-text substring
	// for each first-failure validation step. JSON-type failures MUST
	// surface "supported_models must be array of strings" (NOT a bare
	// "supported_models" badField — that would miss the
	// isSpec010CatalogBadField allowlist and fall through to the
	// generic close path, violating AC-K.15).
	presence := Spec010Presence{}
	if v, ok := raw["supported_models"]; ok {
		presence.SupportedModels = true
		if string(v) == "null" {
			return AuthRequest{}, presence, "supported_models must be array of strings", fieldError{Field: "supported_models must be array of strings"}
		}
		if err := json.Unmarshal(v, &req.SupportedModels); err != nil {
			return AuthRequest{}, presence, "supported_models must be array of strings", fieldError{Field: "supported_models must be array of strings"}
		}
	}
	if v, ok := raw["publishes_supported_models"]; ok {
		presence.PublishesSupportedModels = true
		if string(v) == "null" {
			return AuthRequest{}, presence, "publishes_supported_models", fmt.Errorf("publishes_supported_models must be a bool")
		}
		if err := json.Unmarshal(v, &req.PublishesSupportedModels); err != nil {
			return AuthRequest{}, presence, "publishes_supported_models", err
		}
	}
	if presence.SupportedModels {
		if len(req.SupportedModels) == 0 {
			return AuthRequest{}, presence, "supported_models cannot be empty", fieldError{Field: "supported_models cannot be empty"}
		}
		for _, model := range req.SupportedModels {
			if len([]byte(model)) > 256 {
				return AuthRequest{}, presence, "supported_models entry exceeds 256 bytes", fieldError{Field: "supported_models entry exceeds 256 bytes"}
			}
		}
		if len(req.SupportedModels) > 64 {
			return AuthRequest{}, presence, "supported_models exceeds 64 entries", fieldError{Field: "supported_models exceeds 64 entries"}
		}
		// SPEC-002-R011: an entry that is not a well-formed model id
		// (surrounding whitespace, control or non-canonical characters) is
		// no model id string.
		for _, model := range req.SupportedModels {
			if !wellFormedModelID(model) {
				return AuthRequest{}, presence, "supported_models must be array of strings", fieldError{Field: "supported_models must be array of strings"}
			}
		}
		seen := make(map[string]struct{}, len(req.SupportedModels))
		for _, model := range req.SupportedModels {
			normalized := normalizeSupportedModelEntry(model)
			if _, ok := seen[normalized]; ok {
				return AuthRequest{}, presence, "supported_models contains duplicate entries", fieldError{Field: "supported_models contains duplicate entries"}
			}
			seen[normalized] = struct{}{}
		}
		// SPEC-010 v1.5 R-3.1.4 / R-3.1.9 — containment failure surfaces
		// the LOCKED substring "model_id not in supported_models". The
		// inverted ordering caught by the pre-merge audit is excluded
		// from the AC-K.15 allowlist; only the verbatim spec substring
		// passes isSpec010CatalogBadField.
		if _, ok := seen[normalizeSupportedModelEntry(req.ModelID)]; !ok {
			return AuthRequest{}, presence, "model_id not in supported_models", fieldError{Field: "model_id not in supported_models"}
		}
	}
	if field, err := parseCatalogAdmissionMetadata(raw, &req.CatalogReleaseID, &req.CatalogPolicyVersion, &req.CandidateCatalogSHA256, &req.CatalogSignerKeyID, &req.CandidateRowIdentity); err != nil {
		return AuthRequest{}, presence, field, err
	}
	parseOptionalCompatibilitySetID(raw, &req.CompatibilitySetID)
	if field, err := parseRelayBlindKeyRecords(raw, &req.RelayBlindKeyRecords); err != nil {
		return AuthRequest{}, presence, field, err
	}
	if field, err := parsePrivacyKeyRecords(raw, &req.PrivacyKeyRecords); err != nil {
		return AuthRequest{}, presence, field, err
	}
	if field, err := parsePrivacyEnrollment(raw, &req.PrivacyEnrollment); err != nil {
		return AuthRequest{}, presence, field, err
	}
	warmModels, err := parseWarmModels(raw, warmModelsTopLevel{ramGB: req.RAMGB})
	if err == nil {
		err = validateWarmModelsSupported(warmModels, req.SupportedModels, req.ModelID)
	}
	if err != nil {
		req.WarmModelsErr = err
		return req, presence, "", nil
	}
	req.WarmModels = warmModels
	return req, presence, "", nil
}

func parseAuthProof(raw map[string]json.RawMessage, req AuthRequest) (AuthRequest, Spec010Presence, string, error) {
	if err := requireString(raw, "auth_attempt_id", &req.AuthAttemptID); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	if err := requireString(raw, "provider_id", &req.ProviderID); err != nil {
		return AuthRequest{}, Spec010Presence{}, err.Field, err
	}
	// Issue #274: see ParseHello comment — same canonical validator.
	if err := config.ValidateProviderID(req.ProviderID); err != nil {
		return AuthRequest{}, Spec010Presence{}, "provider_id", err
	}
	if token, ok := raw["attestation_token"]; ok {
		if len(token) > maxHandshakeMetadataBytes {
			return AuthRequest{}, Spec010Presence{}, "attestation_token", fmt.Errorf("attestation_token exceeds %d bytes", maxHandshakeMetadataBytes)
		}
		req.AttestationToken = token
	}
	if v, ok := raw["identity_signature"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.IdentitySignature); err != nil {
			return AuthRequest{}, Spec010Presence{}, "identity_signature", err
		}
	}
	if v, ok := raw["identity_signature_transcript_sha256"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.IdentityTranscriptSHA256); err != nil {
			return AuthRequest{}, Spec010Presence{}, "identity_signature_transcript_sha256", err
		}
	}
	if v, ok := raw["credential_bootstrap"]; ok {
		if string(v) == "null" || json.Unmarshal(v, &req.CredentialBootstrap) != nil {
			return AuthRequest{}, Spec010Presence{}, "credential_bootstrap", fmt.Errorf("credential_bootstrap must be a bool")
		}
	}
	if v, ok := raw["referral_code"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &req.ReferralCode); err != nil || len([]byte(req.ReferralCode)) > maxReferralCodeBytes || containsControlChar(req.ReferralCode) {
			return AuthRequest{}, Spec010Presence{}, "referral_code", fmt.Errorf("referral_code must be a string of at most %d bytes", maxReferralCodeBytes)
		}
	}
	// Proof-stage MUST keep the bare "supported_models" badField (NOT
	// the locked initial-stage substring) — AC-K.15's surfacing
	// contract is initial-stage-only, and the R2V regression test
	// TestProviderAuthV2ProofStageFirstWithMalformedCatalogTakesEnvelopePath
	// requires a proof-stage-first frame with malformed
	// supported_models to take CloseUnrecognizedAuthMessage (4000),
	// not the AC-K.15 CloseInvalidHello path. Keeping the bare
	// badField out of isSpec010CatalogBadField's exact-match list is
	// what implements this separation.
	presence := Spec010Presence{}
	if v, ok := raw["supported_models"]; ok {
		presence.SupportedModels = true
		if string(v) == "null" {
			return AuthRequest{}, presence, "supported_models", fmt.Errorf("supported_models must be an array of strings")
		}
		if err := json.Unmarshal(v, &req.SupportedModels); err != nil {
			return AuthRequest{}, presence, "supported_models", err
		}
		for _, model := range req.SupportedModels {
			if !wellFormedModelID(model) {
				return AuthRequest{}, presence, "supported_models", fmt.Errorf("supported_models entries must be well-formed model ids")
			}
		}
	}
	if v, ok := raw["publishes_supported_models"]; ok {
		presence.PublishesSupportedModels = true
		if string(v) == "null" {
			return AuthRequest{}, presence, "publishes_supported_models", fmt.Errorf("publishes_supported_models must be a bool")
		}
		if err := json.Unmarshal(v, &req.PublishesSupportedModels); err != nil {
			return AuthRequest{}, presence, "publishes_supported_models", err
		}
	}
	if field, err := parseRelayBlindKeyRecords(raw, &req.RelayBlindKeyRecords); err != nil {
		return AuthRequest{}, presence, field, err
	}
	if field, err := parsePrivacyKeyRecords(raw, &req.PrivacyKeyRecords); err != nil {
		return AuthRequest{}, presence, field, err
	}
	if field, err := parsePrivacyEnrollment(raw, &req.PrivacyEnrollment); err != nil {
		return AuthRequest{}, presence, field, err
	}
	return req, presence, "", nil
}

func (r AuthRequest) Hello() Hello {
	return Hello{
		Type:               "hello",
		Version:            1,
		Tier:               1,
		ProviderID:         r.ProviderID,
		Hostname:           r.Hostname,
		ModelID:            r.ModelID,
		RuntimeSource:      r.RuntimeSource,
		FleetCacheProtocol: r.FleetCacheProtocol,

		ToolSelectionCapabilities: r.ToolSelectionCapabilities,
		VisionRuntimeCapabilities: r.VisionRuntimeCapabilities,
		ProbedCapabilities:        r.ProbedCapabilities,
		ProbedCapabilitiesPresent: r.ProbedCapabilitiesPresent,
		VerificationTier:          r.VerificationTier,

		ModelHash:              r.ModelHash,
		ModelHashAlgorithm:     r.ModelHashAlgorithm,
		WeightsManifestSHA256:  r.WeightsManifestSHA256,
		WeightsHashAlgorithm:   r.WeightsHashAlgorithm,
		ModelParamsB:           r.ModelParamsB,
		RAMGB:                  r.RAMGB,
		MaxContextTokens:       r.MaxContextTokens,
		MaxConcurrency:         r.MaxConcurrency,
		ThroughputTPSEstimate:  r.ThroughputTPSEstimate,
		ModelLoadTimeMs:        r.ModelLoadTimeMs,
		BinaryVersion:          r.BinaryVersion,
		EndpointURL:            r.EndpointURL,
		CatalogReleaseID:       r.CatalogReleaseID,
		CatalogPolicyVersion:   r.CatalogPolicyVersion,
		CandidateCatalogSHA256: r.CandidateCatalogSHA256,
		CatalogSignerKeyID:     r.CatalogSignerKeyID,
		CandidateRowIdentity:   r.CandidateRowIdentity,
		CompatibilitySetID:     r.CompatibilitySetID,
		CredentialBootstrap:    r.CredentialBootstrap,
		ReferralCode:           r.ReferralCode,
		RelayBlindKeyRecords:   append([]relayblind.KeyRecord(nil), r.RelayBlindKeyRecords...),
		PrivacyKeyRecords:      append([]relayblind.PrivacyKeyRecord(nil), r.PrivacyKeyRecords...),
		PrivacyEnrollment:      r.PrivacyEnrollment,
		WarmModels:             append([]pool.WarmModel(nil), r.WarmModels...),
	}
}

func parseFleetCacheProtocol(raw map[string]json.RawMessage, out *int) (string, error) {
	v, ok := raw["fleet_cache_protocol"]
	if !ok || string(v) == "null" {
		return "", nil
	}
	if err := json.Unmarshal(v, out); err != nil || *out != 1 {
		return "fleet_cache_protocol", fmt.Errorf("fleet_cache_protocol must be 1 when present")
	}
	return "", nil
}

// parseOptionalRuntimeSource parses the SPEC-047 v0.1.6 hello/auth `runtime_source`
// declaration. It is optional (MLX providers omit it) but, when present, must be a
// known adapter source under the same closed vocabulary the offer path enforces.
// The coordinator never dereferences it; it is stored on the session and echoed to
// operator/harness readbacks so an ollama_loopback sandbox session is identifiable.
func parseOptionalRuntimeSource(raw map[string]json.RawMessage, out *string) (string, error) {
	v, ok := raw["runtime_source"]
	if !ok || string(v) == "null" {
		return "", nil
	}
	var value string
	if err := json.Unmarshal(v, &value); err != nil {
		return "runtime_source", fmt.Errorf("runtime_source must be a string")
	}
	if !validModelAdmissionRuntimeSource(value) {
		return "runtime_source", fmt.Errorf("runtime_source is not a recognized adapter source")
	}
	*out = value
	return "", nil
}

func parseRelayBlindKeyRecords(raw map[string]json.RawMessage, out *[]relayblind.KeyRecord) (string, error) {
	value, ok := raw["relay_blind_key_records"]
	if !ok {
		return "", nil
	}
	if string(value) == "null" {
		return "relay_blind_key_records", fmt.Errorf("relay_blind_key_records must be an array")
	}
	var records []json.RawMessage
	if err := json.Unmarshal(value, &records); err != nil || len(records) > relayblind.MaxModelCount {
		return "relay_blind_key_records", fmt.Errorf("relay_blind_key_records must contain at most %d records", relayblind.MaxModelCount)
	}
	parsed := make([]relayblind.KeyRecord, 0, len(records))
	for _, rawRecord := range records {
		record, err := relayblind.ParseKeyRecord(rawRecord)
		if err != nil {
			return "relay_blind_key_records", err
		}
		parsed = append(parsed, record)
	}
	*out = parsed
	return "", nil
}

// parsePrivacyEnrollment parses the optional SPEC-049 §4.10 claim. It is
// omitted, never null; a malformed claim fails like malformed key records.
func parsePrivacyEnrollment(raw map[string]json.RawMessage, out **relayblind.PrivacyEnrollmentClaim) (string, error) {
	value, ok := raw["privacy_enrollment"]
	if !ok {
		return "", nil
	}
	claim, err := relayblind.ParsePrivacyEnrollmentClaim(value)
	if err != nil {
		return "privacy_enrollment", err
	}
	*out = &claim
	return "", nil
}

func parsePrivacyKeyRecords(raw map[string]json.RawMessage, out *[]relayblind.PrivacyKeyRecord) (string, error) {
	value, ok := raw["privacy_key_records"]
	if !ok {
		return "", nil
	}
	if string(value) == "null" {
		return "privacy_key_records", fmt.Errorf("privacy_key_records must be an array")
	}
	var records []json.RawMessage
	if err := json.Unmarshal(value, &records); err != nil || len(records) > relayblind.MaxPrivacyKeyRecordDigests {
		return "privacy_key_records", fmt.Errorf("privacy_key_records must contain at most %d records", relayblind.MaxPrivacyKeyRecordDigests)
	}
	parsed := make([]relayblind.PrivacyKeyRecord, 0, len(records))
	for _, rawRecord := range records {
		record, err := relayblind.ParsePrivacyKeyRecord(rawRecord)
		if err != nil {
			return "privacy_key_records", err
		}
		parsed = append(parsed, record)
	}
	*out = parsed
	return "", nil
}

// parseOptionalCompatibilitySetID extracts the field without changing legacy
// parsing behavior when the coordinator policy is unconfigured. Configured
// admission performs the required syntax and length validation in Server,
// where missing, non-string, malformed, and unaccepted IDs receive stable
// policy-specific rejection codes.
func parseOptionalCompatibilitySetID(raw map[string]json.RawMessage, out *string) {
	value, ok := raw["compatibility_set_id"]
	if !ok || string(value) == "null" {
		return
	}
	var parsed string
	if json.Unmarshal(value, &parsed) == nil {
		*out = parsed
	}
}

func parseCatalogAdmissionMetadata(raw map[string]json.RawMessage, releaseID, policyVersion, digest, signerKeyID, rowIdentity *string) (string, error) {
	fields := []struct {
		name string
		out  *string
	}{
		{"catalog_release_id", releaseID},
		{"catalog_policy_version", policyVersion},
		{"catalog_candidate_sha256", digest},
		{"catalog_signer_key_id", signerKeyID},
		{"catalog_row_identity", rowIdentity},
	}
	for _, field := range fields {
		value, ok := raw[field.name]
		if !ok {
			continue
		}
		if string(value) == "null" || json.Unmarshal(value, field.out) != nil || strings.TrimSpace(*field.out) == "" || containsControlChar(*field.out) {
			return field.name, fieldError{Field: field.name}
		}
		if len([]byte(*field.out)) > maxHandshakeMetadataBytes {
			return field.name, fmt.Errorf("%s exceeds %d bytes", field.name, maxHandshakeMetadataBytes)
		}
	}
	return "", nil
}

type fieldError struct {
	Field string
}

func (e fieldError) Error() string {
	return e.Field
}

func requireString(raw map[string]json.RawMessage, field string, out *string) *fieldError {
	v, ok := raw[field]
	if !ok {
		return &fieldError{Field: "missing " + field}
	}
	if err := json.Unmarshal(v, out); err != nil || *out == "" {
		return &fieldError{Field: field}
	}
	if containsControlChar(*out) {
		return &fieldError{Field: field}
	}
	return nil
}

// requireModelID is requireString for a model id, which must also be
// wellFormedModelID (SPEC-002-R011).
func requireModelID(raw map[string]json.RawMessage, field string, out *string) *fieldError {
	if err := requireString(raw, field, out); err != nil {
		return err
	}
	if !wellFormedModelID(*out) {
		return &fieldError{Field: field}
	}
	return nil
}

// wellFormedModelID is the SPEC-002-R011 decode rule for every model id a
// provider sends (top-level model_id, supported_models entries, warm_models
// entry ids): not empty, no surrounding whitespace, no control character,
// and no case or Unicode-form variance beyond ASCII letter case. Every
// accepted id then has one canonical form, pool.ModelKey, and the ASCII
// lower() settlement SQL applies to a recorded model id yields exactly that
// form, so no spelling of a model escapes a sanction keyed on it.
func wellFormedModelID(s string) bool {
	if s == "" || s != strings.TrimSpace(s) || containsControlChar(s) {
		return false
	}
	return pool.ModelKey(s) == asciiLower(s)
}

func asciiLower(s string) string {
	return strings.Map(func(r rune) rune {
		if r >= 'A' && r <= 'Z' {
			return r + ('a' - 'A')
		}
		return r
	}, s)
}

// containsControlChar reports whether s contains any C0 control
// (`<0x20`), DEL (`0x7f`), or C1 control (`0x80-0x9f`) codepoint.
// SPEC-002 v1.5.1 R-2 / issue #197 R4-R5 security: provider-controlled
// strings reaching structured logs or close-frame reason fields MUST
// be rejected when they carry these codepoints. JSON “ decodes
// to U+009B and is valid UTF-8 but would otherwise inject a terminal
// CSI sequence into log sinks.
func containsControlChar(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) {
			return true
		}
	}
	return false
}

func requireInt(raw map[string]json.RawMessage, field string, out *int) *fieldError {
	v, ok := raw[field]
	if !ok {
		return &fieldError{Field: "missing " + field}
	}
	if err := json.Unmarshal(v, out); err != nil {
		return &fieldError{Field: field}
	}
	return nil
}

func requireBool(raw map[string]json.RawMessage, field string, out *bool) *fieldError {
	v, ok := raw[field]
	if !ok {
		return &fieldError{Field: "missing " + field}
	}
	if string(v) == "null" {
		return &fieldError{Field: field}
	}
	if err := json.Unmarshal(v, out); err != nil {
		return &fieldError{Field: field}
	}
	return nil
}

func requireAuthVersion(raw map[string]json.RawMessage, out *int) *fieldError {
	v, ok := raw["version"]
	if !ok {
		return &fieldError{Field: "missing version"}
	}
	if err := json.Unmarshal(v, out); err == nil {
		return nil
	}
	var s string
	if err := json.Unmarshal(v, &s); err != nil || s == "" {
		return &fieldError{Field: "version"}
	}
	parsed, err := strconv.Atoi(s)
	if err != nil {
		return &fieldError{Field: "version"}
	}
	*out = parsed
	return nil
}

func requireFloat(raw map[string]json.RawMessage, field string, out *float64) *fieldError {
	v, ok := raw[field]
	if !ok {
		return &fieldError{Field: "missing " + field}
	}
	if err := json.Unmarshal(v, out); err != nil {
		return &fieldError{Field: field}
	}
	return nil
}

func parseOptionalIdentityString(raw map[string]json.RawMessage, field string, out *string) (bool, error) {
	v, ok := raw[field]
	if !ok {
		return false, nil
	}
	if string(v) == "null" {
		return true, fmt.Errorf("%s must be a string", field)
	}
	if err := json.Unmarshal(v, out); err != nil {
		return true, err
	}
	if *out == "" || len([]byte(*out)) > 128 || containsControlChar(*out) {
		return true, fmt.Errorf("%s must be a non-empty string of at most 128 bytes", field)
	}
	return true, nil
}

func parseModelIdentityMetadata(
	raw map[string]json.RawMessage,
	modelHash string,
	modelHashAlgorithm, weightsHash, weightsHashAlgorithm *string,
) (string, error) {
	modelAlgorithmPresent, err := parseOptionalIdentityString(raw, "model_hash_algorithm", modelHashAlgorithm)
	if err != nil {
		return "model_hash_algorithm", err
	}
	if modelAlgorithmPresent && modelHash == "" {
		return "model_hash_algorithm", fmt.Errorf("model_hash_algorithm requires model_hash")
	}
	if modelAlgorithmPresent && !modelidentity.CanonicalAlgorithm(*modelHashAlgorithm) {
		return "model_hash_algorithm", fmt.Errorf("unsupported model_hash_algorithm")
	}
	if modelAlgorithmPresent && !modelidentity.ValidSHA256(modelHash) {
		return "model_hash", fmt.Errorf("model_hash must be a lowercase SHA-256 digest")
	}
	weightsPresent, err := parseOptionalIdentityString(raw, "weights_manifest_sha256", weightsHash)
	if err != nil {
		return "weights_manifest_sha256", err
	}
	weightsAlgorithmPresent, err := parseOptionalIdentityString(raw, "weights_manifest_algorithm", weightsHashAlgorithm)
	if err != nil {
		return "weights_manifest_algorithm", err
	}
	if weightsPresent != weightsAlgorithmPresent {
		return "weights_manifest_algorithm", fmt.Errorf("weights_manifest_sha256 and weights_manifest_algorithm must be reported together")
	}
	if weightsAlgorithmPresent && *weightsHashAlgorithm != modelidentity.SafetensorsManifestV1 {
		return "weights_manifest_algorithm", fmt.Errorf("unsupported weights_manifest_algorithm")
	}
	if weightsPresent && !modelidentity.ValidSHA256(*weightsHash) {
		return "weights_manifest_sha256", fmt.Errorf("weights_manifest_sha256 must be a lowercase SHA-256 digest")
	}
	return "", nil
}

// parseCBSelfCheck validates the optional SPEC-038 v0.3.15 heartbeat object.
// It is bounded observability, never a routing input.
func parseCBSelfCheck(v json.RawMessage) (*pool.ProviderCBSelfCheck, error) {
	if len(v) > 2048 {
		return nil, fmt.Errorf("cb_self_check exceeds 2048 bytes")
	}
	var selfCheck pool.ProviderCBSelfCheck
	if err := json.Unmarshal(v, &selfCheck); err != nil {
		return nil, err
	}
	if selfCheck.Decision == "" || len(selfCheck.Decision) > 64 || !isPrintableASCII(selfCheck.Decision) {
		return nil, fmt.Errorf("cb_self_check.decision must be 1..64 printable ASCII bytes")
	}
	for _, n := range []int{selfCheck.ServedSlots, selfCheck.VerifiedK, selfCheck.Deferrals} {
		if n < 0 || n > 1_000_000 {
			return nil, fmt.Errorf("cb_self_check counts must be in 0..1000000")
		}
	}
	for _, s := range []*string{selfCheck.ModelSHA256, selfCheck.MetallibSHA256, selfCheck.KernelIdentifier, selfCheck.HardwareClass, selfCheck.OSBuild, selfCheck.RuntimeBuild} {
		if s != nil && (len(*s) > 256 || !isPrintableASCII(*s)) {
			return nil, fmt.Errorf("cb_self_check identity fields must be at most 256 printable ASCII bytes")
		}
	}
	return &selfCheck, nil
}

// parseEngineProfile validates the optional SPEC-001-R006 heartbeat object.
// Any violation drops the profile (nil) and never rejects the heartbeat; the
// profile is a routing prior only.
func parseEngineProfile(v json.RawMessage) *pool.EngineProfile {
	if len(v) == 0 || len(v) > 512 || string(v) == "null" {
		return nil
	}
	dec := json.NewDecoder(bytes.NewReader(v))
	dec.DisallowUnknownFields()
	var wire struct {
		Version                *string `json:"version"`
		EngineFamily           *string `json:"engine_family"`
		CBGrantedSlots         *int    `json:"cb_granted_slots"`
		NativeMTPActive        *bool   `json:"native_mtp_active"`
		ChipClass              *string `json:"chip_class"`
		RAMClassGB             *int    `json:"ram_class_gb"`
		MaxStableContextTokens *int    `json:"max_stable_context_tokens"`
	}
	if err := dec.Decode(&wire); err != nil || dec.More() {
		return nil
	}
	if wire.Version == nil || wire.EngineFamily == nil || wire.CBGrantedSlots == nil || wire.NativeMTPActive == nil ||
		wire.ChipClass == nil || wire.RAMClassGB == nil || wire.MaxStableContextTokens == nil {
		return nil
	}
	if *wire.Version != "engine-profile-v1" {
		return nil
	}
	switch *wire.EngineFamily {
	case "general_mlx", "continuous_batching", "native_mtp":
	default:
		return nil
	}
	// Cross-field invariants: the family is native_mtp exactly when native
	// MTP is active, and plain MLX grants no continuous-batching slots.
	if (*wire.EngineFamily == "native_mtp") != *wire.NativeMTPActive || (*wire.EngineFamily == "general_mlx" && *wire.CBGrantedSlots != 0) {
		return nil
	}
	if *wire.CBGrantedSlots < 0 || *wire.CBGrantedSlots > 256 || *wire.MaxStableContextTokens < 0 || *wire.MaxStableContextTokens > 10_000_000 {
		return nil
	}
	if !engineProfileChipClass(*wire.ChipClass) || !engineProfileRAMClass(*wire.RAMClassGB) {
		return nil
	}
	return &pool.EngineProfile{
		Version:                *wire.Version,
		EngineFamily:           *wire.EngineFamily,
		CBGrantedSlots:         *wire.CBGrantedSlots,
		NativeMTPActive:        *wire.NativeMTPActive,
		ChipClass:              *wire.ChipClass,
		RAMClassGB:             *wire.RAMClassGB,
		MaxStableContextTokens: *wire.MaxStableContextTokens,
	}
}

func engineProfileChipClass(s string) bool {
	if s == "unknown" {
		return true
	}
	if len(s) < 2 || s[0] != 'm' || s[1] < '1' || s[1] > '9' {
		return false
	}
	switch s[2:] {
	case "", "_pro", "_max", "_ultra":
		return true
	default:
		return false
	}
}

// engineProfileRAMClassFor is the SPEC-001-R006 class for a reported ram_gb.
func engineProfileRAMClassFor(ramGB int) int {
	class := 8
	for _, c := range []int{8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 512} {
		if c <= ramGB {
			class = c
		}
	}
	return class
}

func engineProfileRAMClass(gb int) bool {
	switch gb {
	case 8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 512:
		return true
	default:
		return false
	}
}

func isPrintableASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] > 0x7e {
			return false
		}
	}
	return true
}

func ParseHeartbeat(payload []byte) (Heartbeat, HeartbeatPresence, string, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, "json", err
	}
	var hb Heartbeat
	if v, ok := raw["tool_selection_capabilities"]; ok {
		if err := json.Unmarshal(v, &hb.ToolSelectionCapabilities); err != nil {
			return Heartbeat{}, HeartbeatPresence{}, "tool_selection_capabilities", err
		}
	}
	if v, ok := raw["vision_runtime_capabilities"]; ok {
		if err := json.Unmarshal(v, &hb.VisionRuntimeCapabilities); err != nil {
			return Heartbeat{}, HeartbeatPresence{}, "vision_runtime_capabilities", err
		}
	}
	if v, ok := raw["probed_capabilities"]; ok {
		hb.ProbedCapabilitiesPresent = true
		if err := json.Unmarshal(v, &hb.ProbedCapabilities); err != nil {
			return Heartbeat{}, HeartbeatPresence{}, "probed_capabilities", err
		}
		hb.ProbedCapabilities = pool.NormalizeProbedCapabilities(hb.ProbedCapabilities)
	}
	if v, ok := raw["verification_tier"]; ok {
		if err := json.Unmarshal(v, &hb.VerificationTier); err != nil {
			return Heartbeat{}, HeartbeatPresence{}, "verification_tier", err
		}
		if strings.EqualFold(strings.TrimSpace(hb.VerificationTier), pool.VerificationTierCustom) {
			hb.VerificationTier = pool.VerificationTierCustom
		} else {
			hb.VerificationTier = ""
		}
	}
	if err := requireString(raw, "type", &hb.Type); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if hb.Type != "heartbeat" {
		return Heartbeat{}, HeartbeatPresence{}, "type", fmt.Errorf("expected heartbeat, got %q", hb.Type)
	}
	if err := requireString(raw, "status", &hb.Status); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireModelID(raw, "model_id", &hb.ModelID); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if len([]byte(hb.ModelID)) > maxHandshakeModelIDBytes {
		return Heartbeat{}, HeartbeatPresence{}, "model_id", fmt.Errorf("model_id exceeds %d bytes", maxHandshakeModelIDBytes)
	}
	if err := requireFloat(raw, "model_params_b", &hb.ModelParamsB); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireInt(raw, "ram_gb", &hb.RAMGB); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireInt(raw, "max_context_tokens", &hb.MaxContextTokens); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireInt(raw, "max_concurrency", &hb.MaxConcurrency); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireInt(raw, "slots_free", &hb.SlotsFree); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireInt(raw, "slots_total", &hb.SlotsTotal); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireFloat(raw, "throughput_tps_estimate", &hb.ThroughputTPSEstimate); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireInt(raw, "requests_served_since_last", &hb.RequestsServedSinceLast); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireFloat(raw, "avg_latency_ms_since_last", &hb.AvgLatencyMSSinceLast); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	if err := requireFloat(raw, "throughput_tps_since_last", &hb.ThroughputTPSSinceLast); err != nil {
		return Heartbeat{}, HeartbeatPresence{}, err.Field, err
	}
	presence := HeartbeatPresence{}
	if v, ok := raw["model_hash"]; ok {
		presence.ModelHash = true
		if string(v) == "null" {
			return Heartbeat{}, presence, "model_hash", fmt.Errorf("model_hash must be a string")
		}
		if err := json.Unmarshal(v, &hb.ModelHash); err != nil {
			return Heartbeat{}, presence, "model_hash", err
		}
		if containsControlChar(hb.ModelHash) {
			return Heartbeat{}, presence, "model_hash", fieldError{Field: "model_hash"}
		}
	}
	var err error
	presence.ModelHashAlgorithm, err = parseOptionalIdentityString(raw, "model_hash_algorithm", &hb.ModelHashAlgorithm)
	if err != nil {
		return Heartbeat{}, presence, "model_hash_algorithm", err
	}
	presence.WeightsManifestSHA256, err = parseOptionalIdentityString(raw, "weights_manifest_sha256", &hb.WeightsManifestSHA256)
	if err != nil {
		return Heartbeat{}, presence, "weights_manifest_sha256", err
	}
	presence.WeightsHashAlgorithm, err = parseOptionalIdentityString(raw, "weights_manifest_algorithm", &hb.WeightsHashAlgorithm)
	if err != nil {
		return Heartbeat{}, presence, "weights_manifest_algorithm", err
	}
	if presence.ModelHashAlgorithm && !presence.ModelHash {
		return Heartbeat{}, presence, "model_hash_algorithm", fmt.Errorf("model_hash_algorithm requires model_hash")
	}
	if presence.ModelHashAlgorithm && !modelidentity.CanonicalAlgorithm(hb.ModelHashAlgorithm) {
		return Heartbeat{}, presence, "model_hash_algorithm", fmt.Errorf("unsupported model_hash_algorithm")
	}
	if presence.ModelHashAlgorithm && !modelidentity.ValidSHA256(hb.ModelHash) {
		return Heartbeat{}, presence, "model_hash", fmt.Errorf("model_hash must be a lowercase SHA-256 digest")
	}
	if presence.WeightsManifestSHA256 != presence.WeightsHashAlgorithm {
		return Heartbeat{}, presence, "weights_manifest_algorithm", fmt.Errorf("weights_manifest_sha256 and weights_manifest_algorithm must be reported together")
	}
	if presence.WeightsHashAlgorithm && hb.WeightsHashAlgorithm != modelidentity.SafetensorsManifestV1 {
		return Heartbeat{}, presence, "weights_manifest_algorithm", fmt.Errorf("unsupported weights_manifest_algorithm")
	}
	if presence.WeightsManifestSHA256 && !modelidentity.ValidSHA256(hb.WeightsManifestSHA256) {
		return Heartbeat{}, presence, "weights_manifest_sha256", fmt.Errorf("weights_manifest_sha256 must be a lowercase SHA-256 digest")
	}
	if v, ok := raw["loading"]; ok {
		presence.Loading = true
		if string(v) == "null" {
			return Heartbeat{}, presence, "loading", fmt.Errorf("loading must be a bool")
		}
		if err := json.Unmarshal(v, &hb.Loading); err != nil {
			return Heartbeat{}, presence, "loading", err
		}
	}
	if v, ok := raw["last_autoupdate_event"]; ok && string(v) != "null" {
		if !validAutoupdateEventObject(v) {
			return Heartbeat{}, presence, "last_autoupdate_event", fieldError{Field: "last_autoupdate_event"}
		}
		hb.LastAutoupdateEvent = append([]byte(nil), v...)
	}
	// SPEC-025 §5.4 / SPEC-001 §6.15.2 (F5): last_supervisor_event is
	// observability-only and best-effort — unlike last_autoupdate_event it MUST
	// NOT reject the frame. A malformed/oversized/non-object value is simply
	// dropped while the heartbeat is still accepted. service_instance_id is a
	// bounded opaque correlation nonce (never gates anything).
	if v, ok := raw["last_supervisor_event"]; ok && string(v) != "null" && validAutoupdateEventObject(v) {
		hb.LastSupervisorEvent = append([]byte(nil), v...)
	}
	if v, ok := raw["service_instance_id"]; ok {
		var sid string
		if err := json.Unmarshal(v, &sid); err == nil && len(sid) <= 128 && !containsControlChar(sid) {
			hb.ServiceInstanceID = sid
		}
	}
	if v, ok := raw["hardware_summary"]; ok && string(v) != "null" {
		var summary HardwareSummary
		if err := json.Unmarshal(v, &summary); err == nil {
			summary.Chip = strings.TrimSpace(summary.Chip)
			if len([]byte(summary.Chip)) <= pool.MaxProviderHardwareChipBytes &&
				!containsControlChar(summary.Chip) &&
				summary.BandwidthGBPerSec >= 0 &&
				summary.BandwidthGBPerSec <= pool.MaxProviderHardwareBandwidthGBPerSec &&
				summary.NetworkPowerKW >= 0 &&
				!math.IsNaN(summary.NetworkPowerKW) &&
				!math.IsInf(summary.NetworkPowerKW, 0) &&
				summary.NetworkPowerKW <= pool.MaxProviderHardwareNetworkPowerKW &&
				summary.GPUCoresTotal >= 0 &&
				summary.GPUCoresTotal <= pool.MaxProviderHardwareGPUCoresTotal &&
				summary.CPUCoresTotal >= 0 &&
				summary.CPUCoresTotal <= pool.MaxProviderHardwareCPUCoresTotal {
				hb.HardwareSummary = &summary
			}
		}
	}
	if v, ok := raw["safety_telemetry"]; ok && string(v) != "null" {
		var telemetryRaw map[string]json.RawMessage
		if err := json.Unmarshal(v, &telemetryRaw); err != nil {
			return Heartbeat{}, presence, "safety_telemetry", err
		}
		for _, required := range []string{
			"schema_version", "provider_id", "model_id", "model_loaded", "runtime_state",
			"hardware_tier", "requests_in_flight", "requests_queued", "memory_rss_mb",
			"memory_capacity_mb", "memory_pressure", "thermal_state", "thermally_throttled",
			"restart_count", "uptime_s", "coordinator_connected", "observation_id",
			"observed_at", "valid_for_ms",
		} {
			if value, exists := telemetryRaw[required]; !exists || string(value) == "null" {
				return Heartbeat{}, presence, "safety_telemetry." + required, fmt.Errorf("missing safety telemetry field %s", required)
			}
		}
		var schemaVersion int
		if err := json.Unmarshal(telemetryRaw["schema_version"], &schemaVersion); err != nil {
			return Heartbeat{}, presence, "safety_telemetry.schema_version", err
		}
		if schemaVersion == 2 {
			for _, required := range []string{
				"coordinator_session_id", "cpu_utilization_pct", "gpu_utilization_pct", "gpu_utilization_scope", "power_source",
				"binary_version", "compatibility_set_id", "model_hash", "model_hash_algorithm",
			} {
				if _, exists := telemetryRaw[required]; !exists {
					return Heartbeat{}, presence, "safety_telemetry." + required, fmt.Errorf("missing safety telemetry field %s", required)
				}
			}
		}
		var telemetry pool.ProviderSafetyTelemetry
		if err := json.Unmarshal(v, &telemetry); err != nil {
			return Heartbeat{}, presence, "safety_telemetry", err
		}
		if (telemetry.SchemaVersion != 1 && telemetry.SchemaVersion != 2) || telemetry.ProviderID == "" || telemetry.ModelID != hb.ModelID ||
			telemetry.RuntimeState != hb.Status || telemetry.HardwareTier == "" ||
			len(telemetry.ProviderID) > 256 || len(telemetry.ModelID) > maxHandshakeModelIDBytes ||
			len(telemetry.HardwareTier) > 128 || len(telemetry.ObservationID) > 128 || len(telemetry.ObservedAt) > 64 ||
			containsControlChar(telemetry.ProviderID) || containsControlChar(telemetry.ModelID) ||
			containsControlChar(telemetry.HardwareTier) || containsControlChar(telemetry.ObservationID) ||
			telemetry.RequestsInFlight < 0 || telemetry.RequestsQueued < 0 ||
			telemetry.MemoryRSSMB < 0 || telemetry.MemoryCapacityMB < 1 ||
			telemetry.RestartCount < 0 || telemetry.UptimeS < 0 ||
			telemetry.ObservationID == "" ||
			telemetry.ValidForMS < 1 || telemetry.ValidForMS > 300_000 {
			return Heartbeat{}, presence, "safety_telemetry", fmt.Errorf("invalid safety telemetry")
		}
		if telemetry.SchemaVersion == 2 {
			if telemetry.CoordinatorSessionID == "" || telemetry.GPUUtilizationScope != "host" ||
				telemetry.BinaryVersion == "" || telemetry.CompatibilitySetID == "" ||
				len(telemetry.CoordinatorSessionID) > 256 ||
				len(telemetry.BinaryVersion) > maxHandshakeBinaryVersionBytes || len(telemetry.CompatibilitySetID) > 1024 ||
				containsControlChar(telemetry.CoordinatorSessionID) ||
				containsControlChar(telemetry.BinaryVersion) || containsControlChar(telemetry.CompatibilitySetID) {
				return Heartbeat{}, presence, "safety_telemetry", fmt.Errorf("invalid version 2 safety telemetry identity")
			}
			if !modelidentity.CanonicalAlgorithm(telemetry.ModelHashAlgorithm) {
				return Heartbeat{}, presence, "safety_telemetry.model_hash_algorithm", fmt.Errorf("unsupported safety telemetry model_hash_algorithm")
			}
			if !modelidentity.ValidSHA256(telemetry.ModelHash) {
				return Heartbeat{}, presence, "safety_telemetry.model_hash", fmt.Errorf("invalid safety telemetry model_hash")
			}
			if !presence.ModelHash || !presence.ModelHashAlgorithm {
				return Heartbeat{}, presence, "safety_telemetry.model_hash", fmt.Errorf("version 2 safety telemetry requires the outer heartbeat model identity")
			}
			if telemetry.ModelHash != hb.ModelHash {
				return Heartbeat{}, presence, "safety_telemetry.model_hash", fmt.Errorf("safety telemetry model_hash does not match heartbeat")
			}
			if telemetry.ModelHashAlgorithm != hb.ModelHashAlgorithm {
				return Heartbeat{}, presence, "safety_telemetry.model_hash_algorithm", fmt.Errorf("safety telemetry model_hash_algorithm does not match heartbeat")
			}
			_, telemetryWeightsPresent := telemetryRaw["weights_manifest_sha256"]
			_, telemetryWeightsAlgorithmPresent := telemetryRaw["weights_manifest_algorithm"]
			if telemetryWeightsPresent != telemetryWeightsAlgorithmPresent {
				return Heartbeat{}, presence, "safety_telemetry.weights_manifest_algorithm", fmt.Errorf("safety telemetry weights identity must be reported together")
			}
			if telemetryWeightsPresent {
				if telemetry.WeightsHashAlgorithm != modelidentity.SafetensorsManifestV1 {
					return Heartbeat{}, presence, "safety_telemetry.weights_manifest_algorithm", fmt.Errorf("unsupported safety telemetry weights_manifest_algorithm")
				}
				if !modelidentity.ValidSHA256(telemetry.WeightsManifestSHA256) {
					return Heartbeat{}, presence, "safety_telemetry.weights_manifest_sha256", fmt.Errorf("invalid safety telemetry weights_manifest_sha256")
				}
				if !presence.WeightsManifestSHA256 || !presence.WeightsHashAlgorithm {
					return Heartbeat{}, presence, "safety_telemetry.weights_manifest_sha256", fmt.Errorf("safety telemetry weights identity requires the outer heartbeat weights identity")
				}
				if telemetry.WeightsManifestSHA256 != hb.WeightsManifestSHA256 {
					return Heartbeat{}, presence, "safety_telemetry.weights_manifest_sha256", fmt.Errorf("safety telemetry weights_manifest_sha256 does not match heartbeat")
				}
				if telemetry.WeightsHashAlgorithm != hb.WeightsHashAlgorithm {
					return Heartbeat{}, presence, "safety_telemetry.weights_manifest_algorithm", fmt.Errorf("safety telemetry weights_manifest_algorithm does not match heartbeat")
				}
			}
			for field, value := range map[string]*float64{
				"cpu_utilization_pct": telemetry.CPUUtilizationPct,
				"gpu_utilization_pct": telemetry.GPUUtilizationPct,
			} {
				if value != nil && (math.IsNaN(*value) || math.IsInf(*value, 0) || *value < 0 || *value > 100) {
					return Heartbeat{}, presence, "safety_telemetry." + field, fmt.Errorf("invalid utilization")
				}
			}
			if telemetry.PowerSource != "external" && telemetry.PowerSource != "battery" && telemetry.PowerSource != "unknown" {
				return Heartbeat{}, presence, "safety_telemetry.power_source", fmt.Errorf("invalid power source")
			}
		}
		if telemetry.MemoryPressure != "normal" && telemetry.MemoryPressure != "warning" && telemetry.MemoryPressure != "critical" {
			return Heartbeat{}, presence, "safety_telemetry.memory_pressure", fmt.Errorf("invalid memory pressure")
		}
		if telemetry.ThermalState != "nominal" && telemetry.ThermalState != "fair" && telemetry.ThermalState != "serious" && telemetry.ThermalState != "critical" {
			return Heartbeat{}, presence, "safety_telemetry.thermal_state", fmt.Errorf("invalid thermal state")
		}
		if _, err := time.Parse(time.RFC3339Nano, telemetry.ObservedAt); err != nil {
			return Heartbeat{}, presence, "safety_telemetry.observed_at", err
		}
		hb.SafetyTelemetry = &telemetry
	}
	if v, ok := raw["conversation_cache"]; ok && string(v) != "null" {
		var cache pool.ConversationCacheTelemetry
		// Observe-only: malformed optional cache telemetry never fences inference.
		if len(v) <= 256*1024 && json.Unmarshal(v, &cache) == nil && cache.Valid() {
			hb.ConversationCache = &cache
		}
	}
	if v, ok := raw["cb_self_check"]; ok && string(v) != "null" {
		selfCheck, err := parseCBSelfCheck(v)
		if err != nil {
			return Heartbeat{}, presence, "cb_self_check", err
		}
		hb.CBSelfCheck = selfCheck
	}
	if v, ok := raw["engine_profile"]; ok {
		hb.EngineProfile = parseEngineProfile(v)
		// The profile must agree with the heartbeat it rides on.
		if p := hb.EngineProfile; p != nil && (p.MaxStableContextTokens != hb.MaxContextTokens || p.RAMClassGB != engineProfileRAMClassFor(hb.RAMGB)) {
			hb.EngineProfile = nil
		}
	}
	if field, err := parseRelayBlindKeyRecords(raw, &hb.RelayBlindKeyRecords); err != nil {
		return Heartbeat{}, presence, field, err
	}
	if field, err := parsePrivacyKeyRecords(raw, &hb.PrivacyKeyRecords); err != nil {
		return Heartbeat{}, presence, field, err
	}
	if field, err := parsePrivacyEnrollment(raw, &hb.PrivacyEnrollment); err != nil {
		return Heartbeat{}, presence, field, err
	}
	// supported_models lives on the session, so handleHeartbeat checks the
	// entries against it (validateWarmModelsSupported).
	hb.WarmModels, err = parseWarmModels(raw, warmModelsTopLevel{
		ramGB:          hb.RAMGB,
		slotsReported:  true,
		slotsTotal:     hb.SlotsTotal,
		slotsFree:      hb.SlotsFree,
		loadingPresent: presence.Loading,
		loading:        hb.Loading,
	})
	if err != nil {
		return Heartbeat{}, presence, warmModelsField, err
	}
	return hb, presence, "", nil
}

func ParseDiagnosticStatus(payload []byte) (DiagnosticStatus, string, error) {
	if len(payload) > 8192 {
		return DiagnosticStatus{}, "payload", fmt.Errorf("diagnostic_status exceeds 8192 bytes")
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return DiagnosticStatus{}, "json", err
	}
	var diag DiagnosticStatus
	if err := requireString(raw, "type", &diag.Type); err != nil {
		return DiagnosticStatus{}, err.Field, err
	}
	if diag.Type != "diagnostic_status" {
		return DiagnosticStatus{}, "type", fmt.Errorf("expected diagnostic_status, got %q", diag.Type)
	}
	if err := requireInt(raw, "schema_version", &diag.SchemaVersion); err != nil {
		return DiagnosticStatus{}, err.Field, err
	}
	if diag.SchemaVersion != 1 {
		return DiagnosticStatus{}, "schema_version", fmt.Errorf("unsupported diagnostic_status schema")
	}
	if err := requireString(raw, "provider_id", &diag.ProviderID); err != nil {
		return DiagnosticStatus{}, err.Field, err
	}
	if err := requireString(raw, "assigned_id", &diag.AssignedID); err != nil {
		return DiagnosticStatus{}, err.Field, err
	}
	if err := requireString(raw, "status", &diag.Status); err != nil {
		return DiagnosticStatus{}, err.Field, err
	}
	if err := requireString(raw, "model_id", &diag.ModelID); err != nil {
		return DiagnosticStatus{}, err.Field, err
	}
	if len([]byte(diag.ModelID)) > maxHandshakeModelIDBytes {
		return DiagnosticStatus{}, "model_id", fmt.Errorf("model_id exceeds %d bytes", maxHandshakeModelIDBytes)
	}
	if err := requireBool(raw, "model_loaded", &diag.ModelLoaded); err != nil {
		return DiagnosticStatus{}, err.Field, err
	}
	_ = json.Unmarshal(raw["binary_version"], &diag.BinaryVersion)
	_ = json.Unmarshal(raw["reason"], &diag.Reason)
	_ = json.Unmarshal(raw["observed_at"], &diag.ObservedAt)
	_ = json.Unmarshal(raw["model_hash"], &diag.ModelHash)
	_ = json.Unmarshal(raw["model_hash_algorithm"], &diag.ModelHashAlgorithm)
	_ = json.Unmarshal(raw["uptime_s"], &diag.UptimeS)
	_ = json.Unmarshal(raw["requests_total"], &diag.RequestsTotal)
	_ = json.Unmarshal(raw["requests_in_flight"], &diag.RequestsInFlight)
	_ = json.Unmarshal(raw["errors_total"], &diag.ErrorsTotal)
	_ = json.Unmarshal(raw["restart_count"], &diag.RestartCount)
	_ = json.Unmarshal(raw["memory_rss_mb"], &diag.MemoryRSSMB)
	_ = json.Unmarshal(raw["memory_pressure"], &diag.MemoryPressure)
	_ = json.Unmarshal(raw["thermal_state"], &diag.ThermalState)
	_ = json.Unmarshal(raw["thermally_throttled"], &diag.ThermallyThrottled)
	diag.LastConnectionFailure = raw["last_connection_failure"]
	for field, value := range map[string]string{
		"provider_id":          diag.ProviderID,
		"assigned_id":          diag.AssignedID,
		"binary_version":       diag.BinaryVersion,
		"status":               diag.Status,
		"model_id":             diag.ModelID,
		"model_hash":           diag.ModelHash,
		"model_hash_algorithm": diag.ModelHashAlgorithm,
		"memory_pressure":      diag.MemoryPressure,
		"thermal_state":        diag.ThermalState,
	} {
		if containsControlChar(value) {
			return DiagnosticStatus{}, field, fmt.Errorf("%s contains control characters", field)
		}
	}
	return diag, "", nil
}

func ParseIdlePrewarmEvent(payload []byte) (IdlePrewarmEvent, string, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return IdlePrewarmEvent{}, "json", err
	}
	var ev IdlePrewarmEvent
	if err := requireString(raw, "type", &ev.Type); err != nil {
		return IdlePrewarmEvent{}, err.Field, err
	}
	if ev.Type != "idle_prewarm_event" {
		return IdlePrewarmEvent{}, "type", fmt.Errorf("expected idle_prewarm_event, got %q", ev.Type)
	}
	if err := requireString(raw, "event", &ev.Event); err != nil {
		return IdlePrewarmEvent{}, err.Field, err
	}
	if !validIdlePrewarmEvent(ev.Event) {
		return IdlePrewarmEvent{}, "event", fmt.Errorf("invalid idle prewarm event %q", ev.Event)
	}
	if v, ok := raw["reason"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &ev.Reason); err != nil {
			return IdlePrewarmEvent{}, "reason", err
		}
		if !validIdlePrewarmReason(ev.Reason) {
			return IdlePrewarmEvent{}, "reason", fmt.Errorf("invalid idle prewarm reason %q", ev.Reason)
		}
	}
	if ev.Event == "idle_prewarm_skipped" && ev.Reason == "" {
		return IdlePrewarmEvent{}, "reason", fmt.Errorf("idle_prewarm_skipped requires reason")
	}
	if ev.Event != "idle_prewarm_skipped" && ev.Reason != "" {
		return IdlePrewarmEvent{}, "reason", fmt.Errorf("reason is only valid for idle_prewarm_skipped")
	}
	return ev, "", nil
}

func validIdlePrewarmEvent(event string) bool {
	switch event {
	case "idle_prewarm_fired",
		"idle_prewarm_completed",
		"idle_prewarm_skipped",
		"idle_prewarm_cancelled_by_real_request",
		"idle_prewarm_failed":
		return true
	default:
		return false
	}
}

func validIdlePrewarmReason(reason string) bool {
	switch reason {
	case "disabled", "busy", "not_idle_yet", "thermal_pressure", "on_battery", "model_not_loaded":
		return true
	default:
		return false
	}
}

func ParseStateUpdate(payload []byte) (StateUpdate, string, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return StateUpdate{}, "json", err
	}
	var update StateUpdate
	if err := requireString(raw, "type", &update.Type); err != nil {
		return StateUpdate{}, err.Field, err
	}
	if update.Type != "state_update" {
		return StateUpdate{}, "type", fmt.Errorf("expected state_update, got %q", update.Type)
	}
	if err := requireString(raw, "state", &update.State); err != nil {
		return StateUpdate{}, err.Field, err
	}
	if v, ok := raw["reason"]; ok {
		_ = json.Unmarshal(v, &update.Reason)
		if containsControlChar(update.Reason) {
			return StateUpdate{}, "reason", fieldError{Field: "reason"}
		}
	}
	if v, ok := raw["since"]; ok {
		_ = json.Unmarshal(v, &update.Since)
		if containsControlChar(update.Since) {
			return StateUpdate{}, "since", fieldError{Field: "since"}
		}
	}
	if v, ok := raw["metrics_snapshot"]; ok && string(v) != "null" {
		if err := json.Unmarshal(v, &update.MetricsSnapshot); err != nil {
			return StateUpdate{}, "metrics_snapshot", err
		}
	}
	if v, ok := raw["last_autoupdate_event"]; ok && string(v) != "null" {
		if !validAutoupdateEventObject(v) {
			return StateUpdate{}, "last_autoupdate_event", fieldError{Field: "last_autoupdate_event"}
		}
		update.LastAutoupdateEvent = append([]byte(nil), v...)
	}
	// SPEC-025 §5.4 (F5): observability-only, best-effort, non-rejecting (see
	// ParseHeartbeat).
	if v, ok := raw["last_supervisor_event"]; ok && string(v) != "null" && validAutoupdateEventObject(v) {
		update.LastSupervisorEvent = append([]byte(nil), v...)
	}
	if v, ok := raw["service_instance_id"]; ok {
		var sid string
		if err := json.Unmarshal(v, &sid); err == nil && len(sid) <= 128 && !containsControlChar(sid) {
			update.ServiceInstanceID = sid
		}
	}
	return update, "", nil
}

func validAutoupdateEventObject(raw json.RawMessage) bool {
	if len(raw) == 0 || len(raw) > 4096 {
		return false
	}
	var object map[string]json.RawMessage
	if err := json.Unmarshal(raw, &object); err != nil {
		return false
	}
	return object != nil
}

func ParsePreflightAck(payload []byte) (PreflightAck, string, error) {
	var ack PreflightAck
	if err := json.Unmarshal(payload, &ack); err != nil {
		return PreflightAck{}, "json", err
	}
	if ack.Type != "preflight_ack" {
		return PreflightAck{}, "type", fmt.Errorf("expected preflight_ack, got %q", ack.Type)
	}
	if ack.RequestID == "" {
		return PreflightAck{}, "request_id", fieldError{Field: "missing request_id"}
	}
	if containsControlChar(ack.RequestID) {
		return PreflightAck{}, "request_id", fieldError{Field: "request_id"}
	}
	if !ack.Accepted {
		if _, ok := preflightRejectionReasons[ack.Reason]; !ok {
			return PreflightAck{}, "reason", fieldError{Field: "invalid reason"}
		}
	}
	return ack, "", nil
}

func ParseDrainStatus(payload []byte) (DrainStatus, string, error) {
	var status DrainStatus
	if err := json.Unmarshal(payload, &status); err != nil {
		return DrainStatus{}, "json", err
	}
	if status.Type != "drain_status" {
		return DrainStatus{}, "type", fmt.Errorf("expected drain_status, got %q", status.Type)
	}
	switch status.Phase {
	case "starting", "in_progress", "complete", "timeout_skipped":
	default:
		return DrainStatus{}, "phase", fieldError{Field: "invalid phase"}
	}
	if status.InflightRequests < 0 {
		return DrainStatus{}, "inflight_requests", fieldError{Field: "invalid inflight_requests"}
	}
	if status.EstimatedDrainSeconds < 0 {
		return DrainStatus{}, "estimated_drain_seconds", fieldError{Field: "invalid estimated_drain_seconds"}
	}
	return status, "", nil
}

const maxNativeMTPCanaryPayloadBytes = 16384

var nativeMTPCanaryRequestFields = map[string]struct{}{
	"type": {}, "version": {}, "request_id": {}, "provider_id": {}, "assigned_id": {},
	"model_id": {}, "model_hash": {}, "model_hash_algorithm": {}, "target_generation": {},
	"provider_revision": {}, "runtime_revision": {},
	"tokenizer_digest": {}, "artifact_digest": {}, "manifest_digest": {}, "sidecar_digest": {},
	"provider_binary_sha256": {}, "runtime_cdhash": {}, "cache_namespace": {}, "state_digest": {},
	"runtime_tuple": {}, "challenge_id": {}, "challenge_corpus_sha256": {}, "challenge_bank_sha256": {},
	"native_mtp_admission_tuple_sha256": {}, "served_snapshot_id": {},
	"native_mtp_runtime_tuple_sha256": {}, "expected_token_id_sha256": {}, "expected_terminal_reason": {},
	"expected_counters": {}, "expected_committed_state_sha256": {}, "nonce": {}, "request_digest": {},
	"issued_at": {}, "expires_at": {}, "prompt_token_ids": {},
	"max_completion_tokens": {}, "proposal_depth": {},
}

var nativeMTPCanaryResultFields = map[string]struct{}{
	"type": {}, "version": {}, "request_id": {}, "provider_id": {}, "assigned_id": {},
	"request_digest": {}, "result_digest": {}, "target_generation": {}, "provider_revision": {}, "runtime_revision": {}, "challenge_id": {}, "challenge_bank_sha256": {},
	"nonce": {}, "native_mtp_runtime_tuple_sha256": {}, "expected_token_id_sha256": {}, "actual_token_id_sha256": {},
	"terminal_reason": {}, "counters": {}, "committed_state_sha256": {}, "actual_decode_path": {},
	"fallback_used": {}, "runtime_tuple": {}, "diagnostic": {},
}

var nativeMTPTupleOfferFields = map[string]struct{}{
	"type": {}, "version": {}, "provider_id": {}, "assigned_id": {}, "target_generation": {},
	"provider_revision": {}, "runtime_revision": {}, "runtime_tuple": {},
	"native_mtp_admission_tuple_sha256": {}, "served_snapshot_id": {}, "native_mtp_runtime_tuple_sha256": {}, "sidecar_digest": {},
	"challenge_bank_release_id": {}, "challenge_bank_sha256": {}, "challenge_corpus_sha256": {},
	"selftest_profile": {}, "selftest_pass_digest": {}, "selftest_observed_at": {},
}

var nativeMTPTupleDisableFields = map[string]struct{}{
	"type": {}, "version": {}, "provider_id": {}, "assigned_id": {}, "target_generation": {},
	"native_mtp_admission_tuple_sha256": {}, "served_snapshot_id": {}, "native_mtp_runtime_tuple_sha256": {},
	"reason": {}, "nonce": {}, "issued_at": {}, "request_digest": {},
}

func ParseNativeMTPCanaryRequest(payload []byte) (NativeMTPCanaryRequest, string, error) {
	if len(payload) > maxNativeMTPCanaryPayloadBytes {
		return NativeMTPCanaryRequest{}, "payload", fmt.Errorf("native_mtp_canary_request_v1 exceeds %d bytes", maxNativeMTPCanaryPayloadBytes)
	}
	if field, err := rejectDuplicateJSONFields(payload); err != nil {
		return NativeMTPCanaryRequest{}, field, err
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return NativeMTPCanaryRequest{}, "json", err
	}
	if field := rejectUnknownFields(raw, nativeMTPCanaryRequestFields); field != "" {
		return NativeMTPCanaryRequest{}, field, fmt.Errorf("unknown field %s", field)
	}
	var req NativeMTPCanaryRequest
	dec := json.NewDecoder(bytes.NewReader(payload))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		return NativeMTPCanaryRequest{}, "json", err
	}
	if req.Type != "native_mtp_canary_request_v1" {
		return NativeMTPCanaryRequest{}, "type", fmt.Errorf("expected native_mtp_canary_request_v1, got %q", req.Type)
	}
	if req.Version != 1 {
		return NativeMTPCanaryRequest{}, "version", fmt.Errorf("unsupported native_mtp_canary_request_v1 version %d", req.Version)
	}
	if field, err := validateNativeMTPCanaryRequest(req); err != nil {
		return NativeMTPCanaryRequest{}, field, err
	}
	return req, "", nil
}

func ParseNativeMTPCanaryResult(payload []byte) (NativeMTPCanaryResult, string, error) {
	if len(payload) > maxNativeMTPCanaryPayloadBytes {
		return NativeMTPCanaryResult{}, "payload", fmt.Errorf("native_mtp_canary_result_v1 exceeds %d bytes", maxNativeMTPCanaryPayloadBytes)
	}
	if field, err := rejectDuplicateJSONFields(payload); err != nil {
		return NativeMTPCanaryResult{}, field, err
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return NativeMTPCanaryResult{}, "json", err
	}
	if field := rejectUnknownFields(raw, nativeMTPCanaryResultFields); field != "" {
		return NativeMTPCanaryResult{}, field, fmt.Errorf("unknown field %s", field)
	}
	var result NativeMTPCanaryResult
	dec := json.NewDecoder(bytes.NewReader(payload))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&result); err != nil {
		return NativeMTPCanaryResult{}, "json", err
	}
	if result.Type != "native_mtp_canary_result_v1" {
		return NativeMTPCanaryResult{}, "type", fmt.Errorf("expected native_mtp_canary_result_v1, got %q", result.Type)
	}
	if result.Version != 1 {
		return NativeMTPCanaryResult{}, "version", fmt.Errorf("unsupported native_mtp_canary_result_v1 version %d", result.Version)
	}
	if field, err := validateNativeMTPCanaryResult(result); err != nil {
		return NativeMTPCanaryResult{}, field, err
	}
	return result, "", nil
}

func ParseNativeMTPTupleOffer(payload []byte) (NativeMTPTupleOffer, string, error) {
	if len(payload) > maxNativeMTPCanaryPayloadBytes {
		return NativeMTPTupleOffer{}, "payload", fmt.Errorf("native_mtp_tuple_offer_v1 exceeds %d bytes", maxNativeMTPCanaryPayloadBytes)
	}
	if field, err := rejectDuplicateJSONFields(payload); err != nil {
		return NativeMTPTupleOffer{}, field, err
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return NativeMTPTupleOffer{}, "json", err
	}
	if field := rejectUnknownFields(raw, nativeMTPTupleOfferFields); field != "" {
		return NativeMTPTupleOffer{}, field, fmt.Errorf("unknown field %s", field)
	}
	var offer NativeMTPTupleOffer
	dec := json.NewDecoder(bytes.NewReader(payload))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&offer); err != nil {
		return NativeMTPTupleOffer{}, "json", err
	}
	if offer.Type != "native_mtp_tuple_offer_v1" {
		return NativeMTPTupleOffer{}, "type", fmt.Errorf("expected native_mtp_tuple_offer_v1, got %q", offer.Type)
	}
	if offer.Version != 1 {
		return NativeMTPTupleOffer{}, "version", fmt.Errorf("unsupported native_mtp_tuple_offer_v1 version %d", offer.Version)
	}
	if field, err := validateNativeMTPTupleOffer(offer); err != nil {
		return NativeMTPTupleOffer{}, field, err
	}
	return offer, "", nil
}

func ParseNativeMTPTupleDisable(payload []byte) (NativeMTPTupleDisable, string, error) {
	if len(payload) > maxNativeMTPCanaryPayloadBytes {
		return NativeMTPTupleDisable{}, "payload", fmt.Errorf("native_mtp_tuple_disable_v1 exceeds %d bytes", maxNativeMTPCanaryPayloadBytes)
	}
	if field, err := rejectDuplicateJSONFields(payload); err != nil {
		return NativeMTPTupleDisable{}, field, err
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil {
		return NativeMTPTupleDisable{}, "json", err
	}
	if field := rejectUnknownFields(raw, nativeMTPTupleDisableFields); field != "" {
		return NativeMTPTupleDisable{}, field, fmt.Errorf("unknown field %s", field)
	}
	var disable NativeMTPTupleDisable
	dec := json.NewDecoder(bytes.NewReader(payload))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&disable); err != nil {
		return NativeMTPTupleDisable{}, "json", err
	}
	if disable.Type != "native_mtp_tuple_disable_v1" {
		return NativeMTPTupleDisable{}, "type", fmt.Errorf("expected native_mtp_tuple_disable_v1, got %q", disable.Type)
	}
	if disable.Version != 1 {
		return NativeMTPTupleDisable{}, "version", fmt.Errorf("unsupported native_mtp_tuple_disable_v1 version %d", disable.Version)
	}
	if field, err := validateNativeMTPTupleDisable(disable); err != nil {
		return NativeMTPTupleDisable{}, field, err
	}
	return disable, "", nil
}

func validateNativeMTPCanaryRequest(req NativeMTPCanaryRequest) (string, error) {
	for field, value := range map[string]string{
		"request_id":                        req.RequestID,
		"provider_id":                       req.ProviderID,
		"assigned_id":                       req.AssignedID,
		"model_id":                          req.ModelID,
		"model_hash":                        req.ModelHash,
		"model_hash_algorithm":              req.ModelHashAlgorithm,
		"provider_revision":                 req.ProviderRevision,
		"runtime_revision":                  req.RuntimeRevision,
		"tokenizer_digest":                  req.TokenizerDigest,
		"artifact_digest":                   req.ArtifactDigest,
		"manifest_digest":                   req.ManifestDigest,
		"sidecar_digest":                    req.SidecarDigest,
		"provider_binary_sha256":            req.ProviderBinarySHA256,
		"runtime_cdhash":                    req.RuntimeCDHash,
		"cache_namespace":                   req.CacheNamespace,
		"state_digest":                      req.StateDigest,
		"challenge_id":                      req.ChallengeID,
		"challenge_corpus_sha256":           req.ChallengeCorpusSHA256,
		"challenge_bank_sha256":             req.ChallengeBankSHA256,
		"native_mtp_admission_tuple_sha256": req.NativeMTPAdmissionTupleSHA256,
		"served_snapshot_id":                req.ServedSnapshotID,
		"native_mtp_runtime_tuple_sha256":   req.NativeMTPRuntimeTupleSHA256,
		"expected_token_id_sha256":          req.ExpectedTokenIDSHA256,
		"expected_terminal_reason":          req.ExpectedTerminalReason,
		"expected_committed_state_sha256":   req.ExpectedCommittedStateSHA256,
		"nonce":                             req.Nonce,
		"request_digest":                    req.RequestDigest,
		"issued_at":                         req.IssuedAt,
		"expires_at":                        req.ExpiresAt,
	} {
		if value == "" || containsControlChar(value) {
			return field, fieldError{Field: field}
		}
	}
	if err := config.ValidateProviderID(req.ProviderID); err != nil {
		return "provider_id", err
	}
	if len([]byte(req.ModelID)) > maxHandshakeModelIDBytes {
		return "model_id", fmt.Errorf("model_id exceeds %d bytes", maxHandshakeModelIDBytes)
	}
	if !modelidentity.ValidSHA256(req.ModelHash) {
		return "model_hash", fmt.Errorf("model_hash must be a lowercase SHA-256 digest")
	}
	for field, digest := range nativeMTPCanaryDigestFields(req) {
		if !modelidentity.ValidSHA256(digest) {
			return field, fmt.Errorf("%s must be a lowercase SHA-256 digest", field)
		}
	}
	if !isLowerHexLenAny(req.RuntimeCDHash, 40, 64) {
		return "runtime_cdhash", fmt.Errorf("runtime_cdhash must be 40 or 64 lowercase hex characters")
	}
	if expected := nativeMTPRuntimeTupleIdentitySHA256(req.ProviderID, req.AssignedID, req.TargetGeneration, req.NativeMTPAdmissionTupleSHA256, req.ServedSnapshotID); req.NativeMTPRuntimeTupleSHA256 != expected {
		return "native_mtp_runtime_tuple_sha256", fmt.Errorf("native_mtp_runtime_tuple_sha256 does not match SPEC-023 runtime tuple identity")
	}
	if !validNativeMTPTerminalReason(req.ExpectedTerminalReason) {
		return "expected_terminal_reason", fmt.Errorf("unsupported expected_terminal_reason")
	}
	if !isLowerHexLen(req.Nonce, 32) {
		return "nonce", fmt.Errorf("nonce must be 32 lowercase hex characters")
	}
	if _, err := time.Parse(time.RFC3339, req.IssuedAt); err != nil {
		return "issued_at", err
	}
	if _, err := time.Parse(time.RFC3339, req.ExpiresAt); err != nil {
		return "expires_at", err
	}
	if len(req.PromptTokenIDs) == 0 || len(req.PromptTokenIDs) > 2048 {
		return "prompt_token_ids", fmt.Errorf("prompt_token_ids must contain 1..2048 tokens")
	}
	for _, tokenID := range req.PromptTokenIDs {
		if tokenID < 0 {
			return "prompt_token_ids", fmt.Errorf("prompt_token_ids must be non-negative")
		}
	}
	if req.MaxCompletionTokens < 1 || req.MaxCompletionTokens > 64 {
		return "max_completion_tokens", fmt.Errorf("max_completion_tokens must be 1..64")
	}
	if req.ProposalDepth < 1 || req.ProposalDepth > 16 {
		return "proposal_depth", fmt.Errorf("proposal_depth must be 1..16")
	}
	if field, err := validateNativeMTPRuntimeTuple(req.RuntimeTuple, req.ProposalDepth); err != nil {
		return "runtime_tuple." + field, err
	}
	return "", nil
}

func validateNativeMTPCanaryResult(result NativeMTPCanaryResult) (string, error) {
	for field, value := range map[string]string{
		"request_id":                      result.RequestID,
		"provider_id":                     result.ProviderID,
		"assigned_id":                     result.AssignedID,
		"request_digest":                  result.RequestDigest,
		"result_digest":                   result.ResultDigest,
		"provider_revision":               result.ProviderRevision,
		"runtime_revision":                result.RuntimeRevision,
		"challenge_id":                    result.ChallengeID,
		"challenge_bank_sha256":           result.ChallengeBankSHA256,
		"nonce":                           result.Nonce,
		"native_mtp_runtime_tuple_sha256": result.NativeMTPRuntimeTupleSHA256,
		"expected_token_id_sha256":        result.ExpectedTokenIDSHA256,
		"actual_token_id_sha256":          result.ActualTokenIDSHA256,
		"terminal_reason":                 result.TerminalReason,
		"committed_state_sha256":          result.CommittedStateSHA256,
		"actual_decode_path":              result.ActualDecodePath,
	} {
		if value == "" || containsControlChar(value) {
			return field, fieldError{Field: field}
		}
	}
	if err := config.ValidateProviderID(result.ProviderID); err != nil {
		return "provider_id", err
	}
	for field, digest := range map[string]string{
		"request_digest":                  result.RequestDigest,
		"result_digest":                   result.ResultDigest,
		"challenge_bank_sha256":           result.ChallengeBankSHA256,
		"native_mtp_runtime_tuple_sha256": result.NativeMTPRuntimeTupleSHA256,
		"expected_token_id_sha256":        result.ExpectedTokenIDSHA256,
		"actual_token_id_sha256":          result.ActualTokenIDSHA256,
		"committed_state_sha256":          result.CommittedStateSHA256,
	} {
		if !modelidentity.ValidSHA256(digest) {
			return field, fmt.Errorf("%s must be a lowercase SHA-256 digest", field)
		}
	}
	if !validNativeMTPTerminalReason(result.TerminalReason) {
		return "terminal_reason", fmt.Errorf("unsupported terminal_reason")
	}
	switch result.ActualDecodePath {
	case "native_mtp", "ordinary", "classic_spec_decode", "unavailable":
	default:
		return "actual_decode_path", fmt.Errorf("unsupported actual_decode_path")
	}
	if containsControlChar(result.Diagnostic) || len([]byte(result.Diagnostic)) > 512 {
		return "diagnostic", fieldError{Field: "diagnostic"}
	}
	if field, err := validateNativeMTPRuntimeTuple(result.RuntimeTuple, result.RuntimeTuple.ProposalDepth); err != nil {
		return "runtime_tuple." + field, err
	}
	if expected := nativeMTPCanaryResultDigest(result); result.ResultDigest != expected {
		return "result_digest", fmt.Errorf("result_digest does not match native_mtp_canary_result_v1 payload")
	}
	return "", nil
}

func nativeMTPCanaryResultDigest(result NativeMTPCanaryResult) string {
	canonical := `{"actual_decode_path":` + strconv.Quote(result.ActualDecodePath) +
		`,"actual_token_id_sha256":` + strconv.Quote(result.ActualTokenIDSHA256) +
		`,"assigned_id":` + strconv.Quote(result.AssignedID) +
		`,"challenge_bank_sha256":` + strconv.Quote(result.ChallengeBankSHA256) +
		`,"challenge_id":` + strconv.Quote(result.ChallengeID) +
		`,"committed_state_sha256":` + strconv.Quote(result.CommittedStateSHA256) +
		`,"counters":` + nativeMTPCanaryCountersJCS(result.Counters) +
		`,"diagnostic":` + strconv.Quote(result.Diagnostic) +
		`,"expected_token_id_sha256":` + strconv.Quote(result.ExpectedTokenIDSHA256) +
		`,"fallback_used":` + strconv.FormatBool(result.FallbackUsed) +
		`,"native_mtp_runtime_tuple_sha256":` + strconv.Quote(result.NativeMTPRuntimeTupleSHA256) +
		`,"nonce":` + strconv.Quote(result.Nonce) +
		`,"provider_id":` + strconv.Quote(result.ProviderID) +
		`,"provider_revision":` + strconv.Quote(result.ProviderRevision) +
		`,"request_digest":` + strconv.Quote(result.RequestDigest) +
		`,"request_id":` + strconv.Quote(result.RequestID) +
		`,"runtime_revision":` + strconv.Quote(result.RuntimeRevision) +
		`,"runtime_tuple":` + nativeMTPRuntimeTupleJCS(result.RuntimeTuple) +
		`,"schema_version":"macprovider.native-mtp-canary-result.v1"` +
		`,"target_generation":` + strconv.FormatUint(result.TargetGeneration, 10) +
		`,"terminal_reason":` + strconv.Quote(result.TerminalReason) + `}`
	sum := sha256.Sum256([]byte("macprovider.native-mtp-canary-result.v1\n" + canonical))
	return fmt.Sprintf("%x", sum[:])
}

func nativeMTPCanaryCountersJCS(counters NativeMTPCanaryCounters) string {
	return `{"accepted":` + strconv.FormatUint(counters.Accepted, 10) +
		`,"bonus":` + strconv.FormatUint(counters.Bonus, 10) +
		`,"committed":` + strconv.FormatUint(counters.Committed, 10) +
		`,"rejected":` + strconv.FormatUint(counters.Rejected, 10) + `}`
}

func nativeMTPRuntimeTupleJCS(tuple NativeMTPRuntimeTuple) string {
	return `{"artifact_digest":` + strconv.Quote(tuple.ArtifactDigest) +
		`,"cache_namespace":` + strconv.Quote(tuple.CacheNamespace) +
		`,"manifest_digest":` + strconv.Quote(tuple.ManifestDigest) +
		`,"model_hash":` + strconv.Quote(tuple.ModelHash) +
		`,"model_hash_algorithm":` + strconv.Quote(tuple.ModelHashAlgorithm) +
		`,"model_id":` + strconv.Quote(tuple.ModelID) +
		`,"proposal_depth":` + strconv.Itoa(tuple.ProposalDepth) +
		`,"provider_binary_sha256":` + strconv.Quote(tuple.ProviderBinarySHA256) +
		`,"provider_revision":` + strconv.Quote(tuple.ProviderRevision) +
		`,"runtime_cdhash":` + strconv.Quote(tuple.RuntimeCDHash) +
		`,"runtime_revision":` + strconv.Quote(tuple.RuntimeRevision) +
		`,"sidecar_digest":` + strconv.Quote(tuple.SidecarDigest) +
		`,"state_digest":` + strconv.Quote(tuple.StateDigest) +
		`,"tokenizer_digest":` + strconv.Quote(tuple.TokenizerDigest) + `}`
}

func validateNativeMTPTupleOffer(offer NativeMTPTupleOffer) (string, error) {
	for field, value := range map[string]string{
		"provider_id":                       offer.ProviderID,
		"assigned_id":                       offer.AssignedID,
		"provider_revision":                 offer.ProviderRevision,
		"runtime_revision":                  offer.RuntimeRevision,
		"native_mtp_admission_tuple_sha256": offer.NativeMTPAdmissionTupleSHA256,
		"served_snapshot_id":                offer.ServedSnapshotID,
		"native_mtp_runtime_tuple_sha256":   offer.NativeMTPRuntimeTupleSHA256,
		"sidecar_digest":                    offer.SidecarDigest,
		"challenge_bank_release_id":         offer.ChallengeBankReleaseID,
		"challenge_bank_sha256":             offer.ChallengeBankSHA256,
		"challenge_corpus_sha256":           offer.ChallengeCorpusSHA256,
		"selftest_profile":                  offer.SelftestProfile,
		"selftest_pass_digest":              offer.SelftestPassDigest,
		"selftest_observed_at":              offer.SelftestObservedAt,
	} {
		if value == "" || containsControlChar(value) {
			return field, fieldError{Field: field}
		}
	}
	if err := config.ValidateProviderID(offer.ProviderID); err != nil {
		return "provider_id", err
	}
	for field, digest := range map[string]string{
		"native_mtp_admission_tuple_sha256": offer.NativeMTPAdmissionTupleSHA256,
		"native_mtp_runtime_tuple_sha256":   offer.NativeMTPRuntimeTupleSHA256,
		"sidecar_digest":                    offer.SidecarDigest,
		"challenge_bank_sha256":             offer.ChallengeBankSHA256,
		"challenge_corpus_sha256":           offer.ChallengeCorpusSHA256,
		"selftest_pass_digest":              offer.SelftestPassDigest,
	} {
		if !modelidentity.ValidSHA256(digest) {
			return field, fmt.Errorf("%s must be a lowercase SHA-256 digest", field)
		}
	}
	if _, err := time.Parse(time.RFC3339, offer.SelftestObservedAt); err != nil {
		return "selftest_observed_at", err
	}
	if expected := nativeMTPRuntimeTupleIdentitySHA256(offer.ProviderID, offer.AssignedID, offer.TargetGeneration, offer.NativeMTPAdmissionTupleSHA256, offer.ServedSnapshotID); offer.NativeMTPRuntimeTupleSHA256 != expected {
		return "native_mtp_runtime_tuple_sha256", fmt.Errorf("native_mtp_runtime_tuple_sha256 does not match SPEC-023 runtime tuple identity")
	}
	if field, err := validateNativeMTPRuntimeTuple(offer.RuntimeTuple, offer.RuntimeTuple.ProposalDepth); err != nil {
		return "runtime_tuple." + field, err
	}
	return "", nil
}

func validateNativeMTPTupleDisable(disable NativeMTPTupleDisable) (string, error) {
	for field, value := range map[string]string{
		"provider_id":                       disable.ProviderID,
		"assigned_id":                       disable.AssignedID,
		"native_mtp_admission_tuple_sha256": disable.NativeMTPAdmissionTupleSHA256,
		"served_snapshot_id":                disable.ServedSnapshotID,
		"native_mtp_runtime_tuple_sha256":   disable.NativeMTPRuntimeTupleSHA256,
		"reason":                            disable.Reason,
		"nonce":                             disable.Nonce,
		"issued_at":                         disable.IssuedAt,
		"request_digest":                    disable.RequestDigest,
	} {
		if value == "" || containsControlChar(value) {
			return field, fieldError{Field: field}
		}
	}
	if err := config.ValidateProviderID(disable.ProviderID); err != nil {
		return "provider_id", err
	}
	for field, digest := range map[string]string{
		"native_mtp_admission_tuple_sha256": disable.NativeMTPAdmissionTupleSHA256,
		"native_mtp_runtime_tuple_sha256":   disable.NativeMTPRuntimeTupleSHA256,
		"request_digest":                    disable.RequestDigest,
	} {
		if !modelidentity.ValidSHA256(digest) {
			return field, fmt.Errorf("%s must be a lowercase SHA-256 digest", field)
		}
	}
	if !validNativeMTPTupleDisableReason(disable.Reason) {
		return "reason", fmt.Errorf("unsupported native MTP tuple disable reason")
	}
	if !isLowerHexLen(disable.Nonce, 32) {
		return "nonce", fmt.Errorf("nonce must be 32 lowercase hex characters")
	}
	if _, err := time.Parse(time.RFC3339, disable.IssuedAt); err != nil {
		return "issued_at", err
	}
	if expected := nativeMTPRuntimeTupleIdentitySHA256(disable.ProviderID, disable.AssignedID, disable.TargetGeneration, disable.NativeMTPAdmissionTupleSHA256, disable.ServedSnapshotID); disable.NativeMTPRuntimeTupleSHA256 != expected {
		return "native_mtp_runtime_tuple_sha256", fmt.Errorf("native_mtp_runtime_tuple_sha256 does not match SPEC-023 runtime tuple identity")
	}
	if expected := nativeMTPTupleDisableRequestDigest(disable); disable.RequestDigest != expected {
		return "request_digest", fmt.Errorf("request_digest does not match native_mtp_tuple_disable_v1 payload")
	}
	return "", nil
}

func nativeMTPTupleDisableRequestDigest(disable NativeMTPTupleDisable) string {
	canonical := `{"assigned_id":` + strconv.Quote(disable.AssignedID) +
		`,"issued_at":` + strconv.Quote(disable.IssuedAt) +
		`,"native_mtp_admission_tuple_sha256":` + strconv.Quote(disable.NativeMTPAdmissionTupleSHA256) +
		`,"native_mtp_runtime_tuple_sha256":` + strconv.Quote(disable.NativeMTPRuntimeTupleSHA256) +
		`,"nonce":` + strconv.Quote(disable.Nonce) +
		`,"provider_id":` + strconv.Quote(disable.ProviderID) +
		`,"reason":` + strconv.Quote(disable.Reason) +
		`,"schema_version":1` +
		`,"served_snapshot_id":` + strconv.Quote(disable.ServedSnapshotID) +
		`,"target_generation":` + strconv.FormatUint(disable.TargetGeneration, 10) + `}`
	sum := sha256.Sum256([]byte(canonical))
	return fmt.Sprintf("%x", sum[:])
}

func validNativeMTPTupleDisableReason(value string) bool {
	switch value {
	case "mismatch", "timeout", "expired", "fallback", "ordinary_or_classic", "bank_mismatch", "operator":
		return true
	default:
		return false
	}
}

func validNativeMTPTerminalReason(value string) bool {
	switch value {
	case "passed", "failed", "inconclusive", "expired", "runtime_unavailable",
		"stop", "length", "cancelled", "request_failed", "batch_failed", "rejected":
		return true
	default:
		return false
	}
}

func nativeMTPCanaryDigestFields(req NativeMTPCanaryRequest) map[string]string {
	return map[string]string{
		"tokenizer_digest":                  req.TokenizerDigest,
		"artifact_digest":                   req.ArtifactDigest,
		"manifest_digest":                   req.ManifestDigest,
		"sidecar_digest":                    req.SidecarDigest,
		"provider_binary_sha256":            req.ProviderBinarySHA256,
		"state_digest":                      req.StateDigest,
		"challenge_corpus_sha256":           req.ChallengeCorpusSHA256,
		"challenge_bank_sha256":             req.ChallengeBankSHA256,
		"native_mtp_admission_tuple_sha256": req.NativeMTPAdmissionTupleSHA256,
		"native_mtp_runtime_tuple_sha256":   req.NativeMTPRuntimeTupleSHA256,
		"expected_token_id_sha256":          req.ExpectedTokenIDSHA256,
		"expected_committed_state_sha256":   req.ExpectedCommittedStateSHA256,
		"request_digest":                    req.RequestDigest,
	}
}

func validateNativeMTPRuntimeTuple(tuple NativeMTPRuntimeTuple, expectedDepth int) (string, error) {
	if tuple.ProposalDepth != expectedDepth || tuple.ProposalDepth < 1 || tuple.ProposalDepth > 16 {
		return "proposal_depth", fmt.Errorf("runtime tuple proposal_depth mismatch")
	}
	for field, value := range map[string]string{
		"model_id":               tuple.ModelID,
		"model_hash":             tuple.ModelHash,
		"model_hash_algorithm":   tuple.ModelHashAlgorithm,
		"provider_revision":      tuple.ProviderRevision,
		"runtime_revision":       tuple.RuntimeRevision,
		"tokenizer_digest":       tuple.TokenizerDigest,
		"artifact_digest":        tuple.ArtifactDigest,
		"manifest_digest":        tuple.ManifestDigest,
		"sidecar_digest":         tuple.SidecarDigest,
		"provider_binary_sha256": tuple.ProviderBinarySHA256,
		"runtime_cdhash":         tuple.RuntimeCDHash,
		"cache_namespace":        tuple.CacheNamespace,
		"state_digest":           tuple.StateDigest,
	} {
		if value == "" || containsControlChar(value) {
			return field, fieldError{Field: field}
		}
	}
	if !modelidentity.ValidSHA256(tuple.ModelHash) {
		return "model_hash", fmt.Errorf("model_hash must be a lowercase SHA-256 digest")
	}
	for field, digest := range map[string]string{
		"tokenizer_digest":       tuple.TokenizerDigest,
		"artifact_digest":        tuple.ArtifactDigest,
		"manifest_digest":        tuple.ManifestDigest,
		"sidecar_digest":         tuple.SidecarDigest,
		"provider_binary_sha256": tuple.ProviderBinarySHA256,
		"state_digest":           tuple.StateDigest,
	} {
		if !modelidentity.ValidSHA256(digest) {
			return field, fmt.Errorf("%s must be a lowercase SHA-256 digest", field)
		}
	}
	if !isLowerHexLenAny(tuple.RuntimeCDHash, 40, 64) {
		return "runtime_cdhash", fmt.Errorf("runtime_cdhash must be 40 or 64 lowercase hex characters")
	}
	return "", nil
}

func nativeMTPRuntimeTupleIdentitySHA256(providerID, assignedID string, targetGeneration uint64, admissionTupleSHA256, servedSnapshotID string) string {
	canonical := nativeMTPRuntimeTupleIdentityJCS(providerID, assignedID, targetGeneration, admissionTupleSHA256, servedSnapshotID)
	sum := sha256.Sum256([]byte("macprovider.native-mtp-runtime-tuple.v1\n" + canonical))
	return fmt.Sprintf("%x", sum[:])
}

func nativeMTPRuntimeTupleIdentityJCS(providerID, assignedID string, targetGeneration uint64, admissionTupleSHA256, servedSnapshotID string) string {
	// SPEC-023 fixes native_mtp_runtime_tuple_sha256 to a domain-separated hash
	// of this closed scalar JCS object.
	// The keys below are in RFC8785 lexicographic order; inputs are bounded ASCII IDs
	// or lowercase SHA-256 digests before this identity is accepted.
	return `{"assigned_id":` + strconv.Quote(assignedID) +
		`,"native_mtp_admission_tuple_sha256":` + strconv.Quote(admissionTupleSHA256) +
		`,"provider_id":` + strconv.Quote(providerID) +
		`,"schema_version":"macprovider.native-mtp-runtime-tuple.v1"` +
		`,"served_snapshot_id":` + strconv.Quote(servedSnapshotID) +
		`,"target_generation":` + strconv.FormatUint(targetGeneration, 10) + `}`
}

func rejectUnknownFields(raw map[string]json.RawMessage, allowed map[string]struct{}) string {
	for field := range raw {
		if _, ok := allowed[field]; !ok {
			return field
		}
	}
	return ""
}

func rejectDuplicateJSONFields(payload []byte) (string, error) {
	dec := json.NewDecoder(bytes.NewReader(payload))
	return rejectDuplicateJSONObjectFields(dec, "")
}

func rejectDuplicateJSONObjectFields(dec *json.Decoder, path string) (string, error) {
	tok, err := dec.Token()
	if err != nil {
		return "json", err
	}
	delim, ok := tok.(json.Delim)
	if !ok {
		return "json", fmt.Errorf("expected object")
	}
	switch delim {
	case '{':
		seen := map[string]struct{}{}
		for dec.More() {
			keyTok, err := dec.Token()
			if err != nil {
				return "json", err
			}
			key, ok := keyTok.(string)
			if !ok {
				return "json", fmt.Errorf("expected object key")
			}
			field := key
			if path != "" {
				field = path + "." + key
			}
			if _, exists := seen[key]; exists {
				return field, fmt.Errorf("duplicate field %s", field)
			}
			seen[key] = struct{}{}
			if field, err := rejectDuplicateJSONValue(dec, field); err != nil {
				return field, err
			}
		}
		_, err := dec.Token()
		return "", err
	case '[':
		for dec.More() {
			if field, err := rejectDuplicateJSONValue(dec, path); err != nil {
				return field, err
			}
		}
		_, err := dec.Token()
		return "", err
	default:
		return "json", fmt.Errorf("expected object")
	}
}

func rejectDuplicateJSONValue(dec *json.Decoder, path string) (string, error) {
	tok, err := dec.Token()
	if err != nil {
		return "json", err
	}
	if delim, ok := tok.(json.Delim); ok {
		switch delim {
		case '{':
			seen := map[string]struct{}{}
			for dec.More() {
				keyTok, err := dec.Token()
				if err != nil {
					return "json", err
				}
				key, ok := keyTok.(string)
				if !ok {
					return "json", fmt.Errorf("expected object key")
				}
				field := key
				if path != "" {
					field = path + "." + key
				}
				if _, exists := seen[key]; exists {
					return field, fmt.Errorf("duplicate field %s", field)
				}
				seen[key] = struct{}{}
				if field, err := rejectDuplicateJSONValue(dec, field); err != nil {
					return field, err
				}
			}
			_, err := dec.Token()
			return "", err
		case '[':
			for dec.More() {
				if field, err := rejectDuplicateJSONValue(dec, path); err != nil {
					return field, err
				}
			}
			_, err := dec.Token()
			return "", err
		default:
			return "json", fmt.Errorf("unexpected delimiter")
		}
	}
	return "", nil
}

func isLowerHexLen(value string, n int) bool {
	if len(value) != n {
		return false
	}
	for _, r := range value {
		if (r < '0' || r > '9') && (r < 'a' || r > 'f') {
			return false
		}
	}
	return true
}

func isLowerHexLenAny(value string, lengths ...int) bool {
	for _, n := range lengths {
		if isLowerHexLen(value, n) {
			return true
		}
	}
	return false
}

func ParseNak(payload []byte) (Nak, string, error) {
	var nak Nak
	if err := json.Unmarshal(payload, &nak); err != nil {
		return Nak{}, "json", err
	}
	if nak.Type != "nak" {
		return Nak{}, "type", fmt.Errorf("expected nak, got %q", nak.Type)
	}
	if nak.InReplyTo == "" {
		return Nak{}, "in_reply_to", fieldError{Field: "missing in_reply_to"}
	}
	if nak.Error.Code == "" {
		return Nak{}, "error.code", fieldError{Field: "missing error.code"}
	}
	// SPEC-002 v1.5.1 R-2 / issue #197 R5 security: nak.in_reply_to,
	// nak.error.code, and nak.error.message all reach structured logs
	// on the inference-failure path; reject control-character payloads
	// at parse time to prevent terminal-CSI log injection.
	if containsControlChar(nak.InReplyTo) {
		return Nak{}, "in_reply_to", fieldError{Field: "in_reply_to"}
	}
	if containsControlChar(nak.Error.Code) {
		return Nak{}, "error.code", fieldError{Field: "error.code"}
	}
	if containsControlChar(nak.Error.Message) {
		return Nak{}, "error.message", fieldError{Field: "error.message"}
	}
	return nak, "", nil
}
