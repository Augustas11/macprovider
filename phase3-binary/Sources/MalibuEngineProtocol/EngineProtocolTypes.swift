import Foundation
import MacProviderCore

public enum EngineProtocolConstants {
    public static let protocolVersion = 2
    public static let defaultEnginePort = 18080
    public static let controlStreamID: UInt64 = 0
    public static let defaultInitialStreamCredit = 64

    public static func defaultRuntimeDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home
            .appendingPathComponent("Library/Application Support/macprovider", isDirectory: true)
            .appendingPathComponent("engine", isDirectory: true)
    }

    public static func defaultSocketURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        defaultRuntimeDirectory(home: home).appendingPathComponent("engine.sock", isDirectory: false)
    }

    public static func defaultNonceURL(forSocket socketURL: URL) -> URL {
        socketURL.deletingLastPathComponent().appendingPathComponent("engine.nonce", isDirectory: false)
    }
}

/// Three-tier local/remote admission priority on `malibu-engine`:
/// - `paidMalibu`: Tier 0, authenticated over `engine.sock`; preempts Tier 2, never aborts admitted Tier 1.
/// - `paidExternal`: Tier 1, authenticated over loopback HTTP via `external-tenants.json`; non-preemptible once admitted.
/// - `localInteractive`: Tier 2, Malibu.app Chat / local tools; preemptible by Tier 0 and Tier 1.
public enum EngineAdmissionTier: String, Codable, Sendable, Equatable {
    case paidMalibu = "paid_malibu"
    case paidExternal = "paid_external"
    case localInteractive = "local_interactive"
}

public struct EngineTenantSpec: Codable, Sendable, Equatable {
    public let tenantID: String
    public let tokenSHA256: String
    public let maxSlots: Int
    public let rpmCap: Int?
    public let tpmCap: Int?
    public let enabled: Bool

    enum CodingKeys: String, CodingKey {
        case tenantID = "tenant_id"
        case tokenSHA256 = "token_sha256"
        case maxSlots = "max_slots"
        case rpmCap = "rpm_cap"
        case tpmCap = "tpm_cap"
        case enabled
    }

    public init(
        tenantID: String,
        tokenSHA256: String,
        maxSlots: Int = 1,
        rpmCap: Int? = nil,
        tpmCap: Int? = nil,
        enabled: Bool = true
    ) {
        self.tenantID = tenantID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tokenSHA256 = tokenSHA256.lowercased()
        self.maxSlots = max(1, maxSlots)
        self.rpmCap = rpmCap
        self.tpmCap = tpmCap
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawTenant = try c.decode(String.self, forKey: .tenantID)
        let rawTokenSHA = try c.decode(String.self, forKey: .tokenSHA256)
        let rawMaxSlots = try c.decodeIfPresent(Int.self, forKey: .maxSlots) ?? 1
        let rawRPM = try c.decodeIfPresent(Int.self, forKey: .rpmCap)
        let rawTPM = try c.decodeIfPresent(Int.self, forKey: .tpmCap)
        let rawEnabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.init(
            tenantID: rawTenant,
            tokenSHA256: rawTokenSHA,
            maxSlots: rawMaxSlots,
            rpmCap: rawRPM,
            tpmCap: rawTPM,
            enabled: rawEnabled
        )
    }
}

public struct EngineTenantUsageSnapshot: Codable, Sendable, Equatable {
    public let tenantID: String
    public var activeSlots: Int
    public var requestsTotal: Int
    public var requestsCompleted: Int
    public var requestsRejectedBusy: Int
    public var requestsRejectedRateLimit: Int
    public var requestsFailed: Int
    public var promptTokensTotal: Int64
    public var completionTokensTotal: Int64

    enum CodingKeys: String, CodingKey {
        case tenantID = "tenant_id"
        case activeSlots = "active_slots"
        case requestsTotal = "requests_total"
        case requestsCompleted = "requests_completed"
        case requestsRejectedBusy = "requests_rejected_busy"
        case requestsRejectedRateLimit = "requests_rejected_rate_limit"
        case requestsFailed = "requests_failed"
        case promptTokensTotal = "prompt_tokens_total"
        case completionTokensTotal = "completion_tokens_total"
    }

    public init(
        tenantID: String,
        activeSlots: Int = 0,
        requestsTotal: Int = 0,
        requestsCompleted: Int = 0,
        requestsRejectedBusy: Int = 0,
        requestsRejectedRateLimit: Int = 0,
        requestsFailed: Int = 0,
        promptTokensTotal: Int64 = 0,
        completionTokensTotal: Int64 = 0
    ) {
        self.tenantID = tenantID
        self.activeSlots = activeSlots
        self.requestsTotal = requestsTotal
        self.requestsCompleted = requestsCompleted
        self.requestsRejectedBusy = requestsRejectedBusy
        self.requestsRejectedRateLimit = requestsRejectedRateLimit
        self.requestsFailed = requestsFailed
        self.promptTokensTotal = promptTokensTotal
        self.completionTokensTotal = completionTokensTotal
    }
}

public struct EngineNativeMTPStatusSnapshot: Codable, Sendable, Equatable {
    public var supported: Bool
    public var enabled: Bool
    public var mode: String
    public var family: String
    public var proposalDepth: Int
    public var requestsSinceReset: UInt64
    public var proposedTokens: UInt64
    public var acceptedTokens: UInt64
    public var rejectedTokens: UInt64
    public var bonusTokens: UInt64
    public var committedTokens: UInt64
    public var targetForwards: UInt64
    public var mtpForwards: UInt64
    public var preoutputFallbacks: UInt64
    public var postoutputFailures: UInt64
    public var capacityRejections: UInt64
    public var acceptedByPosition: [UInt64]
    public var verificationOverheadMS: UInt64
    public var throughputDeltaPPM: Int
    public var resetGeneration: UInt64
    public var lastReason: String

    enum CodingKeys: String, CodingKey {
        case supported
        case enabled
        case mode
        case family
        case proposalDepth = "proposal_depth"
        case requestsSinceReset = "requests_since_reset"
        case proposedTokens = "proposed_tokens"
        case acceptedTokens = "accepted_tokens"
        case rejectedTokens = "rejected_tokens"
        case bonusTokens = "bonus_tokens"
        case committedTokens = "committed_tokens"
        case targetForwards = "target_forwards"
        case mtpForwards = "mtp_forwards"
        case preoutputFallbacks = "preoutput_fallbacks"
        case postoutputFailures = "postoutput_failures"
        case capacityRejections = "capacity_rejections"
        case acceptedByPosition = "accepted_by_position"
        case verificationOverheadMS = "verification_overhead_ms"
        case throughputDeltaPPM = "throughput_delta_ppm"
        case resetGeneration = "reset_generation"
        case lastReason = "last_reason"
    }

    public init(
        supported: Bool,
        enabled: Bool,
        mode: String,
        family: String,
        proposalDepth: Int,
        requestsSinceReset: UInt64,
        proposedTokens: UInt64,
        acceptedTokens: UInt64,
        rejectedTokens: UInt64,
        bonusTokens: UInt64,
        committedTokens: UInt64,
        targetForwards: UInt64,
        mtpForwards: UInt64,
        preoutputFallbacks: UInt64,
        postoutputFailures: UInt64,
        capacityRejections: UInt64,
        acceptedByPosition: [UInt64],
        verificationOverheadMS: UInt64,
        throughputDeltaPPM: Int,
        resetGeneration: UInt64,
        lastReason: String
    ) {
        self.supported = supported
        self.enabled = enabled
        self.mode = mode
        self.family = family
        self.proposalDepth = proposalDepth
        self.requestsSinceReset = requestsSinceReset
        self.proposedTokens = proposedTokens
        self.acceptedTokens = acceptedTokens
        self.rejectedTokens = rejectedTokens
        self.bonusTokens = bonusTokens
        self.committedTokens = committedTokens
        self.targetForwards = targetForwards
        self.mtpForwards = mtpForwards
        self.preoutputFallbacks = preoutputFallbacks
        self.postoutputFailures = postoutputFailures
        self.capacityRejections = capacityRejections
        self.acceptedByPosition = acceptedByPosition
        self.verificationOverheadMS = verificationOverheadMS
        self.throughputDeltaPPM = throughputDeltaPPM
        self.resetGeneration = resetGeneration
        self.lastReason = lastReason
    }
}

public struct EngineCBSelfCheckReportSnapshot: Codable, Sendable, Equatable {
    public var decision: String
    public var servedSlots: Int
    public var verifiedSlots: Int
    public var deferrals: Int
    public var modelSHA256: String?
    public var metallibSHA256: String?
    public var kernelIdentifier: String?
    public var hardwareClass: String?
    public var osBuild: String?
    public var runtimeBuild: String?
    public var decodeWindow: Int?

    enum CodingKeys: String, CodingKey {
        case decision
        case servedSlots = "served_slots"
        case verifiedSlots = "verified_k"
        case deferrals
        case modelSHA256 = "model_sha256"
        case metallibSHA256 = "metallib_sha256"
        case kernelIdentifier = "kernel_identifier"
        case hardwareClass = "hardware_class"
        case osBuild = "os_build"
        case runtimeBuild = "runtime_build"
        case decodeWindow = "decode_window"
    }

    public init(
        decision: String,
        servedSlots: Int,
        verifiedSlots: Int,
        deferrals: Int = 0,
        modelSHA256: String? = nil,
        metallibSHA256: String? = nil,
        kernelIdentifier: String? = nil,
        hardwareClass: String? = nil,
        osBuild: String? = nil,
        runtimeBuild: String? = nil,
        decodeWindow: Int? = nil
    ) {
        self.decision = decision
        self.servedSlots = servedSlots
        self.verifiedSlots = verifiedSlots
        self.deferrals = deferrals
        self.modelSHA256 = modelSHA256
        self.metallibSHA256 = metallibSHA256
        self.kernelIdentifier = kernelIdentifier
        self.hardwareClass = hardwareClass
        self.osBuild = osBuild
        self.runtimeBuild = runtimeBuild
        self.decodeWindow = decodeWindow
    }
}

public struct EngineRuntimeSnapshot: Codable, Sendable, Equatable {
    public var instanceID: String
    public var snapshotSequence: UInt64
    public var pid: Int
    public var binaryVersion: String
    public var startedAt: Date
    public var uptimeSeconds: Int
    /// `"warm"`, `"loading"`, `"draining"`, `"updating"`, or `"disconnected"`.
    public var state: String
    public var modelID: String?
    public var modelLoaded: Bool
    public var modelHash: String?
    public var modelHashAlgorithm: String?
    public var weightsManifestSHA256: String?
    public var weightsManifestAlgorithm: String?
    public var templateSupportsThinkingToggle: Bool
    public var templateSupportsPreserveThinking: Bool
    public var specDecodeGeneration: Int
    public var kvCacheWarm: Bool
    public var kvCacheEntries: Int
    public var kvRamBytes: Int
    public var externalRequestsInFlight: Int
    public var externalSlotsOccupied: Int
    public var enginePort: Int?
    public var decodePathDigest: String?
    public var engineCDHash: String?
    public var engineTeamID: String?
    public var engineSigningIdentifier: String?
    public var privacyEligible: Bool?
    public var fleetCachePurgeReady: Bool?
    public var maxContextTokens: Int?
    public var slotsTotal: Int?
    public var slotsFree: Int?
    public var throughputTPSEstimate: Double?
    public var continuousBatchingMode: String?
    public var continuousBatchingActive: Bool?
    public var cbPolicyLoadStatus: String?
    public var cbPolicyAuthorized: Bool?
    public var cbPolicyReleaseID: String?
    public var cbPolicyVersion: String?
    public var cbPolicySHA256: String?
    public var cbPolicySignerKeyID: String?
    public var cbPolicyExpiresAt: String?
    public var cbPolicyTupleSHA256: String?
    public var cbPolicyCachedTurnsAuthorized: Bool?
    public var cbPolicyEmergencyOffOverride: Bool?
    public var cbLocalProofResult: String?
    public var cbDecisionReason: String?
    public var cbPagedKVDecision: String?
    public var cbCacheClass: String?
    public var cbSchedulerWaitingCount: Int?
    public var cbSchedulerSharedForwardCalls: Int?
    public var cbSchedulerMaxObservedBatchDepth: Int?
    public var smallMRoute: String?
    public var smallMRouteReason: String?
    public var smallMRouteMixed: Bool?
    public var smallMRouteRequests: [String: Int]?
    public var smallMRouteAdmissions: [String: Int]?
    public var specDecodeDraftModelID: String?
    public var specDecodeNumDraftTokens: Int?
    public var hasTargetCompatibleDraft: Bool?
    public var nativeMTPSupported: Bool?
    public var nativeMTPMode: String?
    public var nativeMTPStatus: EngineNativeMTPStatusSnapshot?
    public var kvDiskActivated: Bool?
    public var kvDiskEnabled: Bool?
    public var kvDiskBytesUsed: Int64?
    public var kvDiskMaxBytes: Int64?
    public var modelProgressTokens: Int64?
    public var isSettlementReceiptEligible: Bool
    public var settlementRuntimeSource: String?
    public var verifiedArtifactSHA256: String?
    public var verifiedArtifactPath: String?
    public var cbSelfCheckAdmissionHoldActive: Bool?
    public var cbSelfCheckAdmissionHoldExpectedEndAt: Double?
    public var cbSelfCheckReport: EngineCBSelfCheckReportSnapshot?
    public var maxContextSourceRaw: String?

    enum CodingKeys: String, CodingKey {
        case instanceID = "instance_id"
        case snapshotSequence = "snapshot_seq"
        case pid
        case binaryVersion = "binary_version"
        case startedAt = "started_at"
        case uptimeSeconds = "uptime_s"
        case state
        case modelID = "model_id"
        case modelLoaded = "model_loaded"
        case modelHash = "model_hash"
        case modelHashAlgorithm = "model_hash_algorithm"
        case weightsManifestSHA256 = "weights_manifest_sha256"
        case weightsManifestAlgorithm = "weights_manifest_algorithm"
        case templateSupportsThinkingToggle = "template_supports_thinking_toggle"
        case templateSupportsPreserveThinking = "template_supports_preserve_thinking"
        case specDecodeGeneration = "spec_decode_generation"
        case kvCacheWarm = "kv_cache_warm"
        case kvCacheEntries = "kv_cache_entries"
        case kvRamBytes = "kv_ram_bytes"
        case externalRequestsInFlight = "external_requests_in_flight"
        case externalSlotsOccupied = "external_slots_occupied"
        case enginePort = "engine_port"
        case decodePathDigest = "decode_path_digest"
        case engineCDHash = "engine_cdhash"
        case engineTeamID = "engine_team_id"
        case engineSigningIdentifier = "engine_signing_identifier"
        case privacyEligible = "privacy_eligible"
        case fleetCachePurgeReady = "fleet_cache_purge_ready"
        case maxContextTokens = "max_context_tokens"
        case slotsTotal = "slots_total"
        case slotsFree = "slots_free"
        case throughputTPSEstimate = "throughput_tps_estimate"
        case continuousBatchingMode = "continuous_batching_mode"
        case continuousBatchingActive = "continuous_batching_active"
        case cbPolicyLoadStatus = "cb_policy_load_status"
        case cbPolicyAuthorized = "cb_policy_authorized"
        case cbPolicyReleaseID = "cb_policy_release_id"
        case cbPolicyVersion = "cb_policy_version"
        case cbPolicySHA256 = "cb_policy_sha256"
        case cbPolicySignerKeyID = "cb_policy_signer_key_id"
        case cbPolicyExpiresAt = "cb_policy_expires_at"
        case cbPolicyTupleSHA256 = "cb_policy_tuple_sha256"
        case cbPolicyCachedTurnsAuthorized = "cb_policy_cached_turns_authorized"
        case cbPolicyEmergencyOffOverride = "cb_policy_emergency_off_override"
        case cbLocalProofResult = "cb_local_proof_result"
        case cbDecisionReason = "cb_decision_reason"
        case cbPagedKVDecision = "cb_paged_kv_decision"
        case cbCacheClass = "cb_cache_class"
        case cbSchedulerWaitingCount = "cb_scheduler_waiting_count"
        case cbSchedulerSharedForwardCalls = "cb_scheduler_shared_forward_calls"
        case cbSchedulerMaxObservedBatchDepth = "cb_scheduler_max_observed_batch_depth"
        case smallMRoute = "small_m_route"
        case smallMRouteReason = "small_m_route_reason"
        case smallMRouteMixed = "small_m_route_mixed"
        case smallMRouteRequests = "small_m_route_requests"
        case smallMRouteAdmissions = "small_m_route_admissions"
        case specDecodeDraftModelID = "spec_decode_draft_model_id"
        case specDecodeNumDraftTokens = "spec_decode_num_draft_tokens"
        case hasTargetCompatibleDraft = "has_target_compatible_draft"
        case nativeMTPSupported = "native_mtp_supported"
        case nativeMTPMode = "native_mtp_mode"
        case nativeMTPStatus = "native_mtp_status"
        case kvDiskActivated = "kv_disk_activated"
        case kvDiskEnabled = "kv_disk_enabled"
        case kvDiskBytesUsed = "kv_disk_bytes_used"
        case kvDiskMaxBytes = "kv_disk_max_bytes"
        case modelProgressTokens = "model_progress_tokens"
        case isSettlementReceiptEligible = "is_settlement_receipt_eligible"
        case settlementRuntimeSource = "settlement_runtime_source"
        case verifiedArtifactSHA256 = "verified_artifact_sha256"
        case verifiedArtifactPath = "verified_artifact_path"
        case cbSelfCheckAdmissionHoldActive = "cb_self_check_admission_hold_active"
        case cbSelfCheckAdmissionHoldExpectedEndAt = "cb_self_check_admission_hold_expected_end_at"
        case cbSelfCheckReport = "cb_self_check_report"
        case maxContextSourceRaw = "max_context_source"
    }

    public init(
        instanceID: String,
        snapshotSequence: UInt64 = 0,
        pid: Int,
        binaryVersion: String,
        startedAt: Date,
        uptimeSeconds: Int,
        state: String,
        modelID: String?,
        modelLoaded: Bool,
        modelHash: String? = nil,
        modelHashAlgorithm: String? = nil,
        weightsManifestSHA256: String? = nil,
        weightsManifestAlgorithm: String? = nil,
        templateSupportsThinkingToggle: Bool = false,
        templateSupportsPreserveThinking: Bool = false,
        specDecodeGeneration: Int = 0,
        kvCacheWarm: Bool = false,
        kvCacheEntries: Int = 0,
        kvRamBytes: Int = 0,
        externalRequestsInFlight: Int = 0,
        externalSlotsOccupied: Int = 0,
        enginePort: Int? = nil,
        decodePathDigest: String? = nil,
        engineCDHash: String? = nil,
        engineTeamID: String? = nil,
        engineSigningIdentifier: String? = nil,
        privacyEligible: Bool? = nil,
        fleetCachePurgeReady: Bool? = nil,
        maxContextTokens: Int? = nil,
        slotsTotal: Int? = nil,
        slotsFree: Int? = nil,
        throughputTPSEstimate: Double? = nil,
        continuousBatchingMode: String? = nil,
        continuousBatchingActive: Bool? = nil,
        cbPolicyLoadStatus: String? = nil,
        cbPolicyAuthorized: Bool? = nil,
        cbPolicyReleaseID: String? = nil,
        cbPolicyVersion: String? = nil,
        cbPolicySHA256: String? = nil,
        cbPolicySignerKeyID: String? = nil,
        cbPolicyExpiresAt: String? = nil,
        cbPolicyTupleSHA256: String? = nil,
        cbPolicyCachedTurnsAuthorized: Bool? = nil,
        cbPolicyEmergencyOffOverride: Bool? = nil,
        cbLocalProofResult: String? = nil,
        cbDecisionReason: String? = nil,
        cbPagedKVDecision: String? = nil,
        cbCacheClass: String? = nil,
        cbSchedulerWaitingCount: Int? = nil,
        cbSchedulerSharedForwardCalls: Int? = nil,
        cbSchedulerMaxObservedBatchDepth: Int? = nil,
        smallMRoute: String? = nil,
        smallMRouteReason: String? = nil,
        smallMRouteMixed: Bool? = nil,
        smallMRouteRequests: [String: Int]? = nil,
        smallMRouteAdmissions: [String: Int]? = nil,
        specDecodeDraftModelID: String? = nil,
        specDecodeNumDraftTokens: Int? = nil,
        hasTargetCompatibleDraft: Bool? = nil,
        nativeMTPSupported: Bool? = nil,
        nativeMTPMode: String? = nil,
        nativeMTPStatus: EngineNativeMTPStatusSnapshot? = nil,
        kvDiskActivated: Bool? = nil,
        kvDiskEnabled: Bool? = nil,
        kvDiskBytesUsed: Int64? = nil,
        kvDiskMaxBytes: Int64? = nil,
        modelProgressTokens: Int64? = nil,
        isSettlementReceiptEligible: Bool = true,
        settlementRuntimeSource: String? = nil,
        verifiedArtifactSHA256: String? = nil,
        verifiedArtifactPath: String? = nil,
        cbSelfCheckAdmissionHoldActive: Bool? = nil,
        cbSelfCheckAdmissionHoldExpectedEndAt: Double? = nil,
        cbSelfCheckReport: EngineCBSelfCheckReportSnapshot? = nil,
        maxContextSourceRaw: String? = nil
    ) {
        self.instanceID = instanceID
        self.snapshotSequence = snapshotSequence
        self.pid = pid
        self.binaryVersion = binaryVersion
        self.startedAt = startedAt
        self.uptimeSeconds = uptimeSeconds
        self.state = state
        self.modelID = modelID
        self.modelLoaded = modelLoaded
        self.modelHash = modelHash
        self.modelHashAlgorithm = modelHashAlgorithm
        self.weightsManifestSHA256 = weightsManifestSHA256
        self.weightsManifestAlgorithm = weightsManifestAlgorithm
        self.templateSupportsThinkingToggle = templateSupportsThinkingToggle
        self.templateSupportsPreserveThinking = templateSupportsPreserveThinking
        self.specDecodeGeneration = specDecodeGeneration
        self.kvCacheWarm = kvCacheWarm
        self.kvCacheEntries = kvCacheEntries
        self.kvRamBytes = kvRamBytes
        self.externalRequestsInFlight = externalRequestsInFlight
        self.externalSlotsOccupied = externalSlotsOccupied
        self.enginePort = enginePort
        self.decodePathDigest = decodePathDigest
        self.engineCDHash = engineCDHash
        self.engineTeamID = engineTeamID
        self.engineSigningIdentifier = engineSigningIdentifier
        self.privacyEligible = privacyEligible
        self.fleetCachePurgeReady = fleetCachePurgeReady
        self.maxContextTokens = maxContextTokens
        self.slotsTotal = slotsTotal
        self.slotsFree = slotsFree
        self.throughputTPSEstimate = throughputTPSEstimate
        self.continuousBatchingMode = continuousBatchingMode
        self.continuousBatchingActive = continuousBatchingActive
        self.cbPolicyLoadStatus = cbPolicyLoadStatus
        self.cbPolicyAuthorized = cbPolicyAuthorized
        self.cbPolicyReleaseID = cbPolicyReleaseID
        self.cbPolicyVersion = cbPolicyVersion
        self.cbPolicySHA256 = cbPolicySHA256
        self.cbPolicySignerKeyID = cbPolicySignerKeyID
        self.cbPolicyExpiresAt = cbPolicyExpiresAt
        self.cbPolicyTupleSHA256 = cbPolicyTupleSHA256
        self.cbPolicyCachedTurnsAuthorized = cbPolicyCachedTurnsAuthorized
        self.cbPolicyEmergencyOffOverride = cbPolicyEmergencyOffOverride
        self.cbLocalProofResult = cbLocalProofResult
        self.cbDecisionReason = cbDecisionReason
        self.cbPagedKVDecision = cbPagedKVDecision
        self.cbCacheClass = cbCacheClass
        self.cbSchedulerWaitingCount = cbSchedulerWaitingCount
        self.cbSchedulerSharedForwardCalls = cbSchedulerSharedForwardCalls
        self.cbSchedulerMaxObservedBatchDepth = cbSchedulerMaxObservedBatchDepth
        self.smallMRoute = smallMRoute
        self.smallMRouteReason = smallMRouteReason
        self.smallMRouteMixed = smallMRouteMixed
        self.smallMRouteRequests = smallMRouteRequests
        self.smallMRouteAdmissions = smallMRouteAdmissions
        self.specDecodeDraftModelID = specDecodeDraftModelID
        self.specDecodeNumDraftTokens = specDecodeNumDraftTokens
        self.hasTargetCompatibleDraft = hasTargetCompatibleDraft
        self.nativeMTPSupported = nativeMTPSupported
        self.nativeMTPMode = nativeMTPMode
        self.nativeMTPStatus = nativeMTPStatus
        self.kvDiskActivated = kvDiskActivated
        self.kvDiskEnabled = kvDiskEnabled
        self.kvDiskBytesUsed = kvDiskBytesUsed
        self.kvDiskMaxBytes = kvDiskMaxBytes
        self.modelProgressTokens = modelProgressTokens
        self.isSettlementReceiptEligible = isSettlementReceiptEligible
        self.settlementRuntimeSource = settlementRuntimeSource
        self.verifiedArtifactSHA256 = verifiedArtifactSHA256
        self.verifiedArtifactPath = verifiedArtifactPath
        self.cbSelfCheckAdmissionHoldActive = cbSelfCheckAdmissionHoldActive
        self.cbSelfCheckAdmissionHoldExpectedEndAt = cbSelfCheckAdmissionHoldExpectedEndAt
        self.cbSelfCheckReport = cbSelfCheckReport
        self.maxContextSourceRaw = maxContextSourceRaw
    }

    public func statusJSONObject() -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var dict: [String: Any] = [
            "instance_id": instanceID,
            "snapshot_seq": snapshotSequence,
            "pid": pid,
            "binary_version": binaryVersion,
            "started_at": formatter.string(from: startedAt),
            "uptime_s": uptimeSeconds,
            "state": state,
            "model_loaded": modelLoaded,
            "kv_cache_warm": kvCacheWarm,
            "kv_cache_entries": kvCacheEntries,
            "kv_ram_bytes": kvRamBytes,
            "external_requests_in_flight": externalRequestsInFlight,
            "external_slots_occupied": externalSlotsOccupied,
        ]
        if let modelID { dict["model_id"] = modelID }
        if let modelHash { dict["model_hash"] = modelHash }
        if let enginePort { dict["engine_port"] = enginePort }
        if let decodePathDigest { dict["decode_path_digest"] = decodePathDigest }
        if let engineCDHash { dict["engine_cdhash"] = engineCDHash }
        if let privacyEligible { dict["privacy_eligible"] = privacyEligible }
        if let fleetCachePurgeReady { dict["fleet_cache_purge_ready"] = fleetCachePurgeReady }
        if let maxContextTokens { dict["max_context_tokens"] = maxContextTokens }
        if let slotsTotal { dict["slots_total"] = slotsTotal }
        if let slotsFree { dict["slots_free"] = slotsFree }
        if let verifiedArtifactSHA256 { dict["verified_artifact_sha256"] = verifiedArtifactSHA256 }
        if let verifiedArtifactPath { dict["verified_artifact_path"] = verifiedArtifactPath }
        return dict
    }
}

public struct EngineHelloRequest: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let cliVersion: String
    public let cliPID: Int
    public let authNonceHex: String?
    public let clientNonceHex: String
    public let requestedCapabilities: [String]
    public let forceTakeover: Bool

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case cliVersion = "cli_version"
        case cliPID = "cli_pid"
        case authNonceHex = "auth_nonce_hex"
        case clientNonceHex = "client_nonce_hex"
        case requestedCapabilities = "requested_capabilities"
        case forceTakeover = "force_takeover"
    }

    public init(
        protocolVersion: Int = EngineProtocolConstants.protocolVersion,
        cliVersion: String,
        cliPID: Int = Int(getpid()),
        authNonceHex: String? = nil,
        clientNonceHex: String = EnginePeerAuthenticator.generateRandomHex(byteCount: 32),
        requestedCapabilities: [String] = [],
        forceTakeover: Bool = false
    ) {
        self.protocolVersion = protocolVersion
        self.cliVersion = cliVersion
        self.cliPID = cliPID
        self.authNonceHex = authNonceHex
        self.clientNonceHex = clientNonceHex
        self.requestedCapabilities = requestedCapabilities
        self.forceTakeover = forceTakeover
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.protocolVersion = try c.decode(Int.self, forKey: .protocolVersion)
        self.cliVersion = try c.decode(String.self, forKey: .cliVersion)
        self.cliPID = try c.decode(Int.self, forKey: .cliPID)
        self.authNonceHex = try c.decodeIfPresent(String.self, forKey: .authNonceHex)
        self.clientNonceHex = try c.decodeIfPresent(String.self, forKey: .clientNonceHex) ?? ""
        self.requestedCapabilities = try c.decodeIfPresent([String].self, forKey: .requestedCapabilities) ?? []
        self.forceTakeover = try c.decodeIfPresent(Bool.self, forKey: .forceTakeover) ?? false
    }
}

public struct EngineHelloChallenge: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let serverChallengeHex: String
    public let enginePID: Int
    public let engineBinaryVersion: String
    public let engineDecodePathDigest: String?
    public let privacyEligible: Bool

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case serverChallengeHex = "server_challenge_hex"
        case enginePID = "engine_pid"
        case engineBinaryVersion = "engine_binary_version"
        case engineDecodePathDigest = "engine_decode_path_digest"
        case privacyEligible = "privacy_eligible"
    }

    public init(
        protocolVersion: Int = EngineProtocolConstants.protocolVersion,
        serverChallengeHex: String,
        enginePID: Int = Int(getpid()),
        engineBinaryVersion: String,
        engineDecodePathDigest: String? = nil,
        privacyEligible: Bool = false
    ) {
        self.protocolVersion = protocolVersion
        self.serverChallengeHex = serverChallengeHex
        self.enginePID = enginePID
        self.engineBinaryVersion = engineBinaryVersion
        self.engineDecodePathDigest = engineDecodePathDigest
        self.privacyEligible = privacyEligible
    }
}

public struct EngineHelloResponse: Codable, Sendable, Equatable {
    public let responseMACHex: String
    public let cliPID: Int

    enum CodingKeys: String, CodingKey {
        case responseMACHex = "response_mac_hex"
        case cliPID = "cli_pid"
    }

    public init(responseMACHex: String, cliPID: Int = Int(getpid())) {
        self.responseMACHex = responseMACHex
        self.cliPID = cliPID
    }
}

public struct EngineHelloAck: Codable, Sendable, Equatable {
    public let accepted: Bool
    public let rejectionReason: String?
    public let protocolVersion: Int
    public let controllerEpoch: UInt64
    public let privacyEligible: Bool
    public let snapshot: EngineRuntimeSnapshot?
    public let serverNonceHex: String?

    enum CodingKeys: String, CodingKey {
        case accepted
        case rejectionReason = "rejection_reason"
        case protocolVersion = "protocol_version"
        case controllerEpoch = "controller_epoch"
        case privacyEligible = "privacy_eligible"
        case snapshot
        case serverNonceHex = "server_nonce_hex"
    }

    public init(
        accepted: Bool,
        rejectionReason: String? = nil,
        protocolVersion: Int = EngineProtocolConstants.protocolVersion,
        controllerEpoch: UInt64 = 0,
        privacyEligible: Bool = false,
        snapshot: EngineRuntimeSnapshot? = nil,
        serverNonceHex: String? = nil
    ) {
        self.accepted = accepted
        self.rejectionReason = rejectionReason
        self.protocolVersion = protocolVersion
        self.controllerEpoch = controllerEpoch
        self.privacyEligible = privacyEligible
        self.snapshot = snapshot
        self.serverNonceHex = serverNonceHex
    }
}

public struct EngineDetachRequest: Codable, Sendable, Equatable {
    public let controllerEpoch: UInt64
    public let keepWarm: Bool

    enum CodingKeys: String, CodingKey {
        case controllerEpoch = "controller_epoch"
        case keepWarm = "keep_warm"
    }

    public init(controllerEpoch: UInt64, keepWarm: Bool = true) {
        self.controllerEpoch = controllerEpoch
        self.keepWarm = keepWarm
    }
}

public struct EngineControlRequest: Codable, Sendable, Equatable {
    public let requestID: String
    public let controllerEpoch: UInt64
    public let action: String
    public let argumentsJSON: Data?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case controllerEpoch = "controller_epoch"
        case action
        case argumentsJSON = "arguments_json"
    }

    public init(requestID: String = UUID().uuidString.lowercased(), controllerEpoch: UInt64, action: String, argumentsJSON: Data? = nil) {
        self.requestID = requestID
        self.controllerEpoch = controllerEpoch
        self.action = action
        self.argumentsJSON = argumentsJSON
    }
}

public struct EngineControlResponse: Codable, Sendable, Equatable {
    public let requestID: String
    public let ok: Bool
    public let errorCode: String?
    public let errorMessage: String?
    public let payloadJSON: Data?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case ok
        case errorCode = "error_code"
        case errorMessage = "error_message"
        case payloadJSON = "payload_json"
    }

    public init(requestID: String, ok: Bool, errorCode: String? = nil, errorMessage: String? = nil, payloadJSON: Data? = nil) {
        self.requestID = requestID
        self.ok = ok
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.payloadJSON = payloadJSON
    }
}

public struct EngineControlCancel: Codable, Sendable, Equatable {
    public let requestID: String
    public let controllerEpoch: UInt64
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case controllerEpoch = "controller_epoch"
        case reason
    }

    public init(requestID: String, controllerEpoch: UInt64, reason: String? = nil) {
        self.requestID = requestID
        self.controllerEpoch = controllerEpoch
        self.reason = reason
    }
}

public struct EngineEventPush: Codable, Sendable, Equatable {
    public let kind: String
    public let snapshot: EngineRuntimeSnapshot?
    public let detailJSON: Data?

    enum CodingKeys: String, CodingKey {
        case kind
        case snapshot
        case detailJSON = "detail_json"
    }

    public init(kind: String, snapshot: EngineRuntimeSnapshot? = nil, detailJSON: Data? = nil) {
        self.kind = kind
        self.snapshot = snapshot
        self.detailJSON = detailJSON
    }
}

/// Codable representation of a `ChatCompletionRequest` + routing/admission metadata.
public struct EngineWireChatMessage: Codable, Sendable, Equatable {
    public let role: String
    public let content: String?
    public let reasoningContent: String?
    public let toolCallID: String?
    public let toolCalls: [EngineWireToolCall]?

    public init(
        role: String,
        content: String?,
        reasoningContent: String? = nil,
        toolCallID: String? = nil,
        toolCalls: [EngineWireToolCall]? = nil
    ) {
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCallID = toolCallID
        self.toolCalls = toolCalls
    }
}

public struct EngineWireToolCall: Codable, Sendable, Equatable {
    public let id: String
    public let functionName: String
    public let arguments: String

    public init(id: String, functionName: String, arguments: String) {
        self.id = id
        self.functionName = functionName
        self.arguments = arguments
    }
}

public struct EngineInferRequest: Codable, Sendable, Equatable {
    public let controllerEpoch: UInt64
    public let tier: EngineAdmissionTier
    public let tenantID: String?
    public let isLocal: Bool
    public let stream: Bool
    public let requestID: String?
    public let model: String
    public let rawRequestJSON: Data
    public let conversationKey: String?
    public let conversationCacheOnly: Bool
    public let ingestProvenance: String
    public let isRelayBlind: Bool
    public let isPrivacyClass: Bool
    public let expectedModelHash: String?

    enum CodingKeys: String, CodingKey {
        case controllerEpoch = "controller_epoch"
        case tier
        case tenantID = "tenant_id"
        case isLocal = "is_local"
        case stream
        case requestID = "request_id"
        case model
        case rawRequestJSON = "raw_request_json"
        case conversationKey = "conversation_key"
        case conversationCacheOnly = "conversation_cache_only"
        case ingestProvenance = "ingest_provenance"
        case isRelayBlind = "is_relay_blind"
        case isPrivacyClass = "is_privacy_class"
        case expectedModelHash = "expected_model_hash"
    }

    public init(
        controllerEpoch: UInt64,
        tier: EngineAdmissionTier,
        tenantID: String? = nil,
        isLocal: Bool,
        stream: Bool,
        requestID: String?,
        model: String,
        rawRequestJSON: Data,
        conversationKey: String? = nil,
        conversationCacheOnly: Bool = false,
        ingestProvenance: String = KVIngestProvenance.unknown.rawValue,
        isRelayBlind: Bool = false,
        isPrivacyClass: Bool = false,
        expectedModelHash: String? = nil
    ) {
        self.controllerEpoch = controllerEpoch
        self.tier = tier
        self.tenantID = tenantID
        self.isLocal = isLocal
        self.stream = stream
        self.requestID = requestID
        self.model = model
        self.rawRequestJSON = rawRequestJSON
        self.conversationKey = conversationKey
        self.conversationCacheOnly = conversationCacheOnly
        self.ingestProvenance = ingestProvenance
        self.isRelayBlind = isRelayBlind
        self.isPrivacyClass = isPrivacyClass
        self.expectedModelHash = expectedModelHash
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.controllerEpoch = try c.decode(UInt64.self, forKey: .controllerEpoch)
        self.tier = try c.decode(EngineAdmissionTier.self, forKey: .tier)
        self.tenantID = try c.decodeIfPresent(String.self, forKey: .tenantID)
        self.isLocal = try c.decode(Bool.self, forKey: .isLocal)
        self.stream = try c.decode(Bool.self, forKey: .stream)
        self.requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
        self.model = try c.decode(String.self, forKey: .model)
        self.rawRequestJSON = try c.decode(Data.self, forKey: .rawRequestJSON)
        self.conversationKey = try c.decodeIfPresent(String.self, forKey: .conversationKey)
        self.conversationCacheOnly = try c.decodeIfPresent(Bool.self, forKey: .conversationCacheOnly) ?? false
        self.ingestProvenance = try c.decode(String.self, forKey: .ingestProvenance)
        self.isRelayBlind = try c.decodeIfPresent(Bool.self, forKey: .isRelayBlind) ?? false
        self.isPrivacyClass = try c.decodeIfPresent(Bool.self, forKey: .isPrivacyClass) ?? false
        self.expectedModelHash = try c.decodeIfPresent(String.self, forKey: .expectedModelHash)
    }
}

public struct EngineInferAdmitted: Codable, Sendable, Equatable {
    public let modelID: String?
    public let modelHash: String?
    public let modelHashAlgorithm: String?
    public let weightsManifestSHA256: String?
    public let weightsManifestAlgorithm: String?

    enum CodingKeys: String, CodingKey {
        case modelID = "model_id"
        case modelHash = "model_hash"
        case modelHashAlgorithm = "model_hash_algorithm"
        case weightsManifestSHA256 = "weights_manifest_sha256"
        case weightsManifestAlgorithm = "weights_manifest_algorithm"
    }

    public init(
        modelID: String?,
        modelHash: String?,
        modelHashAlgorithm: String?,
        weightsManifestSHA256: String?,
        weightsManifestAlgorithm: String?
    ) {
        self.modelID = modelID
        self.modelHash = modelHash
        self.modelHashAlgorithm = modelHashAlgorithm
        self.weightsManifestSHA256 = weightsManifestSHA256
        self.weightsManifestAlgorithm = weightsManifestAlgorithm
    }
}

public struct EngineInferChunk: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case content
        case reasoning
        case toolCallDelta = "tool_call_delta"
        case progress
    }

    public let seq: UInt64
    public let kind: Kind
    public let text: String?
    public let toolCallIndex: Int?
    public let toolCallID: String?
    public let toolCallName: String?
    public let toolCallArgumentsDelta: String?

    enum CodingKeys: String, CodingKey {
        case seq
        case kind
        case text
        case toolCallIndex = "tool_call_index"
        case toolCallID = "tool_call_id"
        case toolCallName = "tool_call_name"
        case toolCallArgumentsDelta = "tool_call_arguments_delta"
    }

    public init(
        seq: UInt64,
        kind: Kind,
        text: String? = nil,
        toolCallIndex: Int? = nil,
        toolCallID: String? = nil,
        toolCallName: String? = nil,
        toolCallArgumentsDelta: String? = nil
    ) {
        self.seq = seq
        self.kind = kind
        self.text = text
        self.toolCallIndex = toolCallIndex
        self.toolCallID = toolCallID
        self.toolCallName = toolCallName
        self.toolCallArgumentsDelta = toolCallArgumentsDelta
    }
}

public struct EngineInferComplete: Codable, Sendable, Equatable {
    public let content: String
    public let finishReason: String
    public let stopSequence: String?
    public let promptTokens: Int
    public let cachedPromptTokens: Int
    public let kvCacheBytesReused: Int
    public let completionTokens: Int
    public let generatedCompletionTokens: Int
    public let ttftMilliseconds: Int64?
    public let generationMilliseconds: Int64?
    public let toolCalls: [EngineWireToolCall]?
    public let modelHashObserved: String?
    public let settlementDisposition: String
    public let specDecodeDraftedTokens: Int
    public let specDecodeAcceptedTokens: Int
    public let specDecodeGeneration: Int?
    public let nativeMTPProposedTokens: Int
    public let nativeMTPAcceptedTokens: Int
    public let reasoningContent: String?
    public let reasoningTokens: Int
    public let snapshot: EngineRuntimeSnapshot?

    enum CodingKeys: String, CodingKey {
        case content
        case finishReason = "finish_reason"
        case stopSequence = "stop_sequence"
        case promptTokens = "prompt_tokens"
        case cachedPromptTokens = "cached_prompt_tokens"
        case kvCacheBytesReused = "kv_cache_bytes_reused"
        case completionTokens = "completion_tokens"
        case generatedCompletionTokens = "generated_completion_tokens"
        case ttftMilliseconds = "ttft_ms"
        case generationMilliseconds = "generation_ms"
        case toolCalls = "tool_calls"
        case modelHashObserved = "model_hash_observed"
        case settlementDisposition = "settlement_disposition"
        case specDecodeDraftedTokens = "spec_decode_drafted_tokens"
        case specDecodeAcceptedTokens = "spec_decode_accepted_tokens"
        case specDecodeGeneration = "spec_decode_generation"
        case nativeMTPProposedTokens = "native_mtp_proposed_tokens"
        case nativeMTPAcceptedTokens = "native_mtp_accepted_tokens"
        case reasoningContent = "reasoning_content"
        case reasoningTokens = "reasoning_tokens"
        case snapshot
    }

    public init(
        content: String,
        finishReason: String,
        stopSequence: String? = nil,
        promptTokens: Int,
        cachedPromptTokens: Int = 0,
        kvCacheBytesReused: Int = 0,
        completionTokens: Int,
        generatedCompletionTokens: Int? = nil,
        ttftMilliseconds: Int64? = nil,
        generationMilliseconds: Int64? = nil,
        toolCalls: [EngineWireToolCall]? = nil,
        modelHashObserved: String? = nil,
        settlementDisposition: String,
        specDecodeDraftedTokens: Int = 0,
        specDecodeAcceptedTokens: Int = 0,
        specDecodeGeneration: Int? = nil,
        nativeMTPProposedTokens: Int = 0,
        nativeMTPAcceptedTokens: Int = 0,
        reasoningContent: String? = nil,
        reasoningTokens: Int = 0,
        snapshot: EngineRuntimeSnapshot? = nil
    ) {
        self.content = content
        self.finishReason = finishReason
        self.stopSequence = stopSequence
        self.promptTokens = promptTokens
        self.cachedPromptTokens = cachedPromptTokens
        self.kvCacheBytesReused = kvCacheBytesReused
        self.completionTokens = completionTokens
        self.generatedCompletionTokens = generatedCompletionTokens ?? completionTokens
        self.ttftMilliseconds = ttftMilliseconds
        self.generationMilliseconds = generationMilliseconds
        self.toolCalls = toolCalls
        self.modelHashObserved = modelHashObserved
        self.settlementDisposition = settlementDisposition
        self.specDecodeDraftedTokens = specDecodeDraftedTokens
        self.specDecodeAcceptedTokens = specDecodeAcceptedTokens
        self.specDecodeGeneration = specDecodeGeneration
        self.nativeMTPProposedTokens = nativeMTPProposedTokens
        self.nativeMTPAcceptedTokens = nativeMTPAcceptedTokens
        self.reasoningContent = reasoningContent
        self.reasoningTokens = reasoningTokens
        self.snapshot = snapshot
    }
}

public struct EngineInferError: Codable, Sendable, Equatable, Error {
    public let status: Int
    public let message: String
    public let type: String
    public let code: String
    public let retryable: Bool?
    public let retryableOverride: Bool?
    public let inferenceRan: Bool?
    public let settlementRan: Bool?
    public let cancelled: Bool

    enum CodingKeys: String, CodingKey {
        case status
        case message
        case type
        case code
        case retryable
        case retryableOverride = "retryable_override"
        case inferenceRan = "inference_ran"
        case settlementRan = "settlement_ran"
        case cancelled
    }

    public init(
        status: Int,
        message: String,
        type: String = "server_error",
        code: String = "engine_error",
        retryable: Bool? = nil,
        retryableOverride: Bool? = nil,
        inferenceRan: Bool? = nil,
        settlementRan: Bool? = nil,
        cancelled: Bool = false
    ) {
        self.status = status
        self.message = message
        self.type = type
        self.code = code
        self.retryable = retryable
        self.retryableOverride = retryableOverride
        self.inferenceRan = inferenceRan
        self.settlementRan = settlementRan
        self.cancelled = cancelled
    }
}

public struct EngineInferCredit: Codable, Sendable, Equatable {
    public let deltaChunks: Int

    enum CodingKeys: String, CodingKey {
        case deltaChunks = "delta_chunks"
    }

    public init(deltaChunks: Int) {
        self.deltaChunks = deltaChunks
    }
}

public struct EngineInferCancel: Codable, Sendable, Equatable {
    public let reason: String?

    public init(reason: String? = nil) {
        self.reason = reason
    }
}

public enum EngineJSONCodec {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}
