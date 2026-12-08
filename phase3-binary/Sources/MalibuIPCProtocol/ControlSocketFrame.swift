import Foundation

// Shared IPC wire types and framing for Malibu's local `ctl.sock` control
// channel (#2735). Compiled into both `macprovider-cli` (via the
// `MalibuIPCProtocol` SwiftPM library target) and `Malibu.app` (via
// `phase3-binary/app/project.yml`), so both sides share one source of truth
// and cannot drift on wire framing or shared control payloads.

/// Canonical `"type"` discriminators for newline-delimited JSON frames on `ctl.sock`.
public enum ControlSocketFrameType {
    public static let statusRequest = "status_request"
    public static let statusResponse = "status_response"
    public static let switchRequest = "switch_request"
    public static let switchAck = "switch_ack"
    public static let switchProgress = "switch_progress"
    public static let metricsRequest = "metrics_request"
    public static let metricsResponse = "metrics_response"
    public static let rewardAuditRequest = "reward_audit_request"
    public static let rewardAuditResponse = "reward_audit_response"
    public static let rewardAuditError = "reward_audit_error"
    public static let pauseRequest = "pause_request"
    public static let pauseAck = "pause_ack"
    public static let resumeRequest = "resume_request"
    public static let resumeAck = "resume_ack"
    public static let shutdownRequest = "shutdown_request"
    public static let shutdownAck = "shutdown_ack"
    public static let referralStatusRequest = "referral_status_request"
    public static let referralStatusResponse = "referral_status_response"
    public static let referralChallengeRequest = "referral_challenge_request"
    public static let referralChallengeResponse = "referral_challenge_response"
    public static let referralChallengeReopenRequest = "referral_challenge_reopen_request"
    public static let referralChallengeReopenAck = "referral_challenge_reopen_ack"
    public static let referralVerifyRequest = "referral_verify_request"
    public static let referralChallengeCancelRequest = "referral_challenge_cancel_request"
    public static let referralChallengeCancelAck = "referral_challenge_cancel_ack"
    public static let referralError = "referral_error"
    public static let warmSetRequest = "warm_set_request"
    public static let warmSetResponse = "warm_set_response"
    public static let configUpdateRequest = "config_update_request"
    public static let configUpdateResponse = "config_update_response"
    public static let serviceStatusRequest = "service_status_request"
    public static let serviceStatusResponse = "service_status_response"
}

/// Shared newline-delimited JSON framing rules for `ctl.sock`.
public enum ControlSocketLineFraming {
    /// Cap accumulated pre-newline bytes at 1 MiB so a malformed peer cannot OOM either process.
    public static let maxFrameBytes = 1 << 20
    public static let newlineByte: UInt8 = 0x0A

    public enum FramingError: Error, Equatable, Sendable {
        case frameTooLarge(Int)
        case embeddedNewline
    }

    public static func framePayload(_ jsonBytes: Data) throws -> Data {
        guard jsonBytes.count < maxFrameBytes else {
            throw FramingError.frameTooLarge(jsonBytes.count)
        }
        guard !jsonBytes.contains(newlineByte) else {
            throw FramingError.embeddedNewline
        }
        var framed = jsonBytes
        framed.append(newlineByte)
        return framed
    }

    /// Extracts all complete non-empty newline-delimited lines from `buffer`,
    /// mutating `buffer` to retain only any trailing partial line.
    public static func extractLines(from buffer: inout Data) throws -> [Data] {
        guard buffer.count <= maxFrameBytes else {
            throw FramingError.frameTooLarge(buffer.count)
        }
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: newlineByte) {
            let line = buffer.subdata(in: 0..<nl)
            buffer.removeSubrange(0...nl)
            if !line.isEmpty {
                lines.append(line)
            }
        }
        return lines
    }
}

public enum ReferralWireDate {
    public static func parse(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}

public enum SwitchAckReason: String, Sendable, Equatable {
    case loadingInProgress = "loading_in_progress"
    case cooldown
    case notInSupportedModels = "not_in_supported_models"
    case other
}

public enum SwitchProgressState: String, Sendable, Equatable {
    case loading
    case draining
    case loaded
    case failed
}

public enum ReceiptKeyRotationResultStatus: String, Sendable, Equatable {
    case accepted
    case rejected
    case committedUnconfirmed = "committed_unconfirmed"
}

public enum RewardAuditControlErrorCode: String, Sendable, Equatable {
    case authenticationRequired = "authentication_required"
    case rateLimited = "rate_limited"
    case temporarilyUnavailable = "temporarily_unavailable"
    case invalidResponse = "invalid_response"
}

public enum ReferralControlOperation: String, Codable, Equatable, Sendable {
    case status
    case challenge
    case verify
    case cancel
}

public enum ReferralControlErrorCode: String, Codable, Equatable, Sendable {
    case authenticationRequired = "authentication_required"
    case featureUnavailable = "feature_unavailable"
    case rateLimited = "rate_limited"
    case temporarilyUnavailable = "temporarily_unavailable"
    case invalidResponse = "invalid_response"
    case invalidPostURL = "invalid_post_url"
    case firstServingRequired = "first_serving_required"
    case challengeUnavailable = "challenge_unavailable"
    case challengeInvalid = "challenge_invalid"
    case postNotVerified = "post_not_verified"
    case referralLocked = "referral_locked"
}

/// One warm-set member in a `warm_set_response`: the `warm_models` wire
/// entry fields plus the requests holding it (`leases`).
public struct WarmSetControlEntry: Codable, Equatable, Sendable {
    public var modelID: String
    public var state: String
    public var primary: Bool
    public var pinned: Bool
    public var leases: Int
    public var slotsTotal: Int
    /// Absent unless `warm`.
    public var slotsFree: Int?
    public var maxContextTokens: Int?
    public var throughputTPSEstimate: Double?
    public var modelParamsB: Double?
    public var modelHash: String?
    public var modelHashAlgorithm: String?
    public var weightsManifestSHA256: String?

    public init(
        modelID: String,
        state: String,
        primary: Bool,
        pinned: Bool,
        leases: Int,
        slotsTotal: Int,
        slotsFree: Int? = nil,
        maxContextTokens: Int? = nil,
        throughputTPSEstimate: Double? = nil,
        modelParamsB: Double? = nil,
        modelHash: String? = nil,
        modelHashAlgorithm: String? = nil,
        weightsManifestSHA256: String? = nil
    ) {
        self.modelID = modelID
        self.state = state
        self.primary = primary
        self.pinned = pinned
        self.leases = leases
        self.slotsTotal = slotsTotal
        self.slotsFree = slotsFree
        self.maxContextTokens = maxContextTokens
        self.throughputTPSEstimate = throughputTPSEstimate
        self.modelParamsB = modelParamsB
        self.modelHash = modelHash
        self.modelHashAlgorithm = modelHashAlgorithm
        self.weightsManifestSHA256 = weightsManifestSHA256
    }

    enum CodingKeys: String, CodingKey {
        case modelID = "model_id"
        case state
        case primary
        case pinned
        case leases
        case slotsTotal = "slots_total"
        case slotsFree = "slots_free"
        case maxContextTokens = "max_context_tokens"
        case throughputTPSEstimate = "throughput_tps_estimate"
        case modelParamsB = "model_params_b"
        case modelHash = "model_hash"
        case modelHashAlgorithm = "model_hash_algorithm"
        case weightsManifestSHA256 = "weights_manifest_sha256"
    }
}

/// The running process's own load decision for a `warm_set check`
/// (`SharedModelMemoryRules.LoadDecision`).
public struct WarmSetCheckReport: Codable, Equatable, Sendable {
    public var decision: String
    public var limitBytes: Int?
    public var requiredBytes: Int
    public var loadedResidentBytes: Int
    public var estimatedResidentBytes: Int
    public var evict: [String]

    public init(
        decision: String,
        limitBytes: Int?,
        requiredBytes: Int,
        loadedResidentBytes: Int,
        estimatedResidentBytes: Int,
        evict: [String]
    ) {
        self.decision = decision
        self.limitBytes = limitBytes
        self.requiredBytes = requiredBytes
        self.loadedResidentBytes = loadedResidentBytes
        self.estimatedResidentBytes = estimatedResidentBytes
        self.evict = evict
    }

    enum CodingKeys: String, CodingKey {
        case decision
        case limitBytes = "limit_bytes"
        case requiredBytes = "required_bytes"
        case loadedResidentBytes = "loaded_resident_bytes"
        case estimatedResidentBytes = "estimated_resident_bytes"
        case evict
    }
}

/// The reply to every `warm_set_request`.
public struct WarmSetControlReply: Codable, Equatable, Sendable {
    public var action: String
    public var status: String
    public var modelID: String?
    public var detail: String?
    public var entries: [WarmSetControlEntry]
    public var check: WarmSetCheckReport? = nil

    public init(
        action: String,
        status: String,
        modelID: String? = nil,
        detail: String? = nil,
        entries: [WarmSetControlEntry] = [],
        check: WarmSetCheckReport? = nil
    ) {
        self.action = action
        self.status = status
        self.modelID = modelID
        self.detail = detail
        self.entries = entries
        self.check = check
    }

    enum CodingKeys: String, CodingKey {
        case action
        case status
        case modelID = "model_id"
        case detail
        case entries
        case check
    }
}

/// Runtime configuration mutation routed through authenticated `ctl.sock`
/// when the daemon is running (#2735), avoiding direct `config.yaml` races.
public enum ControlConfigUpdateAction: String, Codable, Equatable, Sendable {
    case enableLocalAPIKey = "enable_local_api_key"
    case setWarmModels = "set_warm_models"
    case clearLocalOnly = "clear_local_only"
    case setLinkState = "set_link_state"
}

public struct ControlConfigUpdateRequest: Codable, Equatable, Sendable {
    public var action: ControlConfigUpdateAction
    public var warmModels: [String]?
    public var linkState: String?

    public init(
        action: ControlConfigUpdateAction,
        warmModels: [String]? = nil,
        linkState: String? = nil
    ) {
        self.action = action
        self.warmModels = warmModels
        self.linkState = linkState
    }

    enum CodingKeys: String, CodingKey {
        case action
        case warmModels = "warm_models"
        case linkState = "link_state"
    }
}

public struct ControlConfigUpdateReply: Codable, Equatable, Sendable {
    public var action: ControlConfigUpdateAction
    public var status: String
    public var localAPIKeyPath: String?
    public var warmModels: [String]?
    public var detail: String?

    public init(
        action: ControlConfigUpdateAction,
        status: String,
        localAPIKeyPath: String? = nil,
        warmModels: [String]? = nil,
        detail: String? = nil
    ) {
        self.action = action
        self.status = status
        self.localAPIKeyPath = localAPIKeyPath
        self.warmModels = warmModels
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case action
        case status
        case localAPIKeyPath = "local_api_key_path"
        case warmModels = "warm_models"
        case detail
    }
}

/// Live daemon and engine process metadata returned over `ctl.sock` so
/// `Malibu.app` can query live process/program status without shelling out to
/// `/bin/launchctl` while the daemon is running (#2735).
public struct ControlServiceStatusReply: Codable, Equatable, Sendable {
    public var providerPID: Int
    public var enginePID: Int?
    public var programPath: String?
    public var configPath: String?
    public var httpPort: Int?
    public var localOnly: Bool
    public var currentModelID: String
    public var runtimeState: String

    public init(
        providerPID: Int,
        enginePID: Int? = nil,
        programPath: String? = nil,
        configPath: String? = nil,
        httpPort: Int? = nil,
        localOnly: Bool = false,
        currentModelID: String = "",
        runtimeState: String = ""
    ) {
        self.providerPID = providerPID
        self.enginePID = enginePID
        self.programPath = programPath
        self.configPath = configPath
        self.httpPort = httpPort
        self.localOnly = localOnly
        self.currentModelID = currentModelID
        self.runtimeState = runtimeState
    }

    enum CodingKeys: String, CodingKey {
        case providerPID = "provider_pid"
        case enginePID = "engine_pid"
        case programPath = "program_path"
        case configPath = "config_path"
        case httpPort = "http_port"
        case localOnly = "local_only"
        case currentModelID = "current_model_id"
        case runtimeState = "runtime_state"
    }
}
