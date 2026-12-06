package router

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"
)

type tier1Disclosure struct {
	Version                     string                                 `json:"version"`
	PlaintextToProvider         bool                                   `json:"plaintext_to_provider"`
	ModelIdentity               string                                 `json:"model_identity"`
	HardwareAttestation         string                                 `json:"hardware_attestation"`
	Tier2Milestone              string                                 `json:"tier2_milestone"`
	StickyAffinity              *stickyAffinityDisclosure              `json:"sticky_affinity"`
	PrefixCache                 *prefixCacheDisclosure                 `json:"prefix_cache"`
	RoutedBackend               *routedBackendDisclosure               `json:"routed_backend,omitempty"`
	RelayBlindRequestEncryption *relayBlindRequestEncryptionDisclosure `json:"relay_blind_request_encryption,omitempty"`
	OperatorConstrainedPrivacy  *operatorConstrainedPrivacyDisclosure  `json:"operator_constrained_privacy,omitempty"`
	ModelVerificationLimit      string                                 `json:"model_verification_limit"`
	VerifiedModelSettlement     verifiedModelSettlementDisclosure      `json:"verified_model_settlement"`
	ComputeIntegrity            computeIntegrityDisclosure             `json:"compute_integrity"`
	ModelHashVerified           string                                 `json:"model_hash_verified,omitempty"`
	ProviderLegEncryption       string                                 `json:"provider_leg_encryption,omitempty"`
	UntrustedProviderSafety     string                                 `json:"untrusted_provider_safety,omitempty"`
	Tier2                       *tier2Disclosure                       `json:"tier2,omitempty"`
}

type stickyAffinityDisclosure struct {
	Enabled     bool   `json:"enabled"`
	TTLSeconds  int    `json:"ttl_seconds"`
	Description string `json:"description"`
}

type prefixCacheDisclosure struct {
	Enabled     bool   `json:"enabled"`
	Description string `json:"description"`
}

type routedBackendDisclosure struct {
	Enabled             bool   `json:"enabled"`
	PlaintextToRouter   bool   `json:"plaintext_to_router"`
	HardwareAttestation string `json:"hardware_attestation"`
	Receipts            string `json:"receipts"`
	Description         string `json:"description"`
}

// routedBackendDisclosureText is SPEC-006 v0.9.100 §1.6 property 13. Keep this
// string byte-identical across disclosure.go and SPEC-006.
const routedBackendDisclosureText = "Router-only catalog models are dispatched through the gateway's outbound router adapter rather than a local Mac provider. Prompts and responses are plaintext to the gateway and the external router backend. External routers provide no hardware attestation and emit no signed provider settlement receipts (`receipt: \"none\"`, settled as `gateway_metered` from gateway-observed usage). The gateway strips caller `user` labels, sets `store: false`, sends an opaque per-credential rotating HMAC `prompt_cache_key`, and scrubs `usage.prompt_tokens_details.cached_tokens` to `0` so shared-credential prefix caching cannot be probed across callers."

// prefixCacheDisclosureText is SPEC-006 v0.9.28 §1.6 property 12. Keep this
// string byte-identical across disclosure.go and SPEC-006 —
// TestTier1DisclosureMatchesSpecSection16 greps it.
const prefixCacheDisclosureText = "Authenticated non-demo chat completions may let the serving Mac reuse an encrypted provider-local KV cache under an opaque HMAC conversation identifier. Reuse remains bounded by the conversation-cache TTL (12 hours by default); encrypted files are cleanup-bounded by the configured retention (12 hours by default) and cleanup does not extend reuse. Older provider versions may use up to 3 days for both. The identifier does not pin routing or reveal your account id to the provider. DELETE /v1/sticky durably revokes registered cache scopes; its response remains pending while a disconnected provider or coordinator restart delays provider acknowledgement. GET /v1/sticky reports whether acknowledgements remain pending without starting another revocation."

type relayBlindRequestEncryptionDisclosure struct {
	Version          string                                  `json:"version"`
	Scope            string                                  `json:"scope"`
	EndpointFamilies map[string]relayBlindEndpointDisclosure `json:"endpoint_families"`
	Settlement       relayBlindSettlementDisclosure          `json:"settlement"`
	Description      string                                  `json:"description"`
}

type relayBlindEndpointDisclosure struct {
	RequiredMode           string `json:"required_mode"`
	PoolComposition        string `json:"pool_composition"`
	CapableProviderCount   *int   `json:"capable_provider_count,omitempty"`
	IncapableProviderCount *int   `json:"incapable_provider_count,omitempty"`
}

type relayBlindSettlementDisclosure struct {
	VerifiedModelSettlement string `json:"verified_model_settlement"`
	UsageSettlement         string `json:"usage_settlement"`
}

type tier2Disclosure struct {
	Phase            any                        `json:"phase"`
	ModelHash        modelHashDisclosure        `json:"model_hash"`
	EncryptedLeg     encryptedLegDisclosure     `json:"encrypted_leg"`
	Attestation      attestationDisclosure      `json:"attestation"`
	BehavioralSafety behavioralSafetyDisclosure `json:"behavioral_safety"`
}

type modelHashDisclosure struct {
	State                     string `json:"state"`
	VerifiedProviderCount     int    `json:"verified_provider_count"`
	UncataloguedProviderCount int    `json:"uncatalogued_provider_count"`
	Mixed                     bool   `json:"mixed"`
}

type encryptedLegDisclosure struct {
	State                    string `json:"state"`
	EncryptedProviderCount   int    `json:"encrypted_provider_count"`
	UnencryptedProviderCount int    `json:"unencrypted_provider_count"`
	Mixed                    bool   `json:"mixed"`
	Scope                    string `json:"scope"`
}

type attestationDisclosure struct {
	State                    string `json:"state"`
	AttestedProviderCount    int    `json:"attested_provider_count"`
	UnsupportedProviderCount int    `json:"unsupported_provider_count"`
	Mixed                    bool   `json:"mixed"`
}

type behavioralSafetyDisclosure struct {
	State              string `json:"state"`
	SizeCap            bool   `json:"size_cap"`
	EncodingValidation bool   `json:"encoding_validation"`
	TTFTAnomalyLogging bool   `json:"ttft_anomaly_logging"`
}

type verifiedModelSettlementDisclosure struct {
	IncludedPaidEntrypoints []string                      `json:"included_paid_entrypoints"`
	ExcludedPaidEntrypoints []string                      `json:"excluded_paid_entrypoints"`
	ModelIdentity           string                        `json:"model_identity"`
	ModelIdentityCaveat     string                        `json:"model_identity_caveat"`
	SettlementIntegrity     settlementIntegrityDisclosure `json:"settlement_integrity"`
	ObserveMode             string                        `json:"observe_mode"`
	EnforceMode             string                        `json:"enforce_mode"`
	PendingReservation      string                        `json:"pending_reservation"`
	Outcomes                settlementOutcomeDisclosure   `json:"outcomes"`
	PartialCharge           string                        `json:"partial_charge"`
	StreamingFailover       string                        `json:"streaming_failover"`
	BuyerReceiptStatus      string                        `json:"buyer_receipt_status"`
}

type settlementIntegrityDisclosure struct {
	SchemaVersion    string `json:"schema_version"`
	ReceiptBinding   string `json:"receipt_binding"`
	ComputeIntegrity string `json:"compute_integrity"`
	ClaimLimit       string `json:"claim_limit"`
}

type settlementOutcomeDisclosure struct {
	Pending     string `json:"pending"`
	Verified    string `json:"verified"`
	Quarantined string `json:"quarantined"`
	ZeroSettled string `json:"zero_settled"`
	// RelayBlindSettled is the SPEC-022 R-10.7 label for the relay-blind lane.
	RelayBlindSettled string `json:"relay_blind_settled"`
}

type computeIntegrityDisclosure struct {
	SchemaVersion          string                        `json:"schema_version"`
	CurrentStatus          string                        `json:"current_status"`
	CurrentMode            string                        `json:"current_mode"`
	StatusSource           string                        `json:"status_source"`
	LiveTelemetryAvailable bool                          `json:"live_telemetry_available"`
	SettlementEffect       string                        `json:"settlement_effect"`
	Labels                 computeIntegrityLabelGlossary `json:"labels"`
	Disclosure             string                        `json:"disclosure"`
}

type computeIntegrityLabelGlossary struct {
	Unavailable  string `json:"unavailable"`
	Observing    string `json:"observing"`
	WarnOnly     string `json:"warn_only"`
	Enforcing    string `json:"enforcing"`
	Quarantined  string `json:"quarantined"`
	Blocked      string `json:"blocked"`
	StaleExpired string `json:"stale_expired"`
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

type coordinatorRoutingMetadata struct {
	Sticky struct {
		Enabled    bool `json:"enabled"`
		TTLSeconds int  `json:"ttl_seconds"`
	} `json:"sticky"`
	// Pools is the SPEC-042-R010 positive pool-capability advertisement. An
	// old coordinator omits it entirely, decoding to the zero value
	// (Enabled=false) so the gateway fails pool dispatch closed.
	Pools coordinatorPoolsMetadata `json:"pools"`
	Tier2 struct {
		Phase     any `json:"phase"`
		ModelHash struct {
			Active bool   `json:"active"`
			State  string `json:"state"`
		} `json:"model_hash"`
		EncryptedLeg     coordinatorEncryptedLegMetadata     `json:"encrypted_leg"`
		Attestation      coordinatorAttestationMetadata      `json:"attestation"`
		BehavioralSafety coordinatorBehavioralSafetyMetadata `json:"behavioral_safety"`
	} `json:"tier2"`
}

type coordinatorPoolsMetadata struct {
	Enabled                      bool                `json:"enabled"`
	AccountPools                 map[string][]string `json:"account_pools"`
	BuyerAuthorizationGeneration uint64              `json:"buyer_authorization_generation"`
	// RouteablePools lists the pools the coordinator can route now. A
	// coordinator that omits it routes none for this gateway (fail closed).
	RouteablePools []string `json:"routeable_pools"`
}

// Routeable reports whether the coordinator listed poolID as routeable.
func (m coordinatorPoolsMetadata) Routeable(poolID string) bool {
	if poolID == "" {
		return false
	}
	for _, p := range m.RouteablePools {
		if p == poolID {
			return true
		}
	}
	return false
}

func (m coordinatorPoolsMetadata) Authorizes(accountID, poolID string) bool {
	if accountID == "" || poolID == "" {
		return false
	}
	for _, p := range m.AccountPools[accountID] {
		if p == poolID {
			return true
		}
	}
	return false
}

type coordinatorEncryptedLegMetadata struct {
	State                    string `json:"state"`
	EncryptedProviderCount   int    `json:"encrypted_provider_count"`
	UnencryptedProviderCount int    `json:"unencrypted_provider_count"`
	Mixed                    bool   `json:"mixed"`
	Scope                    string `json:"scope"`
}

func (m coordinatorEncryptedLegMetadata) active() bool {
	return m.State != "" && m.State != "none"
}

func (m coordinatorEncryptedLegMetadata) disclosureState() string {
	switch m.State {
	case "all":
		return "all"
	case "partial":
		return "partial"
	default:
		return "none"
	}
}

func (m coordinatorEncryptedLegMetadata) toDisclosure() encryptedLegDisclosure {
	state := m.disclosureState()
	if state == "none" {
		return encryptedLegDisclosure{State: "none", Scope: "coordinator_to_provider_only"}
	}
	scope := m.Scope
	if scope != "coordinator_to_provider_only" {
		scope = "coordinator_to_provider_only"
	}
	return encryptedLegDisclosure{
		State:                    state,
		EncryptedProviderCount:   m.EncryptedProviderCount,
		UnencryptedProviderCount: m.UnencryptedProviderCount,
		Mixed:                    m.Mixed || state == "partial",
		Scope:                    scope,
	}
}

type coordinatorAttestationMetadata struct {
	State                    string `json:"state"`
	AttestedProviderCount    int    `json:"attested_provider_count"`
	UnsupportedProviderCount int    `json:"unsupported_provider_count"`
	Mixed                    bool   `json:"mixed"`
}

func (m coordinatorAttestationMetadata) active() bool {
	return m.State != "" && m.State != "none"
}

func (m coordinatorAttestationMetadata) disclosureState() string {
	switch m.State {
	case "all", "partial", "unsupported":
		return m.State
	default:
		return "none"
	}
}

func (m coordinatorAttestationMetadata) toDisclosure() attestationDisclosure {
	state := m.disclosureState()
	if state == "none" {
		return attestationDisclosure{State: "none"}
	}
	return attestationDisclosure{
		State:                    state,
		AttestedProviderCount:    m.AttestedProviderCount,
		UnsupportedProviderCount: m.UnsupportedProviderCount,
		Mixed:                    m.Mixed || state == "partial",
	}
}

type coordinatorBehavioralSafetyMetadata struct {
	State              string `json:"state"`
	SizeCap            bool   `json:"size_cap"`
	EncodingValidation bool   `json:"encoding_validation"`
	TTFTAnomalyLogging bool   `json:"ttft_anomaly_logging"`
}

func (m coordinatorBehavioralSafetyMetadata) active() bool {
	return m.State != "" && m.State != "none"
}

func (m coordinatorBehavioralSafetyMetadata) disclosureState() string {
	switch m.State {
	case "enforced":
		return "enforced"
	case "partial":
		return "partial"
	default:
		return "none"
	}
}

func (m coordinatorBehavioralSafetyMetadata) toDisclosure() behavioralSafetyDisclosure {
	state := m.disclosureState()
	if state == "none" {
		return behavioralSafetyDisclosure{State: "none"}
	}
	return behavioralSafetyDisclosure{
		State:              state,
		SizeCap:            m.SizeCap,
		EncodingValidation: m.EncodingValidation,
		TTFTAnomalyLogging: m.TTFTAnomalyLogging,
	}
}

const routingMetaTTL = 5 * time.Second

// Buyer-visible disclosure copy for authenticated GET /v1/models
// tier1_disclosure and GET /v1/usage settlement_disclosure. SPEC-022 is
// verified-model settlement, SPEC-036 is sampled compute integrity, and
// SPEC-006 is this buyer API. Those document IDs stay in comments; the
// strings below are serialized to buyers and must not name internal hosts.
const modelVerificationLimitDisclosure = "v0.4 settlement receipts verify the provider-reported request-start model hash against the route-time catalog snapshot. They do not detect a provider falsifying its own loaded-model hash measurement."
const settlementModelIdentityDisclosure = "/v1/models distinguishes provider-reported model IDs from catalog-known hash status and settlement-enforced receipt matching. Settlement enforcement applies only to included paid entrypoints in enforce mode after a receipt matches the route-time catalog snapshot; excluded legacy/direct paths are described separately."
const settlementModelIdentityCaveatDisclosure = "Verified model settlement means the provider-reported request-start model hash matched the route-time catalog snapshot and settlement receipt. It does not provide hardware attestation, runtime binary attestation, private prompts, malicious-output prevention, or detection of a provider falsifying its own loaded-model hash measurement."
const settlementIntegrityReceiptBindingDisclosure = "Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize. In observe mode, this label is disclosure-only and does not change buyer debit or provider payout."
const settlementIntegrityComputeDisclosure = "Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available."
const settlementIntegrityClaimLimitDisclosure = "Do not describe settlement-integrity labels as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance."
const settlementObserveModeDisclosure = "Observe mode may record receipt and model-hash diagnostics, but it cannot claim verified model integrity and it does not change buyer debit or provider payout."
const settlementEnforceModeDisclosure = "Enforce mode may settle only covered paid entrypoints listed in this disclosure whose settlement-capable receipt reaches verified finality; mixed pools are not described as fully verified."
const settlementPendingReservationDisclosure = "Pending means quota or balance can remain reserved while receipt verification is incomplete. Non-verified terminal outcomes release or refund that reservation. A relay-blind request is charged only on relay_blind_settled; any other terminal outcome releases or refunds its reservation."
const settlementPendingOutcomeDisclosure = "pending: receipt verification is still incomplete and the reservation is not final usage."
const settlementVerifiedOutcomeDisclosure = "verified: a settlement-capable receipt matched the route-time catalog snapshot and can finalize buyer debit and provider settlement."
const settlementQuarantinedOutcomeDisclosure = "quarantined: not charged because model-integrity or receipt verification failed; this is not labeled as buyer fault."
const settlementZeroSettledOutcomeDisclosure = "zero_settled: not charged because no billable verified work was produced; this is not labeled as buyer fault."

// SPEC-022 R-10.7: relay-blind settlement is a distinct charged lane and is
// never described as verified.
const settlementRelayBlindSettledOutcomeDisclosure = "relay_blind_settled: charged under the relay-blind settlement lane. Model identity is checked against the signed catalog exactly as for plaintext routing, and usage is provider-signed and capped by the buyer's declared bounds. A relay-blind request is never reported as verified and never counted as verified work."
const settlementPartialChargeDisclosure = "Buyer cancel, gateway timeout, provider error, or upstream disconnect can create a partial charge only when a settlement-capable receipt binds the delivered output prefix and partial usage."
const settlementStreamingFailoverDisclosure = "Streaming failover is transparent only before response bytes are committed. After the first buyer-visible SSE event, a provider disconnect terminates the stream with provider_disconnected and the buyer may retry as a new request. That retry is a separate billable request with its own reservation and settlement; cross-request overlapping output is not deduplicated. Settlement remains limited to delivered, receipt-verified output prefixes and must not double-charge overlapping output if a future resume or failover protocol spans multiple provider attempts; verified here means receipt-bound under the provider-reported-hash caveat above."
const settlementBuyerReceiptStatusDisclosure = "Buyer receipt and status surfaces expose pending, verified, quarantined, zero_settled, and relay_blind_settled labels without raw prompts or raw outputs."
const computeIntegrityDisclosureCopy = "Compute integrity is sampled/overt distribution-drift readiness telemetry against approved references. It is unavailable here until live sanitized telemetry backs the per-model status. It is not proof of honest computation, hardware integrity, runtime binary integrity, private inference, or malicious-provider resistance."
const modelComputeIntegrityUnavailableDisclosure = "Compute integrity is an overt distribution-drift readiness signal against approved references. It is not cryptographic proof of honest computation, not hardware integrity, not runtime binary integrity, and not covert attestation. Per-model buyer status is unavailable until live sanitized telemetry is wired; this field is not derived from static specification text or package availability."

func makeModelComputeIntegrityUnavailableStatus() modelComputeIntegrityStatus {
	return modelComputeIntegrityStatus{
		SchemaVersion:          "buyer_compute_integrity_status_v1",
		Status:                 "unavailable",
		Mode:                   "unavailable",
		SettlementEffect:       "not_evaluated",
		LiveTelemetryAvailable: false,
		Reason:                 "live_status_source_unavailable",
		Disclosure:             modelComputeIntegrityUnavailableDisclosure,
	}
}

func makeComputeIntegrityDisclosure() computeIntegrityDisclosure {
	return computeIntegrityDisclosure{
		SchemaVersion:          "buyer_compute_integrity_disclosure_v1",
		CurrentStatus:          "unavailable",
		CurrentMode:            "unavailable",
		StatusSource:           "live_telemetry_unavailable",
		LiveTelemetryAvailable: false,
		SettlementEffect:       "not_evaluated",
		Labels: computeIntegrityLabelGlossary{
			Unavailable:  "no live sanitized telemetry currently backs buyer-visible per-model compute-integrity status",
			Observing:    "live telemetry is sampled/overt observation only and does not affect settlement",
			WarnOnly:     "live telemetry reports warn readiness without blocking paid admission",
			Enforcing:    "policy-backed live telemetry may affect covered verified-model settlement and admission gates",
			Quarantined:  "live telemetry/adjudication marked compute drift or a related adverse state",
			Blocked:      "covered paid admission is blocked for the affected compute-integrity scope",
			StaleExpired: "previous live telemetry is stale or expired and needs fresh evidence",
		},
		Disclosure: computeIntegrityDisclosureCopy,
	}
}

func makeVerifiedModelSettlementDisclosure(includeResponses, includeAnthropicMessages bool) verifiedModelSettlementDisclosure {
	included := []string{"POST /v1/chat/completions"}
	if includeResponses {
		included = append(included, "POST /v1/responses")
	}
	if includeAnthropicMessages {
		included = append(included, "POST /v1/messages")
	}
	enforceMode := settlementEnforceModeDisclosure
	if includeResponses || includeAnthropicMessages {
		enforceMode = "Enforce mode may settle only covered paid " + strings.Join(included, ", ") + " attempts whose settlement-capable receipt reaches verified finality; mixed pools are not described as fully verified."
	}
	return verifiedModelSettlementDisclosure{
		IncludedPaidEntrypoints: included,
		ExcludedPaidEntrypoints: []string{
			"legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger, unless those paths are separately disabled or migrated behind the gateway paid ledger",
		},
		ModelIdentity:       settlementModelIdentityDisclosure,
		ModelIdentityCaveat: settlementModelIdentityCaveatDisclosure,
		SettlementIntegrity: settlementIntegrityDisclosure{
			SchemaVersion:    "buyer_settlement_integrity_disclosure_v1",
			ReceiptBinding:   settlementIntegrityReceiptBindingDisclosure,
			ComputeIntegrity: settlementIntegrityComputeDisclosure,
			ClaimLimit:       settlementIntegrityClaimLimitDisclosure,
		},
		ObserveMode:        settlementObserveModeDisclosure,
		EnforceMode:        enforceMode,
		PendingReservation: settlementPendingReservationDisclosure,
		Outcomes: settlementOutcomeDisclosure{
			Pending:           settlementPendingOutcomeDisclosure,
			Verified:          settlementVerifiedOutcomeDisclosure,
			Quarantined:       settlementQuarantinedOutcomeDisclosure,
			ZeroSettled:       settlementZeroSettledOutcomeDisclosure,
			RelayBlindSettled: settlementRelayBlindSettledOutcomeDisclosure,
		},
		PartialCharge:      settlementPartialChargeDisclosure,
		StreamingFailover:  settlementStreamingFailoverDisclosure,
		BuyerReceiptStatus: settlementBuyerReceiptStatusDisclosure,
	}
}

func (s *Server) coordinatorRoutingMetadata(ctx context.Context) (coordinatorRoutingMetadata, bool) {
	// Per-request roundtrip cost is bad at scale (audit HIGH). 5s TTL is
	// safe for sticky-affinity hints because staleness only affects whether
	// sticky headers are attempted on the next request. Buyer-visible trust
	// disclosure uses coordinatorRoutingMetadataFresh instead.
	s.routingMeta.mu.Lock()
	if s.routingMeta.ok && s.now().Sub(s.routingMeta.fetchedAt) < routingMetaTTL {
		v, ok := s.routingMeta.value, s.routingMeta.ok
		s.routingMeta.mu.Unlock()
		return v, ok
	}
	s.routingMeta.mu.Unlock()

	return s.coordinatorRoutingMetadataFresh(ctx)
}

func (s *Server) coordinatorRoutingMetadataFresh(ctx context.Context) (coordinatorRoutingMetadata, bool) {
	var metadata coordinatorRoutingMetadata
	reqCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, strings.TrimRight(s.cfg.Coordinator.OperatorURL, "/")+"/internal/routing", nil)
	if err != nil {
		return metadata, false
	}
	// M3-2 / SECU-4 post-cutover: /internal/routing uses the
	// service-token-only upstream bearer.
	req.Header.Set("Authorization", "Bearer "+s.cfg.Coordinator.UpstreamCoordinatorBearer())
	resp, err := s.client.Do(req)
	if err != nil {
		return metadata, false
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return metadata, false
	}
	if err := json.NewDecoder(resp.Body).Decode(&metadata); err != nil {
		slog.Warn("coordinator routing metadata decode failed", "error", err.Error())
		return metadata, false
	}

	s.routingMeta.mu.Lock()
	s.routingMeta.value = metadata
	s.routingMeta.ok = true
	s.routingMeta.fetchedAt = s.now()
	s.routingMeta.mu.Unlock()
	return metadata, true
}

func (s *Server) makeTier1Disclosure(ctxs ...context.Context) tier1Disclosure {
	disclosure := tier1Disclosure{
		Version:                 "v0.8",
		PlaintextToProvider:     true,
		ModelIdentity:           "provider_reported",
		HardwareAttestation:     "none",
		Tier2Milestone:          "future",
		ModelVerificationLimit:  modelVerificationLimitDisclosure,
		VerifiedModelSettlement: makeVerifiedModelSettlementDisclosure(s.cfg.Features.ResponsesAPIEnabled, s.cfg.Features.AnthropicMessagesEnabled),
		ComputeIntegrity:        makeComputeIntegrityDisclosure(),
		StickyAffinity: &stickyAffinityDisclosure{
			Enabled: false, TTLSeconds: 0,
			Description: "Sticky affinity is disabled; related requests are not preferentially routed to the same provider.",
		},
		PrefixCache: &prefixCacheDisclosure{
			Enabled:     true,
			Description: prefixCacheDisclosureText,
		},
	}
	if s.cfg.RouterBackend.Enabled {
		disclosure.RoutedBackend = &routedBackendDisclosure{
			Enabled:             true,
			PlaintextToRouter:   true,
			HardwareAttestation: "none",
			Receipts:            "none",
			Description:         routedBackendDisclosureText,
		}
	}
	s.applyRelayBlindDisclosure(&disclosure)
	if s.cfg.Routing.StickyEnabled {
		ctx := context.Background()
		if len(ctxs) > 0 && ctxs[0] != nil {
			ctx = ctxs[0]
		}
		metadata, ok := s.coordinatorRoutingMetadata(ctx)
		if !ok || !metadata.Sticky.Enabled || metadata.Sticky.TTLSeconds != s.cfg.Routing.StickyTTLS {
			return disclosure
		}
		disclosure.StickyAffinity = &stickyAffinityDisclosure{
			Enabled: true, TTLSeconds: metadata.Sticky.TTLSeconds,
			Description: "Related requests with the same conversation tag are preferentially routed to one provider for up to this many seconds, so that provider can observe and correlate more of your traffic than under default routing.",
		}
	}
	return disclosure
}

func (s *Server) applyRelayBlindDisclosure(disclosure *tier1Disclosure) {
	if s.cfg.Features.RelayBlindRequests.Enabled {
		disclosure.RelayBlindRequestEncryption = relayBlindDisclosureUnavailable()
	}
}

func relayBlindDisclosureUnavailable() *relayBlindRequestEncryptionDisclosure {
	return &relayBlindRequestEncryptionDisclosure{
		// spec-041-v0.1 is the existing compatibility token for this object.
		// This copy fix does not rename it. SPEC-008 stays out of Description.
		Version: "spec-041-v0.1",
		Scope:   relayBlindScope,
		EndpointFamilies: map[string]relayBlindEndpointDisclosure{
			"chat_completions": {RequiredMode: "required_unavailable", PoolComposition: "none"},
			"responses":        {RequiredMode: "unsupported", PoolComposition: "none"},
			"messages":         {RequiredMode: "unsupported", PoolComposition: "none"},
		},
		Settlement: relayBlindSettlementDisclosure{
			VerifiedModelSettlement: "unavailable_for_relay_blind_request",
			UsageSettlement:         "standard_usage_settlement_and_clear_cap_enforcement_still_apply",
		},
		// SPEC-008 is the separate coordinator-to-provider encryption milestone.
		// Keep that document ID out of this serialized buyer description.
		Description: "Relay-blind request encryption is default-off and unavailable until fresh provider-signed key evidence exists. When available, it prevents the gateway and coordinator from reading request content; it does not hide prompts from the selected provider and is separate from coordinator-to-provider encryption.",
	}
}

func (s *Server) makeTier1DisclosureForModels(body map[string]any, ctxs ...context.Context) tier1Disclosure {
	disclosure, _ := s.tier1DisclosureForModels(body, ctxs...)
	return disclosure
}

func (s *Server) tier1DisclosureForModels(body map[string]any, ctxs ...context.Context) (tier1Disclosure, bool) {
	disclosure := s.makeTier1Disclosure(ctxs...)
	bodyActive, state, verified, uncatalogued := tier2ModelHashState(body)
	bodyMetadataActive := tier2BodyMetadataActive(body)
	phase := any(1)
	ctx := context.Background()
	if len(ctxs) > 0 && ctxs[0] != nil {
		ctx = ctxs[0]
	}
	s.applyRelayBlindModelsDisclosure(ctx, body, &disclosure)
	metadata, ok := s.coordinatorRoutingMetadataFresh(ctx)
	if !ok {
		if bodyActive {
			phase = 1
		} else {
			return disclosure, !bodyMetadataActive
		}
	} else if !metadata.Tier2.ModelHash.Active && !metadata.Tier2.EncryptedLeg.active() && !metadata.Tier2.Attestation.active() && !metadata.Tier2.BehavioralSafety.active() {
		return disclosure, !(bodyActive || bodyMetadataActive)
	} else {
		phase = tier2PhaseFromMetadata(metadata.Tier2.Phase)
		if !bodyActive {
			state = disclosureStateFromMetadata(metadata.Tier2.ModelHash.State)
		}
	}
	disclosure.Version = "v0.8+tier2-v0.2"
	disclosure.ModelHashVerified = state
	disclosure.ProviderLegEncryption = metadata.Tier2.EncryptedLeg.disclosureState()
	disclosure.HardwareAttestation = metadata.Tier2.Attestation.disclosureState()
	disclosure.UntrustedProviderSafety = metadata.Tier2.BehavioralSafety.disclosureState()
	disclosure.Tier2 = &tier2Disclosure{
		Phase: phase,
		ModelHash: modelHashDisclosure{
			State:                     state,
			VerifiedProviderCount:     verified,
			UncataloguedProviderCount: uncatalogued,
			Mixed:                     state == "partial",
		},
		EncryptedLeg:     metadata.Tier2.EncryptedLeg.toDisclosure(),
		Attestation:      metadata.Tier2.Attestation.toDisclosure(),
		BehavioralSafety: metadata.Tier2.BehavioralSafety.toDisclosure(),
	}
	return disclosure, true
}

func tier2BodyMetadataActive(body map[string]any) bool {
	tier2Raw, _ := body["tier2"].(map[string]any)
	if tier2Raw == nil {
		return false
	}
	modelHash, _ := tier2Raw["model_hash"].(map[string]any)
	active, _ := modelHash["active"].(bool)
	if active {
		return true
	}
	encryptedLeg, _ := tier2Raw["encrypted_leg"].(map[string]any)
	state, _ := encryptedLeg["state"].(string)
	if state != "" && state != "none" {
		return true
	}
	attestation, _ := tier2Raw["attestation"].(map[string]any)
	state, _ = attestation["state"].(string)
	if state != "" && state != "none" {
		return true
	}
	behavioralSafety, _ := tier2Raw["behavioral_safety"].(map[string]any)
	state, _ = behavioralSafety["state"].(string)
	return state != "" && state != "none"
}

func disclosureStateFromMetadata(state string) string {
	switch state {
	case "all", "partial", "none":
		return state
	case "required":
		return "none"
	default:
		return "none"
	}
}

func tier2PhaseFromMetadata(phase any) any {
	switch v := phase.(type) {
	case string:
		if v == "mixed" {
			return v
		}
	case float64:
		if v == 0 || v == 1 || v == 2 || v == 3 {
			return int(v)
		}
	case json.Number:
		i, err := v.Int64()
		if err == nil && i >= 0 && i <= 3 {
			return int(i)
		}
	}
	return 0
}

func tier2ModelHashState(body map[string]any) (active bool, state string, verified int, uncatalogued int) {
	state = "none"
	data, _ := body["data"].([]any)
	nonVerified := 0
	for _, item := range data {
		entry, _ := item.(map[string]any)
		if entry == nil {
			continue
		}
		hvRaw, hashFieldPresent := entry["hash_verified"]
		hv, ok := entry["hash_verification"].(map[string]any)
		if !ok {
			if hashFieldPresent {
				active = true
				if b, ok := hvRaw.(bool); ok && b {
					verified++
				} else {
					nonVerified++
				}
			}
			continue
		}
		active = true
		v := intFromModelField(hv["verified_provider_count"])
		u := intFromModelField(hv["uncatalogued_provider_count"])
		m := intFromModelField(hv["mismatch_provider_count"])
		invalid := intFromModelField(hv["invalid_provider_count"])
		verified += v
		uncatalogued += u
		nonVerified += u + m + invalid
		if b, ok := hvRaw.(bool); ok && !b && u+m+invalid == 0 {
			nonVerified++
		}
		if s, ok := hv["status"].(string); ok && s == "catalog_unavailable" {
			nonVerified++
		}
	}
	switch {
	case !active:
		return false, "", 0, 0
	case verified > 0 && nonVerified == 0:
		state = "all"
	case verified > 0:
		state = "partial"
	default:
		state = "none"
	}
	return active, state, verified, uncatalogued
}

func intFromModelField(v any) int {
	switch n := v.(type) {
	case float64:
		return int(n)
	case json.Number:
		i, _ := n.Int64()
		return int(i)
	default:
		return 0
	}
}

type routingMetaCache struct {
	mu        sync.Mutex
	value     coordinatorRoutingMetadata
	ok        bool
	fetchedAt time.Time
}
