import CryptoKit
import Foundation
import MacProviderCore

enum DecodePath: String, Sendable, Equatable {
    case ordinary
    case classicDraftSpec = "classic_draft_spec"
    case nativeMTP = "native_mtp"
}

enum NativeMTPProposalBounds {
    /// `maximumBlockSize` is the total target-verification width: the current
    /// bonus token plus the proposed tokens. A signed proposal depth therefore
    /// needs one extra slot and must never be silently clamped.
    static func fits(maximumProposalDepth: Int, maximumBlockSize: Int?) -> Bool {
        guard maximumProposalDepth >= 1 else { return false }
        guard let maximumBlockSize else { return true }
        return maximumBlockSize > 0 && maximumProposalDepth <= maximumBlockSize - 1
    }
}

struct DecodePathSelection: Sendable, Equatable {
    let path: DecodePath
    let nativeMTPReason: NativeMTPSelectorReason?
}

struct NativeMTPCapability: Sendable, Equatable {
    let admitted: Bool
    let revoked: Bool
    let revocationStateAvailable: Bool
    let supportsCurrentProcessor: Bool
    let supportsCurrentStateCache: Bool
    let supportsStreaming: Bool
    let supportsNonStreaming: Bool
    let supportsStopSequences: Bool
    let hasQualifiedRowMappedTransactions: Bool
    let maximumProposalDepth: Int
    let maximumPromptTokens: Int
    let maximumCompletionTokens: Int
    let completeWindowBytesByDepth: [Int]
    let family: String?
    let throughputDeltaPPM: Int
    /// SPEC-048-R007 signed load bound. `Int.max` is only for capabilities
    /// that never came from a signed sidecar (unit fixtures).
    let maximumNativeActiveRows: Int
    /// The signed tuple qualified sampled rows (SPEC-023-R024
    /// `native_mtp_sampled_text_v1`); greedy-only tuples route them ordinary.
    let supportsSampling: Bool
    let adaptationConfig: NativeMTPAdaptationConfig?

    init(
        admitted: Bool,
        revoked: Bool,
        revocationStateAvailable: Bool,
        supportsCurrentProcessor: Bool,
        supportsCurrentStateCache: Bool,
        supportsStreaming: Bool,
        supportsNonStreaming: Bool,
        supportsStopSequences: Bool,
        hasQualifiedRowMappedTransactions: Bool,
        maximumProposalDepth: Int,
        maximumPromptTokens: Int,
        maximumCompletionTokens: Int,
        completeWindowBytesByDepth: [Int] = [],
        family: String? = nil,
        throughputDeltaPPM: Int = 0,
        maximumNativeActiveRows: Int = Int.max,
        supportsSampling: Bool = false,
        adaptationConfig: NativeMTPAdaptationConfig? = nil
    ) {
        self.admitted = admitted
        self.revoked = revoked
        self.revocationStateAvailable = revocationStateAvailable
        self.supportsCurrentProcessor = supportsCurrentProcessor
        self.supportsCurrentStateCache = supportsCurrentStateCache
        self.supportsStreaming = supportsStreaming
        self.supportsNonStreaming = supportsNonStreaming
        self.supportsStopSequences = supportsStopSequences
        self.hasQualifiedRowMappedTransactions = hasQualifiedRowMappedTransactions
        self.maximumProposalDepth = maximumProposalDepth
        self.maximumPromptTokens = maximumPromptTokens
        self.maximumCompletionTokens = maximumCompletionTokens
        self.completeWindowBytesByDepth = completeWindowBytesByDepth
        self.family = family
        self.throughputDeltaPPM = throughputDeltaPPM
        self.maximumNativeActiveRows = max(1, maximumNativeActiveRows)
        self.supportsSampling = supportsSampling
        self.adaptationConfig = adaptationConfig
    }

    /// The same capability with its prompt bound lowered to `limit` (never
    /// raised above the signed bound). #2496: the on-device self-check's
    /// measured ceiling for a model whose long probe point missed the bar.
    func cappingPromptTokens(at limit: Int) -> NativeMTPCapability {
        NativeMTPCapability(
            admitted: admitted, revoked: revoked, revocationStateAvailable: revocationStateAvailable,
            supportsCurrentProcessor: supportsCurrentProcessor, supportsCurrentStateCache: supportsCurrentStateCache,
            supportsStreaming: supportsStreaming, supportsNonStreaming: supportsNonStreaming,
            supportsStopSequences: supportsStopSequences, hasQualifiedRowMappedTransactions: hasQualifiedRowMappedTransactions,
            maximumProposalDepth: maximumProposalDepth, maximumPromptTokens: min(maximumPromptTokens, max(0, limit)),
            maximumCompletionTokens: maximumCompletionTokens, completeWindowBytesByDepth: completeWindowBytesByDepth,
            family: family, throughputDeltaPPM: throughputDeltaPPM,
            maximumNativeActiveRows: maximumNativeActiveRows, supportsSampling: supportsSampling,
            adaptationConfig: adaptationConfig)
    }

    /// The same capability with its proposal depth lowered to `limit` (never
    /// raised above the signed bound). #2586: on-device self-check depth
    /// step-down for smaller GPUs where the signed depth has no net gain.
    /// Also caps `adaptationConfig.qualifiedMaximumDepth` so adaptive depth
    /// never winds up past the admitted served ceiling.
    func cappingProposalDepth(at limit: Int) -> NativeMTPCapability {
        let cappedDepth = min(maximumProposalDepth, max(0, limit))
        let cappedAdaptation = adaptationConfig.flatMap { cfg in
            try? NativeMTPAdaptationConfig(
                qualifiedMaximumDepth: min(cfg.qualifiedMaximumDepth, cappedDepth),
                decreaseThresholdPPM: cfg.decreaseThresholdPPM,
                increaseThresholdPPM: cfg.increaseThresholdPPM,
                maxVerificationPositionsPerCommittedMilli: cfg.maxVerificationPositionsPerCommittedMilli
            )
        }
        return NativeMTPCapability(
            admitted: admitted, revoked: revoked, revocationStateAvailable: revocationStateAvailable,
            supportsCurrentProcessor: supportsCurrentProcessor, supportsCurrentStateCache: supportsCurrentStateCache,
            supportsStreaming: supportsStreaming, supportsNonStreaming: supportsNonStreaming,
            supportsStopSequences: supportsStopSequences, hasQualifiedRowMappedTransactions: hasQualifiedRowMappedTransactions,
            maximumProposalDepth: cappedDepth, maximumPromptTokens: maximumPromptTokens,
            maximumCompletionTokens: maximumCompletionTokens, completeWindowBytesByDepth: completeWindowBytesByDepth,
            family: family, throughputDeltaPPM: throughputDeltaPPM,
            maximumNativeActiveRows: maximumNativeActiveRows, supportsSampling: supportsSampling,
            adaptationConfig: cappedAdaptation)
    }

    static let unavailable = NativeMTPCapability(
        admitted: false,
        revoked: false,
        revocationStateAvailable: false,
        supportsCurrentProcessor: false,
        supportsCurrentStateCache: false,
        supportsStreaming: false,
        supportsNonStreaming: false,
        supportsStopSequences: false,
        hasQualifiedRowMappedTransactions: false,
        maximumProposalDepth: 0,
        maximumPromptTokens: 0,
        maximumCompletionTokens: 0,
        completeWindowBytesByDepth: []
    )
}

/// SPEC-048 R012: the bytes one row's native round stages, from the row's own
/// context, for a family whose round copies context-sized state. The signed
/// `complete_window_bytes_by_depth` is derived from these at one context
/// length (the live GLM tuple at 65,536 tokens); a row past that context
/// stages more than the signed value, so the scheduler reserves the larger.
enum NativeMTPStagedRoundBytes {
    /// glm5_next_mtp_v1, as the provider stages a round: a copy of every
    /// sparse layer's latent and pooled keys (11 target layers plus the
    /// next-N layer, 1,088 bytes per context token each, SPEC-048 MTP-12
    /// sizing) and one KDA recurrent plus convolution state set (34 layers x
    /// 4,341,760 bytes) per kept prefix of a depth-d verify (d + 1 sets).
    static let glm5NextFamilyAdapter = "glm5_next_mtp_v1"
    static let glm5NextStagedLatentLayers = 12
    static let glm5NextLatentBytesPerToken = 1_088
    static let glm5NextKDALayers = 34
    static let glm5NextKDAStateBytes = 64 * 128 * 128 * 4 + 3 * 24_576 * 2

    /// Staged bytes for `contextTokens` tokens at proposal depth `depth`, nil
    /// for a family without a context-sized round (its signed value stands)
    /// or on overflow.
    static func bytes(familyAdapter: String?, contextTokens: Int, depth: Int) -> Int? {
        guard familyAdapter == glm5NextFamilyAdapter, depth >= 0 else { return nil }
        let context = max(1, contextTokens)
        let perToken = glm5NextStagedLatentLayers * glm5NextLatentBytesPerToken
        let latent = perToken.multipliedReportingOverflow(by: context)
        let sets = (depth + 1).multipliedReportingOverflow(by: glm5NextKDALayers * glm5NextKDAStateBytes)
        guard !latent.overflow, !sets.overflow else { return nil }
        let total = latent.partialValue.addingReportingOverflow(sets.partialValue)
        return total.overflow ? nil : total.partialValue
    }
}

/// Legal edges of one native-MTP round.
/// RowLifecyclePool stores `round` on the row and refuses a propose, accept,
/// reject, or cancel whose edge is not in this table. Verify is not its own
/// pool event: accept and reject require the verify edge out of the stored
/// phase, then reset to idle and return the borrowed block. The scheduler
/// does not call this table. Proposal scratch is 0 tokens. Commit and
/// abort both leave the row without an open proposal.
enum NativeMTPRoundMachine {
    static func allows(from: String, event: String, to: String) -> Bool {
        switch (from, event, to) {
        case ("idle", "propose", "proposed"):
            return true
        case ("proposed", "verify", "verifying"):
            return true
        case ("verifying", "accept", "accepted"):
            return true
        case ("verifying", "reject", "rewound"):
            return true
        case ("proposed", "cancel", "rewound"), ("verifying", "cancel", "rewound"):
            return true
        case ("accepted", "reset", "idle"), ("rewound", "reset", "idle"):
            return true
        default:
            return false
        }
    }
}

enum NativeMTPSelectorReason: String, CaseIterable, Sendable {
    case eligible
    case modeOff = "mode_off"
    case classicDraftConfigured = "classic_draft_configured"
    case sampling
    case multipleCompletions = "multiple_completions"
    case tools
    case structuredOutput = "structured_output"
    case logprobs
    case logitControls = "logit_controls"
    case reasoningOrTemplate = "reasoning_or_template"
    case unknownRequestField = "unknown_request_field"
    case conversationKey = "conversation_key"
    case multimodal
    case unsupportedProcessor = "unsupported_processor"
    case unsupportedStateCache = "unsupported_state_cache"
    case insufficientVerificationCapacity = "insufficient_verification_capacity"
    case capacityAboveNativeBound = "capacity_above_native_bound"
    case capabilityMismatch = "capability_mismatch"
    case tupleNotAdmitted = "tuple_not_admitted"
    case tupleRevoked = "tuple_revoked"
    case revocationStateUnavailable = "revocation_state_unavailable"

    var isEligible: Bool { self == .eligible }
}

struct NativeMTPSelector: Sendable {
    static let admittedTopLevelKeys: Set<String> = [
        "model",
        "messages",
        "max_tokens",
        "max_completion_tokens",
        "stream",
        "stream_options",
        "temperature",
        "top_p",
        "top_k",
        "min_p",
        "presence_penalty",
        "frequency_penalty",
        "repetition_penalty",
        "n",
        "response_format",
        "tools",
        "tool_choice",
        "logprobs",
        "top_logprobs",
        "logit_bias",
        "stop",
        "seed",
        "user",
    ]

    static let admittedStreamOptionKeys: Set<String> = ["include_usage"]

    static func select(
        request: ChatCompletionRequest,
        draftConfigured: Bool,
        draftLoaded: Bool,
        numDraftTokens: Int?,
        nativeMTPMode: NativeMTPMode,
        nativeCapability: NativeMTPCapability?
    ) -> DecodePathSelection {
        if draftConfigured {
            let classic = ModelRuntime.speculativeRoute(
                for: request,
                draftLoaded: draftLoaded,
                numDraftTokens: numDraftTokens
            )
            return DecodePathSelection(
                path: classic == .speculative ? .classicDraftSpec : .ordinary,
                nativeMTPReason: .classicDraftConfigured
            )
        }

        let reason = reason(
            request: request,
            mode: nativeMTPMode,
            nativeCapability: nativeCapability
        )
        return DecodePathSelection(
            path: reason.isEligible ? .nativeMTP : .ordinary,
            nativeMTPReason: reason
        )
    }

    static func reason(
        request: ChatCompletionRequest,
        mode: NativeMTPMode,
        nativeCapability: NativeMTPCapability?
    ) -> NativeMTPSelectorReason {
        guard mode == .auto else {
            return .modeOff
        }
        guard let nativeCapability else { return .capabilityMismatch }
        guard nativeCapability.hasQualifiedRowMappedTransactions else {
            return .capabilityMismatch
        }
        guard nativeCapability.revocationStateAvailable else {
            return .revocationStateUnavailable
        }
        guard !nativeCapability.revoked else {
            return .tupleRevoked
        }
        guard nativeCapability.admitted else {
            return .tupleNotAdmitted
        }
        guard nativeCapability.supportsCurrentProcessor else {
            return .unsupportedProcessor
        }
        guard nativeCapability.supportsCurrentStateCache else {
            return .unsupportedStateCache
        }
        guard request.stream
                ? nativeCapability.supportsStreaming
                : nativeCapability.supportsNonStreaming else {
            return .capabilityMismatch
        }
        guard nativeCapability.maximumProposalDepth > 0 else {
            return .insufficientVerificationCapacity
        }
        guard nativeCapability.maximumPromptTokens > 0,
              nativeCapability.maximumCompletionTokens > 0 else {
            return .capabilityMismatch
        }
        if let maxTokens = request.maxTokens,
           maxTokens > nativeCapability.maximumCompletionTokens {
            return .capabilityMismatch
        }
        guard request.stop.isEmpty || nativeCapability.supportsStopSequences else {
            return .capabilityMismatch
        }
        // oMLX's rendered-prompt eligibility: tool/history and reasoning tokens
        // use the ordinary parser after target verification. Only the GLM adapter
        // implements these shapes. The existing signed sampled profile also
        // authorizes their expanded scope; an identity-only release rebind of
        // the old greedy profile must preserve its prior text-only scope.
        let supportsToolPrompt = nativeCapability.family == "glm5_next_mtp_v1"
            && nativeCapability.supportsSampling
        var eligibleKeys = admittedTopLevelKeys
        if supportsToolPrompt {
            eligibleKeys.formUnion(["reasoning_effort", "parallel_tool_calls"])
        }
        if nativeCapability.family == NativeMTPAdmissionSidecar.deepseekDSparkFamilyAdapter {
            eligibleKeys.insert("reasoning_effort")
        }
        guard request.topLevelKeys.isSubset(of: eligibleKeys),
              request.streamOptionKeys.isSubset(of: admittedStreamOptionKeys) else {
            return .unknownRequestField
        }
        // Sampled rows verify by target-sample exact match with the row's own
        // sampler, so a tuple qualified for sampling admits any temperature/
        // top_p pair the ordinary row sampler supports; anything else, and
        // every sampled request on a greedy-only tuple, stays ordinary.
        if request.temperature != 0.0 || request.topP != 1.0 {
            guard nativeCapability.supportsSampling,
                  ContinuousBatchRowSampler.supports(
                      temperature: request.temperature,
                      topP: request.topP
                  ) else {
                return .sampling
            }
        }
        guard jsonInt(request.promptSource.n) ?? 1 == 1 else {
            return .multipleCompletions
        }
        guard request.presencePenalty == 0.0,
              request.frequencyPenalty == 0.0,
              isAbsentOrNull(request.promptSource.topK),
              absentOrZero(request.promptSource.minPValue),
              absentOrOne(request.promptSource.repetitionPenaltyValue) else {
            return .logitControls
        }
        // SPEC-048-R009 (G7): a sticky key stays ordinary. A cache-only
        // auto-prefix key stays eligible here; the conversation-cache lease
        // decides before any native state exists
        // (`resolvingConversationCacheLease`).
        guard request.conversationKey == nil || request.conversationCacheOnly else {
            return .conversationKey
        }
        guard !request.containsNonTextMessageContentPart else {
            return .multimodal
        }
        guard case .text = request.responseFormat else {
            return .structuredOutput
        }
        // Grammar processors are mutable target-sampler state. Until the
        // verifier snapshots them, required/named tools must remain ordinary.
        guard !GrammarConstraintState.isRequired(request),
              !request.stopsAfterFirstCompleteToolCall else { return .tools }
        guard supportsToolPrompt || (hasNoTools(request.promptSource.tools)
              && isAbsentOrNull(request.promptSource.toolChoice)
              && !hasToolTurnState(request.messages)) else {
            return .tools
        }
        guard isAbsentNullOrFalse(request.promptSource.logprobs),
              isAbsentOrNull(request.promptSource.topLogprobs) else {
            return .logprobs
        }
        guard isAbsentOrNull(request.promptSource.logitBias) else {
            return .logitControls
        }
        guard !HarmonyResponseParser.isHarmonyModelID(request.model) else {
            return .reasoningOrTemplate
        }
        return .eligible
    }

    private static func hasNoTools(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null:
            return true
        case .array(let entries):
            return entries.isEmpty
        default:
            return false
        }
    }

    private static func isAbsentOrNull(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null:
            return true
        default:
            return false
        }
    }

    private static func isAbsentNullOrFalse(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null:
            return true
        case .bool(let bool):
            return bool == false
        default:
            return false
        }
    }

    private static func hasToolTurnState(_ messages: [ChatMessage]) -> Bool {
        messages.contains { message in
            message.role == .tool || !(message.toolCalls?.isEmpty ?? true)
        }
    }

    private static func jsonInt(_ value: JSONValue?) -> Int? {
        guard case .int(let int)? = value else { return nil }
        return int
    }

    private static func absentOrZero(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null:
            return true
        case .int(let int):
            return int == 0
        case .double(let double):
            return double == 0
        default:
            return false
        }
    }

    private static func absentOrOne(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null:
            return true
        case .int(let int):
            return int == 1
        case .double(let double):
            return double == 1
        default:
            return false
        }
    }
}

struct NativeMTPRuntimeAdmission: Sendable, Equatable {
    let selection: DecodePathSelection
    let effectivePath: DecodePath
    let initialProposalDepth: Int
    let maximumPromptTokens: Int
    let maximumCompletionTokens: Int
    let completeWindowBytesByDepth: [Int]
    let maximumNativeActiveRows: Int
    let tupleFence: NativeMTPTupleFence?
    var adaptationConfig: NativeMTPAdaptationConfig? = nil
    /// The tuple's family adapter, for the row's staged-round bytes
    /// (`NativeMTPStagedRoundBytes`).
    var familyAdapter: String? = nil

    var usesNativeMTP: Bool {
        effectivePath == .nativeMTP
    }

    var allowsConversationCacheLease: Bool {
        !usesNativeMTP
    }

    /// SPEC-048-R009 (G7): a native row may take a conversation-cache lease
    /// only for a cache-only key, so the lease can decide its path.
    func allowsConversationCacheLease(cacheOnlyKey: Bool) -> Bool {
        !usesNativeMTP || cacheOnlyKey
    }

    /// SPEC-048-R009 (G7). A native admission that carries a cache-only key
    /// stays native only when the lease the ordinary path would take is a
    /// miss and the runtime publishes keyed rows in the serial conversation
    /// cache format. Then serving the row natively changes no cache outcome:
    /// no discount is forgone and the same entry kind is committed. Any hit,
    /// missing lease, or retained paged-KV handoff reselects ordinary with
    /// reason `conversation_key` before native state exists. A request whose
    /// provenance forbids any lease (SPEC-049) has no cache outcome to change.
    /// **(0.1.57, SPEC-024-R005)** A hit on a GLM-5-Next prompt snapshot that
    /// carries the MTP head state at its boundary also stays native: the CB
    /// row restores target and head state together and keeps the hit.
    /// **(0.1.118)** `keyedRowsCommitProvenRetainedEntry`: the runtime hands
    /// back the ordinary CB retained paged-KV entry, and a native hybrid row
    /// builds it from committed state only (accepted-prefix paged KV,
    /// `stageCommit`-selected recurrent state, prompt checkpoints), so it
    /// equals the ordinary row's entry. A miss stays native; a hit stays
    /// native only when the retained entry restores the MTP head at the
    /// resume point.
    func resolvingConversationCacheLease(
        hasConversationKey: Bool,
        leaseAllowed: Bool,
        cachedPromptTokens: Int?,
        keyedRowsCommitSerialFormat: Bool,
        keyedRowsCommitProvenRetainedEntry: Bool = false,
        cachedPrefixRestoresNativeMTPDrafter: Bool = false
    ) -> NativeMTPRuntimeAdmission {
        guard usesNativeMTP, hasConversationKey, leaseAllowed else { return self }
        guard keyedRowsCommitSerialFormat || keyedRowsCommitProvenRetainedEntry,
              cachedPromptTokens == 0
                || ((cachedPromptTokens ?? 0) > 0 && cachedPrefixRestoresNativeMTPDrafter)
        else {
            return Self.ordinary(reason: .conversationKey)
        }
        return self
    }

    static func resolve(
        selection: DecodePathSelection,
        capability: NativeMTPCapability?,
        schedulerSupportsNativeMTP: Bool
    ) -> NativeMTPRuntimeAdmission {
        guard selection.path == .nativeMTP,
              schedulerSupportsNativeMTP,
              let capability,
              capability.maximumProposalDepth > 0 else {
            return NativeMTPRuntimeAdmission(
                selection: selection,
                effectivePath: selection.path == .classicDraftSpec ? .classicDraftSpec : .ordinary,
                initialProposalDepth: 0,
                maximumPromptTokens: 0,
                maximumCompletionTokens: 0,
                completeWindowBytesByDepth: [],
                maximumNativeActiveRows: 0,
                tupleFence: nil
            )
        }
        return NativeMTPRuntimeAdmission(
            selection: selection,
            effectivePath: .nativeMTP,
            initialProposalDepth: capability.maximumProposalDepth,
            maximumPromptTokens: capability.maximumPromptTokens,
            maximumCompletionTokens: capability.maximumCompletionTokens,
            completeWindowBytesByDepth: capability.completeWindowBytesByDepth,
            maximumNativeActiveRows: capability.maximumNativeActiveRows,
            tupleFence: nil,
            adaptationConfig: capability.adaptationConfig,
            familyAdapter: capability.family
        )
    }

    /// SPEC-048-R007 load gate at admission. `otherActiveRows` counts every
    /// other in-flight request on the served runtime, native or ordinary.
    /// Admitting this request native would make the active row count exceed
    /// the signed bound, so it takes ordinary decode before any native state
    /// exists.
    func resolvingActiveRows(otherActiveRows: Int) -> NativeMTPRuntimeAdmission {
        guard usesNativeMTP, max(0, otherActiveRows) >= maximumNativeActiveRows else { return self }
        return Self.ordinary(reason: .capacityAboveNativeBound)
    }

    private static func ordinary(reason: NativeMTPSelectorReason) -> NativeMTPRuntimeAdmission {
        NativeMTPRuntimeAdmission(
            selection: DecodePathSelection(path: .ordinary, nativeMTPReason: reason),
            effectivePath: .ordinary,
            initialProposalDepth: 0,
            maximumPromptTokens: 0,
            maximumCompletionTokens: 0,
            completeWindowBytesByDepth: [],
            maximumNativeActiveRows: 0,
            tupleFence: nil
        )
    }

    func resolvingTokenBounds(
        promptTokenCount: Int,
        maxOutputTokens: Int
    ) -> NativeMTPRuntimeAdmission {
        guard usesNativeMTP else { return self }
        let effectiveMaximumPromptTokens = maximumPromptTokens
        let reason: NativeMTPSelectorReason?
        if promptTokenCount < 0
            || effectiveMaximumPromptTokens <= 0
            || promptTokenCount > effectiveMaximumPromptTokens {
            reason = .capabilityMismatch
        } else if maxOutputTokens < 0 || maximumCompletionTokens <= 0 || maxOutputTokens > maximumCompletionTokens {
            reason = .capabilityMismatch
        } else {
            reason = nil
        }
        guard let reason else { return self }
        return Self.ordinary(reason: reason)
    }

    func binding(to fence: NativeMTPTupleFence?) -> NativeMTPRuntimeAdmission {
        NativeMTPRuntimeAdmission(
            selection: selection,
            effectivePath: effectivePath,
            initialProposalDepth: initialProposalDepth,
            maximumPromptTokens: maximumPromptTokens,
            maximumCompletionTokens: maximumCompletionTokens,
            completeWindowBytesByDepth: completeWindowBytesByDepth,
            maximumNativeActiveRows: maximumNativeActiveRows,
            tupleFence: usesNativeMTP ? fence : nil,
            adaptationConfig: adaptationConfig,
            familyAdapter: familyAdapter
        )
    }
}

struct NativeMTPTupleFence: Sendable, Hashable, Codable {
    let admissionTupleSHA256: String
    let servedSnapshotID: String
    let targetGeneration: UInt64
}

private extension ChatCompletionPromptSource {
    var minPValue: JSONValue? { minP }
    var repetitionPenaltyValue: JSONValue? { repetitionPenalty }
}

/// SPEC-048-R016 (v0.1.32) on-device native-MTP qualification: MTP-on greedy
/// tokens must equal ordinary decode on the same paged engine (same kernels,
/// so near-tied logits resolve the same way), and MTP must be faster than
/// ordinary decode, as the SPEC-048-R015 (0.1.71) decode-throughput gate
/// requires a positive lower bound.
///
/// (0.1.125, #2481) The check measures the served one-row shape: besides the
/// signed challenge it probes the parity grid's own prompts at a short and a
/// long context, times ordinary decode on the route an ordinary request takes
/// when native MTP is off, and admits native MTP only when it beats that by
/// `minimumSpeedup` at every probe point.
enum NativeMTPOnDeviceSelfCheck {
    /// Exclusive: the speedup must exceed it at every probe point. The 3%
    /// margin keeps a best-of-two wall-clock win inside run-to-run noise from
    /// admitting a path that serves slower (#2481: 1.11 on the challenge,
    /// -2% to -8% on the served grid).
    static let minimumSpeedup = 1.03
    static let repetitions = 2

    /// A workload probe point: a parity-grid prompt of about `contextTokens`
    /// tokens (row 0, `scripts/lab/parity-grid/prompts.py`) decoded for
    /// `outputTokens` tokens, timed over the whole request (prefill included),
    /// as the grid's one-row request tok/s is.
    struct ProbePoint: Equatable, Sendable {
        let name: String
        let contextTokens: Int
        let outputTokens: Int
    }

    /// The grid's short and 4k contexts. The long point decodes 256 tokens so
    /// the verify cost at a 4k context reaches steady state; both are clamped
    /// to the tuple's signed prompt and completion bounds.
    static let workloadPoints: [ProbePoint] = [
        ProbePoint(name: "ctx200_out128", contextTokens: 200, outputTokens: 128),
        ProbePoint(name: "ctx4000_out256", contextTokens: 4000, outputTokens: 256),
    ]

    /// Scheduler request ids are durable replay keys (SPEC-038 AC-25): an
    /// ordinary-decode run is claimed on disk and never released. The
    /// reference therefore carries a per-run nonce, or every load after the
    /// first would replay the previous process's claim and throw.
    static func ordinaryReferenceRequestID(challengeID: String, runNonce: String, attempt: Int) -> String {
        "native-mtp-selfcheck-ordinary-\(challengeID)-\(runNonce)-\(attempt)"
    }

    /// #2586: native challenge probe request id carries a per-run nonce and
    /// candidate depth so remeasure attempts and depth step-down probes never
    /// collide with earlier scheduler idempotency entries or expire past the
    /// idempotency window.
    static func nativeChallengeRequestID(
        challengeID: String,
        runNonce: String,
        depth: Int,
        attempt: Int
    ) -> String {
        "native-mtp-selftest-\(challengeID)-d\(depth)-\(runNonce)-\(attempt)"
    }

    /// #2586: native workload probe request id carries a per-run nonce and
    /// candidate depth.
    static func nativeWorkloadRequestID(
        label: String,
        runNonce: String,
        depth: Int,
        attempt: Int
    ) -> String {
        "native-mtp-selfcheck-native-\(label)-d\(depth)-\(runNonce)-\(attempt)"
    }

    /// #2586: candidate proposal depths to probe on `no_net_gain` (or when the
    /// primary depth only achieved a prompt ceiling). Always tries `maxDepth`
    /// first; when `adaptiveStartDepth` is set (CB adaptive tuples starting at
    /// depth 2), only steps down below `adaptiveStartDepth` so identical
    /// effective depths are not re-probed.
    static func candidateProposalDepths(
        startingAt maxDepth: Int,
        adaptiveStartDepth: Int? = nil
    ) -> [Int] {
        guard maxDepth > 0 else { return [] }
        let stepCeiling = adaptiveStartDepth.map { min(maxDepth, $0) } ?? maxDepth
        return [maxDepth] + [3, 2, 1].filter { $0 < maxDepth && $0 <= stepCeiling }
    }

    /// Outcome of evaluating one candidate proposal depth during self-check.
    struct DepthCandidate: Equatable, Sendable {
        let depth: Int
        let points: [PointMeasurement]
        let verdict: Verdict
        let promptCeiling: Int?
    }

    /// #2586: selects the fastest passing candidate depth. Prefers a full pass
    /// (`promptCeiling == nil`) over a ceiling-capped pass, then the highest
    /// passing speedup, breaking ties by preferring the larger depth.
    static func bestAdmittedDepth(_ candidates: [DepthCandidate]) -> DepthCandidate? {
        candidates
            .filter { $0.verdict.passed }
            .max { lhs, rhs in
                let lhsFull = lhs.promptCeiling == nil
                let rhsFull = rhs.promptCeiling == nil
                if lhsFull != rhsFull { return !lhsFull && rhsFull }
                if lhs.verdict.speedup != rhs.verdict.speedup {
                    return lhs.verdict.speedup < rhs.verdict.speedup
                }
                return lhs.depth < rhs.depth
            }
    }

    /// #2586: runs the self-check at `maxDepth`, and if that misses on speed
    /// alone (`no_net_gain`) or only achieves a prompt-ceiling pass, steps down
    /// through `candidateProposalDepths(startingAt: maxDepth, adaptiveStartDepth:)`
    /// and admits the fastest passing depth (preferring a full pass over a
    /// ceiling-capped pass). Fast GPUs that get a full pass at `maxDepth` run
    /// zero extra probes. Any non-speed failure (`token_mismatch`, `empty_output`,
    /// `no_probe_points`) at ANY depth fails closed immediately.
    static func evaluateDepthStepDown<Context>(
        startingAt maxDepth: Int,
        adaptiveStartDepth: Int? = nil,
        measure: (Int) async throws -> (candidate: DepthCandidate, context: Context)
    ) async throws -> (selected: DepthCandidate, context: Context)? {
        let depths = candidateProposalDepths(startingAt: maxDepth, adaptiveStartDepth: adaptiveStartDepth)
        guard let primaryDepth = depths.first else { return nil }
        let primary = try await measure(primaryDepth)
        if primary.candidate.verdict.passed && primary.candidate.promptCeiling == nil {
            return (selected: primary.candidate, context: primary.context)
        }
        if !primary.candidate.verdict.passed && primary.candidate.verdict.reason != "no_net_gain" {
            return (selected: primary.candidate, context: primary.context)
        }
        let stepDownDepths = Array(depths.dropFirst())
        guard !stepDownDepths.isEmpty else { return (selected: primary.candidate, context: primary.context) }
        var evaluated: [(candidate: DepthCandidate, context: Context)] = [primary]
        for depth in stepDownDepths {
            let result = try await measure(depth)
            if !result.candidate.verdict.passed && result.candidate.verdict.reason != "no_net_gain" {
                return (selected: result.candidate, context: result.context)
            }
            evaluated.append(result)
        }
        if let best = bestAdmittedDepth(evaluated.map(\.candidate)),
           let winner = evaluated.first(where: { $0.candidate.depth == best.depth }) {
            return (selected: winner.candidate, context: winner.context)
        }
        return (selected: primary.candidate, context: primary.context)
    }

    struct Verdict: Equatable, Sendable {
        let passed: Bool
        /// `passed`, `token_mismatch`, `no_net_gain`, `empty_output`,
        /// `no_probe_points`.
        let reason: String
        /// The verdict's speedup: the failing point's, else the smallest.
        let speedup: Double
        /// The probe point the verdict names (the failing one, else the
        /// tightest); nil for a single-point decision.
        var point: String? = nil
    }

    /// One measured probe point. `referenceTokens` is ordinary decode on the
    /// native request's own route (the R015 exactness reference);
    /// `ordinarySeconds` is the best ordinary run on the route an ordinary
    /// request takes with native MTP off (the speed a buyer gets without it).
    struct PointMeasurement: Equatable, Sendable {
        let name: String
        let mtpTokens: [Int]
        let mtpSeconds: Double
        let referenceTokens: [Int]
        let ordinarySeconds: Double
        /// The probe's prompt length in tokens (0 when unknown).
        var promptTokens: Int = 0
    }

    static func decide(
        mtpTokens: [Int],
        mtpSeconds: Double,
        ordinaryTokens: [Int],
        ordinarySeconds: Double
    ) -> Verdict {
        guard !ordinaryTokens.isEmpty else {
            return Verdict(passed: false, reason: "empty_output", speedup: 0)
        }
        guard mtpTokens == ordinaryTokens else {
            return Verdict(passed: false, reason: "token_mismatch", speedup: 0)
        }
        guard mtpSeconds > 0, mtpSeconds.isFinite, ordinarySeconds.isFinite else {
            return Verdict(passed: false, reason: "no_net_gain", speedup: 0)
        }
        let speedup = ordinarySeconds / mtpSeconds
        guard speedup > minimumSpeedup else {
            return Verdict(passed: false, reason: "no_net_gain", speedup: speedup)
        }
        return Verdict(passed: true, reason: "passed", speedup: speedup)
    }

    /// Admits native MTP only when every probe point passes `decide`: the
    /// first failing point decides the verdict; otherwise it passes with the
    /// smallest speedup. No points is a failure.
    static func admit(_ points: [PointMeasurement]) -> Verdict {
        var tightest: Verdict?
        for point in points {
            var verdict = decide(
                mtpTokens: point.mtpTokens,
                mtpSeconds: point.mtpSeconds,
                ordinaryTokens: point.referenceTokens,
                ordinarySeconds: point.ordinarySeconds
            )
            verdict.point = point.name
            guard verdict.passed else { return verdict }
            if let current = tightest, current.speedup <= verdict.speedup { continue }
            tightest = verdict
        }
        return tightest ?? Verdict(passed: false, reason: "no_probe_points", speedup: 0)
    }

    /// #2496: the prompt ceiling under which native MTP still serves when the
    /// only failing point is the last (longest) workload point and it failed
    /// on speed alone (tokens equal). Every earlier point, the challenge and at
    /// least one workload point, must pass. When the failing point was still
    /// faster than ordinary decode (speedup > 1), the ceiling is where a
    /// straight line between the last passing and the failing point crosses
    /// `minimumSpeedup`, kept below the failing point's prompt; otherwise it
    /// is the last passing point's prompt. Nil means no ceiling admits.
    static func promptCeiling(_ points: [PointMeasurement]) -> Int? {
        guard points.count >= 3, let failing = points.last else { return nil }
        let earlier = points.dropLast()
        guard earlier.allSatisfy({ admit([$0]).passed }),
              let lastPass = earlier.last, lastPass.name != "challenge",
              lastPass.promptTokens > 0, failing.promptTokens > lastPass.promptTokens else { return nil }
        let failed = decide(
            mtpTokens: failing.mtpTokens, mtpSeconds: failing.mtpSeconds,
            ordinaryTokens: failing.referenceTokens, ordinarySeconds: failing.ordinarySeconds
        )
        guard !failed.passed, failed.reason == "no_net_gain" else { return nil }
        guard failed.speedup > 1.0 else { return lastPass.promptTokens }
        let passSpeedup = admit([lastPass]).speedup
        guard passSpeedup > failed.speedup else { return lastPass.promptTokens }
        let fraction = (passSpeedup - minimumSpeedup) / (passSpeedup - failed.speedup)
        let span = Double(failing.promptTokens - lastPass.promptTokens)
        let ceiling = lastPass.promptTokens + Int((span * fraction).rounded(.down))
        return max(lastPass.promptTokens, min(ceiling, failing.promptTokens - 1))
    }

    /// The ordinary routes of a probe point: `speed` is the route an ordinary
    /// request takes when native MTP is off (stock order in a `mixed`
    /// process), `reference` the native request's own route (row-invariant
    /// in `mixed`), whose ordinary output native tokens must equal.
    static func ordinaryRoutes(
        processRoute: SmallMRoute = SmallMRoute.processRoute,
        mixed: Bool = SmallMRoute.processMixed
    ) -> (speed: SmallMRoute, reference: SmallMRoute) {
        (
            SmallMRoute.requestRoute(nativeAdmitted: false, processRoute: processRoute, mixed: mixed),
            SmallMRoute.requestRoute(nativeAdmitted: true, processRoute: processRoute, mixed: mixed)
        )
    }

    /// The probe's prompt and completion lengths inside the tuple's signed
    /// bounds; nil when the bounds leave nothing to measure.
    static func boundedPoint(
        _ point: ProbePoint,
        maxPromptTokens: Int,
        maxCompletionTokens: Int
    ) -> ProbePoint? {
        let context = min(point.contextTokens, maxPromptTokens)
        let output = min(point.outputTokens, maxCompletionTokens)
        guard context > 0, output > 1 else { return nil }
        return ProbePoint(name: point.name, contextTokens: context, outputTokens: output)
    }

    /// A smaller character target when the tokenized prompt exceeds the
    /// signed prompt bound: scaled by the overshoot with 3% headroom.
    static func shrunkContextTokens(current: Int, tokenized: Int, maxPromptTokens: Int) -> Int {
        guard tokenized > 0 else { return 0 }
        return max(0, Int(Double(current) * Double(maxPromptTokens) / Double(tokenized) * 0.97))
    }

    // MARK: parity-grid prompt (scripts/lab/parity-grid/prompts.py, byte for byte)

    private static let workloadWords: [String] = (
        "harbor lantern keeper granite tide ledger copper meadow orchard river "
        + "signal compass winter archive bridge foundry cellar market weaver canal "
        + "quarry beacon glacier valley ferry orbit thicket summit furnace carriage "
        + "pigment chapel cistern barley ember falcon garnet hollow island juniper "
        + "kettle lagoon marble nectar osprey pewter quiver rafter saddle timber "
        + "umber velvet walnut yarrow zephyr anchor bramble cinder dune estuary "
        + "fjord gully heron inlet jetty kiln loom moor"
    ).split(separator: " ").map(String.init)

    private static let workloadInstruction =
        "\n\nTask: using the notes above only as loose inspiration, write a very long, "
        + "detailed, continuous story of at least 6000 words about the people who keep "
        + "a remote coastal lighthouse. Write many chapters with dialogue and description. "
        + "Do not summarize, do not conclude, do not add a closing remark, and do not stop "
        + "early; keep writing the story."

    /// The user message of `prompts.build_messages(contextTokens, row)`:
    /// deterministic pseudo-prose sized at four characters per token. No buyer
    /// data; the same text the grid sends.
    static func workloadPromptText(contextTokens: Int, row: Int = 0) -> String {
        let header = "Notebook \(String(format: "%04ld", row)). Field notes follow.\n\n"
        let target = max(0, contextTokens) * 4
        let bodyCount = max(0, target - header.utf8.count - workloadInstruction.utf8.count)
        var body = ""
        var size = 0
        var index = 0
        while size < bodyCount {
            let digest = SHA256.hash(data: Data("parity-grid:\(row):\(index)".utf8))
            let words = digest.prefix(12).map { workloadWords[Int($0) % workloadWords.count] }
            let joined = words.joined(separator: " ")
            let sentence = joined.prefix(1).uppercased() + String(joined.dropFirst()) + ". "
            body += sentence
            size += sentence.utf8.count
            index += 1
        }
        // ASCII only: characters and UTF-8 bytes count alike, as Python's len.
        return header + String(body.prefix(bodyCount)) + workloadInstruction
    }
}

extension NativeMTPOnDeviceSelfCheck {
    /// #2530 item 2.4: when the load-time self-check misses only the speed bar
    /// (`selftest_no_net_gain`), native MTP stays off but is measured again
    /// later: after `waitSeconds` or after `requestThreshold` further served
    /// requests, whichever comes first, and only while the Mac is idle. Each
    /// further miss doubles both, up to the caps. A probe the scheduler refused
    /// before it ran (`selftest_backpressure`) is retried the same way. A token
    /// mismatch, an empty output or a failed run keeps native MTP off for the
    /// process, as before.
    /// A re-measure is the full self-check, so native MTP serves only while a
    /// measured gain holds.
    struct Remeasure: Equatable, Sendable {
        static let baseSeconds: Double = 10 * 60
        static let maxSeconds: Double = 4 * 60 * 60
        static let baseRequests = 64
        static let maxRequests = 4_096

        /// Misses since the first one: 0 after the load-time miss.
        let attempt: Int
        let failedAt: Date
        /// The provider's served-request total when the miss was recorded.
        let requestsAtFailure: Int

        /// A speed-only miss, or a probe the scheduler refused before it ran.
        static func isRetryable(rejection: String) -> Bool {
            rejection == "selftest_no_net_gain" || rejection == "selftest_backpressure"
        }

        var waitSeconds: Double {
            min(Self.baseSeconds * pow(2, Double(min(max(attempt, 0), 16))), Self.maxSeconds)
        }

        var requestThreshold: Int {
            min(Self.baseRequests << min(max(attempt, 0), 16), Self.maxRequests)
        }

        func isDue(now: Date, requestsTotal: Int) -> Bool {
            now.timeIntervalSince(failedAt) >= waitSeconds
                || requestsTotal - requestsAtFailure >= requestThreshold
        }

        /// The schedule after this re-measure missed again.
        func afterMiss(at now: Date, requestsTotal: Int) -> Remeasure {
            Remeasure(attempt: attempt + 1, failedAt: now, requestsAtFailure: requestsTotal)
        }
    }
}

/// #2530 item 2.4: runs a due native-MTP re-measure while the provider is
/// idle, holding the process's self-check turn so it never measures beside
/// a continuous-batching self-check. Never blocks serving.
actor NativeMTPRemeasureDriver {
    private let pollSeconds: Double
    private let turn: ContinuousBatchingSelfCheckTurn?
    private let idle: @Sendable () async -> Bool
    private let due: @Sendable (Date) async -> Bool
    private let remeasure: @Sendable () async -> Void

    init(
        pollSeconds: Double = 30,
        turn: ContinuousBatchingSelfCheckTurn?,
        idle: @escaping @Sendable () async -> Bool,
        due: @escaping @Sendable (Date) async -> Bool,
        remeasure: @escaping @Sendable () async -> Void
    ) {
        self.pollSeconds = max(0.1, pollSeconds)
        self.turn = turn
        self.idle = idle
        self.due = due
        self.remeasure = remeasure
    }

    func run() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(pollSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            _ = await step(now: Date())
        }
    }

    /// One poll: re-measures when one is due and the provider is idle, both
    /// read again under the turn. Returns whether a re-measure ran.
    func step(now: Date) async -> Bool {
        guard await due(now), await idle() else { return false }
        if let turn {
            guard await turn.acquire() else { return false }
        }
        var ran = false
        if await due(now), await idle() {
            await remeasure()
            ran = true
        }
        if let turn { await turn.release() }
        return ran
    }
}
