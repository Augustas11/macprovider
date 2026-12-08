import AppKit
import Combine
import Darwin
import Foundation
import IOKit.ps
import Security

// MARK: - Capability contract

/// The checked-in JSON resource is the source of truth for feature floors and
/// schema requirements. A model operation is enabled only when that manifest
/// agrees with a fresh, launchd-owned provider observation.
struct MalibuModelCapabilityManifest: Decodable, Sendable {
    struct Tier: Decodable, Sendable {
        let firstSupportingBinaryVersion: String
        let localStatusCapabilities: Set<String>
        let commandSchemas: Set<String>
        let controlFrameSchemas: Set<String>

        enum CodingKeys: String, CodingKey {
            case firstSupportingBinaryVersion = "first_supporting_binary_version"
            case localStatusCapabilities = "local_status_capabilities"
            case commandSchemas = "command_schemas"
            case controlFrameSchemas = "control_frame_schemas"
        }
    }

    static let schemaVersion = "malibu_model_capabilities.v1"
    static let catalogJSON = "model_catalog_json_v1"
    static let catalogEconomics = "model_catalog_economics_v1"
    /// SPEC-044-R015: `models catalog-economics --model-facts`.
    static let catalogModelFacts = "model_catalog_model_facts_v1"
    static let readySwitch = "model_ready_switch_v1"
    static let recommendationCheck = "model_recommendation_check_v1"
    static let recommendationAdoption = "model_recommendation_apply_switch_v1"

    let tiers: [String: Tier]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case tiers
    }

    static let checkedIn: MalibuModelCapabilityManifest = {
        let candidates = [
            Bundle.main.url(forResource: "MalibuModelCapabilities", withExtension: "json"),
            Bundle(for: MalibuModelCLI.self).url(forResource: "MalibuModelCapabilities", withExtension: "json"),
        ].compactMap { $0 }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let manifest = try? JSONDecoder().decode(Self.self, from: data),
               manifest.schemaVersion == Self.schemaVersion {
                return manifest
            }
        }
        return MalibuModelCapabilityManifest(schemaVersion: Self.schemaVersion, tiers: [:])
    }()

    private let schemaVersion: String

    init(schemaVersion: String, tiers: [String: Tier]) {
        self.schemaVersion = schemaVersion
        self.tiers = tiers
    }

    func supports(_ capability: String, peer: MalibuModelPeerEvidence) -> Bool {
        guard let tier = tiers[capability],
                  peer.contractCompatible,
                  peer.lifecycleOwner == "macprovider_cli",
                  peer.serviceInstanceID != nil,
                  peer.servicePID != nil,
                  peer.isFresh(),
              peer.capabilities.isSuperset(of: tier.localStatusCapabilities)
                && peer.capabilities.isSuperset(of: tier.commandSchemas)
                && peer.capabilities.isSuperset(of: tier.controlFrameSchemas),
              let binaryVersion = peer.binaryVersion,
              ProviderCLIVersion.strictNormalize(binaryVersion) != nil,
              ProviderCLIVersion.compare(binaryVersion, tier.firstSupportingBinaryVersion) != .ascending
        else { return false }
        return true
    }
}

struct MalibuModelPeerEvidence: Equatable, Sendable {
    let binaryVersion: String?
    let capabilities: Set<String>
    let contractCompatible: Bool
    let lifecycleOwner: String?
    let serviceInstanceID: String?
    let servicePID: Int?
    let observedAt: Date?
    let observationValidForMS: Int?
    let observationFresh: Bool

    init(
        binaryVersion: String?,
        capabilities: Set<String>,
        contractCompatible: Bool,
        lifecycleOwner: String?,
        serviceInstanceID: String?,
        servicePID: Int? = nil,
        observedAt: Date? = nil,
        observationValidForMS: Int? = nil,
        observationFresh: Bool
    ) {
        self.binaryVersion = binaryVersion
        self.capabilities = capabilities
        self.contractCompatible = contractCompatible
        self.lifecycleOwner = lifecycleOwner
        self.serviceInstanceID = serviceInstanceID
        self.servicePID = servicePID
        self.observedAt = observedAt
        self.observationValidForMS = observationValidForMS
        self.observationFresh = observationFresh
    }

    init(snapshot: AgentSnapshot) {
        binaryVersion = snapshot.cliVersion
        capabilities = snapshot.localStatusCapabilities
        contractCompatible = snapshot.localStatusContractCompatible == true
        lifecycleOwner = snapshot.localStatusLifecycleOwner
        serviceInstanceID = snapshot.serviceInstanceID
        servicePID = snapshot.servicePID
        observedAt = snapshot.statusObservedAt
        observationValidForMS = snapshot.statusObservationValidForMS
        observationFresh = snapshot.isLocalStatusObservationCurrent()
    }

    func isFresh(at now: Date = Date()) -> Bool {
        guard observationFresh,
              let observedAt,
              let observationValidForMS,
              (1...60_000).contains(observationValidForMS) else { return false }
        // Model actions use the provider's advertised lease, not the longer
        // UI retention window used for rendering a stale status snapshot.
        // A cached observation must never enable a switch after its lease.
        let validFor = TimeInterval(observationValidForMS) / 1_000
        return observedAt.addingTimeInterval(validFor) >= now
    }

    static let unavailable = MalibuModelPeerEvidence(
        binaryVersion: nil,
        capabilities: [],
        contractCompatible: false,
        lifecycleOwner: nil,
        serviceInstanceID: nil,
        servicePID: nil,
        observedAt: nil,
        observationValidForMS: nil,
        observationFresh: false
    )
}

// MARK: - CLI JSON contracts

struct MalibuModelsListDocument: Decodable, Equatable, Sendable {
    struct Row: Decodable, Equatable, Sendable {
        let modelID: String
        let displayID: String
        let actionModelID: String
        let state: String
        let weightsPresentLocally: Bool
        let source: String
        let fit: String?
        let estimatedGB: Double?

        enum CodingKeys: String, CodingKey {
            case modelID = "model_id"
            case displayID = "display_id"
            case actionModelID = "action_model_id"
            case state
            case weightsPresentLocally = "weights_present_locally"
            case source
            case fit
            case estimatedGB = "estimated_gb"
        }

        init(
            modelID: String,
            displayID: String,
            actionModelID: String,
            state: String,
            weightsPresentLocally: Bool,
            source: String,
            fit: String?,
            estimatedGB: Double?
        ) {
            self.modelID = modelID
            self.displayID = displayID
            self.actionModelID = actionModelID
            self.state = state
            self.weightsPresentLocally = weightsPresentLocally
            self.source = source
            self.fit = fit
            self.estimatedGB = estimatedGB
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            modelID = try container.decode(String.self, forKey: .modelID)
            displayID = try container.decode(String.self, forKey: .displayID)
            actionModelID = try container.decode(String.self, forKey: .actionModelID)
            state = try container.decode(String.self, forKey: .state)
            weightsPresentLocally = try container.decode(Bool.self, forKey: .weightsPresentLocally)
            source = try container.decode(String.self, forKey: .source)
            guard container.contains(.fit) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.fit,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "models_list.v1 requires fit, including explicit null")
                )
            }
            guard container.contains(.estimatedGB) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.estimatedGB,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "models_list.v1 requires estimated_gb, including explicit null")
                )
            }
            fit = try container.decodeIfPresent(String.self, forKey: .fit)
            estimatedGB = try container.decodeIfPresent(Double.self, forKey: .estimatedGB)
        }
    }

    let schemaVersion: String
    let generatedAt: String
    let source: String
    let warmSwapAvailable: Bool
    let currentModelID: String?
    let rows: [Row]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case source
        case warmSwapAvailable = "warm_swap_available"
        case currentModelID = "current_model_id"
        case rows
    }

    init(
        schemaVersion: String,
        generatedAt: String,
        source: String,
        warmSwapAvailable: Bool,
        currentModelID: String?,
        rows: [Row]
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.source = source
        self.warmSwapAvailable = warmSwapAvailable
        self.currentModelID = currentModelID
        self.rows = rows
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(String.self, forKey: .schemaVersion)
        generatedAt = try container.decode(String.self, forKey: .generatedAt)
        source = try container.decode(String.self, forKey: .source)
        warmSwapAvailable = try container.decode(Bool.self, forKey: .warmSwapAvailable)
        guard container.contains(.currentModelID) else {
            throw DecodingError.keyNotFound(
                CodingKeys.currentModelID,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "models_list.v1 requires current_model_id, including explicit null")
            )
        }
        currentModelID = try container.decodeIfPresent(String.self, forKey: .currentModelID)
        rows = try container.decode([Row].self, forKey: .rows)
    }

    func validated() throws -> MalibuModelsListDocument {
        // Several models may be loaded together; then the list must name
        // the current one, and it must be one of them.
        let warmRows = rows.filter { $0.state == "warm" }
        guard schemaVersion == "models_list.v1",
              ["control_socket", "config_fallback"].contains(source),
              currentModelID == nil || isSafeModelID(currentModelID),
              Self.isValidGeneratedAt(generatedAt),
              warmRows.count <= 1 || currentModelID != nil else {
            throw ModelManagementError.invalidCatalog
        }
        var seenModelKeys = Set<String>()
        for row in rows {
            guard isSafeModelID(row.modelID),
                  isSafeModelID(row.actionModelID),
                  row.modelID == row.actionModelID,
                  seenModelKeys.insert(row.actionModelID.lowercased(with: nil)).inserted,
                  isSafeDisplayID(row.displayID),
                  ["warm", "idle"].contains(row.state),
                  ["status_response", "supported_models", "config_fallback"].contains(row.source),
                  row.fit == nil || ["fits", "tight", "wont_fit", "unknown"].contains(row.fit!) else {
                throw ModelManagementError.invalidCatalog
            }
        }
        if let currentModelID, !warmRows.isEmpty,
           !warmRows.contains(where: { $0.modelID == currentModelID }) {
            throw ModelManagementError.invalidCatalog
        }
        return self
    }

    /// Whether `row` is loaded beside the current model rather than being it.
    func isLoadedBesideCurrent(_ row: Row) -> Bool {
        row.state == "warm" && rows.filter({ $0.state == "warm" }).count > 1 && row.modelID != currentModelID
    }

    private static func isValidGeneratedAt(_ value: String) -> Bool {
        let formatter = ISO8601DateFormatter()
        if formatter.date(from: value) != nil { return true }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value) != nil
    }
}

struct MalibuModelCatalogEconomicsDocument: Decodable, Equatable, Sendable {
    struct Source: Decodable, Equatable, Sendable {
        let cliVersion: String
        let cliBuildCommit: String
        let processLaunchID: String
        let processStartedAt: String
        let projectionProtocolVersion: String
        let rateCardSource: String
        let rateCardDigest: String?
        let rateCardSignatureDigest: String?
        let demandFeedDigest: String?
        let candidateFeedDigest: String?
        let rateCardMaxAgeSeconds: Int

        enum CodingKeys: String, CodingKey, CaseIterable {
            case cliVersion = "cli_version"
            case cliBuildCommit = "cli_build_commit"
            case processLaunchID = "process_launch_id"
            case processStartedAt = "process_started_at"
            case projectionProtocolVersion = "projection_protocol_version"
            case rateCardSource = "rate_card_source"
            case rateCardDigest = "rate_card_digest"
            case rateCardSignatureDigest = "rate_card_signature_digest"
            case demandFeedDigest = "demand_feed_digest"
            case candidateFeedDigest = "candidate_feed_digest"
            case rateCardMaxAgeSeconds = "rate_card_max_age_seconds"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            cliVersion = try container.decode(String.self, forKey: .cliVersion)
            cliBuildCommit = try container.decode(String.self, forKey: .cliBuildCommit)
            processLaunchID = try container.decode(String.self, forKey: .processLaunchID)
            processStartedAt = try container.decode(String.self, forKey: .processStartedAt)
            projectionProtocolVersion = try container.decode(String.self, forKey: .projectionProtocolVersion)
            rateCardSource = try container.decode(String.self, forKey: .rateCardSource)
            rateCardDigest = try decodeExplicitNullableString(container, .rateCardDigest)
            rateCardSignatureDigest = try decodeExplicitNullableString(container, .rateCardSignatureDigest)
            demandFeedDigest = try decodeExplicitNullableString(container, .demandFeedDigest)
            candidateFeedDigest = try decodeExplicitNullableString(container, .candidateFeedDigest)
            rateCardMaxAgeSeconds = try container.decode(Int.self, forKey: .rateCardMaxAgeSeconds)
        }
    }

    struct Admission: Decodable, Equatable, Sendable {
        let state: String
        let source: String
        let coordinatorEventID: String?
        let stateObservedAt: String?
        let catalogEconomicsPermitted: Bool
        let settlementCapable: Bool

        enum CodingKeys: String, CodingKey, CaseIterable {
            case state
            case source
            case coordinatorEventID = "coordinator_event_id"
            case stateObservedAt = "state_observed_at"
            case catalogEconomicsPermitted = "catalog_economics_permitted"
            case settlementCapable = "settlement_capable"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            state = try container.decode(String.self, forKey: .state)
            source = try container.decode(String.self, forKey: .source)
            coordinatorEventID = try decodeExplicitNullableString(container, .coordinatorEventID)
            stateObservedAt = try decodeExplicitNullableString(container, .stateObservedAt)
            catalogEconomicsPermitted = try container.decode(Bool.self, forKey: .catalogEconomicsPermitted)
            settlementCapable = try container.decode(Bool.self, forKey: .settlementCapable)
        }
    }

    struct ProviderGuidance: Decodable, Equatable, Sendable {
        let stateLabelKey: String
        let stateMeaningKey: String
        let nextAction: String
        let transitionReasonCode: String?
        let earningPathClass: String

        enum CodingKeys: String, CodingKey, CaseIterable {
            case stateLabelKey = "state_label_key"
            case stateMeaningKey = "state_meaning_key"
            case nextAction = "next_action"
            case transitionReasonCode = "transition_reason_code"
            case earningPathClass = "earning_path_class"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            stateLabelKey = try container.decode(String.self, forKey: .stateLabelKey)
            stateMeaningKey = try container.decode(String.self, forKey: .stateMeaningKey)
            nextAction = try container.decode(String.self, forKey: .nextAction)
            transitionReasonCode = try decodeExplicitNullableString(container, .transitionReasonCode)
            earningPathClass = try container.decode(String.self, forKey: .earningPathClass)
        }
    }

    struct Action: Decodable, Equatable, Sendable {
        let available: Bool
        let requiresConfirmation: Bool
        let transactionKind: String?
        let transactionID: String?
        let actionTimeoutSeconds: Int?
        let estimatedBytes: Int64?
        let unavailableReason: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case available
            case requiresConfirmation = "requires_confirmation"
            case transactionKind = "transaction_kind"
            case transactionID = "transaction_id"
            case actionTimeoutSeconds = "action_timeout_seconds"
            case estimatedBytes = "estimated_bytes"
            case unavailableReason = "unavailable_reason"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            available = try container.decode(Bool.self, forKey: .available)
            requiresConfirmation = try container.decode(Bool.self, forKey: .requiresConfirmation)
            transactionKind = try decodeExplicitNullableString(container, .transactionKind)
            transactionID = try decodeExplicitNullableString(container, .transactionID)
            actionTimeoutSeconds = try decodeExplicitNullableInt(container, .actionTimeoutSeconds)
            estimatedBytes = try decodeExplicitNullableInt64(container, .estimatedBytes)
            unavailableReason = try decodeExplicitNullableString(container, .unavailableReason)
        }
    }

    struct Row: Decodable, Equatable, Sendable {
        let modelKey: String
        let servedModelID: String
        let displayModelID: String
        let actionModelID: String?
        let isCurrent: Bool
        let weightsPresentLocally: Bool
        let runtimeState: String
        let estimatedGB: Double?
        let fit: String
        let disabledReason: String?
        let warningCodes: [String]
        let admission: Admission
        let providerGuidance: ProviderGuidance
        let rateCardVersion: String?
        let rateCardGeneratedAt: String?
        let rateCardKey: String?
        let rateSource: String
        let promptRateUSDPerMillionTokens: Double?
        let completionRateUSDPerMillionTokens: Double?
        let providerShareBPS: Int?
        let providerPromptPayoutUSDPerMillionTokens: Double?
        let providerCompletionPayoutUSDPerMillionTokens: Double?
        let economicsState: String
        let demandRank: Int?
        let demandWeight: Double?
        let readyProviderCount: Int?
        let supplyDeficitScore: Double?
        let switchAction: Action
        let prepareAction: Action
        let evaluateAction: Action
        let adoptRecommendationAction: Action
        let cleanupStagingAction: Action
        /// SPEC-044-R015: present only when Malibu asked for model facts.
        /// The declared context window in tokens, or nil.
        let contextLength: Int?
        /// SPEC-044-R015 capabilities Malibu knows, sorted; values it does
        /// not know are dropped (display only).
        let capabilities: [String]

        enum ModelFactsKeys: String, CodingKey, CaseIterable {
            case contextLength = "context_length"
            case capabilities
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case modelKey = "model_key"
            case servedModelID = "served_model_id"
            case displayModelID = "display_model_id"
            case actionModelID = "action_model_id"
            case isCurrent = "is_current"
            case weightsPresentLocally = "weights_present_locally"
            case runtimeState = "runtime_state"
            case estimatedGB = "estimated_gb"
            case fit
            case disabledReason = "disabled_reason"
            case warningCodes = "warning_codes"
            case admission
            case providerGuidance = "provider_guidance"
            case rateCardVersion = "rate_card_version"
            case rateCardGeneratedAt = "rate_card_generated_at"
            case rateCardKey = "rate_card_key"
            case rateSource = "rate_source"
            case promptRateUSDPerMillionTokens = "prompt_rate_usd_per_million_tokens"
            case completionRateUSDPerMillionTokens = "completion_rate_usd_per_million_tokens"
            case providerShareBPS = "provider_share_bps"
            case providerPromptPayoutUSDPerMillionTokens = "provider_prompt_payout_usd_per_million_tokens"
            case providerCompletionPayoutUSDPerMillionTokens = "provider_completion_payout_usd_per_million_tokens"
            case economicsState = "economics_state"
            case demandRank = "demand_rank"
            case demandWeight = "demand_weight"
            case readyProviderCount = "ready_provider_count"
            case supplyDeficitScore = "supply_deficit_score"
            case switchAction = "switch"
            case prepareAction = "prepare"
            case evaluateAction = "evaluate"
            case adoptRecommendationAction = "adopt_recommendation"
            case cleanupStagingAction = "cleanup_staging"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(
                decoder,
                allowed: CodingKeys.allCases.map(\.stringValue) + ModelFactsKeys.allCases.map(\.stringValue)
            )
            let facts = try decoder.container(keyedBy: ModelFactsKeys.self)
            switch (facts.contains(.contextLength), facts.contains(.capabilities)) {
            case (false, false):
                contextLength = nil
                capabilities = []
            case (true, true):
                let length = try facts.decodeIfPresent(Int.self, forKey: .contextLength)
                if let length, !MalibuModelFacts.contextLengthRange.contains(length) {
                    throw DecodingError.dataCorruptedError(forKey: .contextLength, in: facts, debugDescription: "context_length out of range")
                }
                contextLength = length
                capabilities = MalibuModelFacts.knownCapabilities(try facts.decode([String].self, forKey: .capabilities))
            default:
                // R015 carries both keys or neither.
                throw DecodingError.dataCorruptedError(forKey: .capabilities, in: facts, debugDescription: "model facts keys come in pairs")
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            modelKey = try container.decode(String.self, forKey: .modelKey)
            servedModelID = try container.decode(String.self, forKey: .servedModelID)
            displayModelID = try container.decode(String.self, forKey: .displayModelID)
            actionModelID = try decodeExplicitNullableString(container, .actionModelID)
            isCurrent = try container.decode(Bool.self, forKey: .isCurrent)
            weightsPresentLocally = try container.decode(Bool.self, forKey: .weightsPresentLocally)
            runtimeState = try container.decode(String.self, forKey: .runtimeState)
            estimatedGB = try decodeExplicitNullableDouble(container, .estimatedGB)
            fit = try container.decode(String.self, forKey: .fit)
            disabledReason = try decodeExplicitNullableString(container, .disabledReason)
            warningCodes = try container.decode([String].self, forKey: .warningCodes)
            admission = try container.decode(Admission.self, forKey: .admission)
            providerGuidance = try container.decode(ProviderGuidance.self, forKey: .providerGuidance)
            rateCardVersion = try decodeExplicitNullableString(container, .rateCardVersion)
            rateCardGeneratedAt = try decodeExplicitNullableString(container, .rateCardGeneratedAt)
            rateCardKey = try decodeExplicitNullableString(container, .rateCardKey)
            rateSource = try container.decode(String.self, forKey: .rateSource)
            promptRateUSDPerMillionTokens = try decodeExplicitNullableDouble(container, .promptRateUSDPerMillionTokens)
            completionRateUSDPerMillionTokens = try decodeExplicitNullableDouble(container, .completionRateUSDPerMillionTokens)
            providerShareBPS = try decodeExplicitNullableInt(container, .providerShareBPS)
            providerPromptPayoutUSDPerMillionTokens = try decodeExplicitNullableDouble(container, .providerPromptPayoutUSDPerMillionTokens)
            providerCompletionPayoutUSDPerMillionTokens = try decodeExplicitNullableDouble(container, .providerCompletionPayoutUSDPerMillionTokens)
            economicsState = try container.decode(String.self, forKey: .economicsState)
            demandRank = try decodeExplicitNullableInt(container, .demandRank)
            demandWeight = try decodeExplicitNullableDouble(container, .demandWeight)
            readyProviderCount = try decodeExplicitNullableInt(container, .readyProviderCount)
            supplyDeficitScore = try decodeExplicitNullableDouble(container, .supplyDeficitScore)
            switchAction = try container.decode(Action.self, forKey: .switchAction)
            prepareAction = try container.decode(Action.self, forKey: .prepareAction)
            evaluateAction = try container.decode(Action.self, forKey: .evaluateAction)
            adoptRecommendationAction = try container.decode(Action.self, forKey: .adoptRecommendationAction)
            cleanupStagingAction = try container.decode(Action.self, forKey: .cleanupStagingAction)
        }
    }

    let schema: String
    let generatedAt: String
    let projectionSequence: UInt64
    let source: Source
    let rows: [Row]
    let warnings: [String]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schema
        case generatedAt = "generated_at"
        case projectionSequence = "projection_sequence"
        case source
        case rows
        case warnings
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        generatedAt = try container.decode(String.self, forKey: .generatedAt)
        projectionSequence = try container.decode(UInt64.self, forKey: .projectionSequence)
        source = try container.decode(Source.self, forKey: .source)
        // Strict, closed-schema decode: any malformed / unknown-field row fails
        // the WHOLE projection (fail-closed) rather than being quarantined and the
        // rest of the trusted rows still rendered. A malformed row can indicate a
        // tampered or incompatible projection, so none of it is trustworthy.
        rows = try container.decode([Row].self, forKey: .rows)
        warnings = try container.decode([String].self, forKey: .warnings)
    }

    func validated(now: Date = Date()) throws -> MalibuModelCatalogEconomicsDocument {
        guard schema == "model_catalog_economics.v1",
              Self.isValidGeneratedAt(generatedAt),
              Self.isValidGeneratedAt(source.processStartedAt),
              UUID(uuidString: source.processLaunchID) != nil,
              source.processLaunchID == source.processLaunchID.lowercased(with: nil),
              source.projectionProtocolVersion == "1",
              ["live_signed", "static_signed", "none"].contains(source.rateCardSource),
              (300...604_800).contains(source.rateCardMaxAgeSeconds),
              generatedAtIsCurrent(now: now) else {
            throw ModelManagementError.invalidCatalog
        }
        for warning in warnings {
            guard Self.closedWarnings.contains(warning) else { throw ModelManagementError.invalidCatalog }
        }
        // SPEC-044-R005: the projection MUST contain no duplicate canonical row
        // identity. The identity is the tagged tuple (candidate, action_model_id)
        // when action_model_id is non-null, otherwise (catalog, model_key); tag
        // and value are compared as exact byte strings with no case/Unicode
        // normalization. A duplicate makes the ENTIRE projection malformed
        // (whole-document reject → static fallback), distinct from the per-row
        // demotion applied to individually malformed rows.
        var seenRowIdentities = Set<[String]>()
        for row in rows {
            let identity: [String] = row.actionModelID.map { ["candidate", $0] } ?? ["catalog", row.modelKey]
            guard seenRowIdentities.insert(identity).inserted else {
                throw ModelManagementError.invalidCatalog
            }
        }
        return self
    }

    func rowsForMalibu(currentModelID: String?, warmSwapAvailable: Bool) -> [MalibuModelRow] {
        rows.compactMap { row in
            if (try? validate(row: row)) != nil {
                return MalibuModelRow(
                    economics: row,
                    currentModelID: currentModelID,
                    warmSwapAvailable: warmSwapAvailable
                )
            }
            return MalibuModelRow(
                unsupportedEconomics: row,
                currentModelID: currentModelID
            )
        }
    }

    var generatedAtDate: Date? {
        Self.date(from: generatedAt)
    }

    var freshnessDeadline: Date? {
        guard let generated = Self.date(from: generatedAt) else { return nil }
        let maxAge = min(300, source.rateCardMaxAgeSeconds)
        return generated.addingTimeInterval(TimeInterval(maxAge))
    }

    private func generatedAtIsCurrent(now: Date) -> Bool {
        guard let generated = Self.date(from: generatedAt),
              let deadline = freshnessDeadline else { return false }
        return generated <= now.addingTimeInterval(30)
            && deadline >= now
    }

    private func validate(row: Row) throws {
        guard isSafeModelID(row.modelKey),
              isSafeModelID(row.servedModelID),
              isSafeDisplayID(row.displayModelID),
              row.actionModelID == nil || isSafeModelID(row.actionModelID),
              ["current", "ready", "catalog", "needs_preparation", "blocked"].contains(row.runtimeState),
              ["fits", "does_not_fit", "unknown"].contains(row.fit),
              ["live_signed", "static_signed", "none"].contains(row.rateSource),
              rowRateSourceIsNoLessConservativeThanProjection(row.rateSource),
              ["trusted", "fallback", "stale", "blocked", "unavailable", "catalog_reference"].contains(row.economicsState),
              row.warningCodes.allSatisfy(Self.closedWarnings.contains),
              admissionIsValid(row.admission),
              Self.providerGuidanceIsValid(
                  row.providerGuidance,
                  admission: row.admission,
                  legacyCatalogOnlyRow: Self.isLegacyCatalogOnlySentinel(row)
              ),
              row.estimatedGB == nil || row.estimatedGB! >= 0,
              row.providerShareBPS == nil || (0...10_000).contains(row.providerShareBPS!),
              nonNegative(row.promptRateUSDPerMillionTokens),
              nonNegative(row.completionRateUSDPerMillionTokens),
              nonNegative(row.providerPromptPayoutUSDPerMillionTokens),
              nonNegative(row.providerCompletionPayoutUSDPerMillionTokens),
              nonNegative(row.demandWeight),
              nonNegative(row.supplyDeficitScore),
              row.readyProviderCount == nil || row.readyProviderCount! >= 0,
              row.demandRank == nil || row.demandRank! >= 0 else {
            throw ModelManagementError.invalidCatalog
        }
        // SPEC-044-R006: a row with action_model_id == null has no addressable
        // model, so it MUST carry no live action. Enforce fail-closed for EVERY
        // row regardless of economicsState: every action must be unavailable
        // with null transaction fields and a nonempty unavailable_reason, and the
        // row must carry a nonempty disabled_reason. This prevents a trusted row
        // from surviving validation with economics/payout intact while relying on
        // UI-side button suppression.
        if row.actionModelID == nil {
            let actions = [
                row.switchAction,
                row.prepareAction,
                row.evaluateAction,
                row.adoptRecommendationAction,
                row.cleanupStagingAction,
            ]
            guard actions.allSatisfy({ action in
                !action.available
                    && action.transactionKind == nil
                    && action.transactionID == nil
                    && action.actionTimeoutSeconds == nil
                    && action.unavailableReason?.isEmpty == false
            }),
                  row.disabledReason?.isEmpty == false else {
                throw ModelManagementError.invalidCatalog
            }
        }
        if row.economicsState == "trusted" {
            guard row.admission.catalogEconomicsPermitted,
                  source.rateCardSource == "live_signed",
                  row.rateSource == "live_signed",
                  Set(warnings).isDisjoint(with: Self.trustedEconomicsBlockingWarnings),
                  Set(row.warningCodes).isDisjoint(with: Self.trustedEconomicsBlockingWarnings),
                  row.rateCardVersion != nil,
                  row.rateCardGeneratedAt != nil,
                  trustedRateTimestampIsCurrent(row.rateCardGeneratedAt),
                  admissionStateObservationIsCurrent(row.admission.stateObservedAt),
                  row.rateCardKey != nil,
                  row.promptRateUSDPerMillionTokens != nil,
                  row.completionRateUSDPerMillionTokens != nil,
                  row.providerShareBPS != nil,
                  row.providerPromptPayoutUSDPerMillionTokens != nil,
                  row.providerCompletionPayoutUSDPerMillionTokens != nil else {
                throw ModelManagementError.invalidCatalog
            }
            // A trusted-economics row that is NOT settlement_capable (e.g.
            // catalog_priced) may display signed catalog rates, but the provider
            // is not earning yet. It MUST carry the non-earning disclosure warning
            // so Malibu always shows "No provider credit yet" alongside the rates.
            // Reject a projection that shows catalog economics for a
            // non-settlement row without it — the disclosure must not depend on a
            // possibly-omitted warning, and a settlement_capable row must not
            // carry it.
            if row.admission.settlementCapable {
                guard !row.warningCodes.contains("admission_state_not_settlement_capable") else {
                    throw ModelManagementError.invalidCatalog
                }
            } else {
                guard row.warningCodes.contains("admission_state_not_settlement_capable") else {
                    throw ModelManagementError.invalidCatalog
                }
            }
        }
        if row.switchAction.available {
            guard ["ready", "catalog"].contains(row.runtimeState),
                  row.disabledReason == nil,
                  row.weightsPresentLocally,
                  row.fit == "fits",
                  row.actionModelID != nil,
                  Set(warnings).isDisjoint(with: Self.switchActionBlockingWarnings),
                  Set(row.warningCodes).isDisjoint(with: Self.switchActionBlockingWarnings) else {
                throw ModelManagementError.invalidCatalog
            }
        }
        if let stateObservedAt = row.admission.stateObservedAt,
           Self.date(from: stateObservedAt) == nil {
            throw ModelManagementError.invalidCatalog
        }
        if row.rateSource == "none" || row.economicsState == "unavailable" {
            guard row.rateCardVersion == nil,
                  row.rateCardGeneratedAt == nil,
                  row.rateCardKey == nil,
                  row.promptRateUSDPerMillionTokens == nil,
                  row.completionRateUSDPerMillionTokens == nil,
                  row.providerShareBPS == nil,
                  row.providerPromptPayoutUSDPerMillionTokens == nil,
                  row.providerCompletionPayoutUSDPerMillionTokens == nil else {
                throw ModelManagementError.invalidCatalog
            }
        }
        if row.economicsState == "catalog_reference" {
            try validateCatalogReference(row)
        }
        if row.prepareAction.available {
            // SPEC-044-R014-3: the only prepare a v1 row may offer is the
            // confirmed catalog download on a catalog-only row.
            guard Self.isCatalogDownloadRow(row) else { throw ModelManagementError.invalidCatalog }
        }
        if row.economicsState != "trusted" {
            guard !row.switchAction.available,
                  !row.adoptRecommendationAction.available,
                  !row.cleanupStagingAction.available else {
                throw ModelManagementError.invalidCatalog
            }
            if row.evaluateAction.available {
                guard row.evaluateAction.transactionKind == "evaluate_model",
                      row.evaluateAction.estimatedBytes == nil,
                      (row.evaluateAction.actionTimeoutSeconds ?? 1_801) <= 10 else {
                    throw ModelManagementError.invalidCatalog
                }
            }
        }
        if let disabledReason = row.disabledReason,
           !Self.closedDisabledReasons.contains(disabledReason) {
            throw ModelManagementError.invalidCatalog
        }
        try [
            row.switchAction,
            row.prepareAction,
            row.evaluateAction,
            row.adoptRecommendationAction,
            row.cleanupStagingAction,
        ].forEach(validate(action:))
    }

    /// SPEC-044-R014-1: a v1 catalog-only row, a signed catalog model with no
    /// local candidate. Its admission is the local-default `not_offered`
    /// sentinel; `action_model_id` is null, or the catalog key itself when the
    /// row offers a download (never a `byom_` candidate ID).
    static func isCatalogOnlyRow(_ row: Row) -> Bool {
        guard row.admission.source == "local_default",
              row.admission.state == "not_offered",
              !row.admission.catalogEconomicsPermitted,
              !row.admission.settlementCapable,
              row.admission.coordinatorEventID == nil,
              row.admission.stateObservedAt == nil,
              !row.weightsPresentLocally else { return false }
        guard let actionModelID = row.actionModelID else {
            return row.runtimeState == "catalog"
        }
        return actionModelID == row.modelKey
            && !actionModelID.hasPrefix("byom_")
            && row.runtimeState == "needs_preparation"
    }

    /// The catalog-only row CLI releases up to 1.8.258 emit, labelled
    /// `byom.local.local_only` although its admission state is `not_offered`.
    static func isLegacyCatalogOnlySentinel(_ row: Row) -> Bool {
        row.actionModelID == nil
            && isCatalogOnlyRow(row)
            && row.providerGuidance.stateLabelKey == "byom.local.local_only"
    }

    /// SPEC-044-R014-3: a confirmed `prepare_model` download on a catalog-only
    /// row that fits, with every other action unavailable.
    static func isCatalogDownloadRow(_ row: Row) -> Bool {
        let prepare = row.prepareAction
        guard isCatalogOnlyRow(row),
              row.actionModelID == row.modelKey,
              // The key becomes a CLI argument: the signed catalog key grammar
              // (SPEC-023 §3.7.3), so it can never read as an option.
              row.modelKey.range(of: #"^[a-z0-9][a-z0-9._/-]{0,127}$"#, options: .regularExpression) != nil,
              row.fit == "fits",
              !row.isCurrent,
              prepare.available,
              prepare.transactionKind == "prepare_model",
              prepare.requiresConfirmation,
              let bytes = prepare.estimatedBytes,
              (1...maxDownloadBytes).contains(bytes),
              let timeout = prepare.actionTimeoutSeconds,
              (1...1_800).contains(timeout) else { return false }
        return !row.switchAction.available
            && !row.evaluateAction.available
            && !row.adoptRecommendationAction.available
            && !row.cleanupStagingAction.available
    }

    static let maxDownloadBytes: Int64 = 1_099_511_627_776

    /// SPEC-044-R014-2: the signed catalog rate on a catalog-only row. It is
    /// shown as a rate this Mac is not earning, so it must be complete,
    /// fresh, live-signed and never carry action authority beyond a download.
    private func validateCatalogReference(_ row: Row) throws {
        let projectionBlocking = Self.trustedEconomicsBlockingWarnings.subtracting(["admission_state_missing"])
        guard Self.isCatalogOnlyRow(row),
              source.rateCardSource == "live_signed",
              row.rateSource == "live_signed",
              Set(warnings).isDisjoint(with: projectionBlocking),
              Set(row.warningCodes).isDisjoint(with: Self.trustedEconomicsBlockingWarnings),
              row.warningCodes.contains("admission_state_not_settlement_capable"),
              row.rateCardVersion != nil,
              row.rateCardKey != nil,
              trustedRateTimestampIsCurrent(row.rateCardGeneratedAt),
              row.promptRateUSDPerMillionTokens != nil,
              row.completionRateUSDPerMillionTokens != nil,
              row.providerShareBPS != nil,
              row.providerPromptPayoutUSDPerMillionTokens != nil,
              row.providerCompletionPayoutUSDPerMillionTokens != nil,
              !row.switchAction.available,
              !row.evaluateAction.available,
              !row.adoptRecommendationAction.available,
              !row.cleanupStagingAction.available else {
            throw ModelManagementError.invalidCatalog
        }
    }

    private func admissionIsValid(_ admission: Admission) -> Bool {
        switch admission.source {
        case "local_default":
            return ["local_only", "not_offered", "offerable"].contains(admission.state)
                && !admission.catalogEconomicsPermitted
                && !admission.settlementCapable
        case "coordinator":
            let states = [
                "not_offered",
                "offer_submitted",
                "offer_rejected",
                "sandbox_probe_only",
                "network_visible_unpriced",
                "network_admitted_unsettled",
                "catalog_priced",
                "settlement_capable",
                "withdrawn",
                "revoked",
            ]
            guard states.contains(admission.state) else { return false }
            guard !admission.catalogEconomicsPermitted || ["catalog_priced", "settlement_capable"].contains(admission.state) else { return false }
            guard !admission.settlementCapable || admission.state == "settlement_capable" else { return false }
            return true
        default:
            return false
        }
    }

    private func trustedRateTimestampIsCurrent(_ value: String?) -> Bool {
        guard let value,
              let rateGeneratedAt = Self.date(from: value),
              let projectionGeneratedAt = Self.date(from: generatedAt) else { return false }
        return rateGeneratedAt <= projectionGeneratedAt.addingTimeInterval(30)
            && rateGeneratedAt.addingTimeInterval(TimeInterval(source.rateCardMaxAgeSeconds)) >= projectionGeneratedAt
    }

    private func admissionStateObservationIsCurrent(_ value: String?) -> Bool {
        guard let value,
              let observedAt = Self.date(from: value),
              let projectionGeneratedAt = Self.date(from: generatedAt) else { return false }
        let maxAge = min(300, source.rateCardMaxAgeSeconds)
        return observedAt <= projectionGeneratedAt.addingTimeInterval(30)
            && observedAt.addingTimeInterval(TimeInterval(maxAge)) >= projectionGeneratedAt
    }

    private func rowRateSourceIsNoLessConservativeThanProjection(_ rowRateSource: String) -> Bool {
        guard let rowRank = Self.rateSourceTrustRank(rowRateSource),
              let projectionRank = Self.rateSourceTrustRank(source.rateCardSource) else {
            return false
        }
        return rowRank <= projectionRank
    }

    private static func rateSourceTrustRank(_ value: String) -> Int? {
        switch value {
        case "none": return 0
        case "static_signed": return 1
        case "live_signed": return 2
        default: return nil
        }
    }

    private static func providerGuidanceIsValid(
        _ guidance: ProviderGuidance,
        admission: Admission,
        legacyCatalogOnlyRow: Bool = false
    ) -> Bool {
        let earningClasses = [
            "settlement_capable",
            "not_earning_yet_catalog_or_receipt_path_exists",
            "no_earning_path_in_v0_1",
            "local_inventory_only",
            "pool_attested_earning",
        ]
        let expectedStateLabelPrefix = admission.source == "local_default"
            ? "byom.local."
            : "byom.admission."
        // The state-label key is the source-aware prefix plus the admission
        // state. The coordinator emits "byom.admission." + state (including
        // not_offered), so the label must be computed from the source rather
        // than a hardcoded map that pinned not_offered to the local prefix. This
        // is byte-identical to the previous map for every other entry.
        let knownStates: Set<String> = [
            "local_only",
            "not_offered",
            "offerable",
            "offer_submitted",
            "offer_rejected",
            "sandbox_probe_only",
            "network_visible_unpriced",
            "network_admitted_unsettled",
            "catalog_priced",
            "settlement_capable",
            "withdrawn",
            "revoked",
        ]
        // SPEC-044-R014-1: CLI 1.8.258 and earlier label the catalog-only
        // not_offered sentinel `byom.local.local_only`; accept that one legacy
        // label on that one row shape only.
        let expectedStateLabel: String? = legacyCatalogOnlyRow
            ? "byom.local.local_only"
            : knownStates.contains(admission.state)
                ? expectedStateLabelPrefix + admission.state
                : nil
        return earningClasses.contains(guidance.earningPathClass)
            && expectedStateLabel != nil
            && expectedStateLabel == guidance.stateLabelKey
            && guidance.stateLabelKey.hasPrefix(expectedStateLabelPrefix)
            && Self.isLocalizationKey(guidance.stateLabelKey)
            && Self.isLocalizationKey(guidance.stateMeaningKey)
            && Self.closedNextActions.contains(guidance.nextAction)
            && guidance.transitionReasonCode.map(Self.closedTransitionReasonCodes.contains) ?? true
            && !guidance.stateLabelKey.isEmpty
            && !guidance.stateMeaningKey.isEmpty
            && !guidance.nextAction.isEmpty
            && !(
                guidance.earningPathClass == "settlement_capable"
                && admission.settlementCapable == false
            )
            // SPEC-047-R011: pool earning is never catalog economics or
            // global settlement, and holds only for a coordinator
            // catalog_priced (pool-manifest priced) binding.
            && !(
                guidance.earningPathClass == "pool_attested_earning"
                && (admission.source != "coordinator"
                    || admission.state != "catalog_priced"
                    || admission.catalogEconomicsPermitted
                    || admission.settlementCapable)
            )
    }

    private static func isLocalizationKey(_ value: String) -> Bool {
        value.range(of: "^byom(?:\\.[a-z0-9]+(?:_[a-z0-9_]+)*)+$", options: .regularExpression) != nil
    }

    static func guidanceIsValid(_ guidance: ProviderGuidance) -> Bool {
        ["local_inventory_only", "not_earning_yet_catalog_or_receipt_path_exists", "no_earning_path_in_v0_1", "settlement_capable", "pool_attested_earning"]
            .contains(guidance.earningPathClass)
            && isLocalizationKey(guidance.stateLabelKey)
            && isLocalizationKey(guidance.stateMeaningKey)
            && closedNextActions.contains(guidance.nextAction)
            && guidance.transitionReasonCode.map(closedTransitionReasonCodes.contains) ?? true
    }

    private func validate(action: Action) throws {
        if action.available {
            guard let kind = action.transactionKind,
                  let transactionID = action.transactionID,
                  let timeout = action.actionTimeoutSeconds,
                  Self.closedTransactionKinds.contains(kind),
                  UUID(uuidString: transactionID) != nil,
                  (1...1_800).contains(timeout),
                  // An available action must not carry an unavailable reason.
                  action.unavailableReason == nil else {
                throw ModelManagementError.invalidCatalog
            }
            if ["switch_model", "switch_model_deferred", "prepare_model", "cleanup_staging", "adopt_recommendation"].contains(kind)
                || kind == "evaluate_model" && ((action.estimatedBytes ?? 0) > 0 || timeout > 10) {
                guard action.requiresConfirmation else { throw ModelManagementError.invalidCatalog }
            }
        } else {
            guard action.transactionKind == nil,
                  action.transactionID == nil,
                  action.actionTimeoutSeconds == nil,
                  // An unavailable action must carry a non-empty reason so the UI
                  // never renders a disabled action with no explanation. The reason
                  // is mapped to localized copy through a closed switch at display
                  // time, so unknown values degrade safely rather than showing raw
                  // text.
                  let reason = action.unavailableReason,
                  Self.closedUnavailableReasons.contains(reason) else {
                throw ModelManagementError.invalidCatalog
            }
        }
        if let estimatedBytes = action.estimatedBytes, estimatedBytes < 0 {
            throw ModelManagementError.invalidCatalog
        }
    }

    private func nonNegative(_ value: Double?) -> Bool {
        guard let value else { return true }
        return value.isFinite && value >= 0
    }

    private static func isValidGeneratedAt(_ value: String) -> Bool {
        date(from: value) != nil
    }

    private static func date(from value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }

    static let closedWarnings: Set<String> = [
        "feed_fallback",
        "feed_stale",
        "feed_signature_invalid",
        "feed_generation_mismatch",
        "rate_multiplier_unknown",
        "model_not_local",
        "model_not_supported",
        "hardware_fit_unknown",
        "hardware_does_not_fit",
        "admission_state_missing",
        "admission_state_not_settlement_capable",
        "warm_swap_unavailable",
        "action_unavailable",
        "old_cli_fallback",
        "projection_unavailable",
        "projection_timeout",
        "staging_cleanup_required",
        "capability_family_redacted",
        "capability_quantization_redacted",
        "capability_runtime_version_redacted",
        "model_reference_redacted",
    ]

    private static let closedDisabledReasons: Set<String> = [
        "action_unavailable",
        "local_inventory_only",
        "model_not_local",
        "model_not_supported",
        "hardware_fit_unknown",
        "hardware_does_not_fit",
        "catalog_rate_unavailable",
        "no_cli_transaction_available",
        "admission_state_missing",
        "admission_state_not_settlement_capable",
        "projection_unsupported",
        "staging_cleanup_required",
    ]

    private static let closedUnavailableReasons: Set<String> = [
        "action_unavailable",
        "model_not_supported",
        "candidate_not_evaluatable",
        "staging_cleanup_not_required",
        "no_cli_transaction_available",
    ]

    private static let trustedEconomicsBlockingWarnings: Set<String> = [
        "feed_fallback",
        "feed_stale",
        "feed_signature_invalid",
        "feed_generation_mismatch",
        "rate_multiplier_unknown",
        "admission_state_missing",
        "old_cli_fallback",
        "projection_unavailable",
        "projection_timeout",
    ]

    private static let switchActionBlockingWarnings: Set<String> = [
        "feed_fallback",
        "feed_stale",
        "feed_signature_invalid",
        "feed_generation_mismatch",
        "rate_multiplier_unknown",
        "model_not_local",
        "model_not_supported",
        "hardware_fit_unknown",
        "hardware_does_not_fit",
        "admission_state_missing",
        "warm_swap_unavailable",
        "action_unavailable",
        "old_cli_fallback",
        "projection_unavailable",
        "projection_timeout",
        "staging_cleanup_required",
    ]

    private static let closedTransactionKinds: Set<String> = [
        "switch_model",
        "switch_model_deferred",
        "prepare_model",
        "evaluate_model",
        "adopt_recommendation",
        "cleanup_staging",
    ]

    private static let closedNextActions: Set<String> = [
        "fix_local_blocker",
        "evaluate",
        "offer_dry_run",
        "submit_offer",
        "revise_and_reoffer",
        "check_status",
        "withdraw",
        "wait_for_coordinator",
        "maintain_runtime",
        "none",
    ]

    private static let closedTransitionReasonCodes: Set<String> = [
        "candidate_id_unstable",
        "adapter_unavailable",
        "adapter_timeout",
        "adapter_rejected_non_loopback",
        "adapter_malformed_response",
        "adapter_response_truncated",
        "catalog_match_unverified",
        "capability_unevaluated",
        "evaluation_required",
        "evaluation_failed",
        "requires_preparation",
        "namespace_permission_invalid",
        "coordinator_state_unavailable",
        "no_trusted_catalog_match",
        "catalog_binding_unverified",
        // SPEC-047 withdrawal reasons (a withdrawn status carries one).
        "provider_requested",
        "wrong_model",
        "runtime_unavailable",
        "identity_mismatch",
        "policy_uncertain",
        "other_operator_reason",
        // SPEC-047-R011 pool binding revocations (#1816).
        "pool_manifest_binding_drift",
        "pool_manifest_entry_revoked",
        "pool_membership_revoked",
        "pool_manifest_history_invalid",
    ]
}

struct MalibuBYOMEvaluationDocument: Decodable, Equatable, Sendable {
    struct CapabilityResult: Decodable, Equatable, Sendable {
        let result: String
        let source: String
        let reasonCode: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case result
            case source
            case reasonCode = "reason_code"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            result = try container.decode(String.self, forKey: .result)
            source = try container.decode(String.self, forKey: .source)
            reasonCode = try decodeExplicitNullableString(container, .reasonCode)
        }
    }

    struct MutationSummary: Decodable, Equatable, Sendable {
        let productionConfigMutated: Bool
        let coordinatorStateMutated: Bool
        let productionModelSwitched: Bool
        let runtimeStarted: Bool
        let downloadsStarted: Bool
        let temporaryFilesCreated: Bool

        enum CodingKeys: String, CodingKey, CaseIterable {
            case productionConfigMutated = "production_config_mutated"
            case coordinatorStateMutated = "coordinator_state_mutated"
            case productionModelSwitched = "production_model_switched"
            case runtimeStarted = "runtime_started"
            case downloadsStarted = "downloads_started"
            case temporaryFilesCreated = "temporary_files_created"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            productionConfigMutated = try container.decode(Bool.self, forKey: .productionConfigMutated)
            coordinatorStateMutated = try container.decode(Bool.self, forKey: .coordinatorStateMutated)
            productionModelSwitched = try container.decode(Bool.self, forKey: .productionModelSwitched)
            runtimeStarted = try container.decode(Bool.self, forKey: .runtimeStarted)
            downloadsStarted = try container.decode(Bool.self, forKey: .downloadsStarted)
            temporaryFilesCreated = try container.decode(Bool.self, forKey: .temporaryFilesCreated)
        }
    }

    struct DiagnosticHashes: Decodable, Equatable, Sendable {
        let promptSHA256: String
        let responseBodySHA256: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case promptSHA256 = "prompt_sha256"
            case responseBodySHA256 = "response_body_sha256"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            promptSHA256 = try container.decode(String.self, forKey: .promptSHA256)
            responseBodySHA256 = try decodeExplicitNullableString(container, .responseBodySHA256)
        }
    }

    let schema: String
    let generatedAt: String
    let cliVersion: String
    let candidateID: String
    let runtimeSource: String
    let servedModelRef: String
    let catalogModelKey: String?
    let adapterIdentity: String
    let healthResult: String
    let latencyMs: Int?
    let completionTokens: Int?
    let tokensPerSecond: Double?
    let requestCount: Int
    let outputBytes: Int
    let usageReportingSource: String
    let capabilityResults: [String: CapabilityResult]
    let fitEstimateSource: String
    let mutationSummary: MutationSummary
    let diagnosticHashes: DiagnosticHashes
    let providerGuidance: MalibuModelCatalogEconomicsDocument.ProviderGuidance
    let offerPreconditionsAppearSatisfied: Bool
    let warnings: [String]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schema
        case generatedAt = "generated_at"
        case cliVersion = "cli_version"
        case candidateID = "candidate_id"
        case runtimeSource = "runtime_source"
        case servedModelRef = "served_model_ref"
        case catalogModelKey = "catalog_model_key"
        case adapterIdentity = "adapter_identity"
        case healthResult = "health_result"
        case latencyMs = "latency_ms"
        case completionTokens = "completion_tokens"
        case tokensPerSecond = "tokens_per_second"
        case requestCount = "request_count"
        case outputBytes = "output_bytes"
        case usageReportingSource = "usage_reporting_source"
        case capabilityResults = "capability_results"
        case fitEstimateSource = "fit_estimate_source"
        case mutationSummary = "mutation_summary"
        case diagnosticHashes = "diagnostic_hashes"
        case providerGuidance = "provider_guidance"
        case offerPreconditionsAppearSatisfied = "offer_preconditions_appear_satisfied"
        case warnings
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        generatedAt = try container.decode(String.self, forKey: .generatedAt)
        cliVersion = try container.decode(String.self, forKey: .cliVersion)
        candidateID = try container.decode(String.self, forKey: .candidateID)
        runtimeSource = try container.decode(String.self, forKey: .runtimeSource)
        servedModelRef = try container.decode(String.self, forKey: .servedModelRef)
        catalogModelKey = try decodeExplicitNullableString(container, .catalogModelKey)
        adapterIdentity = try container.decode(String.self, forKey: .adapterIdentity)
        healthResult = try container.decode(String.self, forKey: .healthResult)
        latencyMs = try decodeExplicitNullableInt(container, .latencyMs)
        completionTokens = try decodeExplicitNullableInt(container, .completionTokens)
        tokensPerSecond = try decodeExplicitNullableDouble(container, .tokensPerSecond)
        requestCount = try container.decode(Int.self, forKey: .requestCount)
        outputBytes = try container.decode(Int.self, forKey: .outputBytes)
        usageReportingSource = try container.decode(String.self, forKey: .usageReportingSource)
        capabilityResults = try container.decode([String: CapabilityResult].self, forKey: .capabilityResults)
        fitEstimateSource = try container.decode(String.self, forKey: .fitEstimateSource)
        mutationSummary = try container.decode(MutationSummary.self, forKey: .mutationSummary)
        diagnosticHashes = try container.decode(DiagnosticHashes.self, forKey: .diagnosticHashes)
        providerGuidance = try container.decode(MalibuModelCatalogEconomicsDocument.ProviderGuidance.self, forKey: .providerGuidance)
        offerPreconditionsAppearSatisfied = try container.decode(Bool.self, forKey: .offerPreconditionsAppearSatisfied)
        warnings = try container.decode([String].self, forKey: .warnings)
    }

    func validated(expectedCandidateID: String) throws {
        guard schema == "provider_byom_evaluation.v1",
              candidateID == expectedCandidateID,
              ["passed", "failed", "blocked", "timed_out"].contains(healthResult),
              ["runtime_reported", "absent", "not_evaluated"].contains(usageReportingSource),
              ["discovery_fit_state"].contains(fitEstimateSource),
              warnings.allSatisfy(MalibuModelCatalogEconomicsDocument.closedWarnings.contains),
              !mutationSummary.productionConfigMutated,
              !mutationSummary.coordinatorStateMutated,
              !mutationSummary.productionModelSwitched,
              !mutationSummary.runtimeStarted,
              !mutationSummary.downloadsStarted,
              !mutationSummary.temporaryFilesCreated,
              MalibuModelCatalogEconomicsDocument.guidanceIsValid(providerGuidance) else {
            throw ModelManagementError.invalidCatalog
        }
        for result in capabilityResults.values {
            guard ["passed", "failed", "not_tested"].contains(result.result),
                  ["evaluation", "not_evaluated", "runtime_reported", "absent"].contains(result.source) else {
                throw ModelManagementError.invalidCatalog
            }
        }
        guard Set(capabilityResults.keys).isSubset(of: [
            "chat_completions",
            "streaming",
            "tool_call_passthrough",
            "structured_output_passthrough",
            "json_mode",
            "usage_reporting",
        ]),
              ["mlx_cache", "ollama_loopback", "lmstudio_loopback", "llamacpp_loopback", "openai_compatible_loopback", "mlxlm_loopback", "omlx_loopback", "unknown"].contains(runtimeSource),
              ["openai_compatible_loopback", "mlx_cache_local_artifact", "unknown"].contains(adapterIdentity),
              Self.isLowercaseSHA256(diagnosticHashes.promptSHA256),
              diagnosticHashes.responseBodySHA256.map(Self.isLowercaseSHA256) ?? true else {
            throw ModelManagementError.invalidCatalog
        }
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
    }
}

struct MalibuBYOMOfferDryRunDocument: Decodable, Equatable, Sendable {
    let schema: String
    let generatedAt: String
    let cliVersion: String
    let candidateID: String
    let servedModelRef: String
    let catalogModelKey: String?
    let wouldSubmit: Bool
    let likelyAdmissionState: String
    let likelyAdmissionStateSource: String
    let providerGuidance: MalibuModelCatalogEconomicsDocument.ProviderGuidance
    let reasonCode: String?
    let warnings: [String]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schema
        case generatedAt = "generated_at"
        case cliVersion = "cli_version"
        case candidateID = "candidate_id"
        case servedModelRef = "served_model_ref"
        case catalogModelKey = "catalog_model_key"
        case wouldSubmit = "would_submit"
        case likelyAdmissionState = "likely_admission_state"
        case likelyAdmissionStateSource = "likely_admission_state_source"
        case providerGuidance = "provider_guidance"
        case reasonCode = "reason_code"
        case warnings
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        generatedAt = try container.decode(String.self, forKey: .generatedAt)
        cliVersion = try container.decode(String.self, forKey: .cliVersion)
        candidateID = try container.decode(String.self, forKey: .candidateID)
        servedModelRef = try container.decode(String.self, forKey: .servedModelRef)
        catalogModelKey = try decodeExplicitNullableString(container, .catalogModelKey)
        wouldSubmit = try container.decode(Bool.self, forKey: .wouldSubmit)
        likelyAdmissionState = try container.decode(String.self, forKey: .likelyAdmissionState)
        likelyAdmissionStateSource = try container.decode(String.self, forKey: .likelyAdmissionStateSource)
        providerGuidance = try container.decode(MalibuModelCatalogEconomicsDocument.ProviderGuidance.self, forKey: .providerGuidance)
        reasonCode = try decodeExplicitNullableString(container, .reasonCode)
        warnings = try container.decode([String].self, forKey: .warnings)
    }

    func validated(expectedCandidateID: String) throws {
        guard schema == "model_admission_offer_dry_run.v1",
              candidateID == expectedCandidateID,
              ["local_default", "coordinator"].contains(likelyAdmissionStateSource),
              likelyAdmissionStateSource == "coordinator"
                  ? [
                      "not_offered", "offer_rejected", "sandbox_probe_only", "network_visible_unpriced",
                      "network_admitted_unsettled", "catalog_priced", "settlement_capable", "withdrawn", "revoked",
                  ].contains(likelyAdmissionState)
                  : ["local_only", "not_offered", "offerable"].contains(likelyAdmissionState),
              warnings.allSatisfy(MalibuModelCatalogEconomicsDocument.closedWarnings.contains),
              MalibuModelCatalogEconomicsDocument.guidanceIsValid(providerGuidance) else {
            throw ModelManagementError.invalidCatalog
        }
    }
}

struct MalibuBYOMAdmissionStatusDocument: Decodable, Equatable, Sendable {
    let schema: String
    let generatedAt: String
    let cliVersion: String
    let providerID: String
    let candidateID: String
    let servedModelRef: String
    let catalogModelKey: String?
    let admissionState: String
    let admissionStateSource: String
    let coordinatorEventID: String?
    let stateObservedAt: String?
    let providerGuidance: MalibuModelCatalogEconomicsDocument.ProviderGuidance
    let allowedNextStates: [String]
    let warnings: [String]
    /// SPEC-047-R011 (#1816): absent means a global binding; the closed
    /// `binding_scope` rides inside the object, never at the top level.
    let poolBinding: MalibuBYOMPoolBinding?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schema
        case generatedAt = "generated_at"
        case cliVersion = "cli_version"
        case providerID = "provider_id"
        case candidateID = "candidate_id"
        case servedModelRef = "served_model_ref"
        case catalogModelKey = "catalog_model_key"
        case admissionState = "admission_state"
        case admissionStateSource = "admission_state_source"
        case coordinatorEventID = "coordinator_event_id"
        case stateObservedAt = "state_observed_at"
        case providerGuidance = "provider_guidance"
        case allowedNextStates = "allowed_next_states"
        case warnings
        case poolBinding = "pool_binding"
    }

    init(from decoder: Decoder) throws {
        try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        generatedAt = try container.decode(String.self, forKey: .generatedAt)
        cliVersion = try container.decode(String.self, forKey: .cliVersion)
        providerID = try container.decode(String.self, forKey: .providerID)
        candidateID = try container.decode(String.self, forKey: .candidateID)
        servedModelRef = try container.decode(String.self, forKey: .servedModelRef)
        catalogModelKey = try decodeExplicitNullableString(container, .catalogModelKey)
        admissionState = try container.decode(String.self, forKey: .admissionState)
        admissionStateSource = try container.decode(String.self, forKey: .admissionStateSource)
        coordinatorEventID = try decodeExplicitNullableString(container, .coordinatorEventID)
        stateObservedAt = try decodeExplicitNullableString(container, .stateObservedAt)
        providerGuidance = try container.decode(MalibuModelCatalogEconomicsDocument.ProviderGuidance.self, forKey: .providerGuidance)
        allowedNextStates = try container.decode([String].self, forKey: .allowedNextStates)
        warnings = try container.decode([String].self, forKey: .warnings)
        poolBinding = try container.decodeIfPresent(MalibuBYOMPoolBinding.self, forKey: .poolBinding)
    }

    /// The validated pool binding, nil for a global one.
    var validPoolBinding: MalibuBYOMPoolBinding? {
        poolBinding?.bindingScope == "pool" ? poolBinding : nil
    }

    func validated(expectedCandidateID: String) throws {
        // SPEC-047-R011: a pool binding is never a catalog identity, never
        // settlement_capable, and the only binding that may claim
        // pool_attested_earning (and only while catalog_priced).
        if let poolBinding {
            guard admissionStateSource == "coordinator",
                  admissionState != "settlement_capable",
                  catalogModelKey == nil,
                  poolBinding.isValid,
                  providerGuidance.earningPathClass != "pool_attested_earning" || admissionState == "catalog_priced" else {
                throw ModelManagementError.invalidCatalog
            }
        } else if providerGuidance.earningPathClass == "pool_attested_earning" {
            throw ModelManagementError.invalidCatalog
        }
        guard schema == "model_admission_status.v1",
              candidateID == expectedCandidateID,
              ["local_default", "coordinator"].contains(admissionStateSource),
              admissionStateSource == "coordinator"
                  ? [
                      "not_offered", "offer_submitted", "offer_rejected", "sandbox_probe_only", "network_visible_unpriced",
                      "network_admitted_unsettled", "catalog_priced", "settlement_capable", "withdrawn", "revoked",
                  ].contains(admissionState)
                  : ["local_only", "not_offered", "offerable"].contains(admissionState),
              admissionStateSource == "coordinator" || allowedNextStates.isEmpty,
              admissionStateSource == "local_default" || Set(allowedNextStates).isSubset(of: Self.allowedNextStates(for: admissionState, poolScoped: poolBinding != nil)),
              ["offer_rejected", "withdrawn", "revoked"].contains(admissionState)
                  ? providerGuidance.transitionReasonCode != nil
                  : true,
              warnings.allSatisfy(MalibuModelCatalogEconomicsDocument.closedWarnings.contains),
              MalibuModelCatalogEconomicsDocument.guidanceIsValid(providerGuidance) else {
            throw ModelManagementError.invalidCatalog
        }
    }

    /// SPEC-047-R001/R011: a pool-scoped `catalog_priced` head narrows to the
    /// signed-manifest rebind, withdrawal, and revocation edges, and only a
    /// status carrying `pool_binding` may use that narrowing.
    private static func allowedNextStates(for state: String, poolScoped: Bool) -> Set<String> {
        if poolScoped && state == "catalog_priced" {
            return ["catalog_priced", "withdrawn", "revoked"]
        }
        switch state {
        case "not_offered", "withdrawn", "revoked":
            return ["offer_submitted"]
        case "offer_rejected":
            return ["offer_submitted", "revoked"]
        case "offer_submitted":
            return [
                "offer_rejected", "sandbox_probe_only", "network_visible_unpriced",
                "network_admitted_unsettled", "catalog_priced", "withdrawn", "revoked",
            ]
        case "sandbox_probe_only":
            return [
                "network_visible_unpriced", "network_admitted_unsettled",
                "catalog_priced", "withdrawn", "revoked",
            ]
        case "network_visible_unpriced":
            return ["network_admitted_unsettled", "catalog_priced", "withdrawn", "revoked"]
        case "network_admitted_unsettled":
            return ["catalog_priced", "settlement_capable", "withdrawn", "revoked"]
        case "catalog_priced":
            return ["network_admitted_unsettled", "settlement_capable", "withdrawn", "revoked"]
        case "settlement_capable":
            return ["network_admitted_unsettled", "catalog_priced", "withdrawn", "revoked"]
        default:
            return []
        }
    }
}

struct MalibuModelSwitchEvent: Decodable, Equatable, Sendable {
    let schemaVersion: String
    let type: String
    let transactionID: String
    let fromModelID: String?
    let targetModelID: String
    let phase: String
    let elapsedMS: Int
    let cancellable: Bool
    let reason: String?
    let cooldownSecondsRemaining: Int?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case type
        case transactionID = "transaction_id"
        case fromModelID = "from_model_id"
        case targetModelID = "target_model_id"
        case phase
        case elapsedMS = "elapsed_ms"
        case cancellable
        case reason
        case cooldownSecondsRemaining = "cooldown_seconds_remaining"
    }
}

private func isSafeModelID(_ value: String?) -> Bool {
    guard let value, !value.isEmpty, value.utf8.count <= 256 else { return false }
    return isSafeProviderVisibleText(value)
}

private func isSafeDisplayID(_ value: String) -> Bool {
    guard !value.isEmpty, value.utf8.count <= 256 else { return false }
    return isSafeProviderVisibleText(value)
}

private func isSafeProviderVisibleText(_ value: String) -> Bool {
    guard !looksLikeLocalPathOrURL(value),
          !containsProhibitedMoneyClaim(value) else { return false }
    return value.unicodeScalars.allSatisfy { scalar in
        scalar.value >= 0x20 && scalar.value != 0x7F && !(0x80...0x9F).contains(scalar.value)
            && scalar.properties.generalCategory != .format
    }
}

private func looksLikeLocalPathOrURL(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(with: nil)
    return trimmed.hasPrefix("/")
        || trimmed.hasPrefix("~/")
        || trimmed.hasPrefix("file:")
        || trimmed.contains("://")
        || trimmed.contains("/private/")
        || trimmed.contains("/users/")
        || trimmed.contains("\\")
}

private func containsProhibitedMoneyClaim(_ value: String) -> Bool {
    let lowercased = value.lowercased(with: nil)
    let prohibited = [
        "guaranteed",
        "will pay",
        "daily revenue",
        "hourly pay",
        "estimated daily",
        "up to",
        "up to $",
        "earns",
        "earn $",
        "pays daily",
        "potential earnings",
        "average payout",
        "projected return",
        "higher-paying",
        "higher paying",
    ]
    if prohibited.contains(where: { lowercased.contains($0) }) {
        return true
    }
    if lowercased.contains("$")
        || lowercased.contains("usd")
        || lowercased.contains("dollar") {
        return true
    }
    return false
}

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init?(intValue: Int) {
        stringValue = "\(intValue)"
        self.intValue = intValue
    }
}

private func rejectUnknownKeys(_ decoder: Decoder, allowed: [String]) throws {
    let container = try decoder.container(keyedBy: DynamicCodingKey.self)
    let allowed = Set(allowed)
    if let extra = container.allKeys.first(where: { !allowed.contains($0.stringValue) }) {
        throw DecodingError.dataCorrupted(DecodingError.Context(
            codingPath: decoder.codingPath + [extra],
            debugDescription: "unsupported key \(extra.stringValue)"
        ))
    }
}

private func decodeExplicitNullableString<Key: CodingKey>(
    _ container: KeyedDecodingContainer<Key>,
    _ key: Key
) throws -> String? {
    guard container.contains(key) else {
        throw DecodingError.keyNotFound(key, DecodingError.Context(
            codingPath: container.codingPath,
            debugDescription: "required nullable field missing"
        ))
    }
    return try container.decodeIfPresent(String.self, forKey: key)
}

private func decodeExplicitNullableInt<Key: CodingKey>(
    _ container: KeyedDecodingContainer<Key>,
    _ key: Key
) throws -> Int? {
    guard container.contains(key) else {
        throw DecodingError.keyNotFound(key, DecodingError.Context(
            codingPath: container.codingPath,
            debugDescription: "required nullable field missing"
        ))
    }
    return try container.decodeIfPresent(Int.self, forKey: key)
}

private func decodeExplicitNullableInt64<Key: CodingKey>(
    _ container: KeyedDecodingContainer<Key>,
    _ key: Key
) throws -> Int64? {
    guard container.contains(key) else {
        throw DecodingError.keyNotFound(key, DecodingError.Context(
            codingPath: container.codingPath,
            debugDescription: "required nullable field missing"
        ))
    }
    return try container.decodeIfPresent(Int64.self, forKey: key)
}

private func decodeExplicitNullableDouble<Key: CodingKey>(
    _ container: KeyedDecodingContainer<Key>,
    _ key: Key
) throws -> Double? {
    guard container.contains(key) else {
        throw DecodingError.keyNotFound(key, DecodingError.Context(
            codingPath: container.codingPath,
            debugDescription: "required nullable field missing"
        ))
    }
    return try container.decodeIfPresent(Double.self, forKey: key)
}

// MARK: - Managed CLI invocation

struct ModelCLIResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

enum ModelCLIWorkPriority: Sendable {
    case interactive
    case background

    var dispatchQoS: DispatchQoS.QoSClass {
        switch self {
        case .interactive: .userInitiated
        case .background: .utility
        }
    }
}

@MainActor
protocol MalibuModelCLIRunning: AnyObject {
    func run(
        arguments: [String],
        peer: MalibuModelPeerEvidence?,
        stdinData: Data?,
        priority: ModelCLIWorkPriority,
        onLine: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> ModelCLIResult
    func cancelCurrentOperation()
    func forceTerminateCurrentOperation()
}

extension MalibuModelCLIRunning {
    func cancelCurrentOperation() {}
    func forceTerminateCurrentOperation() {}

    func run(
        arguments: [String],
        peer: MalibuModelPeerEvidence? = nil,
        priority: ModelCLIWorkPriority = .interactive,
        onLine: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> ModelCLIResult {
        try await run(
            arguments: arguments,
            peer: peer,
            stdinData: nil,
            priority: priority,
            onLine: onLine
        )
    }
}

private final class ModelCLIOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    private var byteCount = 0

    /// Appends and returns the total UTF-8 byte count buffered so far.
    @discardableResult
    func append(_ text: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        value.append(text)
        byteCount += text.utf8.count
        return byteCount
    }

    func read() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ModelCLIOutputLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var partial = ""

    func append(_ text: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let combined = partial + text
        let parts = combined.split(separator: "\n", omittingEmptySubsequences: false)
        let endsWithNewline = combined.last == "\n"
        if endsWithNewline {
            partial = ""
        } else {
            partial = parts.last.map(String.init) ?? ""
        }
        let complete = endsWithNewline ? parts : parts.dropLast()
        return complete.compactMap { raw in
            let line = raw.hasSuffix("\r") ? raw.dropLast() : raw[...]
            return line.isEmpty ? nil : String(line)
        }
    }

    func flush() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard !partial.isEmpty else { return [] }
        let line = partial.hasSuffix("\r") ? partial.dropLast() : partial[...]
        partial = ""
        return line.isEmpty ? [] : [String(line)]
    }
}

/// Bounds stdout lines handed to the MainActor and not yet consumed, so a
/// flood of short lines cannot queue unbounded UI work; past the bound the
/// runner stops the process instead of queueing more.
final class ModelCLIPendingDeliveries: @unchecked Sendable {
    static let limit = 1_024
    private let lock = NSLock()
    private var pending = 0

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard pending < Self.limit else { return false }
        pending += 1
        return true
    }

    func release() {
        lock.lock()
        pending -= 1
        lock.unlock()
    }
}

final class ModelCLIProcessCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private weak var process: Process?
    /// One-shot runners latch a cancel that arrives before the process is
    /// installed, so a late launch is refused instead of outliving its deadline.
    private let latches: Bool
    private var cancelled = false

    init(latches: Bool = false) {
        self.latches = latches
    }

    /// False when a latched cancel already arrived; the caller must not launch.
    func install(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        self.process = process
        return true
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func clear(_ process: Process) {
        lock.lock()
        if self.process === process { self.process = nil }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        if latches { cancelled = true }
        let process = self.process
        lock.unlock()
        if process?.isRunning == true { process?.terminate() }
    }

    /// Last resort after `cancel()` when the process ignores SIGTERM.
    func kill() {
        lock.lock()
        if latches { cancelled = true }
        let process = self.process
        lock.unlock()
        if let process, process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }
}

@MainActor
final class MalibuModelCLI: MalibuModelCLIRunning {
    enum Error: Swift.Error, LocalizedError {
        case executableUnavailable
        case launchFailed(String)

        var errorDescription: String? {
            switch self {
            case .executableUnavailable:
                return String(localized: "The managed provider CLI is unavailable. Update or repair provider software to enable model controls.", comment: "Model feature CLI unavailable")
            case let .launchFailed(message):
                return String(localized: "The provider model operation could not start: \(message)", comment: "Model feature CLI launch error")
            }
        }
    }

    static let shared = MalibuModelCLI()
    private let cancellation: ModelCLIProcessCancellation
    /// When set, a process whose stdout or stderr exceeds this many bytes is
    /// killed, so an oversized reply cannot grow memory without bound.
    private let maxOutputBytes: Int?

    /// `oneShot` runners serve a single command: a cancel that lands before
    /// the launch stops it from launching at all.
    init(maxOutputBytes: Int? = nil, oneShot: Bool = false) {
        self.maxOutputBytes = maxOutputBytes
        self.cancellation = ModelCLIProcessCancellation(latches: oneShot)
    }

    func cancelCurrentOperation() {
        cancellation.cancel()
    }

    func forceTerminateCurrentOperation() {
        cancellation.kill()
    }

    func run(
        arguments: [String],
        peer: MalibuModelPeerEvidence? = nil,
        stdinData: Data? = nil,
        priority: ModelCLIWorkPriority = .interactive,
        onLine: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> ModelCLIResult {
        let ctlProgramPath: String?
        if peer != nil {
            let status = await InstalledProviderMonitor.serviceStatusViaControlSocketAsync()
            ctlProgramPath = status?.programPath
        } else {
            ctlProgramPath = nil
        }
        let executable = try resolveExecutable(peer: peer, ctlProgramPath: ctlProgramPath)
        let environment = try ProcessEnvironmentSanitizer.sanitized()
        let cancellation = self.cancellation
        let maxOutputBytes = self.maxOutputBytes
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: priority.dispatchQoS).async {
                let process = Process()
                guard cancellation.install(process) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                defer { cancellation.clear(process) }
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                let stdinPipe = stdinData == nil ? nil : Pipe()
                let stdout = ModelCLIOutputBuffer()
                let stderr = ModelCLIOutputBuffer()
                let stdoutLines = ModelCLIOutputLineBuffer()
                let deliveries = DispatchGroup()
                let pendingDeliveries = ModelCLIPendingDeliveries()
                process.executableURL = executable
                process.arguments = arguments
                process.environment = environment
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                process.standardInput = stdinPipe

                func consume(
                    _ pipe: Pipe,
                    into buffer: ModelCLIOutputBuffer,
                    deliverLines: Bool
                ) {
                    pipe.fileHandleForReading.readabilityHandler = { handle in
                        let data = handle.availableData
                        guard !data.isEmpty else { return }
                        let text = String(decoding: data, as: UTF8.self)
                        if let maxOutputBytes, buffer.append(text) > maxOutputBytes {
                            handle.readabilityHandler = nil
                            cancellation.kill()
                            return
                        }
                        if maxOutputBytes == nil { buffer.append(text) }
                        if deliverLines {
                            for value in stdoutLines.append(text) {
                                guard pendingDeliveries.tryAcquire() else {
                                    handle.readabilityHandler = nil
                                    cancellation.kill()
                                    return
                                }
                                deliveries.enter()
                                Task { @MainActor in
                                    defer {
                                        pendingDeliveries.release()
                                        deliveries.leave()
                                    }
                                    onLine(value)
                                }
                            }
                        }
                    }
                }
                consume(stdoutPipe, into: stdout, deliverLines: true)
                consume(stderrPipe, into: stderr, deliverLines: false)

                do {
                    try process.run()
                    // A latched cancel that raced the launch still stops it.
                    if cancellation.isCancelled { cancellation.kill() }
                    if let stdinData, let stdinPipe {
                        stdinPipe.fileHandleForWriting.write(stdinData)
                        stdinPipe.fileHandleForWriting.closeFile()
                    }
                } catch {
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: Error.launchFailed(error.localizedDescription))
                    return
                }
                process.waitUntilExit()
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                let stdoutTail = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrTail = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                if !stdoutTail.isEmpty { stdout.append(String(decoding: stdoutTail, as: UTF8.self)) }
                if !stderrTail.isEmpty { stderr.append(String(decoding: stderrTail, as: UTF8.self)) }
                for value in stdoutLines.append(String(decoding: stdoutTail, as: UTF8.self)) + stdoutLines.flush() {
                    guard pendingDeliveries.tryAcquire() else { break }
                    deliveries.enter()
                    Task { @MainActor in
                        defer {
                            pendingDeliveries.release()
                            deliveries.leave()
                        }
                        onLine(value)
                    }
                }
                deliveries.wait()
                continuation.resume(returning: ModelCLIResult(
                    exitCode: process.terminationStatus,
                    stdout: stdout.read(),
                    stderr: stderr.read()
                ))
            }
        }
    }

    func resolveExecutable(
        peer: MalibuModelPeerEvidence? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL = Bundle.main.bundleURL,
        ctlProgramPath: String? = nil
    ) throws -> URL {
        if let peer {
            guard peer.contractCompatible,
                  peer.lifecycleOwner == "macprovider_cli",
                  peer.serviceInstanceID != nil,
                  peer.isFresh(),
                  let binaryVersion = peer.binaryVersion,
                  ProviderCLIVersion.strictNormalize(binaryVersion) != nil
            else { throw Error.executableUnavailable }
        }
        #if DEBUG
        if let override = environment["MALIBU_CLI_PATH"],
           !override.isEmpty,
           InstalledProviderMonitor.isOwnerPrivateExecutable(atPath: override) {
            return URL(fileURLWithPath: override)
        }
        #endif

        // A production model operation must use the exact launchd-managed
        // peer whose status evidence enabled the action.
        if let peer {
            guard let launchdPath = launchdProgramPath(ctlProgramPath: ctlProgramPath),
                  InstalledProviderMonitor.isOwnerPrivateExecutable(atPath: launchdPath) else {
                throw Error.executableUnavailable
            }
            let url = URL(fileURLWithPath: launchdPath)
            guard Self.isSignedProviderCLI(at: url, runningPID: peer.servicePID) else {
                throw Error.executableUnavailable
            }
            return url
        }
        let configured = InstalledProviderMonitor.configuredProviderProgram()
        if InstalledProviderMonitor.isOwnerPrivateExecutable(atPath: configured.path),
           Self.isSignedProviderCLI(at: configured, runningPID: nil) {
            return configured
        }
        let bundled = bundleURL.appendingPathComponent("Contents/MacOS/macprovider-cli")
        if InstalledProviderMonitor.isOwnerPrivateExecutable(atPath: bundled.path),
           Self.isSignedProviderCLI(at: bundled, runningPID: nil) {
            return bundled
        }
        throw Error.executableUnavailable
    }

    private static func isSignedProviderCLI(at url: URL, runningPID: Int?) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        var requirement: SecRequirement?
        let requirementText = "identifier \"live.malibu.provider.cli\" and anchor apple generic and certificate leaf[subject.OU] = \"YF7XNRJUG4\""
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else { return false }

        guard let runningPID else { return true }
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: runningPID)] as CFDictionary
        var runningCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &runningCode) == errSecSuccess,
              let runningCode else { return false }
        var runningStaticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(runningCode, [], &runningStaticCode) == errSecSuccess,
              let runningStaticCode else { return false }
        var expectedInfo: CFDictionary?
        var runningInfo: CFDictionary?
        let signingFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, signingFlags, &expectedInfo) == errSecSuccess,
              SecCodeCopySigningInformation(runningStaticCode, signingFlags, &runningInfo) == errSecSuccess,
              let expectedHash = (expectedInfo as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              let runningHash = (runningInfo as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else {
            return false
        }
        return expectedHash == runningHash
    }

    private func launchdProgramPath(ctlProgramPath: String? = nil) -> String? {
        // #2735: prefer the async ctl.sock programPath resolved off @MainActor;
        // only fall back to synchronous ctl.sock probe when already off main thread,
        // and to /bin/launchctl print only when the daemon is stopped/unstarted.
        if let ctlProgramPath, !ctlProgramPath.isEmpty {
            return ctlProgramPath
        }
        if !Thread.isMainThread,
           let status = InstalledProviderMonitor.serviceStatusViaControlSocket(
               socketPath: ProviderPaths.current.controlSocket.path
           ), let programPath = status.programPath, !programPath.isEmpty {
            return programPath
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = [
            "print",
            "gui/\(getuid())/\(InstalledProviderMonitor.providerLaunchdLabel)"
        ]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readData(ofLength: 64 * 1024)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return InstalledProviderMonitor.parseLaunchdServiceProgramPath(
                String(decoding: data, as: UTF8.self)
            )
        } catch {
            return nil
        }
    }
}

// MARK: - Power and local state

enum MalibuPowerState: Equatable, Sendable {
    case external
    case battery
    case unknown

    var label: String {
        switch self {
        case .external: return String(localized: "On external power", comment: "Power state")
        case .battery: return String(localized: "On battery", comment: "Power state")
        case .unknown: return String(localized: "Power state unavailable", comment: "Power state")
        }
    }
}

struct MalibuPowerSample: Equatable, Sendable {
    let state: MalibuPowerState
    let observedAt: Date
}

struct MalibuPowerMonitor: Sendable {
    private let provider: @Sendable () -> MalibuPowerSample

    init(provider: @escaping @Sendable () -> MalibuPowerSample = { MalibuPowerMonitor.readSample() }) {
        self.provider = provider
    }

    func sample() -> MalibuPowerSample {
        provider()
    }

    private static func readSample() -> MalibuPowerSample {
        let now = Date()
        func result(_ state: MalibuPowerState) -> MalibuPowerSample {
            MalibuPowerSample(state: state, observedAt: now)
        }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return result(.unknown) }
        if let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
            if type == kIOPMBatteryPowerKey { return result(.battery) }
            if type == kIOPMACPowerKey || type == kIOPMUPSPowerKey { return result(.external) }
        }
        return result(.unknown)
    }
}

struct ModelActivityEntry: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let operation: String
    let fromModelID: String?
    let toModelID: String
    let outcome: String
    let reason: String?
}

private struct ModelManagementPersistedState: Codable {
    var previousModelID: String?
    var previousModelAt: Date?
    var history: [ModelActivityEntry]
    var backgroundRecommendationsEnabled: Bool
    var recommendationSchedule: MalibuRecommendationSchedule?
}

/// One `model_catalog_transaction_event.v1` line from `models
/// prepare-catalog` (SPEC-044-R002, R014-4), decoded strictly and bounded to
/// the SPEC-044 16,384-byte line cap.
struct MalibuModelDownloadEvent: Equatable, Sendable {
    let transactionID: String
    let transactionKind: String
    let modelKey: String
    let eventSequence: Int
    let state: String
    let errorCode: String?
    let warningCode: String?
    let bytesCompleted: Int64?
    let bytesExpected: Int64?

    private struct Wire: Decodable {
        struct Progress: Decodable {
            let stageLabelKey: String
            let bytesCompleted: Int64?
            let bytesExpected: Int64?
            let percentComplete: Double?
            let heartbeat: Bool?

            enum CodingKeys: String, CodingKey, CaseIterable {
                case stageLabelKey = "stage_label_key"
                case bytesCompleted = "bytes_completed"
                case bytesExpected = "bytes_expected"
                case percentComplete = "percent_complete"
                case heartbeat
            }

            init(from decoder: Decoder) throws {
                try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
                let container = try decoder.container(keyedBy: CodingKeys.self)
                stageLabelKey = try container.decode(String.self, forKey: .stageLabelKey)
                bytesCompleted = try decodeExplicitNullableInt64(container, .bytesCompleted)
                bytesExpected = try decodeExplicitNullableInt64(container, .bytesExpected)
                percentComplete = try decodeExplicitNullableDouble(container, .percentComplete)
                heartbeat = try container.decodeNil(forKey: .heartbeat) ? nil : container.decode(Bool.self, forKey: .heartbeat)
            }
        }

        let schema: String
        let transactionID: String
        let transactionKind: String
        let modelKey: String
        let eventSequence: Int
        let emittedAt: String
        let state: String
        let progress: Progress?
        let errorCode: String?
        let warningCode: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case schema
            case transactionID = "transaction_id"
            case transactionKind = "transaction_kind"
            case modelKey = "model_key"
            case eventSequence = "event_sequence"
            case emittedAt = "emitted_at"
            case state
            case progress
            case errorCode = "error_code"
            case warningCode = "warning_code"
        }

        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schema = try container.decode(String.self, forKey: .schema)
            transactionID = try container.decode(String.self, forKey: .transactionID)
            transactionKind = try container.decode(String.self, forKey: .transactionKind)
            modelKey = try container.decode(String.self, forKey: .modelKey)
            eventSequence = try container.decode(Int.self, forKey: .eventSequence)
            emittedAt = try container.decode(String.self, forKey: .emittedAt)
            state = try container.decode(String.self, forKey: .state)
            progress = try container.decodeNil(forKey: .progress) ? nil : container.decode(Progress.self, forKey: .progress)
            errorCode = try decodeExplicitNullableString(container, .errorCode)
            warningCode = try decodeExplicitNullableString(container, .warningCode)
        }
    }

    static let maxLineBytes = 16_384
    private static let states: Set<String> = ["queued", "running", "cancel_requested", "cancelled", "succeeded", "failed", "timed_out"]
    private static let terminalStates: Set<String> = ["cancelled", "succeeded", "failed", "timed_out"]
    /// The SPEC-044 closed event error and warning codes.
    private static let errorCodes: Set<String> = [
        "action_unavailable", "stale_transaction", "operation_conflict", "authority_unavailable",
        "artifact_unqualified", "artifact_identity_mismatch", "root_unavailable", "root_identity_mismatch",
        "unsafe_filesystem_object", "resource_limit_exceeded", "insufficient_disk_space",
        "managed_budget_exceeded", "managed_object_limit_exceeded", "managed_inventory_invalid",
        "transfer_failed", "transfer_size_exceeded", "verification_failed", "publication_failed",
        "cleanup_failed", "cancel_failed", "timed_out", "internal_error",
    ]
    private static let warningCodes: Set<String> = [
        "staging_cleanup_required", "published_cleanup_available", "configured_legacy_accounting_unavailable",
        "managed_inventory_overflow", "cancellation_pending",
    ]

    static func decode(_ line: String) throws -> MalibuModelDownloadEvent {
        let data = Data(line.utf8)
        guard data.count <= maxLineBytes else { throw ModelManagementError.invalidCatalog }
        try MalibuStrictJSON.rejectDuplicateKeys(data)
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        let completed = wire.progress?.bytesCompleted
        let expected = wire.progress?.bytesExpected
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let emittedAtValid = formatter.date(from: wire.emittedAt) != nil
            || ISO8601DateFormatter().date(from: wire.emittedAt) != nil
        guard wire.schema == "model_catalog_transaction_event.v1",
              UUID(uuidString: wire.transactionID) != nil,
              wire.eventSequence >= 1,
              emittedAtValid,
              states.contains(wire.state),
              completed.map({ $0 >= 0 }) ?? true,
              expected.map({ $0 >= 0 }) ?? true,
              completed.flatMap({ done in expected.map { done <= $0 } }) ?? true,
              wire.progress?.percentComplete.map({ $0.isFinite && $0 >= 0 && $0 <= 100 }) ?? true,
              !(terminalStates.contains(wire.state) && wire.progress != nil),
              (["failed", "timed_out"].contains(wire.state)) == (wire.errorCode != nil),
              wire.errorCode.map(errorCodes.contains) ?? true,
              wire.warningCode.map(warningCodes.contains) ?? true else {
            throw ModelManagementError.invalidCatalog
        }
        return MalibuModelDownloadEvent(
            transactionID: wire.transactionID,
            transactionKind: wire.transactionKind,
            modelKey: wire.modelKey,
            eventSequence: wire.eventSequence,
            state: wire.state,
            errorCode: wire.errorCode,
            warningCode: wire.warningCode,
            bytesCompleted: completed,
            bytesExpected: expected
        )
    }
}

// MARK: - App state and actions

@MainActor
final class ModelManagementStore: ObservableObject {
    static let shared = ModelManagementStore()

    enum ListState: Equatable {
        case checking
        case ready
        case viewOnly
        case unavailable
    }

    enum Operation: Equatable {
        case idle
        case loadingList
        case switching(target: String, phase: String, elapsedMS: Int)
        case reconciling(target: String)
        case runtimeConflict(expected: String, observed: String?)
        case cooldown(target: String, secondsRemaining: Int)
        case checkingRecommendation(phase: String)
        case adoptingRecommendation(target: String, phase: String)
        case failed(String)

        var blocksRefresh: Bool {
            switch self {
            case .loadingList, .switching, .reconciling, .runtimeConflict,
                 .checkingRecommendation, .adoptingRecommendation:
                return true
            case .idle, .cooldown, .failed:
                return false
            }
        }

    }

    private struct PendingSwitch: Equatable {
        let operationName: String
        let fromModelID: String?
        let targetModelID: String
    }

    @Published private(set) var rows: [MalibuModelRow] = []
    @Published private(set) var currentModelID: String?
    @Published private(set) var listState: ListState = .checking
    /// Whether the provider runs with warm swap, independent of whether any
    /// row currently offers an action.
    @Published private(set) var warmSwapAvailable = false
    @Published private(set) var operation: Operation = .idle
    @Published private(set) var cooldownSecondsRemaining: Int? = nil
    @Published private(set) var peerObservationFresh = false
    @Published private(set) var statusLine = String(localized: "Checking model controls…", comment: "Model activity status")
    @Published private(set) var recommendationLine: String?
    @Published private(set) var recommendation: MalibuRecommendationDocument?
    @Published private(set) var previousModelID: String?
    @Published private(set) var history: [ModelActivityEntry] = []
    @Published private(set) var backgroundRecommendationsEnabled: Bool
    /// #1816: local runtime adapter settings passed to BYOM CLI commands.
    @Published private(set) var byomAdapterSettings: MalibuBYOMAdapterSettings
    /// #1816: the last `models propose` bundle, for copy and export.
    @Published private(set) var poolProposal: MalibuPoolProposalResult?
    /// #1816: coordinator pool bindings read back by candidate id.
    @Published private(set) var poolBindings: [String: MalibuBYOMPoolBinding] = [:]

    /// SPEC-044-R014-5: the one catalog download that may run at a time.
    struct DownloadState: Equatable {
        enum Phase: Equatable {
            case starting
            case running
            /// No event for 30 seconds; the download may still be running.
            case delayed
            case cancelling
            /// The CLI finished; Malibu is refreshing the model list.
            case finishing
        }

        /// The catalog key: stable across refreshes, unlike the row a refresh
        /// may replace with a local candidate.
        let modelKey: String
        let title: String
        let transactionID: String
        var phase: Phase
        var bytesCompleted: Int64?
        var bytesExpected: Int64?
    }

    /// The model a Keep loaded or Unload command is running for.
    @Published private(set) var loadedModelActionTarget: String?
    /// The result of the last Keep loaded or Unload.
    @Published private(set) var loadedModelActionLine: String?
    /// Models config.yaml loads beside the main model at start, case-folded.
    @Published private(set) var savedLoadedModelIDs: Set<String> = []

    enum LoadedModelAction: Equatable {
        case keep
        case unload
    }

    @Published private(set) var download: DownloadState?

    /// The last download's outcome, shown beside the row it was for.
    struct DownloadResult: Equatable {
        let modelKey: String
        let message: String
        let succeeded: Bool
        /// The download finished but the model list has not confirmed it yet.
        var needsRefresh = false
    }

    @Published private(set) var downloadResult: DownloadResult?

    /// #2054 P2-5: Hugging Face mlx-community search results. Never earnable,
    /// never actionable, never mixed into the catalog rows.
    @Published private(set) var otherMLXModels: [MalibuOtherMLXModel] = []
    @Published private(set) var otherMLXState: OtherMLXBrowseState = .idle

    private let cli: any MalibuModelCLIRunning
    /// A separate runner so a browse never shares the catalog read's
    /// cancellation slot.
    /// Builds a fresh runner for every search, so a timed-out search's
    /// cancellation can never reach a later one.
    private let makeBrowseCLI: () -> any MalibuModelCLIRunning
    /// A fresh one-shot runner per download, so Cancel reaches only it.
    private let makeDownloadCLI: () -> any MalibuModelCLIRunning
    /// A load can take minutes, so it never shares the runner that a list
    /// refresh cancels on its own timeout.
    private let makeLoadedModelCLI: () -> any MalibuModelCLIRunning
    private var downloadRunner: (any MalibuModelCLIRunning)?
    private var downloadWatchdog: Task<Void, Never>?
    private var downloadLastEventAt = Date()
    private var downloadLastSequence = 0
    private var downloadTerminal: (state: String, errorCode: String?, warningCode: String?)?
    private var downloadCancelRequested = false
    private var downloadTimedOut = false
    /// SPEC-044-R014-5 delayed state after this long without an event.
    var downloadDelayedSeconds: TimeInterval = 30
    var downloadWatchdogIntervalSeconds: TimeInterval = 5
    var browseCommandTimeoutSeconds: TimeInterval = 20
    /// Bumped per search and at the deadline, so a late reply is ignored.
    private var browseGeneration: UInt64 = 0
    /// Upper bound for a model list/catalog read, so "Checking…" always ends
    /// in a result or a retryable "unavailable" (#2029 P1-19). The CLI bounds
    /// its own coordinator reads at about 8 s (SPEC-044-R002: feeds 5 s, then
    /// admission status 3 s) and its loopback adapters at 2 s each, and
    /// usually answers in under 2 s; this leaves headroom for process launch.
    var listCommandTimeoutSeconds: TimeInterval = 15
    private var listCommandTimedOut = false
    private let paths: ProviderPaths
    private let defaults: UserDefaults
    private let powerMonitor: MalibuPowerMonitor
    private var previousModelAt: Date?
    private var peerEvidence = MalibuModelPeerEvidence.unavailable
    private var peerLeaseTask: Task<Void, Never>?
    private var activeSwitchTransactionID: String?
    private var terminalSwitchTransactionID: String?
    private var observedTerminalLoaded = false
    private var pendingSwitch: PendingSwitch?
    private var switchWatchdogTask: Task<Void, Never>?
    private var cooldownTask: Task<Void, Never>?
    private var lastSwitchEventReason: String?
    private var recommendationSchedule = MalibuRecommendationSchedule()
    private var recommendationJSON: Data?
    private var backgroundCheckSafetyCancelled = false
    private var catalogProjectionProcessLaunchID: String?
    private var catalogProjectionSequence: UInt64?
    private var catalogProjectionAcceptedGeneratedAt: Date?
    private var catalogProjectionExpiryTask: Task<Void, Never>?
    /// When the displayed projection stops being usable (SPEC-044-R003).
    private var catalogProjectionFreshUntil: Date?
    /// Status-driven refreshes skip the catalog read until this time while a
    /// usable projection is on screen; Retry and model actions always read.
    private var catalogBackgroundRefreshNotBefore: Date?
    var catalogBackgroundRefreshSeconds: TimeInterval = 120
    /// Total time the pool-binding readback may hold a refresh open.
    var poolBindingReadBudgetSeconds: TimeInterval = 20
    /// The last catalog refresh failed while a usable projection stayed on screen.
    @Published private(set) var catalogRefreshFailed = false

    init(
        cli: any MalibuModelCLIRunning = MalibuModelCLI.shared,
        makeBrowseCLI: @escaping () -> any MalibuModelCLIRunning = { MalibuModelCLI(maxOutputBytes: 1_048_576, oneShot: true) },
        makeDownloadCLI: @escaping () -> any MalibuModelCLIRunning = { MalibuModelCLI(maxOutputBytes: 16_777_216, oneShot: true) },
        makeLoadedModelCLI: @escaping () -> any MalibuModelCLIRunning = { MalibuModelCLI(maxOutputBytes: 1_048_576, oneShot: true) },
        paths: ProviderPaths = .current,
        defaults: UserDefaults = .standard,
        powerMonitor: MalibuPowerMonitor = MalibuPowerMonitor()
    ) {
        self.cli = cli
        self.makeBrowseCLI = makeBrowseCLI
        self.makeDownloadCLI = makeDownloadCLI
        self.makeLoadedModelCLI = makeLoadedModelCLI
        self.paths = paths
        self.defaults = defaults
        self.powerMonitor = powerMonitor
        if let data = defaults.data(forKey: "malibu.model-management.state"),
           let persisted = try? JSONDecoder().decode(ModelManagementPersistedState.self, from: data) {
            previousModelID = persisted.previousModelID
            previousModelAt = persisted.previousModelAt
            history = Array(persisted.history.suffix(20))
            backgroundRecommendationsEnabled = persisted.backgroundRecommendationsEnabled
            recommendationSchedule = persisted.recommendationSchedule ?? MalibuRecommendationSchedule()
        } else {
            backgroundRecommendationsEnabled = true
        }
        if let data = defaults.data(forKey: MalibuBYOMAdapterSettings.defaultsKey),
           let persisted = try? JSONDecoder().decode(MalibuBYOMAdapterSettings.self, from: data),
           let valid = try? persisted.validated() {
            byomAdapterSettings = valid
        } else {
            byomAdapterSettings = MalibuBYOMAdapterSettings()
        }
    }

    /// Validates and persists the BYOM adapter settings; an invalid value is
    /// rejected and nothing is saved.
    func setBYOMAdapterSettings(_ settings: MalibuBYOMAdapterSettings) throws {
        let valid = try settings.validated()
        byomAdapterSettings = valid
        if let data = try? JSONEncoder().encode(valid) {
            defaults.set(data, forKey: MalibuBYOMAdapterSettings.defaultsKey)
        }
    }

    var recommendationCapabilityAvailable: Bool {
        MalibuModelCapabilityManifest.checkedIn.supports(
            MalibuModelCapabilityManifest.recommendationCheck,
            peer: peerEvidence
        )
    }

    var recommendationAdoptionCapabilityAvailable: Bool {
        MalibuModelCapabilityManifest.checkedIn.supports(
            MalibuModelCapabilityManifest.recommendationAdoption,
            peer: peerEvidence
        )
    }

    var canAdoptRecommendation: Bool {
        guard let target = recommendation?.recommendedModel,
              !Self.recommendationTargetIsCurrent(target, currentModelID: currentModelID),
              Self.recommendationTargetIsReadyForAdoption(
                  target,
                  listState: listState,
                  rows: rows
              ),
              recommendation?.isActionable == true,
              recommendationJSON != nil,
              recommendationAdoptionCapabilityAvailable,
              peerObservationFresh,
              peerEvidence.isFresh(),
              catalogProjectionActionable,
              operation == .idle else { return false }
        return true
    }

    var recommendationAdoptionUnavailableReason: String? {
        guard let recommendation, let target = recommendation.recommendedModel else { return nil }
        if let advisoryReason = recommendation.adoptionAdvisoryReason {
            return advisoryReason
        }
        if Self.recommendationTargetIsCurrent(target, currentModelID: currentModelID) {
            return String(localized: "This recommended model is already active.", comment: "Recommendation already active")
        }
        if recommendationJSON == nil {
            return String(localized: "Recommendation evidence is unavailable. Run the check again before adopting.", comment: "Recommendation evidence unavailable")
        }
        if !recommendationAdoptionCapabilityAvailable {
            return String(localized: "Adoption requires a compatible provider update; the recommendation remains advisory.", comment: "Adoption capability unavailable")
        }
        if !peerObservationFresh || !peerEvidence.isFresh() {
            return String(localized: "Waiting for fresh provider status before adoption.", comment: "Recommendation waiting for provider status")
        }
        if listState != .ready {
            return String(localized: "Provider model controls are view-only, so this recommendation cannot be adopted right now.", comment: "Recommendation blocked by view-only model controls")
        }
        if !Self.recommendationTargetIsReadyForAdoption(target, listState: listState, rows: rows) {
            return String(localized: "The recommended model is no longer ready for a live switch. Run the check again.", comment: "Recommendation target no longer actionable")
        }
        if operation != .idle {
            return String(localized: "Finish the current model action before adopting this recommendation.", comment: "Recommendation blocked by active model action")
        }
        return nil
    }

    var recommendationStatus: String {
        if !recommendationCapabilityAvailable {
            return String(localized: "Background recommendations require a provider update. Manual model switching remains available.", comment: "Recommendation capability unavailable")
        }
        return recommendationLine ?? String(localized: "Background recommendation checks are ready.", comment: "Recommendation status")
    }

    nonisolated static func recommendationTargetIsCurrent(
        _ target: String,
        currentModelID: String?
    ) -> Bool {
        guard let currentModelID else { return false }
        return modelIdentityKey(target) == modelIdentityKey(currentModelID)
    }

    nonisolated static func recommendationTargetIsReadyForAdoption(
        _ target: String,
        listState: ListState,
        rows: [MalibuModelRow]
    ) -> Bool {
        guard listState == .ready else { return false }
        let targetKey = modelIdentityKey(target)
        return rows.contains { row in
            modelIdentityKey(row.id) == targetKey
                && row.weightsPresentLocally
                && row.action == .switchModel
        }
    }

    func setBackgroundRecommendationsEnabled(_ enabled: Bool) {
        backgroundRecommendationsEnabled = enabled
        saveState()
        recommendationLine = enabled
            ? String(localized: "Background recommendations enabled.", comment: "Recommendation preference enabled")
            : String(localized: "Background recommendations stopped. Manual model switching remains available.", comment: "Recommendation preference disabled")
    }

    func snoozeRecommendation() {
        if let identity = recommendation?.identity(currentModelID: currentModelID) {
            recommendationSchedule.snooze(identity: identity, at: Date())
        }
        recommendation = nil
        recommendationJSON = nil
        recommendationLine = String(localized: "Recommendation hidden for 24 hours.", comment: "Recommendation snoozed")
        saveState()
    }

    func stopBackgroundRecommendations() {
        setBackgroundRecommendationsEnabled(false)
        recommendation = nil
        recommendationJSON = nil
    }

    var readySwitchCapabilityAvailable: Bool {
        MalibuModelCapabilityManifest.checkedIn.supports(
            MalibuModelCapabilityManifest.readySwitch,
            peer: peerEvidence
        )
    }

    var catalogEconomicsCapabilityAvailable: Bool {
        MalibuModelCapabilityManifest.checkedIn.supports(
            MalibuModelCapabilityManifest.catalogEconomics,
            peer: peerEvidence
        )
    }

    var catalogModelFactsCapabilityAvailable: Bool {
        MalibuModelCapabilityManifest.checkedIn.supports(
            MalibuModelCapabilityManifest.catalogModelFacts,
            peer: peerEvidence
        )
    }

    /// Retry is offered whenever switching is unavailable, and after a failed
    /// refresh that left the last good projection on screen.
    var catalogProjectionRetryAvailable: Bool {
        listState == .unavailable || catalogRefreshFailed
    }

    /// A projection is on screen and still inside its freshness window, so a
    /// refresh can run behind it instead of replacing it with "Checking…"
    /// (SPEC-044-R008 cached projection).
    var hasUsableCatalogProjection: Bool {
        guard listState == .ready || listState == .viewOnly,
              let freshUntil = catalogProjectionFreshUntil else { return false }
        return freshUntil > Date()
    }

    /// Catalog-economics rows authorize actions only inside their freshness
    /// window, checked directly rather than waiting for the expiry task
    /// (SPEC-044-R003). The legacy list has no such window.
    var catalogProjectionActionable: Bool {
        catalogProjectionFreshUntil == nil || hasUsableCatalogProjection
    }

    var canPerformModelAction: Bool {
        guard readySwitchCapabilityAvailable, peerObservationFresh, peerEvidence.isFresh(),
              catalogProjectionActionable else { return false }
        if let cooldownUntil { return cooldownUntil <= Date() }
        return listState == .ready && operation == .idle
    }

    var canRevert: Bool {
        guard let previousModelID,
              let row = rows.first(where: { modelIdentityKey($0.id) == modelIdentityKey(previousModelID) }),
              row.action == .switchModel else { return false }
        return canPerformModelAction
    }

    var revertUnavailableReason: String? {
        guard let previousModelID else { return nil }
        guard let row = rows.first(where: { modelIdentityKey($0.id) == modelIdentityKey(previousModelID) }) else {
            return String(localized: "Revert unavailable: model no longer supported or listed.", comment: "Revert guard")
        }
        guard row.action == .switchModel else {
            return String(localized: "Revert unavailable: the previous model is not currently eligible for a live switch.", comment: "Revert eligibility guard")
        }
        if let seconds = cooldownSecondsRemaining, seconds > 0 {
            return String(localized: "Revert unavailable for \(seconds) seconds while the provider cooldown expires.", comment: "Revert cooldown guard")
        }
        guard readySwitchCapabilityAvailable else {
            return String(localized: "Revert unavailable: this provider does not advertise compatible model switching.", comment: "Revert capability guard")
        }
        guard peerObservationFresh, peerEvidence.isFresh() else {
            return String(localized: "Revert unavailable: provider status is stale. Refresh before switching models.", comment: "Revert stale-status guard")
        }
        guard listState == .ready else {
            return String(localized: "Revert unavailable while the provider model list is unavailable.", comment: "Revert list guard")
        }
        guard operation == .idle else {
            return String(localized: "Revert unavailable while another model operation is in progress.", comment: "Revert operation guard")
        }
        return nil
    }

    private var cooldownUntil: Date?

    /// `background` marks a refresh driven by a provider status observation:
    /// it skips the catalog read while a usable projection is recent, so
    /// status polling neither re-reads the coordinator every 15 s nor keeps
    /// closing model actions behind `.loadingList`.
    func refresh(
        currentModelID: String?,
        peer: MalibuModelPeerEvidence = .unavailable,
        background: Bool = false
    ) async {
        updatePeerEvidence(peer)
        reloadSavedLoadedModels()
        if let pendingSwitch {
            switch operation {
            case .reconciling:
                if peerObservationFresh,
                   Self.recommendationTargetIsCurrent(
                       pendingSwitch.targetModelID,
                       currentModelID: currentModelID
                   ) {
                    commitSuccessfulSwitch(pendingSwitch)
                    return
                } else if peerObservationFresh, let currentModelID {
                    self.currentModelID = currentModelID
                    operation = .runtimeConflict(expected: pendingSwitch.targetModelID, observed: currentModelID)
                    statusLine = String(localized: "Runtime state conflict. The provider reports \(ShellText.display(currentModelID)), not \(ShellText.display(pendingSwitch.targetModelID)). New model actions remain disabled until the runtime state is reconciled.", comment: "Model runtime conflict")
                } else {
                    statusLine = String(localized: "Reconciling runtime state… New model actions remain disabled until the provider confirms the loaded model.", comment: "Model runtime reconciliation")
                }
                return
            case .runtimeConflict:
                if peerObservationFresh,
                   Self.recommendationTargetIsCurrent(
                       pendingSwitch.targetModelID,
                       currentModelID: currentModelID
                   ) {
                    commitSuccessfulSwitch(pendingSwitch)
                }
                return
            case .switching:
                statusLine = String(localized: "A model switch is in progress. New actions remain disabled until the provider confirms the result.", comment: "Model switch refresh guard")
                return
            default:
                break
            }
        } else if case .switching = operation {
            statusLine = String(localized: "A model switch is in progress. New actions remain disabled until the provider confirms the result.", comment: "Model switch refresh guard")
            return
        }
        if operation.blocksRefresh {
            // Status observations may arrive while a CLI subprocess owns the
            // recommendation/adoption protocol. Preserve that operation until
            // its typed terminal frame is consumed.
            return
        }
        let configuredModel = currentModelID ?? ProviderConfig.readModel(paths: paths)
        let servedModelUnchanged = configuredModel.map(modelIdentityKey) == self.currentModelID.map(modelIdentityKey)
        self.currentModelID = configuredModel
        let supportsLegacyList = readySwitchCapabilityAvailable
        if catalogEconomicsCapabilityAvailable {
            if background, servedModelUnchanged, hasUsableCatalogProjection,
               let notBefore = catalogBackgroundRefreshNotBefore, notBefore > Date() {
                return
            }
            await refreshCatalogEconomics(configuredModel: configuredModel)
            return
        }
        clearCatalogProjectionTracking()
        guard supportsLegacyList else {
            listState = .viewOnly
            warmSwapAvailable = false
            operation = .idle
            statusLine = configuredModel == nil
                ? String(localized: "Model controls require a fresh compatible provider update. The current model remains view-only.", comment: "Model capability gate")
                : String(localized: "Configured model: \(configuredModel ?? "unknown"). Live switching is unavailable until the provider is running with warm swap.", comment: "Configured model capability gate")
            return
        }
        listState = .checking
        operation = .loadingList
        do {
            let result = try await runBoundedListCommand(arguments: [
                "models", "list", "--json",
                "--config", paths.configFile.path,
                "--ctl-socket-path", paths.controlSocket.path,
            ])
            guard result.exitCode == 0 else { throw ModelManagementError.invalidCatalog }
            let document = try decodeList(result.stdout).validated()
            self.currentModelID = document.currentModelID ?? configuredModel
            self.rows = document.rows.map {
                MalibuModelRow(
                    row: $0, currentModelID: self.currentModelID, warmSwapAvailable: document.warmSwapAvailable,
                    loadedBesideCurrent: document.isLoadedBesideCurrent($0))
            }
            self.listState = document.warmSwapAvailable ? .ready : .viewOnly
            self.warmSwapAvailable = document.warmSwapAvailable
            self.statusLine = document.warmSwapAvailable
                ? String(localized: "Model controls ready.", comment: "Model activity status")
                : String(localized: "Provider is not running with warm swap; model controls are view-only.", comment: "Model activity status")
            self.operation = .idle
        } catch {
            self.listState = .unavailable
            self.operation = .failed(error.localizedDescription)
            self.statusLine = String(localized: "Switching is unavailable right now. The current model remains visible from provider status.", comment: "Model activity status")
        }
    }

    enum OtherMLXBrowseState: Equatable {
        case idle
        case loading
        case loaded
        case unavailable(String)
    }

    var otherMLXBrowseAvailable: Bool {
        MalibuModelCapabilityManifest.checkedIn.supports(
            MalibuModelCapabilityManifest.catalogJSON,
            peer: peerEvidence
        )
    }

    /// Runs `models browse --json` (Hugging Face mlx-community search) on an
    /// explicit provider request. Results are discovery-only: SPEC-044-R006
    /// keeps them non-actionable and out of the catalog sections.
    func browseOtherMLXModels(query: String) async {
        guard otherMLXBrowseAvailable else {
            otherMLXState = .unavailable(String(localized: "Searching other MLX models needs a newer provider.", comment: "Browse capability unavailable"))
            return
        }
        guard otherMLXState != .loading else { return }
        let family = MalibuOtherMLXModel.sanitizedQuery(query)
        browseGeneration &+= 1
        let generation = browseGeneration
        otherMLXState = .loading
        var arguments = ["models", "browse", "--json", "--limit", "30"]
        if let family { arguments += ["--family", family] }
        let runner = makeBrowseCLI()
        let timeoutNanoseconds = UInt64(max(0, browseCommandTimeoutSeconds) * 1_000_000_000)
        // A hard deadline: the screen leaves "loading" when it passes, whether
        // or not the subprocess has exited yet.
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            guard !Task.isCancelled, let self, self.browseGeneration == generation else { return }
            self.browseGeneration &+= 1
            self.otherMLXModels = []
            self.otherMLXState = .unavailable(String(localized: "Hugging Face did not answer in time. Try again.", comment: "Browse timed out"))
            runner.cancelCurrentOperation()
            runner.forceTerminateCurrentOperation()
        }
        defer { deadline.cancel() }
        do {
            let result = try await runner.run(arguments: arguments, peer: peerEvidence, onLine: { _ in })
            guard browseGeneration == generation else { return }
            guard result.exitCode == 0 else { throw ModelManagementError.invalidCatalog }
            otherMLXModels = try MalibuOtherMLXModel.decodeBrowse(result.stdout)
            otherMLXState = .loaded
        } catch {
            guard browseGeneration == generation else { return }
            otherMLXModels = []
            otherMLXState = .unavailable(String(localized: "Other MLX models can't be listed right now.", comment: "Browse failed"))
        }
    }

    func reloadSavedLoadedModels() {
        savedLoadedModelIDs = Set(ProviderConfig.readSavedWarmModels(paths: paths).map { $0.lowercased(with: nil) })
    }

    /// Keep loaded: `models warm load --save`, which also keeps the model
    /// loaded after a restart. Unload: `models warm unload --save`.
    func runLoadedModelAction(_ action: LoadedModelAction, modelID: String) async {
        guard loadedModelActionTarget == nil else { return }
        loadedModelActionTarget = modelID
        defer { loadedModelActionTarget = nil }
        let arguments = [
            "models", "warm", action == .keep ? "load" : "unload", modelID, "--save",
            "--config", paths.configFile.path,
            "--ctl-socket-path", paths.controlSocket.path,
        ]
        do {
            let result = try await makeLoadedModelCLI().run(arguments: arguments, peer: peerEvidence, onLine: { _ in })
            loadedModelActionLine = Self.loadedModelActionLine(action, modelID: modelID, result: result)
        } catch {
            loadedModelActionLine = Self.loadedModelActionLine(
                action, modelID: modelID, result: ModelCLIResult(exitCode: 1, stdout: "", stderr: ""))
        }
        reloadSavedLoadedModels()
    }

    static func loadedModelActionLine(_ action: LoadedModelAction, modelID: String, result: ModelCLIResult) -> String {
        let name = ShellText.display(modelID)
        if result.exitCode == 0 {
            if result.stderr.contains("Restart the provider to use it.") {
                return String(localized: "\(name) is saved. Restart the provider to use it.", comment: "Keep loaded saved, restart needed")
            }
            return action == .keep
                ? String(localized: "\(name) stays loaded, also after a restart.", comment: "Keep loaded result")
                : String(localized: "\(name) is unloaded.", comment: "Unload result")
        }
        if result.exitCode == 3 {
            return String(localized: "\(name) is serving a request. Try again when it is idle.", comment: "Unload refused while busy")
        }
        return action == .keep
            ? String(localized: "\(name) could not be kept loaded.", comment: "Keep loaded failed")
            : String(localized: "\(name) could not be unloaded.", comment: "Unload failed")
    }

    /// Escalation from SIGTERM to SIGKILL for a bounded read.
    private static let listCommandKillGraceSeconds: TimeInterval = 3

    private func runBoundedListCommand(arguments: [String], timeoutSeconds: TimeInterval? = nil) async throws -> ModelCLIResult {
        listCommandTimedOut = false
        let timeoutNanoseconds = UInt64(max(0, timeoutSeconds ?? listCommandTimeoutSeconds) * 1_000_000_000)
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.listCommandTimedOut = true
            self.cli.cancelCurrentOperation()
            // Escalate if the CLI ignores SIGTERM.
            try? await Task.sleep(nanoseconds: UInt64(Self.listCommandKillGraceSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.cli.forceTerminateCurrentOperation()
        }
        defer { timeout.cancel() }
        let result = try await cli.run(arguments: arguments, peer: peerEvidence, onLine: { _ in })
        if listCommandTimedOut { throw ModelManagementError.listTimedOut }
        return result
    }

    private func clearCatalogProjectionTracking() {
        catalogProjectionExpiryTask?.cancel()
        catalogProjectionExpiryTask = nil
        catalogProjectionFreshUntil = nil
        catalogBackgroundRefreshNotBefore = nil
        catalogRefreshFailed = false
        catalogProjectionProcessLaunchID = nil
        catalogProjectionSequence = nil
        catalogProjectionAcceptedGeneratedAt = nil
    }

    /// SPEC-044-R015: `--model-facts` only when the provider advertises
    /// it, so an older CLI never sees an option it does not know.
    nonisolated static func catalogEconomicsArguments(configPath: String, controlSocketPath: String, modelFacts: Bool) -> [String] {
        ["models", "catalog-economics", "--json"]
            + (modelFacts ? ["--model-facts"] : [])
            + ["--config", configPath, "--ctl-socket-path", controlSocketPath]
    }

    private func refreshCatalogEconomics(configuredModel: String?) async {
        // Keep the last good projection on screen while the refresh runs;
        // "Checking…" is only for a first read or after expiry.
        if !hasUsableCatalogProjection {
            listState = .checking
        }
        operation = .loadingList
        do {
            let result = try await runBoundedListCommand(arguments: Self.catalogEconomicsArguments(
                configPath: paths.configFile.path,
                controlSocketPath: paths.controlSocket.path,
                modelFacts: catalogModelFactsCapabilityAvailable
            ) + byomAdapterSettings.cliArguments)
            guard result.exitCode == 0 else { throw ModelManagementError.invalidCatalog }
            let document = try decodeCatalogEconomics(result.stdout).validated()
            guard acceptCatalogProjection(document) else {
                // A rejected projection is a failed refresh: it keeps a usable
                // projection with Retry, and never leaves the first read stuck
                // on "Checking".
                catalogRefreshDidFail()
                return
            }
            self.rows = document.rowsForMalibu(
                currentModelID: configuredModel,
                warmSwapAvailable: readySwitchCapabilityAvailable
            ).sortedForDisplay()
            self.currentModelID = configuredModel ?? rows.first(where: { $0.category == .current })?.id
            self.listState = rows.contains(where: { $0.action != .none }) ? .ready : .viewOnly
            self.warmSwapAvailable = readySwitchCapabilityAvailable
            self.catalogRefreshFailed = false
            // Install the freshness deadline before any further await.
            scheduleCatalogProjectionExpiry(document)
            reconcilePendingDownload()
            catalogBackgroundRefreshNotBefore = Date().addingTimeInterval(catalogBackgroundRefreshSeconds)
            // The refresh stays a blocking operation until the pool-binding
            // read finishes, so a status-driven refresh or a model action
            // cannot overlap it on the shared CLI runner.
            await refreshPoolBindings()
            if operation == .loadingList { operation = .idle }
            // The projection may have expired or been replaced meanwhile; its
            // own status line then stands.
            guard catalogProjectionProcessLaunchID == document.source.processLaunchID,
                  catalogProjectionSequence == document.projectionSequence,
                  hasUsableCatalogProjection else { return }
            if rows.isEmpty {
                self.statusLine = String(localized: "No network catalog rows or locally discovered models yet. Configure local runtimes in Settings to discover them here.", comment: "Catalog economics empty")
            } else if rows.contains(where: { $0.providerCompletionPayoutUSDPerMillionTokens != nil }) {
                self.statusLine = String(localized: "Network catalog rates loaded from the provider CLI projection.", comment: "Catalog economics loaded")
            } else {
                self.statusLine = String(localized: "Network catalog loaded with no trusted rate rows available.", comment: "Catalog economics no trusted rates")
            }
        } catch {
            catalogRefreshDidFail()
        }
    }

    private func catalogRefreshDidFail() {
        catalogRefreshFailed = true
        if hasUsableCatalogProjection {
            // Status polling waits out the same interval before trying again;
            // Retry reads at once.
            catalogBackgroundRefreshNotBefore = Date().addingTimeInterval(catalogBackgroundRefreshSeconds)
            // A failed refresh behind a still-fresh projection keeps it; the
            // expiry check retires it at its freshness deadline.
            operation = .idle
            statusLine = String(localized: "Couldn't refresh the model catalog. Showing the last update; select Retry to try again.", comment: "Catalog economics refresh failed with cached projection")
            return
        }
        rows = []
        listState = .unavailable
        operation = .failed("projection_unavailable")
        catalogProjectionExpiryTask?.cancel()
        catalogProjectionExpiryTask = nil
        catalogProjectionFreshUntil = nil
        statusLine = String(localized: "Model catalog unavailable right now. The current model remains visible from provider status.", comment: "Catalog economics unavailable")
    }

    private func acceptCatalogProjection(_ document: MalibuModelCatalogEconomicsDocument) -> Bool {
        guard let incomingGeneratedAt = document.generatedAtDate else {
            return false
        }
        // Never accept a projection older than the one currently displayed, even
        // when it carries a different process_launch_id. A slow reply from an
        // OLDER CLI process (before a restart) must not overwrite newer accepted
        // state and reintroduce stale rates/actions. Cross-process ordering is by
        // generated_at; within a process, projection_sequence is the tiebreaker.
        if let acceptedGeneratedAt = catalogProjectionAcceptedGeneratedAt,
           incomingGeneratedAt < acceptedGeneratedAt {
            return false
        }
        if catalogProjectionProcessLaunchID == document.source.processLaunchID,
           let previousSequence = catalogProjectionSequence {
            guard document.projectionSequence > previousSequence else { return false }
        }
        catalogProjectionProcessLaunchID = document.source.processLaunchID
        catalogProjectionSequence = document.projectionSequence
        catalogProjectionAcceptedGeneratedAt = incomingGeneratedAt
        return true
    }

    private func scheduleCatalogProjectionExpiry(_ document: MalibuModelCatalogEconomicsDocument) {
        catalogProjectionExpiryTask?.cancel()
        catalogProjectionFreshUntil = document.freshnessDeadline
        guard let deadline = document.freshnessDeadline else { return }
        scheduleCatalogProjectionExpiryCheck(
            processLaunchID: document.source.processLaunchID,
            sequence: document.projectionSequence,
            delay: max(0, deadline.timeIntervalSinceNow)
        )
    }

    private func scheduleCatalogProjectionExpiryCheck(processLaunchID: String, sequence: UInt64, delay: TimeInterval) {
        catalogProjectionExpiryTask?.cancel()
        catalogProjectionExpiryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard let self,
                  self.catalogProjectionProcessLaunchID == processLaunchID,
                  self.catalogProjectionSequence == sequence else { return }
            self.catalogProjectionExpiryTask = nil
            self.catalogProjectionFreshUntil = nil
            self.rows = []
            self.listState = .unavailable
            if !self.operation.blocksRefresh {
                self.operation = .failed("projection_unavailable")
            }
            self.statusLine = String(localized: "Model catalog unavailable right now. The current model remains visible from provider status.", comment: "Catalog economics unavailable")
        }
    }

    /// A row from a confirmation sheet authorizes an action only while the
    /// projection on screen still carries it unchanged; a row from an expired
    /// or replaced projection does not (SPEC-044-R003, R006).
    private func rowIsInCurrentProjection(_ row: MalibuModelRow) -> Bool {
        rows.contains(row)
    }

    /// `rowIsInCurrentProjection`, telling the provider why nothing started.
    private func rowStillCurrent(_ row: MalibuModelRow) -> Bool {
        guard rowIsInCurrentProjection(row) else {
            statusLine = String(localized: "The model catalog changed since this was opened, so nothing started. Review the updated row and try again.", comment: "Stale model row action refused")
            return false
        }
        return true
    }

    /// Returns false when the switch did not start (controls not ready).
    @discardableResult
    func switchTo(_ row: MalibuModelRow, operationName: String = "switch") async -> Bool {
        guard row.action == .switchModel, rowStillCurrent(row), canPerformModelAction else { return false }
        let from = currentModelID
        activeSwitchTransactionID = nil
        terminalSwitchTransactionID = nil
        observedTerminalLoaded = false
        pendingSwitch = nil
        cooldownUntil = nil
        cooldownTask?.cancel()
        operation = .switching(target: row.id, phase: "requested", elapsedMS: 0)
        lastSwitchEventReason = nil
        startSwitchWatchdog()
        let result: ModelCLIResult
        do {
            result = try await cli.run(
                arguments: [
                    "models", "switch", row.id, "--json",
                    "--config", paths.configFile.path,
                    "--ctl-socket-path", paths.controlSocket.path,
                ],
                peer: peerEvidence,
                onLine: { [weak self] line in
                    self?.consumeSwitchEvent(line, target: row.id)
                }
            )
        } catch {
            cancelSwitchWatchdog()
            recordFailure(operation: operationName, from: from, to: row.id, reason: safeOperationError(error))
            return true
        }
        cancelSwitchWatchdog()
        guard result.exitCode == 0,
              observedTerminalLoaded,
              case .switching(_, let phase, _) = operation,
              phase == "loaded" else {
            let reason = operationFailureReason(from: result)
            recordFailure(operation: operationName, from: from, to: row.id, reason: reason)
            return true
        }
        pendingSwitch = PendingSwitch(operationName: operationName, fromModelID: from, targetModelID: row.id)
        operation = .reconciling(target: row.id)
        statusLine = String(localized: "Reconciling runtime state… New model actions remain disabled until the provider confirms the loaded model.", comment: "Model runtime reconciliation")
        return true
    }

    func activate(_ row: MalibuModelRow) async {
        guard row.action == .evaluate,
              row.evaluateTransaction != nil,
              rowStillCurrent(row),
              canPerformModelAction else { return }
        let from = currentModelID
        operation = .loadingList
        statusLine = String(localized: "Evaluating the BYOM candidate…", comment: "BYOM activation evaluation status")
        do {
            let evaluation = try await runBYOMCommand(
                ["models", "evaluate", row.id, "--json", "--config", paths.configFile.path]
                    + byomAdapterSettings.cliArguments
            )
            let dryRun = try await runBYOMCommand([
                "models", "offer", row.id, "--dry-run", "--json", "--config", paths.configFile.path,
            ] + byomAdapterSettings.cliArguments)
            guard let wouldSubmit = try? Self.decodeBYOMActivationResults(
                evaluation: evaluation,
                dryRun: dryRun,
                candidateID: row.id
            ) else {
                throw ModelManagementError.invalidCatalog
            }
            statusLine = String(localized: "Checking the offer package without changing coordinator state…", comment: "BYOM offer dry-run status")
            guard wouldSubmit else {
                statusLine = String(localized: "Offer dry-run did not approve submission. No coordinator state was changed.", comment: "BYOM offer dry-run blocked")
                operation = .idle
                return
            }
            statusLine = String(localized: "Submitting the coordinator offer…", comment: "BYOM offer submission status")
            let offerArguments = [
                "models", "offer", row.id, "--yes", "--json", "--config", paths.configFile.path,
            ] + byomAdapterSettings.cliArguments
            let offer = try await runBYOMCommand(offerArguments)
            try Self.validateBYOMAdmissionStatus(offer.stdout, expectedCandidateID: row.id)
            statusLine = String(localized: "Reading the resulting admission status…", comment: "BYOM status refresh status")
            let admissionStatus = try await runBYOMCommand([
                "models", "admission", "status", row.id, "--json", "--config", paths.configFile.path,
            ] + byomAdapterSettings.cliArguments)
            try Self.validateBYOMAdmissionStatus(admissionStatus.stdout, expectedCandidateID: row.id)
            statusLine = String(localized: "Offer submitted. Refreshing admission status…", comment: "BYOM offer submitted status")
            operation = .idle
            await refresh(currentModelID: currentModelID, peer: peerEvidence)
        } catch {
            recordFailure(
                operation: "evaluate",
                from: from,
                to: row.id,
                reason: safeOperationError(error)
            )
        }
    }

    /// A download may start from a fresh projection while no other download
    /// runs. It never changes the served model, so it does not wait for
    /// switch controls.
    var canStartDownload: Bool {
        download == nil && catalogProjectionActionable && (listState == .ready || listState == .viewOnly)
    }

    /// SPEC-044-R014-4/5: runs the confirmed `prepare_model` download through
    /// `models prepare-catalog`, follows its events, and refreshes the
    /// projection when it ends. Success needs a `succeeded` event, exit 0 and
    /// a refreshed projection that lists the model on this Mac (R011).
    func startDownload(_ row: MalibuModelRow) async {
        guard row.action == .download,
              let transaction = row.downloadTransaction,
              canStartDownload,
              rowStillCurrent(row) else { return }
        let runner = makeDownloadCLI()
        let name = ModelsPresentation.title(row)
        let modelKey = row.modelKey
        downloadRunner = runner
        downloadLastEventAt = Date()
        downloadLastSequence = 0
        downloadTerminal = nil
        downloadTimedOut = false
        downloadCancelRequested = false
        downloadResult = nil
        pendingDownloadConfirmation = nil
        download = DownloadState(
            modelKey: modelKey,
            title: name,
            transactionID: transaction.transactionID,
            phase: .starting,
            bytesCompleted: nil,
            bytesExpected: transaction.estimatedBytes
        )
        statusLine = String(localized: "Downloading \(name)…", comment: "Model download status")
        startDownloadWatchdog(timeoutSeconds: transaction.timeoutSeconds)
        var result: ModelCLIResult?
        do {
            result = try await runner.run(
                arguments: [
                    "models", "prepare-catalog", modelKey,
                    "--transaction-id", transaction.transactionID,
                    "--json",
                    "--config", paths.configFile.path,
                ],
                peer: peerEvidence,
                onLine: { [weak self] line in
                    self?.consumeDownloadEvent(line, modelKey: modelKey, transactionID: transaction.transactionID)
                }
            )
        } catch {
            result = nil
        }
        downloadWatchdog?.cancel()
        downloadWatchdog = nil
        downloadRunner = nil
        // Capture this transaction's outcome before any await, and keep the
        // download slot until the refresh below, so a second download cannot
        // reset it.
        let terminal = downloadTerminal
        let timedOut = downloadTimedOut
        let cancelRequested = downloadCancelRequested
        if var state = download {
            state.phase = .finishing
            download = state
        }
        let committed = result?.exitCode == 0 && terminal?.state == "succeeded"
        var outcome: String
        var message: String
        if committed {
            outcome = "success"
            message = String(localized: "Downloaded and verified \(name). It's on this Mac now.", comment: "Model download succeeded")
        } else if timedOut {
            outcome = "failed"
            message = String(localized: "The download of \(name) stopped reporting progress, so Malibu cancelled it. The model you serve is unchanged. Try again.", comment: "Model download timed out")
        } else if terminal?.state == "cancelled" || (cancelRequested && terminal == nil) {
            outcome = "cancelled"
            message = String(localized: "Download cancelled. The model you serve is unchanged.", comment: "Model download cancelled")
        } else {
            outcome = "failed"
            message = Self.downloadFailureMessage(terminal?.errorCode, name: name)
        }
        await refresh(currentModelID: currentModelID, peer: peerEvidence)
        var needsRefresh = false
        let cancelTooLate = committed && cancelRequested
        let cleanupRequired = terminal?.warningCode == "staging_cleanup_required"
        let historyID = UUID()
        if committed, !downloadIsListedLocally(modelKey) {
            // R011: report the change only from a refreshed projection; a
            // later refresh that lists it confirms it (reconcilePendingDownload).
            outcome = "failed"
            needsRefresh = true
            pendingDownloadConfirmation = PendingDownloadConfirmation(
                modelKey: modelKey,
                title: name,
                cancelTooLate: cancelTooLate,
                cleanupRequired: cleanupRequired,
                historyID: historyID
            )
            message = String(localized: "The download of \(name) finished, but Malibu couldn't confirm it in the model list yet. Select Refresh to check again.", comment: "Model download not yet reconciled")
        }
        message = Self.downloadMessage(message, modelKey: modelKey, cancelTooLate: cancelTooLate, cleanupRequired: cleanupRequired)
        download = nil
        downloadResult = DownloadResult(modelKey: modelKey, message: message, succeeded: outcome == "success", needsRefresh: needsRefresh)
        appendHistory(ModelActivityEntry(
            id: historyID,
            timestamp: Date(),
            operation: "download",
            fromModelID: nil,
            toModelID: modelKey,
            outcome: outcome,
            reason: outcome == "success" ? nil : String(message.prefix(240))
        ))
        saveState()
        statusLine = message
        MalibuAccessibility.announce(message)
    }

    private struct PendingDownloadConfirmation {
        let modelKey: String
        let title: String
        let cancelTooLate: Bool
        let cleanupRequired: Bool
        let historyID: UUID
    }

    private var pendingDownloadConfirmation: PendingDownloadConfirmation?

    /// The cancel-too-late and cleanup disclosures travel with the outcome,
    /// including a confirmation that arrives on a later refresh.
    private static func downloadMessage(_ base: String, modelKey: String, cancelTooLate: Bool, cleanupRequired: Bool) -> String {
        var message = base
        if cancelTooLate {
            message = String(localized: "Cancel came too late: the download had already finished.", comment: "Model download cancel too late") + " " + message
        }
        if cleanupRequired {
            message += " " + String(localized: "Some partial download files remain. To remove them, run: malibu-cli models prepare \(modelKey) --repair-cache", comment: "Model download cleanup required")
        }
        return message
    }

    private func downloadIsListedLocally(_ modelKey: String) -> Bool {
        !catalogRefreshFailed && hasUsableCatalogProjection
            && rows.contains { $0.modelKey == modelKey && $0.weightsPresentLocally }
    }

    /// A finished download the list had not confirmed yet is confirmed by the
    /// first refreshed projection that lists it on this Mac.
    private func reconcilePendingDownload() {
        guard let pending = pendingDownloadConfirmation, downloadIsListedLocally(pending.modelKey) else { return }
        pendingDownloadConfirmation = nil
        let message = Self.downloadMessage(
            String(localized: "Downloaded and verified \(pending.title). It's on this Mac now.", comment: "Model download succeeded"),
            modelKey: pending.modelKey,
            cancelTooLate: pending.cancelTooLate,
            cleanupRequired: pending.cleanupRequired
        )
        downloadResult = DownloadResult(modelKey: pending.modelKey, message: message, succeeded: true)
        if let index = history.firstIndex(where: { $0.id == pending.historyID }) {
            let entry = history[index]
            history[index] = ModelActivityEntry(
                id: entry.id,
                timestamp: entry.timestamp,
                operation: entry.operation,
                fromModelID: entry.fromModelID,
                toModelID: entry.toModelID,
                outcome: "success",
                reason: nil
            )
            saveState()
        }
        statusLine = message
        MalibuAccessibility.announce(message)
    }

    /// The Refresh action offered while a download is not confirmed yet.
    func refreshAfterDownload() async {
        await refresh(currentModelID: currentModelID, peer: peerEvidence)
    }

    func dismissDownloadResult() {
        downloadResult = nil
    }

    /// Asks the CLI to stop; it removes the partial download and reports
    /// `cancelled`. Nothing is deleted by Malibu.
    func cancelDownload() {
        guard var state = download, state.phase != .cancelling, state.phase != .finishing else { return }
        downloadCancelRequested = true
        state.phase = .cancelling
        download = state
        downloadRunner?.cancelCurrentOperation()
    }

    nonisolated static func downloadFailureMessage(_ errorCode: String?, name: String) -> String {
        switch errorCode {
        case "insufficient_disk_space":
            return String(localized: "Not enough free disk space to download \(name). Free up space and try again.", comment: "Model download failed: disk space")
        case "verification_failed":
            return String(localized: "The downloaded files for \(name) don't match the signed catalog, so they weren't used. Try again later.", comment: "Model download failed: verification")
        case "authority_unavailable":
            return String(localized: "The signed catalog couldn't be checked, so \(name) wasn't downloaded. Try again later.", comment: "Model download failed: catalog")
        default:
            return String(localized: "The download of \(name) didn't finish. Check the network connection and try again.", comment: "Model download failed")
        }
    }

    private func startDownloadWatchdog(timeoutSeconds: Int) {
        downloadWatchdog?.cancel()
        let interval = UInt64(max(0.01, downloadWatchdogIntervalSeconds) * 1_000_000_000)
        downloadWatchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled, let self, var state = self.download else { return }
                let silent = Date().timeIntervalSince(self.downloadLastEventAt)
                if silent >= TimeInterval(timeoutSeconds) {
                    // SPEC-044-R014-5: no event for the action timeout.
                    self.downloadTimedOut = true
                    self.downloadCancelRequested = true
                    state.phase = .cancelling
                    self.download = state
                    self.downloadRunner?.cancelCurrentOperation()
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard !Task.isCancelled else { return }
                    self.downloadRunner?.forceTerminateCurrentOperation()
                    return
                }
                if silent >= self.downloadDelayedSeconds, state.phase == .running || state.phase == .starting {
                    state.phase = .delayed
                    self.download = state
                }
            }
        }
    }

    /// Accepts only this transaction's events, in sequence; other lines are
    /// ignored and never trusted.
    private func consumeDownloadEvent(_ line: String, modelKey: String, transactionID: String) {
        guard var state = download, state.transactionID == transactionID,
              let event = try? MalibuModelDownloadEvent.decode(line),
              event.transactionID == transactionID,
              event.transactionKind == "prepare_model",
              event.modelKey == modelKey,
              event.eventSequence > downloadLastSequence,
              downloadTerminal == nil else { return }
        downloadLastSequence = event.eventSequence
        downloadLastEventAt = Date()
        switch event.state {
        case "succeeded", "failed", "cancelled", "timed_out":
            downloadTerminal = (event.state, event.errorCode, event.warningCode)
        case "cancel_requested":
            state.phase = .cancelling
        default:
            if state.phase != .cancelling { state.phase = .running }
            if let completed = event.bytesCompleted { state.bytesCompleted = completed }
            if let expected = event.bytesExpected, expected > 0 { state.bytesExpected = expected }
        }
        download = state
    }

    private func runBYOMCommand(_ arguments: [String]) async throws -> ModelCLIResult {
        let result = try await cli.run(
            arguments: arguments,
            peer: peerEvidence,
            priority: .interactive,
            onLine: { _ in }
        )
        guard result.exitCode == 0 else { throw ModelManagementError.invalidCatalog }
        return result
    }

    private static func decodeBYOMActivationResults(
        evaluation: ModelCLIResult,
        dryRun: ModelCLIResult,
        candidateID: String
    ) throws -> Bool {
        let evaluation = try Self.decodeStrict(MalibuBYOMEvaluationDocument.self, from: evaluation.stdout)
        let dryRun = try Self.decodeStrict(MalibuBYOMOfferDryRunDocument.self, from: dryRun.stdout)
        try evaluation.validated(expectedCandidateID: candidateID)
        try dryRun.validated(expectedCandidateID: candidateID)
        return dryRun.wouldSubmit
    }

    private static func validateBYOMAdmissionStatus(_ stdout: String, expectedCandidateID: String) throws {
        let status = try Self.decodeStrict(MalibuBYOMAdmissionStatusDocument.self, from: stdout)
        try status.validated(expectedCandidateID: expectedCandidateID)
    }

    private static func decodeStrict<T: Decodable>(_ type: T.Type, from stdout: String) throws -> T {
        guard let data = stdout.data(using: .utf8) else { throw ModelManagementError.invalidCatalog }
        do {
            try MalibuStrictJSON.rejectDuplicateKeys(data)
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ModelManagementError.invalidCatalog
        }
    }

    /// #1816: withdraw a coordinator-backed BYOM offer
    /// (`models admission withdraw --yes`), then refresh.
    func withdraw(_ row: MalibuModelRow) async {
        guard row.canWithdraw, rowStillCurrent(row), canPerformBYOMAction else { return }
        operation = .loadingList
        statusLine = String(localized: "Withdrawing the coordinator offer…", comment: "BYOM withdraw status")
        do {
            let result = try await runBYOMCommand([
                "models", "admission", "withdraw", row.id, "--yes", "--json", "--config", paths.configFile.path,
            ] + byomAdapterSettings.cliArguments)
            let withdrawal = try Self.decodeStrict(MalibuBYOMWithdrawDocument.self, from: result.stdout)
            try withdrawal.validated(expectedCandidateID: row.id)
            poolBindings[row.id] = nil
            statusLine = String(localized: "Offer withdrawn. This model no longer earns anywhere until it is offered again.", comment: "BYOM withdraw done")
            operation = .idle
            await refresh(currentModelID: currentModelID, peer: peerEvidence)
        } catch {
            recordFailure(operation: "withdraw", from: currentModelID, to: row.id, reason: safeOperationError(error))
        }
    }

    /// #1816: propose a locally served, uncatalogued model to a Trusted Pool
    /// (`models propose --pool <id> --yes`): the CLI hashes the served
    /// artifact, submits the normal offer, and prints the bundle the pool
    /// creator signs into the pool manifest.
    func propose(_ row: MalibuModelRow, poolID rawPoolID: String) async {
        let poolID = rawPoolID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard row.canProposeToPool, rowStillCurrent(row), canPerformBYOMAction else { return }
        guard poolID.range(of: MalibuBYOMPoolBinding.poolIDPattern, options: .regularExpression) != nil else {
            statusLine = String(localized: "Enter the 22-character Trusted Pool id from the pool creator.", comment: "BYOM propose invalid pool id")
            return
        }
        operation = .loadingList
        poolProposal = nil
        statusLine = String(localized: "Hashing the served model and submitting the pool offer…", comment: "BYOM propose status")
        do {
            let result = try await cli.run(
                arguments: [
                    "models", "propose", row.id, "--pool", poolID, "--yes", "--json", "--config", paths.configFile.path,
                ] + byomAdapterSettings.proposeArguments,
                peer: peerEvidence,
                priority: .interactive,
                onLine: { _ in }
            )
            guard result.exitCode == 0 else {
                let reason = Self.safeCLIReason(result.stderr)
                    ?? String(localized: "The provider CLI could not build a pool proposal for this model.", comment: "BYOM propose failed")
                recordFailure(operation: "propose", from: currentModelID, to: row.id, reason: reason)
                return
            }
            let bundle = try Self.decodeStrict(MalibuPoolModelProposalDocument.self, from: result.stdout)
            try bundle.validated(expectedCandidateID: row.id, expectedPoolID: poolID)
            poolProposal = MalibuPoolProposalResult(
                candidateID: row.id,
                poolID: poolID,
                poolModelID: bundle.modelEntry.poolModelID,
                bundleJSON: result.stdout
            )
            let proposalReadyStatus = Self.proposalReadyStatusLine(poolID: poolID)
            statusLine = proposalReadyStatus
            operation = .idle
            await refresh(currentModelID: currentModelID, peer: peerEvidence)
            if operation == .idle, listState != .unavailable, poolProposal?.candidateID == row.id, poolProposal?.poolID == poolID {
                statusLine = proposalReadyStatus
            }
        } catch {
            recordFailure(operation: "propose", from: currentModelID, to: row.id, reason: safeOperationError(error))
        }
    }

    func dismissPoolProposal() {
        poolProposal = nil
    }

    private static func proposalReadyStatusLine(poolID: String) -> String {
        String(localized: "Proposal ready for pool \(poolID). Send it to the pool creator; signing is required before this model can become eligible to earn on that pool, and qualifying settled requests are still required while the pool requirements are met.", comment: "BYOM propose done")
    }

    /// BYOM admission actions need a fresh provider observation and no other
    /// model action in flight, but not warm swap.
    var canPerformBYOMAction: Bool {
        peerObservationFresh && peerEvidence.isFresh() && operation == .idle && catalogProjectionActionable
    }

    /// Reads the coordinator's pool binding for rows that need pool-scoped
    /// copy, so Malibu can name the pool only when status readback matches the
    /// displayed row. Read-only; failed, malformed, missing, or mismatched
    /// status clears the prior binding and leaves the row in an unavailable
    /// pool-eligibility state instead of showing an unnamed positive claim.
    /// Each read is bounded like a list read, and the readback as a whole by
    /// `poolBindingReadBudgetSeconds`; rows it does not reach keep no binding.
    private func refreshPoolBindings() async {
        var bindings: [String: MalibuBYOMPoolBinding] = [:]
        let budgetEnds = Date().addingTimeInterval(poolBindingReadBudgetSeconds)
        for row in rows where row.earningPathClass == "pool_attested_earning" || row.poolScopeCandidate {
            // Each read gets only what is left of the budget, less the kill
            // grace, so the readback as a whole ends inside the budget.
            let readSeconds = min(
                listCommandTimeoutSeconds,
                budgetEnds.timeIntervalSinceNow - Self.listCommandKillGraceSeconds
            )
            guard readSeconds >= 1 else { break }
            guard let result = try? await runBoundedListCommand(arguments: [
                "models", "admission", "status", row.id, "--json", "--config", paths.configFile.path,
            ] + byomAdapterSettings.cliArguments, timeoutSeconds: readSeconds), result.exitCode == 0,
                let status = try? Self.decodeStrict(MalibuBYOMAdmissionStatusDocument.self, from: result.stdout),
                (try? status.validated(expectedCandidateID: row.id)) != nil,
                status.providerGuidance.earningPathClass == row.earningPathClass,
                let binding = status.validPoolBinding else { continue }
            bindings[row.id] = binding
        }
        poolBindings = bindings
    }

    /// The first stderr line of a failed BYOM CLI command, bounded and free of
    /// control characters, or nil.
    nonisolated static func safeCLIReason(_ stderr: String) -> String? {
        guard let line = stderr.split(whereSeparator: \.isNewline).first(where: { !$0.allSatisfy(\.isWhitespace) }) else {
            return nil
        }
        let cleaned = String(line.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f && !(0x80...0x9f).contains($0.value) })
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(240))
    }

    func revert() async {
        guard let previousModelID,
              let row = rows.first(where: { modelIdentityKey($0.id) == modelIdentityKey(previousModelID) }) else {
            statusLine = String(localized: "Revert unavailable: the previous model is no longer supported or listed.", comment: "Revert guard")
            return
        }
        guard canRevert else {
            statusLine = String(localized: "Revert unavailable: the previous model is not currently eligible for a live switch.", comment: "Revert eligibility guard")
            return
        }
        await switchTo(row, operationName: "revert")
    }

    private func updatePeerEvidence(_ peer: MalibuModelPeerEvidence) {
        peerEvidence = peer
        peerObservationFresh = peer.isFresh()
        peerLeaseTask?.cancel()
        guard peerObservationFresh,
              let observedAt = peer.observedAt,
              let validForMS = peer.observationValidForMS else { return }
        let expiry = observedAt.addingTimeInterval(TimeInterval(validForMS) / 1_000)
        let delay = max(0, expiry.timeIntervalSinceNow)
        peerLeaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.peerEvidence.observedAt == observedAt else { return }
            self.peerObservationFresh = false
            if self.operation == .idle, self.listState == .ready {
                self.statusLine = String(localized: "Provider status is stale. Refresh the provider before switching models.", comment: "Stale model peer status")
            }
        }
    }

    private func commitSuccessfulSwitch(_ pending: PendingSwitch) {
        pendingSwitch = nil
        // Rows are blocked until the next projection; read it on the next status.
        catalogBackgroundRefreshNotBefore = nil
        currentModelID = pending.targetModelID
        previousModelID = pending.fromModelID
        previousModelAt = Date()
        statusLine = pending.operationName == "revert"
            ? String(localized: "Model reverted successfully.", comment: "Model activity status")
            : String(localized: "Model switched successfully.", comment: "Model activity status")
        operation = .idle
        appendHistory(ModelActivityEntry(
            id: UUID(),
            timestamp: Date(),
            operation: pending.operationName,
            fromModelID: pending.fromModelID,
            toModelID: pending.targetModelID,
            outcome: "success",
            reason: nil
        ))
        rows = rows.map { $0.reclassified(currentModelID: currentModelID, warmSwapAvailable: true) }.sortedForDisplay()
        saveState()
    }

    func startBackgroundCheckIfEligible(thermalState: MalibuThermalState?) async {
        guard backgroundRecommendationsEnabled else {
            recommendationLine = String(localized: "Skipped: background recommendations are stopped in Settings.", comment: "Recommendation skip reason")
            return
        }
        guard recommendationCapabilityAvailable else {
            recommendationLine = recommendationStatus
            return
        }
        guard operation == .idle else {
            recommendationLine = String(localized: "Skipped: another model operation is active.", comment: "Recommendation skip reason")
            return
        }
        guard recommendation == nil else { return }
        let now = Date()
        guard recommendationSchedule.isEligible(at: now) else {
            if let next = [recommendationSchedule.nextEligibleAt, recommendationSchedule.snoozedUntil]
                .compactMap({ $0 }).max() {
                recommendationLine = String(localized: "Next background recommendation check after \(next.formatted(date: .abbreviated, time: .shortened)).", comment: "Recommendation next check")
            }
            return
        }
        let power = powerMonitor.sample()
        guard Self.backgroundSafetyAllows(power: power, thermalState: thermalState, now: now) else {
            let powerAge = now.timeIntervalSince(power.observedAt)
            let powerSafe = power.state == .external && powerAge >= 0 && powerAge <= 10
            recommendationLine = powerSafe
                ? String(localized: "Skipped: thermal pressure is too high for a background check.", comment: "Recommendation skip reason")
                : String(localized: "Skipped: background recommendations require external power.", comment: "Recommendation skip reason")
            return
        }
        operation = .checkingRecommendation(phase: "planning")
        backgroundCheckSafetyCancelled = false
        recommendationLine = String(localized: "Checking installed models for a recommendation…", comment: "Recommendation check status")
        var transcript = MalibuRecommendationCheckTranscript()
        var invalidFrame = false
        var document: MalibuRecommendationDocument?
        var documentData: Data?
        let safetyTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                guard case .checkingRecommendation = self.operation else { return }
                let power = self.powerMonitor.sample()
                let thermal = MalibuThermalState(processInfoState: ProcessInfo.processInfo.thermalState)
                let powerSafe = power.state == .external
                    && power.observedAt.timeIntervalSinceNow <= 0
                    && Date().timeIntervalSince(power.observedAt) <= 10
                guard powerSafe, thermal == .nominal || thermal == .fair else {
                    self.backgroundCheckSafetyCancelled = true
                    self.cli.cancelCurrentOperation()
                    return
                }
            }
        }
        defer { safetyTask.cancel() }
        do {
            let result = try await cli.run(
                arguments: Self.backgroundRecommendationArguments(
                    configURL: paths.configFile,
                    isolatedCacheRoot: paths.appSupport.appendingPathComponent("RecommendationChecks", isDirectory: true)
                ),
                peer: peerEvidence,
                priority: .background,
                onLine: { [weak self] line in
                    guard let self, let data = line.data(using: .utf8) else { return }
                    if let event = try? JSONDecoder().decode(MalibuRecommendationCheckEvent.self, from: data) {
                        do {
                            if event.type == "completed", document == nil {
                                throw MalibuRecommendationError.invalidCheckEvent
                            }
                            try transcript.consume(event)
                            let checked = try event.validatedForBackground()
                            if let phase = checked.phase {
                                self.operation = .checkingRecommendation(phase: phase)
                                self.recommendationLine = self.localizedRecommendationCheckPhase(phase)
                            }
                        } catch {
                            invalidFrame = true
                        }
                        return
                    }
                    if let decoded = try? JSONDecoder().decode(MalibuRecommendationDocument.self, from: data) {
                        do {
                            guard document == nil, transcript.terminalType == nil else {
                                throw MalibuRecommendationError.invalidCheckEvent
                            }
                            document = try decoded.validated()
                            documentData = data
                        } catch {
                            invalidFrame = true
                        }
                        return
                    }
                    invalidFrame = true
                }
            )
            guard result.exitCode == 0,
                  transcript.terminalType == "completed",
                  !invalidFrame,
                  !backgroundCheckSafetyCancelled,
                  let document else {
                throw MalibuRecommendationError.invalidDocument
            }
            recommendationSchedule.recordSuccess(at: now)
            if let target = document.recommendedModel,
               !Self.recommendationTargetIsCurrent(target, currentModelID: currentModelID),
               rows.contains(where: { modelIdentityKey($0.id) == modelIdentityKey(target) && $0.weightsPresentLocally }),
               let identity = document.identity(currentModelID: currentModelID),
               !recommendationSchedule.suppresses(identity: identity, at: now) {
                recommendation = document
                recommendationJSON = documentData
                // Recommendation payloads intentionally remain in memory. Recheck after an
                // app restart instead of suppressing the prompt for a day with no restorable card.
                recommendationSchedule.nextEligibleAt = nil
                recommendationLine = String(localized: "Recommended installed model: \(target)", comment: "Recommendation available")
                MalibuAccessibility.announce(String(localized: "A new installed model recommendation is available for \(target).", comment: "Recommendation VoiceOver announcement"))
            } else {
                recommendation = document.hasVisibleWhyNotFeedback ? document : nil
                recommendationJSON = nil
                if let identity = document.identity(currentModelID: currentModelID),
                   recommendationSchedule.suppresses(identity: identity, at: now) {
                    recommendationLine = String(localized: "The current recommendation is hidden until its inputs change or the 24-hour snooze ends.", comment: "Recommendation identity snoozed")
                } else if document.hasVisibleWhyNotFeedback {
                    recommendationLine = String(localized: "Checked installed models; no installed model is recommended right now.", comment: "No recommendation with explanation result")
                } else {
                    recommendationLine = String(localized: "Checked installed models; no new recommendation is available.", comment: "No recommendation result")
                }
            }
            operation = .idle
            saveState()
        } catch {
            if backgroundCheckSafetyCancelled {
                recommendationSchedule.nextEligibleAt = now.addingTimeInterval(60 * 60)
                recommendation = nil
                recommendationJSON = nil
                operation = .idle
                recommendationLine = String(localized: "Recommendation check deferred because power or thermal conditions changed.", comment: "Recommendation safety deferral")
                saveState()
                return
            }
            recommendationSchedule.recordFailure(at: now)
            recommendation = nil
            recommendationJSON = nil
            operation = .idle
            if let next = recommendationSchedule.nextEligibleAt {
                recommendationLine = String(localized: "Recommendation check failed. Malibu will retry after \(next.formatted(date: .abbreviated, time: .shortened)).", comment: "Recommendation retry status")
            } else {
                recommendationLine = String(localized: "Recommendation check failed.", comment: "Recommendation failure status")
            }
            saveState()
        }
    }

    static func backgroundRecommendationArguments(configURL: URL, isolatedCacheRoot: URL) -> [String] {
        [
            "autotune", "--recommend", "--json", "--check-only", "--progress-json",
            "--installed-only", "--isolated-cache-root", isolatedCacheRoot.path,
            "--no-submit-hardware-evidence", "--config", configURL.path,
        ]
    }

    nonisolated static func backgroundSafetyAllows(
        power: MalibuPowerSample,
        thermalState: MalibuThermalState?,
        now: Date
    ) -> Bool {
        let powerAge = now.timeIntervalSince(power.observedAt)
        return power.state == .external
            && powerAge >= 0
            && powerAge <= 10
            && (thermalState == .nominal || thermalState == .fair)
    }

    func adoptRecommendation() async {
        guard canAdoptRecommendation,
              let recommendation,
              let target = recommendation.recommendedModel,
              let recommendationJSON else { return }
        let from = currentModelID
        var transcript = MalibuModelAdoptionTranscript()
        var invalidFrame = false
        operation = .adoptingRecommendation(target: target, phase: "validating")
        statusLine = String(localized: "Validating recommendation…", comment: "Adoption progress")
        do {
            let result = try await cli.run(
                arguments: [
                    "models", "adopt-recommendation", "--json",
                    "--recommendation-json", "-",
                    "--config", paths.configFile.path,
                    "--ctl-socket-path", paths.controlSocket.path,
                ],
                peer: peerEvidence,
                stdinData: recommendationJSON + Data("\n".utf8),
                priority: .interactive,
                onLine: { [weak self] line in
                    guard let self, let data = line.data(using: .utf8) else {
                        invalidFrame = true
                        return
                    }
                    do {
                        let decoded = try JSONDecoder().decode(MalibuModelAdoptionEvent.self, from: data)
                        try transcript.consume(decoded, target: target)
                        if let phase = decoded.phase {
                            self.operation = .adoptingRecommendation(target: target, phase: phase)
                            self.statusLine = self.localizedAdoptionPhase(phase, rollbackState: decoded.rollbackState)
                            MalibuAccessibility.announce(self.statusLine)
                        }
                    } catch {
                        invalidFrame = true
                    }
                }
            )
            guard result.exitCode == 0,
                  !invalidFrame,
                  transcript.terminalEvent?.type == "completed" else {
                let rollback = transcript.terminalEvent?.rollbackState
                let reason: String
                switch rollback {
                case "rollback_failed":
                    reason = String(localized: "Adoption reached the provider, but configuration recovery needs repair. The recommended model may already be active; Malibu will refresh live status before more model actions.", comment: "Adoption rollback failure")
                case "rolled_back":
                    reason = String(localized: "Recommendation adoption failed; provider configuration was rolled back.", comment: "Adoption rolled back")
                default:
                    reason = String(localized: "Recommendation adoption could not be verified. The provider's current model remains visible.", comment: "Adoption unverified")
                }
                recordFailure(operation: "adopt", from: from, to: target, reason: reason)
                return
            }
            pendingSwitch = PendingSwitch(operationName: "adopt", fromModelID: from, targetModelID: target)
            self.recommendation = nil
            self.recommendationJSON = nil
            operation = .reconciling(target: target)
            statusLine = String(localized: "Recommendation adopted. Confirming the live model…", comment: "Adoption reconciliation")
            saveState()
        } catch {
            recordFailure(operation: "adopt", from: from, to: target, reason: safeOperationError(error))
        }
    }

    private func localizedRecommendationCheckPhase(_ phase: String) -> String {
        switch phase {
        case "benchmarking": return String(localized: "Benchmarking installed models…", comment: "Recommendation progress")
        case "preparing": return String(localized: "Preparing installed model checks…", comment: "Recommendation progress")
        default: return String(localized: "Checking installed models for a recommendation…", comment: "Recommendation progress")
        }
    }

    private func localizedAdoptionPhase(_ phase: String, rollbackState: String?) -> String {
        if rollbackState == "rollback_failed" {
            return String(localized: "Configuration recovery needs repair. The recommended model may already be active; refreshing live status…", comment: "Adoption rollback failure")
        }
        switch phase {
        case "config_backup": return String(localized: "Backing up provider configuration…", comment: "Adoption progress")
        case "config_apply": return String(localized: "Applying recommendation…", comment: "Adoption progress")
        case "switch_loading": return String(localized: "Loading recommended model…", comment: "Adoption progress")
        case "switch_draining": return String(localized: "Finishing current request…", comment: "Adoption progress")
        case "config_verify": return String(localized: "Verifying model and configuration…", comment: "Adoption progress")
        case "rollback": return String(localized: "Restoring previous provider configuration…", comment: "Adoption progress")
        case "completed": return String(localized: "Recommendation adopted.", comment: "Adoption completed")
        default: return String(localized: "Validating recommendation…", comment: "Adoption progress")
        }
    }

    private func consumeSwitchEvent(_ line: String, target: String) {
        guard let data = line.data(using: .utf8),
              let event = try? JSONDecoder().decode(MalibuModelSwitchEvent.self, from: data),
              event.schemaVersion == "model_switch_event.v1",
              UUID(uuidString: event.transactionID) != nil,
              isSafeModelID(event.targetModelID),
              event.targetModelID == target,
              event.elapsedMS >= 0,
              event.cancellable == false,
              event.cooldownSecondsRemaining == nil || event.cooldownSecondsRemaining! >= 0,
              ["requested", "loading", "draining", "loaded", "failed"].contains(event.phase)
        else { return }

        guard terminalSwitchTransactionID != event.transactionID else { return }

        if event.type == "accepted" {
            guard event.phase == "requested", activeSwitchTransactionID == nil else { return }
            activeSwitchTransactionID = event.transactionID
        } else if event.type == "terminal",
                  event.phase == "failed",
                  activeSwitchTransactionID == nil {
            observedTerminalLoaded = false
            terminalSwitchTransactionID = event.transactionID
        } else {
            guard ["progress", "terminal"].contains(event.type),
                  activeSwitchTransactionID == event.transactionID else { return }
            if event.type == "terminal" {
                guard event.phase == "loaded" || event.phase == "failed" else { return }
                observedTerminalLoaded = event.phase == "loaded"
                terminalSwitchTransactionID = event.transactionID
            }
        }
        if let seconds = event.cooldownSecondsRemaining, seconds > 0 {
            beginCooldown(seconds: seconds)
        }
        if event.phase == "failed" {
            lastSwitchEventReason = event.reason
        }
        touchSwitchWatchdog()
        operation = .switching(target: target, phase: event.phase, elapsedMS: event.elapsedMS)
        switch event.phase {
        case "loading":
            statusLine = String(localized: "Loading target model…", comment: "Model switch progress")
            MalibuAccessibility.announce(statusLine)
        case "draining":
            statusLine = String(localized: "Finishing current request…", comment: "Model switch progress")
            MalibuAccessibility.announce(statusLine)
        case "loaded":
            statusLine = String(localized: "Model switched.", comment: "Model switch progress")
            MalibuAccessibility.announce(statusLine)
        case "failed":
            statusLine = localizedSwitchReason(event.reason)
            MalibuAccessibility.announce(statusLine)
        default:
            break
        }
    }

    private func startSwitchWatchdog() {
        switchWatchdogTask?.cancel()
        switchWatchdogTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {
                return
            }
            guard let self, case .switching = self.operation else { return }
            self.statusLine = String(localized: "Still working; the provider is finishing this switch. You can close this window and continue monitoring.", comment: "Stalled model switch status")
            MalibuAccessibility.announce(self.statusLine)
        }
    }

    private func touchSwitchWatchdog() {
        guard case .switching = operation else { return }
        startSwitchWatchdog()
    }

    private func cancelSwitchWatchdog() {
        switchWatchdogTask?.cancel()
        switchWatchdogTask = nil
    }

    private func beginCooldown(seconds: Int) {
        cooldownTask?.cancel()
        cooldownUntil = Date().addingTimeInterval(TimeInterval(seconds))
        cooldownSecondsRemaining = seconds
        cooldownTask = Task { @MainActor [weak self] in
            while let self, let until = self.cooldownUntil {
                let remaining = max(0, Int(ceil(until.timeIntervalSinceNow)))
                self.cooldownSecondsRemaining = remaining == 0 ? nil : remaining
                if remaining == 0 {
                    self.cooldownUntil = nil
                    if case .cooldown = self.operation {
                        self.operation = .idle
                    }
                    break
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func decodeList(_ stdout: String) throws -> MalibuModelsListDocument {
        let lines = stdout.split(whereSeparator: \.isNewline).filter { !$0.isEmpty }
        guard lines.count == 1,
              let data = lines[0].data(using: .utf8) else {
            throw ModelManagementError.invalidCatalog
        }
        return try JSONDecoder().decode(MalibuModelsListDocument.self, from: data)
    }

    private func decodeCatalogEconomics(_ stdout: String) throws -> MalibuModelCatalogEconomicsDocument {
        let lines = stdout.split(whereSeparator: \.isNewline).filter { !$0.isEmpty }
        guard lines.count == 1,
              let data = lines[0].data(using: .utf8) else {
            throw ModelManagementError.invalidCatalog
        }
        // Reject ambiguous input with duplicate object keys before decoding: the
        // closed-schema decoder rejects unknown keys but Foundation silently keeps
        // one value for a duplicated known key, which could smuggle conflicting
        // trusted-economics values into a rendered row.
        try MalibuStrictJSON.rejectDuplicateKeys(data)
        return try JSONDecoder().decode(MalibuModelCatalogEconomicsDocument.self, from: data)
    }

    private func operationFailureReason(from result: ModelCLIResult) -> String {
        if let lastSwitchEventReason, !lastSwitchEventReason.isEmpty {
            return localizedSwitchReason(lastSwitchEventReason)
        }
        let reason = result.stderr
            .split(whereSeparator: \.isNewline)
            .last.map(String.init)?.lowercased() ?? ""
        if reason.contains("cooldown") { return localizedSwitchReason("cooldown") }
        if reason.contains("already loading") || reason.contains("in progress") {
            return localizedSwitchReason("loading_in_progress")
        }
        if reason.contains("not in --supported") { return localizedSwitchReason("not_in_supported_models") }
        if reason.contains("ram") || reason.contains("fit") { return localizedSwitchReason("ram_unfit") }
        return localizedSwitchReason(nil)
    }

    private func safeOperationError(_ error: Swift.Error) -> String {
        if case MalibuModelCLI.Error.executableUnavailable = error {
            return String(localized: "The managed provider CLI is unavailable. Update or repair provider software to enable model controls.", comment: "Model feature CLI unavailable")
        }
        return String(localized: "The provider model operation could not start.", comment: "Safe model operation launch failure")
    }

    private func localizedSwitchReason(_ code: String?) -> String {
        switch code {
        case "cooldown": return String(localized: "Switch unavailable while the provider cooldown expires.", comment: "Model switch cooldown reason")
        case "loading_in_progress": return String(localized: "Another model switch is already in progress.", comment: "Model switch busy reason")
        case "not_in_supported_models": return String(localized: "The provider does not support this model.", comment: "Model switch unsupported reason")
        case "ram_unfit": return String(localized: "This model does not pass the current memory fit check.", comment: "Model switch memory reason")
        case "fit_unknown": return String(localized: "The provider could not verify this model's memory fit.", comment: "Model switch unknown fit reason")
        case "invalid_ack": return String(localized: "The provider returned an invalid switch response.", comment: "Model switch protocol reason")
        default: return String(localized: "Provider rejected the model switch.", comment: "Model switch failure")
        }
    }

    private func recordFailure(operation operationName: String, from: String?, to: String, reason: String) {
        cancelSwitchWatchdog()
        let safeReason = String(reason.prefix(240))
        if let seconds = cooldownSecondsRemaining, seconds > 0 {
            self.operation = .cooldown(target: to, secondsRemaining: seconds)
            statusLine = String(localized: "Switch unavailable for \(seconds) seconds while the provider cooldown expires.", comment: "Model switch cooldown")
        } else {
            self.operation = .failed(safeReason)
            statusLine = safeReason
        }
        appendHistory(ModelActivityEntry(
            id: UUID(),
            timestamp: Date(),
            operation: operationName,
            fromModelID: from,
            toModelID: to,
            outcome: "failed",
            reason: safeReason
        ))
        saveState()
    }

    private func appendHistory(_ entry: ModelActivityEntry) {
        history = Array((history + [entry]).suffix(20))
    }

    private func saveState() {
        let state = ModelManagementPersistedState(
            previousModelID: previousModelID,
            previousModelAt: previousModelAt,
            history: history,
            backgroundRecommendationsEnabled: backgroundRecommendationsEnabled,
            recommendationSchedule: recommendationSchedule
        )
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: "malibu.model-management.state")
        }
    }
}

private func modelIdentityKey(_ modelID: String) -> String {
    modelID.lowercased(with: nil)
}

enum ModelManagementError: LocalizedError {
    case invalidCatalog
    case listTimedOut

    var errorDescription: String? {
        switch self {
        case .invalidCatalog:
            return String(localized: "The provider returned an invalid model catalog. Model actions are disabled until the provider is updated.", comment: "Invalid model catalog")
        case .listTimedOut:
            return String(localized: "The provider did not answer in time.", comment: "Model list timed out")
        }
    }
}

enum MalibuAccessibility {
    @MainActor
    static func announce(_ message: String) {
        NSAccessibility.post(
            element: NSApp,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSNumber(value: 90),
            ]
        )
    }
}

struct MalibuModelRow: Identifiable, Equatable, Sendable {
    enum Category: String, Sendable {
        case current
        case ready
        case networkCatalog
        case needsPreparation
        case blocked
    }

    enum Action: Equatable, Sendable {
        case none
        case switchModel
        case evaluate
        /// SPEC-044-R014: a confirmed catalog download.
        case download
    }

    struct EvaluateTransaction: Equatable, Sendable {
        let transactionID: String
        let timeoutSeconds: Int
    }

    /// SPEC-044-R014-3: the typed `prepare_model` catalog download.
    struct DownloadTransaction: Equatable, Sendable {
        let transactionID: String
        let timeoutSeconds: Int
        let estimatedBytes: Int64
    }

    let id: String
    let displayID: String
    /// The projection's `model_key`: the signed catalog key for catalog rows.
    let modelKey: String
    /// A signed catalog model (SPEC-044-R013 item 1): a trusted catalog row,
    /// a catalog-only row, or a local candidate with a verified catalog key.
    let isSignedCatalogEntry: Bool
    /// SPEC-044-R014-1: a catalog-only row (no local candidate).
    let isCatalogOnly: Bool
    let downloadTransaction: DownloadTransaction?
    /// The model id `models warm load` accepts: a Hugging Face id whose
    /// weights are on this Mac. nil for other local runtimes' models and for
    /// rows Malibu cannot read.
    let warmLoadModelID: String?
    // The coordinator-verified catalog identity (catalog model key) for a
    // trusted-economics network-catalog row. displayID is the provider-REPORTED
    // name and must never be presented as catalog-verified; when this is set the
    // UI shows it as the authoritative catalog identity so provider-reported text
    // cannot masquerade as verified. nil for rows without trusted catalog
    // economics.
    let catalogVerifiedModelKey: String?
    // Non-blocking "no provider credit yet" disclosure for a trusted-economics
    // row that is not settlement_capable (e.g. catalog_priced). It is rendered
    // beside the rates regardless of whether the row is switchable / actionable,
    // so a switchable catalog_priced row can never show rates without the
    // non-earning caveat. nil for settlement_capable and non-economics rows.
    let nonEarningDisclosure: String?
    var category: Category
    let state: String
    let weightsPresentLocally: Bool
    let fit: String
    let estimatedGB: Double?
    let economicsState: String?
    let admissionState: String?
    let admissionSource: String?
    let earningPathClass: String?
    let guidanceNextAction: String?
    let admissionStateLabel: String?
    let admissionStateMeaning: String?
    let evaluateTransaction: EvaluateTransaction?
    let providerPromptPayoutUSDPerMillionTokens: Double?
    let providerCompletionPayoutUSDPerMillionTokens: Double?
    let demandRank: Int?
    /// Provider share of the catalog rate, in basis points; trusted rows only.
    let providerShareBPS: Int?
    /// Providers ready to serve this model on the network; trusted rows only.
    let readyProviderCount: Int?
    /// SPEC-044-R005 tie-break inputs; trusted rows only.
    let supplyDeficitScore: Double?
    let demandWeight: Double?
    /// SPEC-044-R005 canonical row identity: tag and value, each prefixed by
    /// its unsigned 32-bit big-endian UTF-8 byte length.
    let canonicalIdentity: [UInt8]
    let warningCodes: [String]
    /// SPEC-044-R015: the declared context window, from the projection only.
    let contextLength: Int?
    /// SPEC-044-R015: capability badges, from the projection only.
    let capabilities: [MalibuModelCapability]
    var action: Action
    var blockReason: String?

    /// `loadedBesideCurrent`: the row is a model loaded beside the current
    /// one, classified like any other row, not as the current model.
    init(row: MalibuModelsListDocument.Row, currentModelID: String?, warmSwapAvailable: Bool, loadedBesideCurrent: Bool = false) {
        id = row.actionModelID
        displayID = row.displayID
        modelKey = row.actionModelID
        isSignedCatalogEntry = false
        isCatalogOnly = false
        downloadTransaction = nil
        warmLoadModelID = Self.warmLoadModelID(row.actionModelID, weightsPresentLocally: row.weightsPresentLocally)
        catalogVerifiedModelKey = nil
        nonEarningDisclosure = nil
        state = row.state
        weightsPresentLocally = row.weightsPresentLocally
        fit = row.fit ?? "unknown"
        estimatedGB = row.estimatedGB
        economicsState = nil
        admissionState = nil
        admissionSource = nil
        earningPathClass = nil
        guidanceNextAction = nil
        admissionStateLabel = nil
        admissionStateMeaning = nil
        evaluateTransaction = nil
        providerPromptPayoutUSDPerMillionTokens = nil
        providerCompletionPayoutUSDPerMillionTokens = nil
        demandRank = nil
        providerShareBPS = nil
        readyProviderCount = nil
        supplyDeficitScore = nil
        demandWeight = nil
        canonicalIdentity = Self.canonicalIdentity(tag: "catalog", value: row.actionModelID)
        warningCodes = []
        contextLength = nil
        capabilities = []
        if row.modelID == currentModelID || (row.state == "warm" && !loadedBesideCurrent) {
            category = .current
            action = .none
            blockReason = nil
        } else if !warmSwapAvailable {
            category = .blocked
            action = .none
            blockReason = String(localized: "Warm swap is unavailable while the provider is offline.", comment: "Model row guard")
        } else if !row.weightsPresentLocally {
            category = .needsPreparation
            action = .none
            blockReason = String(localized: "Weights are not installed locally. Evaluation requires explicit preparation.", comment: "Model row guard")
        } else if row.fit == "fits" {
            category = .ready
            action = .switchModel
            blockReason = nil
        } else {
            category = .blocked
            action = .none
            blockReason = String(localized: "This model does not pass the current memory fit check.", comment: "Model row guard")
        }
    }

    init?(
        economics row: MalibuModelCatalogEconomicsDocument.Row,
        currentModelID: String?,
        warmSwapAvailable: Bool
    ) {
        let projectedID = row.actionModelID ?? row.modelKey
        id = projectedID
        displayID = row.displayModelID
        modelKey = row.modelKey
        let catalogOnly = MalibuModelCatalogEconomicsDocument.isCatalogOnlyRow(row)
        isCatalogOnly = catalogOnly
        warmLoadModelID = Self.warmLoadModelID(row.servedModelID, weightsPresentLocally: row.weightsPresentLocally)
        catalogVerifiedModelKey = (row.economicsState == "trusted" && row.admission.catalogEconomicsPermitted)
            ? row.modelKey
            : nil
        let isCandidateWithCatalogKey = row.actionModelID.map { $0.hasPrefix("byom_") && $0 != row.modelKey } == true
            && !row.warningCodes.contains("admission_state_missing")
        isSignedCatalogEntry = catalogVerifiedModelKey != nil || catalogOnly || isCandidateWithCatalogKey
        let isCatalogReference = row.economicsState == "catalog_reference" && catalogOnly
        let showsRates = row.economicsState == "trusted" || isCatalogReference
        if isCatalogReference {
            nonEarningDisclosure = String(localized: "Network catalog rate. This Mac is not earning it yet.", comment: "Not-earning caveat beside a catalog-only model's catalog rate")
        } else if row.economicsState == "trusted" && !row.admission.settlementCapable {
            nonEarningDisclosure = String(localized: "No provider credit yet; catalog and receipt checks are still required.", comment: "Non-earning disclosure beside catalog rates for a non-settlement row")
        } else {
            nonEarningDisclosure = nil
        }
        downloadTransaction = MalibuModelCatalogEconomicsDocument.isCatalogDownloadRow(row)
            ? row.prepareAction.transactionID.flatMap { transactionID in
                guard UUID(uuidString: transactionID) != nil,
                      let timeout = row.prepareAction.actionTimeoutSeconds,
                      let bytes = row.prepareAction.estimatedBytes else { return nil }
                return DownloadTransaction(transactionID: transactionID, timeoutSeconds: timeout, estimatedBytes: bytes)
            }
            : nil
        state = row.runtimeState
        weightsPresentLocally = row.weightsPresentLocally
        fit = Self.displayFit(row.fit)
        estimatedGB = row.estimatedGB
        economicsState = row.economicsState
        admissionState = row.admission.state
        admissionSource = row.admission.source
        earningPathClass = row.providerGuidance.earningPathClass
        guidanceNextAction = row.providerGuidance.nextAction
        admissionStateLabel = Self.admissionStateLabel(
            state: row.admission.state,
            source: row.admission.source,
            settlementCapable: row.admission.settlementCapable
        )
        admissionStateMeaning = Self.admissionStateMeaning(
            state: row.admission.state,
            source: row.admission.source,
            settlementCapable: row.admission.settlementCapable
        )
        evaluateTransaction = Self.evaluateTransaction(from: row.evaluateAction)
        warningCodes = row.warningCodes
        contextLength = row.contextLength
        capabilities = MalibuModelFacts.capabilities(row.capabilities)
        demandRank = showsRates ? row.demandRank : nil
        providerShareBPS = showsRates ? row.providerShareBPS : nil
        readyProviderCount = showsRates ? row.readyProviderCount : nil
        supplyDeficitScore = showsRates ? row.supplyDeficitScore : nil
        demandWeight = showsRates ? row.demandWeight : nil
        canonicalIdentity = Self.canonicalIdentity(row)
        providerPromptPayoutUSDPerMillionTokens = showsRates
            ? row.providerPromptPayoutUSDPerMillionTokens
            : nil
        providerCompletionPayoutUSDPerMillionTokens = showsRates
            ? row.providerCompletionPayoutUSDPerMillionTokens
            : nil

        let hasTrustedEconomics = row.economicsState == "trusted" && row.admission.catalogEconomicsPermitted
        let switchAvailable = hasTrustedEconomics && Self.actionIsAvailable(
            row.switchAction,
            kind: "switch_model",
            actionModelID: row.actionModelID
        )
        let isCurrent = row.isCurrent || currentModelID.map { modelIdentityKey($0) == modelIdentityKey(projectedID) } == true
        let evaluateAction = (row.actionModelID != nil && evaluateTransaction != nil) ? MalibuModelRow.Action.evaluate : MalibuModelRow.Action.none

        if isCurrent || row.runtimeState == "current" {
            category = .current
            action = .none
            blockReason = nil
        } else if catalogOnly {
            // SPEC-044-R014: a signed catalog model that is not on this Mac.
            if downloadTransaction != nil {
                category = .needsPreparation
                action = .download
                blockReason = String(localized: "Not on this Mac yet. Download it to serve it here.", comment: "Catalog-only row with a download")
            } else if row.fit == "does_not_fit" {
                category = .blocked
                action = .none
                blockReason = String(localized: "Needs more memory than this Mac has.", comment: "Catalog-only row that does not fit")
            } else if MalibuModelCatalogEconomicsDocument.isLegacyCatalogOnlySentinel(row) {
                category = .needsPreparation
                action = .none
                blockReason = String(localized: "Not on this Mac. Update the provider software to download it from Malibu.", comment: "Catalog-only row from an older provider CLI")
            } else {
                category = .needsPreparation
                action = .none
                blockReason = String(localized: "Not on this Mac. The signed catalog has no verified download for it yet.", comment: "Catalog-only row without a verified download")
            }
        } else if switchAvailable, warmSwapAvailable, row.weightsPresentLocally, row.fit == "fits" {
            category = .ready
            action = .switchModel
            blockReason = nil
        } else if row.runtimeState == "needs_preparation" || !row.weightsPresentLocally {
            category = .needsPreparation
            action = evaluateAction
            blockReason = Self.rowReason(row) ?? String(localized: "Needs preparation through the provider CLI before it can be used here.", comment: "Model row guard")
        } else if hasTrustedEconomics, row.fit != "does_not_fit" {
            category = .networkCatalog
            action = evaluateAction
            blockReason = row.admission.settlementCapable
                ? nil
                : String(localized: "Catalog rate only. Final provider credit still requires settlement-capable route and receipt checks.", comment: "Catalog row settlement guard")
        } else {
            category = .blocked
            action = evaluateAction
            blockReason = Self.rowReason(row) ?? String(localized: "Network catalog rate unavailable for this row.", comment: "Catalog row unavailable")
        }
    }

    private static func evaluateTransaction(from action: MalibuModelCatalogEconomicsDocument.Action) -> EvaluateTransaction? {
        guard action.available,
              action.transactionKind == "evaluate_model",
              let transactionID = action.transactionID,
              let timeout = action.actionTimeoutSeconds,
              !action.requiresConfirmation,
              (1...10).contains(timeout),
              UUID(uuidString: transactionID) != nil else {
            return nil
        }
        return EvaluateTransaction(transactionID: transactionID, timeoutSeconds: timeout)
    }

    fileprivate init?(
        unsupportedEconomics row: MalibuModelCatalogEconomicsDocument.Row,
        currentModelID: String?
    ) {
        let projectedID = row.actionModelID.flatMap { isSafeModelID($0) ? $0 : nil } ?? row.modelKey
        guard isSafeModelID(row.modelKey),
              isSafeModelID(row.servedModelID),
              isSafeModelID(projectedID),
              isSafeDisplayID(row.displayModelID) else { return nil }

        id = projectedID
        displayID = row.displayModelID
        modelKey = row.modelKey
        isSignedCatalogEntry = false
        isCatalogOnly = false
        downloadTransaction = nil
        warmLoadModelID = nil
        catalogVerifiedModelKey = nil
        nonEarningDisclosure = nil
        state = row.runtimeState
        weightsPresentLocally = row.weightsPresentLocally
        fit = Self.displayFit(row.fit)
        estimatedGB = row.estimatedGB
        economicsState = "blocked"
        admissionState = row.admission.state
        admissionSource = nil
        earningPathClass = nil
        guidanceNextAction = nil
        admissionStateLabel = nil
        admissionStateMeaning = nil
        evaluateTransaction = nil
        providerPromptPayoutUSDPerMillionTokens = nil
        providerCompletionPayoutUSDPerMillionTokens = nil
        demandRank = nil
        providerShareBPS = nil
        readyProviderCount = nil
        supplyDeficitScore = nil
        demandWeight = nil
        canonicalIdentity = Self.canonicalIdentity(row)
        warningCodes = ["projection_unsupported"]
        contextLength = nil
        capabilities = []
        action = .none
        if currentModelID.map({ modelIdentityKey($0) == modelIdentityKey(projectedID) }) == true || row.isCurrent {
            category = .current
            blockReason = String(localized: "This Mac is serving this model. Update Malibu to see its catalog details.", comment: "Unsupported current catalog row")
        } else {
            category = .blocked
            // The row failed validation, so nothing on it is trusted for an
            // action; the plain reason uses only local facts.
            if row.fit == "does_not_fit" {
                blockReason = String(localized: "Needs more memory than this Mac has.", comment: "Unsupported catalog row that does not fit")
            } else if !row.weightsPresentLocally {
                blockReason = String(localized: "Not on this Mac, and Malibu can't read this model's catalog details. Update Malibu or the provider software.", comment: "Unsupported catalog row not on this Mac")
            } else {
                blockReason = String(localized: "Malibu can't read this model's catalog details. Update Malibu or the provider software.", comment: "Unsupported catalog row")
            }
        }
    }

    private static func warmLoadModelID(_ reference: String, weightsPresentLocally: Bool) -> String? {
        guard weightsPresentLocally,
              !reference.hasPrefix("-"),
              !reference.contains(":"),
              reference.split(separator: "/").count == 2 else { return nil }
        return reference
    }

    static func canonicalIdentity(_ row: MalibuModelCatalogEconomicsDocument.Row) -> [UInt8] {
        row.actionModelID.map { canonicalIdentity(tag: "candidate", value: $0) }
            ?? canonicalIdentity(tag: "catalog", value: row.modelKey)
    }

    static func canonicalIdentity(tag: String, value: String) -> [UInt8] {
        func prefixed(_ text: String) -> [UInt8] {
            let bytes = Array(text.utf8)
            let length = UInt32(bytes.count)
            return [UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)] + bytes
        }
        return prefixed(tag) + prefixed(value)
    }

    var categoryLabel: String {
        switch category {
        case .current: return String(localized: "Current", comment: "Model category")
        case .ready: return String(localized: "Ready to switch", comment: "Model category")
        case .networkCatalog: return String(localized: "Network catalog", comment: "Model category")
        case .needsPreparation: return String(localized: "Not downloaded", comment: "Model category")
        case .blocked: return String(localized: "Blocked", comment: "Model category")
        }
    }

    var earningVerdict: String? {
        if isCatalogOnly {
            return String(localized: "Not earning on this Mac — the model isn't downloaded", comment: "Earning verdict for a signed catalog model that is not on this Mac")
        }
        guard let earningPathClass else { return nil }
        switch earningPathClass {
        case "settlement_capable":
            return String(localized: "Eligible to earn on qualifying settled requests", comment: "BYOM earning verdict")
        case "not_earning_yet_catalog_or_receipt_path_exists":
            return String(localized: "Not earning yet — \(nextActionLabel ?? "")", comment: "BYOM not-earning verdict and next action")
        case "no_earning_path_in_v0_1":
            return String(localized: "Can't earn in this release", comment: "BYOM no earning path verdict")
        case "local_inventory_only":
            return String(localized: "Local only — not offered to the network", comment: "BYOM local inventory verdict")
        case "pool_attested_earning":
            return nil
        default:
            return nil
        }
    }

    /// #1816: a coordinator-backed offer the provider can withdraw.
    var canWithdraw: Bool {
        guard admissionSource == "coordinator", let admissionState else { return false }
        return [
            "offer_submitted", "sandbox_probe_only", "network_visible_unpriced",
            "network_admitted_unsettled", "catalog_priced", "settlement_capable",
        ].contains(admissionState)
    }

    /// #1816: a locally discovered candidate with no global earning path,
    /// which a Trusted Pool creator can sign into a pool. The provider CLI
    /// refuses runtimes no pool entry can name.
    var canProposeToPool: Bool {
        guard admissionSource != nil, catalogVerifiedModelKey == nil, !isCatalogOnly else { return false }
        return earningPathClass != "settlement_capable" && earningPathClass != "pool_attested_earning"
    }

    /// A coordinator catalog_priced row with no catalog identity that does
    /// not claim current pool eligibility: its pool binding is read back so
    /// Malibu can name the pool and say the binding is inactive.
    var poolScopeCandidate: Bool {
        admissionSource == "coordinator"
            && admissionState == "catalog_priced"
            && catalogVerifiedModelKey == nil
            && earningPathClass == "no_earning_path_in_v0_1"
    }

    /// SPEC-047-R010/R011 wording for a coordinator pool binding.
    func poolBindingLine(_ binding: MalibuBYOMPoolBinding) -> String {
        earningPathClass == "pool_attested_earning"
            ? String(localized: "Eligible to earn on pool \(binding.poolID) as \(binding.poolModelID), only for qualifying settled requests; pool-attested, not network-verified.", comment: "BYOM pool binding eligibility line")
            : String(localized: "Bound to pool \(binding.poolID) as \(binding.poolModelID), but not currently eligible on this pool; pool-attested, not network-verified.", comment: "BYOM pool binding inactive line")
    }

    /// Binding-aware pool display. The positive pool eligibility claim is only
    /// emitted when the latest matching status readback supplied a valid named
    /// binding; otherwise pool-scoped rows ask the operator to refresh status.
    func poolEligibilityDisplayLine(binding: MalibuBYOMPoolBinding?) -> String? {
        guard earningPathClass == "pool_attested_earning" || poolScopeCandidate else { return nil }
        guard let binding else {
            return String(localized: "Pool eligibility unavailable; refresh status.", comment: "BYOM pool eligibility unavailable")
        }
        return poolBindingLine(binding)
    }

    private var nextActionLabel: String? {
        guard let guidanceNextAction else { return nil }
        switch guidanceNextAction {
        case "fix_local_blocker": return String(localized: "fix the local blocker", comment: "BYOM next action: fix local blocker")
        case "evaluate": return String(localized: "evaluate the model", comment: "BYOM next action: evaluate")
        case "offer_dry_run": return String(localized: "run the offer preflight", comment: "BYOM next action: offer dry run")
        case "submit_offer": return String(localized: "submit the offer", comment: "BYOM next action: submit offer")
        case "revise_and_reoffer": return String(localized: "revise and re-offer", comment: "BYOM next action: revise and reoffer")
        case "check_status": return String(localized: "check admission status", comment: "BYOM next action: check status")
        case "withdraw": return String(localized: "withdraw the offer", comment: "BYOM next action: withdraw")
        case "wait_for_coordinator": return String(localized: "wait for the coordinator", comment: "BYOM next action: wait for coordinator")
        case "maintain_runtime": return String(localized: "maintain the runtime", comment: "BYOM next action: maintain runtime")
        case "none": return String(localized: "no further action", comment: "BYOM next action: none")
        default: return nil
        }
    }

    var earningDisclosure: String? {
        // A catalog-only row's verdict and caveat already say it isn't earning.
        if isCatalogOnly { return nil }
        switch earningPathClass {
        case "no_earning_path_in_v0_1":
            return String(localized: "This candidate can't earn in this release. It's shown so its state is honest, not hidden.", comment: "BYOM no earning path disclosure")
        case "local_inventory_only":
            return String(localized: "Local only — not offered to the network, so it isn't earning.", comment: "BYOM local inventory disclosure")
        case "pool_attested_earning":
            return String(localized: "Pool-attested, not network-verified. This is not a network catalog model and is never globally eligible to earn.", comment: "BYOM pool eligibility disclosure")
        default:
            return nil
        }
    }

    private static func admissionStateLabel(state: String, source: String, settlementCapable: Bool) -> String {
        // SPEC-044-R002: earning copy follows the authorization boolean, not
        // the state name alone.
        if state == "settlement_capable", !settlementCapable {
            return String(localized: "Not eligible to earn here", comment: "BYOM admission label when the settlement boolean is false")
        }
        switch state {
        case "local_only": return String(localized: "Local only", comment: "BYOM admission label")
        case "not_offered": return String(localized: "Not offered", comment: "BYOM admission label")
        case "offerable": return String(localized: "Ready to offer", comment: "BYOM admission label")
        case "offer_submitted": return String(localized: "Offer submitted", comment: "BYOM admission label")
        case "offer_rejected": return String(localized: "Offer rejected", comment: "BYOM admission label")
        case "sandbox_probe_only": return String(localized: "Sandbox probe only", comment: "BYOM admission label")
        case "network_visible_unpriced": return String(localized: "Network-visible (unpriced)", comment: "BYOM admission label")
        case "network_admitted_unsettled": return String(localized: "Admitted (not settling)", comment: "BYOM admission label")
        case "catalog_priced": return String(localized: "Catalog-priced", comment: "BYOM admission label")
        case "settlement_capable": return String(localized: "Eligible to earn", comment: "BYOM admission label")
        case "withdrawn": return String(localized: "Withdrawn", comment: "BYOM admission label")
        case "revoked": return String(localized: "Revoked", comment: "BYOM admission label")
        default: return String(localized: "Unknown admission state", comment: "BYOM admission fallback label")
        }
    }

    private static func admissionStateMeaning(state: String, source: String, settlementCapable: Bool) -> String {
        if state == "settlement_capable", !settlementCapable {
            return String(localized: "The coordinator reports this offer settlement-capable, but it is not bound to this catalog identity, so it is not earning here.", comment: "BYOM admission meaning when the settlement boolean is false")
        }
        if state == "not_offered" {
            return source == "coordinator"
                ? String(localized: "Coordinator reports no active network offer for this model.", comment: "BYOM coordinator not-offered meaning")
                : String(localized: "Coordinator offer state is unavailable or has not been queried.", comment: "BYOM local not-offered meaning")
        }
        switch state {
        case "local_only": return String(localized: "Retained as local inventory only; this admission state does not claim the model is prepared, installed, ready, reachable, or usable.", comment: "BYOM admission meaning")
        case "offerable": return String(localized: "Passes local checks; you can submit an offer to the network.", comment: "BYOM admission meaning")
        case "offer_submitted": return String(localized: "The coordinator has your offer and is deciding.", comment: "BYOM admission meaning")
        case "offer_rejected": return String(localized: "The coordinator declined this offer; revise and re-offer.", comment: "BYOM admission meaning")
        case "sandbox_probe_only": return String(localized: "Accepted for synthetic probing only; not buyer-visible and not earning.", comment: "BYOM admission meaning")
        case "network_visible_unpriced": return String(localized: "Buyers can see it, but it carries no price and does not earn yet.", comment: "BYOM admission meaning")
        case "network_admitted_unsettled": return String(localized: "Admitted to the network but not settlement-capable; no earnings yet.", comment: "BYOM admission meaning")
        case "catalog_priced": return String(localized: "Carries a catalog price but is not yet settlement-capable; not earning yet.", comment: "BYOM admission meaning")
        case "settlement_capable": return String(localized: "Eligible to earn only on qualifying settled requests; this does not state current income.", comment: "BYOM admission meaning")
        case "withdrawn": return String(localized: "You withdrew this offer; re-offer with fresh evidence to earn.", comment: "BYOM admission meaning")
        case "revoked": return String(localized: "The coordinator revoked admission (identity or policy drift); re-offer with fresh evidence.", comment: "BYOM admission meaning")
        default: return String(localized: "Admission state is not available.", comment: "BYOM admission fallback meaning")
        }
    }

    /// The provider rate lines shown in the economics block, in display order.
    /// Single source of truth: both the visible `Text` rows and the composed
    /// VoiceOver label (`economicsAccessibilityLabel`) derive from this, so the
    /// visible copy and the accessibility announcement cannot drift apart.
    var economicsRateLines: [String] {
        var lines: [String] = []
        if let completion = providerCompletionPayoutUSDPerMillionTokens {
            let formatted = completion.formatted(.number.precision(.significantDigits(2...4)))
            lines.append(String(localized: "Provider share rate: completion $\(formatted) per 1M tokens.", comment: "Provider completion payout rate"))
        }
        if let prompt = providerPromptPayoutUSDPerMillionTokens {
            let formatted = prompt.formatted(.number.precision(.significantDigits(2...4)))
            lines.append(String(localized: "Provider share rate: prompt $\(formatted) per 1M tokens.", comment: "Provider prompt payout rate"))
        }
        return lines
    }

    /// The single VoiceOver announcement for the economics block: the provider
    /// rate lines and the non-earning caveat are composed into ONE accessibility
    /// label, so a catalog_priced (non-settlement) row's rates can never be
    /// voiced without "No provider credit yet …" (SPEC-047-R004 / #1381 Part C).
    /// The view applies this verbatim as the economics element's accessibility
    /// label; a `nil` result means there is no economics content to announce.
    var economicsAccessibilityLabel: String? {
        var parts = economicsRateLines
        if let nonEarningDisclosure {
            parts.append(nonEarningDisclosure)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    func reclassified(currentModelID: String?, warmSwapAvailable: Bool) -> MalibuModelRow {
        if isCatalogEconomicsProjectionRow {
            return catalogActionSuspendedAfterSwitch(currentModelID: currentModelID)
        }
        var copy = self
        if currentModelID.map({ modelIdentityKey(id) == modelIdentityKey($0) }) == true {
            copy.category = .current
            copy.action = .none
            copy.blockReason = nil
        } else if !warmSwapAvailable {
            copy.category = .blocked
            copy.action = .none
            copy.blockReason = String(localized: "Warm swap is unavailable while the provider is offline.", comment: "Model row guard")
        } else if !weightsPresentLocally {
            copy.category = .needsPreparation
            copy.action = .none
            copy.blockReason = String(localized: "Weights are not installed locally. Evaluation requires explicit preparation.", comment: "Model row guard")
        } else if fit == "fits" {
            copy.category = .ready
            copy.action = .switchModel
            copy.blockReason = nil
        } else {
            copy.category = .blocked
            copy.action = .none
            copy.blockReason = String(localized: "This model does not pass the current memory fit check.", comment: "Model row guard")
        }
        return copy
    }

    private var isCatalogEconomicsProjectionRow: Bool {
        economicsState != nil
            || admissionState != nil
            || providerPromptPayoutUSDPerMillionTokens != nil
            || providerCompletionPayoutUSDPerMillionTokens != nil
            || demandRank != nil
            || !warningCodes.isEmpty
    }

    private func catalogActionSuspendedAfterSwitch(currentModelID: String?) -> MalibuModelRow {
        var copy = self
        copy.action = .none
        if currentModelID.map({ modelIdentityKey(id) == modelIdentityKey($0) }) == true {
            copy.category = .current
            copy.blockReason = nil
        } else if category == .ready || category == .current {
            // The previously current row is no longer served; only one row
            // may read as current until the refreshed projection arrives.
            copy.category = .blocked
            copy.blockReason = String(localized: "Refresh the model catalog before starting another model action.", comment: "Catalog action refresh guard")
        }
        return copy
    }

    private static func displayFit(_ value: String) -> String {
        switch value {
        case "fits": return "fits"
        case "does_not_fit": return "wont_fit"
        default: return "unknown"
        }
    }

    private static func actionIsAvailable(
        _ action: MalibuModelCatalogEconomicsDocument.Action,
        kind: String,
        actionModelID: String?
    ) -> Bool {
        action.available
            && action.transactionKind == kind
            && action.transactionID != nil
            && action.actionTimeoutSeconds != nil
            && actionModelID != nil
    }

    private static func rowReason(_ row: MalibuModelCatalogEconomicsDocument.Row) -> String? {
        if row.providerGuidance.earningPathClass == "pool_attested_earning" {
            return String(localized: "Pool-priced by its Trusted Pool creator; no network catalog rate applies.", comment: "Catalog row pool binding")
        }
        if row.warningCodes.contains("feed_stale") {
            return String(localized: "Network catalog rate unavailable because the signed rate feed is stale.", comment: "Catalog row stale")
        }
        if row.warningCodes.contains("feed_fallback") {
            return String(localized: "Network catalog rate unavailable because only fallback feed data is available.", comment: "Catalog row fallback")
        }
        if row.warningCodes.contains("feed_signature_invalid") {
            return String(localized: "Network catalog rate unavailable because feed trust could not be verified.", comment: "Catalog row feed trust")
        }
        if row.warningCodes.contains("model_not_supported") {
            return String(localized: "Model cannot be served by this provider release.", comment: "Catalog row unsupported")
        }
        if row.warningCodes.contains("model_not_local") {
            return String(localized: "Model needs preparation before local use.", comment: "Catalog row preparation")
        }
        if row.warningCodes.contains("admission_state_not_settlement_capable") {
            return String(localized: "No provider credit yet; catalog and receipt checks are still required.", comment: "Catalog row non-settlement")
        }
        return disabledReasonCopy(row.disabledReason)
    }

    private static func disabledReasonCopy(_ reason: String?) -> String? {
        guard let reason else { return nil }
        switch reason {
        case "local_inventory_only":
            return String(localized: "Local only. Offer it to the network or propose it to a Trusted Pool.", comment: "Catalog row local inventory")
        case "model_not_local":
            return String(localized: "Model needs preparation before local use.", comment: "Catalog row preparation")
        case "model_not_supported":
            return String(localized: "Model cannot be served by this provider release.", comment: "Catalog row unsupported")
        case "hardware_fit_unknown":
            return String(localized: "Hardware fit is not known for this model.", comment: "Catalog row unknown fit")
        case "hardware_does_not_fit":
            return String(localized: "Model does not pass the current memory fit check.", comment: "Catalog row blocked fit")
        case "admission_state_missing":
            return String(localized: "Network admission state is not available for this row.", comment: "Catalog row admission missing")
        case "admission_state_not_settlement_capable":
            return String(localized: "No provider credit yet; catalog and receipt checks are still required.", comment: "Catalog row non-settlement")
        case "staging_cleanup_required":
            return String(localized: "Model staging cleanup is required through the provider CLI.", comment: "Catalog row cleanup")
        case "action_unavailable", "catalog_rate_unavailable", "projection_unsupported":
            return String(localized: "Network catalog rate unavailable for this row.", comment: "Catalog row unavailable")
        default:
            return nil
        }
    }
}

extension Array where Element == MalibuModelRow {
    /// The SPEC-044-R005 total order: section, completion payout (desc),
    /// demand rank (asc), supply deficit (desc), demand weight (desc), ready
    /// provider count (asc), each with nulls last, then the canonical identity
    /// bytes. Non-trusted rows carry no economics, so components 2-6 are null.
    func sortedForDisplay() -> [MalibuModelRow] {
        sorted { lhs, rhs in
            let leftCategory = categoryRank(lhs.category)
            let rightCategory = categoryRank(rhs.category)
            if leftCategory != rightCategory { return leftCategory < rightCategory }
            for order in [
                Self.compare(lhs.providerCompletionPayoutUSDPerMillionTokens, rhs.providerCompletionPayoutUSDPerMillionTokens, descending: true),
                Self.compare(lhs.demandRank.map(Double.init), rhs.demandRank.map(Double.init), descending: false),
                Self.compare(lhs.supplyDeficitScore, rhs.supplyDeficitScore, descending: true),
                Self.compare(lhs.demandWeight, rhs.demandWeight, descending: true),
                Self.compare(lhs.readyProviderCount.map(Double.init), rhs.readyProviderCount.map(Double.init), descending: false),
            ] where order != .orderedSame {
                return order == .orderedAscending
            }
            return lhs.canonicalIdentity.lexicographicallyPrecedes(rhs.canonicalIdentity)
        }
    }

    private static func compare(_ lhs: Double?, _ rhs: Double?, descending: Bool) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (l?, r?):
            if l == r { return .orderedSame }
            return (descending ? l > r : l < r) ? .orderedAscending : .orderedDescending
        case (.some, .none): return .orderedAscending
        case (.none, .some): return .orderedDescending
        case (.none, .none): return .orderedSame
        }
    }

    private func categoryRank(_ category: MalibuModelRow.Category) -> Int {
        switch category {
        case .current: return 0
        case .ready: return 1
        case .networkCatalog: return 2
        case .needsPreparation: return 3
        case .blocked: return 4
        }
    }
}

/// One `models_browse.v1` row: a Hugging Face mlx-community model. It is not
/// in the Malibu catalog, has no rate and cannot be switched to from Malibu.
struct MalibuOtherMLXModel: Identifiable, Equatable, Sendable {
    let id: String
    let fit: String
    let estimatedGB: Double?

    private struct Wire: Decodable {
        struct Row: Decodable {
            let modelID: String
            let displayID: String
            let actionModelID: String?
            let source: String
            let fit: String
            let estimatedGB: Double?
            let actionable: Bool

            enum CodingKeys: String, CodingKey, CaseIterable {
                case modelID = "model_id"
                case displayID = "display_id"
                case actionModelID = "action_model_id"
                case source
                case fit
                case estimatedGB = "estimated_gb"
                case actionable
            }

            init(from decoder: Decoder) throws {
                try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
                let container = try decoder.container(keyedBy: CodingKeys.self)
                modelID = try container.decode(String.self, forKey: .modelID)
                displayID = try container.decode(String.self, forKey: .displayID)
                actionModelID = try decodeExplicitNullableString(container, .actionModelID)
                source = try container.decode(String.self, forKey: .source)
                fit = try container.decode(String.self, forKey: .fit)
                estimatedGB = try decodeExplicitNullableDouble(container, .estimatedGB)
                actionable = try container.decode(Bool.self, forKey: .actionable)
            }
        }

        let schemaVersion: String
        let source: String
        let rows: [Row]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case schemaVersion = "schema_version"
            case generatedAt = "generated_at"
            case source
            case query
            case limit
            case fitsOnly = "fits_only"
            case maxGB = "max_gb"
            case ramGB = "ram_gb"
            case rows
        }

        /// Closed envelope: every models_browse.v1 key is required, and any
        /// other key rejects the reply.
        init(from decoder: Decoder) throws {
            try rejectUnknownKeys(decoder, allowed: CodingKeys.allCases.map(\.stringValue))
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decode(String.self, forKey: .schemaVersion)
            _ = try container.decode(String.self, forKey: .generatedAt)
            source = try container.decode(String.self, forKey: .source)
            _ = try decodeExplicitNullableString(container, .query)
            _ = try container.decode(Int.self, forKey: .limit)
            _ = try container.decode(Bool.self, forKey: .fitsOnly)
            _ = try decodeExplicitNullableInt(container, .maxGB)
            _ = try container.decode(Int.self, forKey: .ramGB)
            rows = try container.decode([Row].self, forKey: .rows)
        }
    }

    static let maxRows = 200

    /// Strict decode: wrong schema, a non-HF source, an actionable row or an
    /// unsafe identifier rejects the whole reply.
    static func decodeBrowse(_ stdout: String) throws -> [MalibuOtherMLXModel] {
        guard let data = stdout.data(using: .utf8) else { throw ModelManagementError.invalidCatalog }
        let wire: Wire
        do {
            try MalibuStrictJSON.rejectDuplicateKeys(data)
            wire = try JSONDecoder().decode(Wire.self, from: data)
        } catch {
            throw ModelManagementError.invalidCatalog
        }
        guard wire.schemaVersion == "models_browse.v1",
              wire.source == "huggingface_mlx_community",
              wire.rows.count <= maxRows else { throw ModelManagementError.invalidCatalog }
        return try wire.rows.map { row in
            guard row.source == "huggingface_mlx_community",
                  !row.actionable,
                  row.actionModelID == nil,
                  isSafeModelID(row.modelID),
                  ["fits", "tight", "wont_fit", "unknown"].contains(row.fit),
                  row.estimatedGB.map({ $0 >= 0 && $0.isFinite }) ?? true else {
                throw ModelManagementError.invalidCatalog
            }
            return MalibuOtherMLXModel(id: row.modelID, fit: row.fit, estimatedGB: row.estimatedGB)
        }
    }

    /// A search term passed as `--family`: letters, digits, space, dot, dash
    /// and underscore only, never starting with a dash (so it cannot read as
    /// a flag), at most 64 characters; nil when empty.
    static func sanitizedQuery(_ raw: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._-"))
        let filtered = String(String.UnicodeScalarView(raw.unicodeScalars.filter { allowed.contains($0) && $0.isASCII }))
            .trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        guard !filtered.isEmpty else { return nil }
        return String(filtered.prefix(64))
    }
}
