import CryptoKit
import Darwin
import Foundation
import MacProviderCore
import Security

enum AutotuneRecommendError: Error, Equatable, CustomStringConvertible {
    case invalidStaticJSON(String)
    case invalidRateCard(String)
    case invalidArtifact(String)
    case candidateProbeFailed(modelKey: String, reason: String)
    case noHMACSecret
    case insufficientDiskSpace(modelID: String, requiredBytes: Int64, availableBytes: Int64)
    case downloadBudgetExceeded(modelID: String, requiredBytes: Int64, remainingBytes: Int64)
    case unsupportedModelType(modelID: String, modelType: String)

    var description: String {
        switch self {
        case .invalidStaticJSON(let message):
            return "invalid static JSON: \(message)"
        case .invalidRateCard(let message):
            return "invalid rate card: \(message)"
        case .invalidArtifact(let message):
            return "invalid model artifact: \(message)"
        case .candidateProbeFailed(let modelKey, let reason):
            return "candidate probe failed for \(modelKey): \(reason)"
        case .noHMACSecret:
            return "HMAC secret unavailable"
        case .insufficientDiskSpace(let modelID, let requiredBytes, let availableBytes):
            let gb = { (bytes: Int64) in String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
            return "not enough free disk space to download \(modelID): need \(gb(requiredBytes)), \(gb(availableBytes)) available"
        case .downloadBudgetExceeded(let modelID, let requiredBytes, let remainingBytes):
            let gb = { (bytes: Int64) in String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
            return "run download cap reached before \(modelID): need \(gb(requiredBytes)), \(gb(remainingBytes)) left in this run"
        case .unsupportedModelType(let modelID, let modelType):
            return "\(modelID) has model_type \(modelType), which this build cannot load; not downloaded"
        }
    }

    /// Errors that disqualify one catalog candidate without ending the sweep:
    /// an unusable artifact, or a model too large for the remaining disk.
    var perCandidateSkipReason: String? {
        switch self {
        case .invalidArtifact(let message): return message
        case .insufficientDiskSpace, .downloadBudgetExceeded, .unsupportedModelType: return description
        default: return nil
        }
    }
}

enum AutotuneRecommendWarning: String, CaseIterable {
    case candidateCatalogFallbackUsed = "candidate_catalog_fallback_used"
    case candidateCatalogIntegrityFailure = "candidate_catalog_integrity_failure"
    case candidateCatalogUpdateRequired = "candidate_catalog_update_required"
    case candidateCatalogStale = "candidate_catalog_stale"
    case demandRankFallbackUsed = "demand_rank_fallback_used"
    case demandRankIntegrityFailure = "demand_rank_integrity_failure"
    case demandRankUpdateRequired = "demand_rank_update_required"
    case demandRankStale = "demand_rank_stale"
    case hardwareTierUnknown = "hardware_tier_unknown"
    case rateCardFallbackUsed = "rate_card_fallback_used"
    case rateCardIntegrityFailure = "rate_card_integrity_failure"
    case rateCardUpdateRequired = "rate_card_update_required"
    case rateCardStale = "rate_card_stale"
    /// SPEC-023 §3.7.6: artifact-feed classes fail closed for artifact-derived
    /// capabilities ONLY and never block paid recommendation or coordinator
    /// join (rule 6); they are deliberately absent from every blocking set.
    case catalogArtifactFeedFallbackUsed = "catalog_artifact_feed_fallback_used"
    case catalogArtifactFeedIntegrityFailure = "catalog_artifact_feed_integrity_failure"
    case catalogArtifactFeedUpdateRequired = "catalog_artifact_feed_update_required"
    case catalogArtifactFeedStale = "catalog_artifact_feed_stale"
    case noEligibleModel = "no_eligible_model"
    /// v1.7.6 Track A1: at least one recommended candidate had no
    /// specific rate-card row and is being priced against the coord's
    /// "default" fallback tier. Coord's `RateFor` already falls through
    /// to this row for served inference, so credits still flow — the
    /// warning surfaces the discovery-tier pricing to the operator.
    case rateCardDefaultTierUsed = "rate_card_default_tier_used"
    /// Sustained CRITICAL memory pressure across the Stage 1 probe. Paid
    /// recommendations treat this as a hard eligibility veto (#742 /
    /// SPEC-023 v0.9); the warning still surfaces so donor-mode transcripts can
    /// name the reason. Advisory WARNING-majority pressure (not a critical
    /// veto) is logged to local probe-safety telemetry, not this wire warning.
    case swapObservedUnderLoad = "swap_observed_under_load"
    /// Advisory QoS warning when measured TPS misses the signed catalog target.
    case tpsBelowGate = "tps_below_gate"
    /// Advisory QoS warning when measured TTFT exceeds the signed catalog target.
    case ttftAboveGate = "ttft_above_gate"
    /// Paid-path veto when measured TTFT exceeds the buyer-facing operator ceiling.
    case buyerTTFTCeilingExceeded = "buyer_ttft_ceiling_exceeded"
}

extension Collection where Element == AutotuneRecommendWarning {
    /// Warnings that must block artifact-derived capabilities. Feed age is
    /// advisory (SPEC-023 v0.22.15): a valid signed, release-bound feed that
    /// is merely old stays usable.
    var blockingArtifactFeedWarnings: [AutotuneRecommendWarning] {
        filter { $0 != .catalogArtifactFeedStale }
    }
}

enum BandwidthTier: String, Codable, CaseIterable, Comparable {
    case c = "C"
    case b = "B"
    case a = "A"
    case s = "S"
    case unknown = "unknown"

    private var order: Int {
        switch self {
        case .unknown, .c: return 0
        case .b: return 1
        case .a: return 2
        case .s: return 3
        }
    }

    static func < (lhs: BandwidthTier, rhs: BandwidthTier) -> Bool {
        lhs.order < rhs.order
    }

    func satisfies(minimum: BandwidthTier) -> Bool {
        self.order >= minimum.order
    }

    static func derive(chip: String) -> BandwidthTier {
        let normalized = chip.lowercased()
        if normalized.contains("ultra") {
            if let generation = appleSiliconGeneration(normalized) {
                return generation >= 3 ? .s : .a
            }
            if normalized.contains("m3") || normalized.contains("m4") {
                return .s
            }
            if normalized.contains("m1") || normalized.contains("m2") {
                return .a
            }
            return .s
        }
        // Non-Ultra chips are tiered by Apple's published memory bandwidth:
        // decode speed follows bandwidth, not the chip's name. A chip missing
        // from the table keeps the name rule.
        if let bandwidth = publishedBandwidthGBps(normalized) {
            if bandwidth >= tierAMinimumBandwidthGBps { return .a }
            if bandwidth >= tierBMinimumBandwidthGBps { return .b }
            return .c
        }
        if normalized.contains("max") {
            return .a
        }
        if normalized.contains("pro") {
            return .b
        }
        return .c
    }

    /// The slowest tier-A chip: M4 Pro (273 GB/s), just below the binned
    /// M3 Max (300 GB/s) that has always been tier A.
    static let tierAMinimumBandwidthGBps = 273
    /// The slowest tier-B chip: M3 Pro (150 GB/s).
    static let tierBMinimumBandwidthGBps = 150

    /// Apple's published unified-memory bandwidth (GB/s) for each non-Ultra
    /// chip, at its lowest configuration (a binned Max is slower than the
    /// full part).
    static let publishedBandwidthTableGBps: [String: Int] = [
        "m1": 68, "m1 pro": 200, "m1 max": 400,
        "m2": 100, "m2 pro": 200, "m2 max": 400,
        "m3": 100, "m3 pro": 150, "m3 max": 300,
        "m4": 120, "m4 pro": 273, "m4 max": 410,
        "m5": 153, "m5 pro": 307, "m5 max": 460,
    ]

    /// The published bandwidth for a lowercased chip name such as
    /// `apple m4 pro`, or nil for an Ultra, an unknown generation or an
    /// unrecognised name.
    static func publishedBandwidthGBps(_ normalizedChip: String) -> Int? {
        guard !normalizedChip.contains("ultra"),
              let generation = appleSiliconGeneration(normalizedChip)
        else { return nil }
        let variant = normalizedChip.contains("max") ? " max" : (normalizedChip.contains("pro") ? " pro" : "")
        return publishedBandwidthTableGBps["m\(generation)\(variant)"]
    }

    private static func appleSiliconGeneration(_ normalizedChip: String) -> Int? {
        guard let match = normalizedChip.range(of: #"m[0-9]+"#, options: .regularExpression) else {
            return nil
        }
        return Int(normalizedChip[match].dropFirst())
    }
}

struct AutotuneRecommendHardware: Equatable {
    var machine: String?
    var chip: String
    var memoryGB: Int
    var bandwidthTier: BandwidthTier
    var detected: Bool
    var osVersion: String
    var binaryVersion: String
    var diversificationID: String
    var hardwareIdentityHash: String

    init(machine: String? = nil, fingerprint: MachineFingerprint, hmacIdentity: HMACIdentity) {
        self.machine = machine
        self.chip = fingerprint.chip
        self.memoryGB = max(1, fingerprint.ramGB)
        self.bandwidthTier = BandwidthTier.derive(chip: fingerprint.chip)
        self.detected = true
        self.osVersion = fingerprint.osVersion
        self.binaryVersion = fingerprint.binaryVersion
        self.diversificationID = hmacIdentity.diversificationID
        self.hardwareIdentityHash = hmacIdentity.cacheIdentityHash
    }

    init(
        machine: String?,
        chip: String,
        memoryGB: Int,
        bandwidthTier: BandwidthTier,
        detected: Bool = true,
        osVersion: String,
        binaryVersion: String,
        diversificationID: String,
        hardwareIdentityHash: String
    ) {
        self.machine = machine
        self.chip = chip
        self.memoryGB = max(1, memoryGB)
        self.bandwidthTier = bandwidthTier
        self.detected = detected
        self.osVersion = osVersion
        self.binaryVersion = binaryVersion
        self.diversificationID = diversificationID
        self.hardwareIdentityHash = hardwareIdentityHash
    }
}

extension AutotuneRecommendHardware {
    var recommendedMaxContext: Int {
        ProviderCapacity.defaultContextTokens(forPhysicalMemoryGB: memoryGB)
    }

    func recommendedMaxContext(
        modelID: String,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        verifiedArtifactSizeBytes: Int? = nil,
        catalogMinRAMGB: Int,
        draftModel: String?
    ) -> Int {
        let hardwareCap = recommendedMaxContext
        let modelCap = AutotuneModelContextCap.safeMaxContextTokens(
            hardwareMemoryGB: memoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            modelID: modelID,
            verifiedConfigJSONData: verifiedConfigJSONData,
            verifiedConfigSHA256: verifiedConfigSHA256,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        )
        // Without the draft term, a provider with `draft_model` configured
        // would refuse to start on the value an apply writes.
        let draftCap = ProviderCapacity.draftModelContextLimit(physicalMemoryGB: memoryGB, draftModel: draftModel)
        return min(hardwareCap, modelCap, draftCap ?? .max)
    }

    /// The uncalibrated serve context for a recommendation on this hardware
    /// (SPEC-023-R018 item 9). Tier 1 without a draft model follows the paged
    /// serve plan so Inkling emits its honest two-row paged context for plain
    /// recommendations, `--calibrate-concurrency`, and `--calibrate-context`
    /// bounds alike; higher tiers and draft-pinned configs keep
    /// `recommendedMaxContext`. Both the recommend writer and
    /// `models adopt-recommendation` call this single function.
    func recommendedServeContext(
        modelID: String,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        verifiedArtifactSizeBytes: Int? = nil,
        catalogMinRAMGB: Int,
        draftModel: String?
    ) -> Int {
        let baseContext = recommendedMaxContext(
            modelID: modelID,
            verifiedConfigJSONData: verifiedConfigJSONData,
            verifiedConfigSHA256: verifiedConfigSHA256,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes,
            catalogMinRAMGB: catalogMinRAMGB,
            draftModel: draftModel
        )
        let hasDraft = ProviderCapacity.draftModelContextLimit(
            physicalMemoryGB: memoryGB,
            draftModel: draftModel
        ) != nil
        guard !hasDraft, recommendedMaxBatch <= 1 else {
            return baseContext
        }
        let fullFit = verifiedConfigJSONData.flatMap { data in
            verifiedConfigSHA256.flatMap { sha in
                AutotuneModelContextCap.memoryFitBatchDepth(
                    configData: data,
                    verifiedConfigSHA256: sha,
                    hardwareMemoryGB: memoryGB,
                    catalogMinRAMGB: catalogMinRAMGB,
                    calibrationContextTokens: baseContext,
                    verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
                )
            }
        }
        let pagedFit = verifiedConfigJSONData.flatMap { data in
            verifiedConfigSHA256.flatMap { sha in
                AutotuneModelContextCap.pagedFitBatchDepth(
                    configData: data,
                    verifiedConfigSHA256: sha,
                    hardwareMemoryGB: memoryGB,
                    catalogMinRAMGB: catalogMinRAMGB,
                    contextTokens: baseContext,
                    verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
                )
            }
        }
        return AutotuneModelContextCap.pagedServePlan(
            context: baseContext,
            tierConstant: recommendedMaxBatch,
            fullContextFit: fullFit,
            pagedFit: pagedFit,
            verifiedConfigJSONData: verifiedConfigJSONData,
            verifiedConfigSHA256: verifiedConfigSHA256,
            hardwareMemoryGB: memoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        ).context
    }

    var recommendedMaxBatch: Int {
        let normalizedChip = chip.lowercased()
        if normalizedChip.contains("ultra") {
            if memoryGB >= 256 {
                return 8
            }
            if memoryGB >= 128 {
                return 4
            }
            if memoryGB >= 96 {
                return 3
            }
            return 1
        }
        if normalizedChip.contains("max"), memoryGB >= 48 {
            return 2
        }
        return 1
    }

    /// The blind chip/RAM tier constant, with no memory-fit term.
    static func tierBatch(chip: String, memoryGB: Int) -> Int {
        AutotuneRecommendHardware(
            machine: nil,
            chip: chip,
            memoryGB: memoryGB,
            bandwidthTier: BandwidthTier.derive(chip: chip),
            osVersion: "",
            binaryVersion: "",
            diversificationID: "",
            hardwareIdentityHash: ""
        ).recommendedMaxBatch
    }
}

enum AutotuneModelContextCap {
    /// The smallest serve context this cap ever emits: the memory-safe floor
    /// when the KV budget is exhausted. It is never a stand-in for an unknown
    /// model or memory bound (#1689).
    static let minimumServeContext = 4_000

    private static let minimumAcceptedContext = 4_000
    static let maximumAcceptedContext = 1_000_000
    private static let bytesPerKVElement = 2
    private static let memorySafetyFractionNumerator = 3
    private static let memorySafetyFractionDenominator = 4
    private static let bytesPerGB: UInt64 = 1_073_741_824

    private static let configFieldPaths: [[String]] = [
        ["max_position_embeddings"],
        ["max_sequence_length"],
        ["max_seq_len"],
        ["seq_length"],
        ["n_ctx"],
        ["context_length"],
        ["text_config", "max_position_embeddings"],
        ["text_config", "max_sequence_length"],
        ["text_config", "max_seq_len"],
        ["text_config", "seq_length"],
        ["text_config", "n_ctx"],
        ["text_config", "context_length"]
    ]

    static func declaredMaxContextTokens(modelID: String, verifiedConfigJSONData: Data?) -> Int? {
        if let verifiedConfigJSONData,
           let value = declaredMaxContextTokens(configData: verifiedConfigJSONData)
        {
            return value
        }
        return knownDeclaredMaxContextTokens(modelID: modelID)
    }

    static func safeMaxContextTokens(
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        modelID: String,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> Int {
        // An unknown bound leaves the caller's RAM-tier default in charge, the
        // same cap `serve` uses without an override. Falling to the 4,000-token
        // floor here wrote a 4K production cap on 256 GB Macs (#1689).
        let architecturalCap = declaredMaxContextTokens(
            modelID: modelID,
            verifiedConfigJSONData: verifiedConfigJSONData
        ) ?? maximumAcceptedContext
        guard let verifiedConfigJSONData,
              let verifiedConfigSHA256,
              Data(SHA256.hash(data: verifiedConfigJSONData)).hexLower == verifiedConfigSHA256,
              let memoryCap = memorySafeContextTokens(
                configData: verifiedConfigJSONData,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
              )
        else {
            return architecturalCap
        }
        return min(architecturalCap, memoryCap)
    }

    static func declaredMaxContextTokens(configData: Data) -> Int? {
        guard let root = strictConfigRoot(configData) else {
            return nil
        }

        for path in configFieldPaths {
            if let value = intValue(in: root, path: path), let saneValue = saneContext(value) {
                return saneValue
            }
        }
        return nil
    }

    static func memorySafeContextTokens(
        configData: Data,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> Int? {
        // Zero per-token KV bytes (no full-attention layer) bind nothing: the
        // memory term drops out like an unknown one.
        guard let root = strictConfigRoot(configData),
              let bytesPerToken = kvCacheBytesPerToken(in: root),
              bytesPerToken > 0
        else {
            return nil
        }

        // The one row's fixed recurrent state comes out of the budget before
        // the per-token term divides it.
        let budgetBytes = usableKVBytes(
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        )
        let fixedBytes = UInt64(recurrentStateBytesPerSequence(in: root))
        let usableKVBytes = budgetBytes > fixedBytes ? budgetBytes - fixedBytes : 0
        let additionalTokens = Int(min(
            UInt64(maximumAcceptedContext - minimumServeContext),
            usableKVBytes / UInt64(bytesPerToken)
        ))
        return saneContext(minimumServeContext + additionalTokens)
    }

    /// SPEC-023-R009 §9.2 step 1: the largest concurrent batch depth whose
    /// per-slot KV cache at the emitted production `calibrationContextTokens`
    /// fits the SAME §5/§9 memory-safety envelope `memorySafeContextTokens`
    /// uses for single-slot context sizing. `usableKVBytes` is the shared KV
    /// budget (3/4 of spare RAM after weights + reserve); dividing by one
    /// slot's KV footprint (`bytesPerToken * context`) yields the slot count.
    /// Returns nil when the verified config is unavailable or its bytes do not
    /// hash to `verifiedConfigSHA256`, or the KV geometry is unreadable — the
    /// caller then falls back to the CONSERVATIVE chip/RAM tier constant (never
    /// the served hard cap), so a box whose memory fit cannot be proven is never
    /// swept above the capacity it already advertises. Clamped to >= 1.
    static func memoryFitBatchDepth(
        configData: Data,
        verifiedConfigSHA256: String,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        calibrationContextTokens: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> Int? {
        guard calibrationContextTokens >= 1,
              Data(SHA256.hash(data: configData)).hexLower == verifiedConfigSHA256,
              let root = strictConfigRoot(configData),
              let bytesPerToken = kvCacheBytesPerToken(in: root)
        else {
            return nil
        }
        let usableKVBytes = usableKVBytes(
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        )
        // One slot holds a full-context KV cache plus its fixed recurrent
        // state; guard the arithmetic against overflow before dividing.
        guard let perSlotTokenBytes = checkedProduct([UInt64(bytesPerToken), UInt64(calibrationContextTokens)]),
              case let perSlot = perSlotTokenBytes.addingReportingOverflow(UInt64(recurrentStateBytesPerSequence(in: root))),
              !perSlot.overflow,
              perSlot.partialValue > 0
        else {
            return nil
        }
        let perSlotKVBytes = perSlot.partialValue
        let slots = usableKVBytes / perSlotKVBytes
        return max(1, Int(min(slots, UInt64(Int.max))))
    }

    /// Largest slot count at which one row may hold `contextTokens` and every
    /// other row holds `minimumServeContext`, plus fixed window state once per
    /// row. Rows are paged, so the planner does not reserve a full context for
    /// every row. Nil when the geometry cannot be read. One when even a single
    /// full row does not fit: the context was already sized for that row.
    static func pagedFitBatchDepth(
        configData: Data,
        verifiedConfigSHA256: String,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        contextTokens: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> Int? {
        guard contextTokens >= 1,
              Data(SHA256.hash(data: configData)).hexLower == verifiedConfigSHA256,
              let root = strictConfigRoot(configData),
              let bytesPerToken = kvCacheBytesPerToken(in: root),
              bytesPerToken > 0
        else {
            return nil
        }
        let fixedBytes = recurrentStateBytesPerSequence(in: root)
        let budget = usableKVBytes(
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        )
        guard let one = pagedReservationBytes(
            context: contextTokens,
            slots: 1,
            bytesPerToken: bytesPerToken,
            fixedBytesPerRow: fixedBytes
        ) else {
            return nil
        }
        if one > budget {
            return 1
        }
        let limit = ProviderCapacity.maxConcurrencyOverrideLimit
        var low = 1
        var high = limit
        var best = 1
        while low <= high {
            let middle = low + (high - low) / 2
            guard let cost = pagedReservationBytes(
                context: contextTokens,
                slots: middle,
                bytesPerToken: bytesPerToken,
                fixedBytesPerRow: fixedBytes
            ), cost <= budget else {
                high = middle - 1
                continue
            }
            best = middle
            low = middle + 1
        }
        return best
    }

    /// SPEC-023-R018 item 9: a generated slot count lowered so that many
    /// full-context KV caches at `context` fit the `memoryFitBatchDepth`
    /// envelope. Unknown geometry leaves `slots` unchanged; callers pass a
    /// value already at or below the chip/RAM tier constant or a calibrated
    /// depth bounded the same way.
    static func memoryBoundedSlots(
        _ slots: Int,
        context: Int,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> Int {
        guard let verifiedConfigJSONData, let verifiedConfigSHA256,
              let fit = memoryFitBatchDepth(
                  configData: verifiedConfigJSONData,
                  verifiedConfigSHA256: verifiedConfigSHA256,
                  hardwareMemoryGB: hardwareMemoryGB,
                  catalogMinRAMGB: catalogMinRAMGB,
                  calibrationContextTokens: context,
                  verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
              )
        else {
            return slots
        }
        return max(1, min(slots, fit))
    }

    /// SPEC-023-R018 item 9, warm-switch direction: the largest context at or
    /// below `context` at which `slots` full-context KV caches fit the
    /// `memoryFitBatchDepth` envelope, never below `minimumServeContext`.
    /// Unknown geometry leaves `context`. Nil when `slots` do not fit even at
    /// `min(context, minimumServeContext)`: the caller must lower the slot
    /// count (see `memoryBoundedServePair`), never serve the floor as if it fit.
    static func memoryBoundedContext(
        _ context: Int,
        slots: Int,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> Int? {
        func fits(_ candidate: Int) -> Bool {
            memoryBoundedSlots(
                slots,
                context: candidate,
                verifiedConfigJSONData: verifiedConfigJSONData,
                verifiedConfigSHA256: verifiedConfigSHA256,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
            ) >= slots
        }
        guard slots > 1, !fits(context) else {
            return context
        }
        guard context > minimumServeContext, fits(minimumServeContext) else {
            return nil
        }
        // The fitting slot count only falls as the context grows, so the
        // largest fitting context is found by bisection.
        var low = minimumServeContext
        var high = context
        while high - low > 1 {
            let middle = low + (high - low) / 2
            if fits(middle) {
                low = middle
            } else {
                high = middle
            }
        }
        return low
    }

    /// SPEC-023-R018 item 9: the served (context, slots) pair. The context
    /// gives way first (`memoryBoundedContext`); when even the floor does not
    /// fit, the context stays at `min(context, minimumServeContext)` and the
    /// slot count comes down to what fits there (at least 1).
    static func memoryBoundedServePair(
        context: Int,
        slots: Int,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> (context: Int, slots: Int) {
        if let bounded = memoryBoundedContext(
            context,
            slots: slots,
            verifiedConfigJSONData: verifiedConfigJSONData,
            verifiedConfigSHA256: verifiedConfigSHA256,
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        ) {
            return (bounded, slots)
        }
        let floorContext = min(context, minimumServeContext)
        return (floorContext, memoryBoundedSlots(
            slots,
            context: floorContext,
            verifiedConfigJSONData: verifiedConfigJSONData,
            verifiedConfigSHA256: verifiedConfigSHA256,
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        ))
    }

    /// Slot count served for this Mac. The baseline is the full-context memory
    /// fit, or the chip/RAM tier constant when that fit is unknown. The paged
    /// reservation may only raise the count. A positive policy ceiling only
    /// caps. `withheld` (a rollout-off revocation of this build) forces 1.
    /// Unknown geometry (`fullContextFit` and `pagedFit` both nil) takes
    /// `unknownGeometryRows` when the caller passes this Mac's memory and the
    /// catalog `min_ram_gb`, else the tier constant.
    static func plannedRowCount(
        tierConstant: Int,
        pagedFit: Int?,
        fullContextFit: Int? = nil,
        policyCeiling: Int? = nil,
        withheld: Bool = false,
        hardwareMemoryGB: Int? = nil,
        catalogMinRAMGB: Int? = nil
    ) -> Int {
        if withheld {
            return 1
        }
        let limit = ProviderCapacity.maxConcurrencyOverrideLimit
        var unknownGeometryBaseline = tierConstant
        if fullContextFit == nil, pagedFit == nil, let hardwareMemoryGB {
            unknownGeometryBaseline = unknownGeometryRows(
                tierConstant: tierConstant,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB
            )
        }
        let baseline = min(limit, max(1, fullContextFit ?? unknownGeometryBaseline))
        let paged = pagedFit.map { min(limit, max(1, $0)) } ?? baseline
        let raised = max(baseline, paged)
        let capped = (policyCeiling ?? 0) > 0 ? min(raised, policyCeiling ?? raised) : raised
        return max(1, min(capped, limit))
    }

    /// The row bound planned when the model's KV geometry is unknown (no
    /// verified config, or one whose attention geometry cannot be read). If
    /// the signed catalog `min_ram_gb` plus the safety margin leaves KV room
    /// on this Mac, rows open to one per `unknownGeometryRowKVBytes` of that
    /// room, at least 1 and at most `unknownGeometryRowCeiling` (within the
    /// 8 GB memory-tier cap), and the CB self-check and the runtime MLX
    /// memory admission check decide the rows served; paged KV grows on
    /// demand, so a planned row reserves no memory. Otherwise, or without a
    /// catalog row, the chip/RAM tier constant stands. Never below it.
    static func unknownGeometryRows(tierConstant: Int, hardwareMemoryGB: Int, catalogMinRAMGB: Int?) -> Int {
        let tier = max(1, tierConstant)
        guard let catalogMinRAMGB, catalogMinRAMGB > 0,
              let memoryBytes = checkedProduct([UInt64(max(hardwareMemoryGB, 0)), bytesPerGB])
        else {
            return tier
        }
        let room = usableKVBytes(
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: nil
        )
        guard room > 0 else { return tier }
        let byRoom = Int(min(room / unknownGeometryRowKVBytes, UInt64(unknownGeometryRowCeiling)))
        let rows = ProviderCapacity.boundedServingRows(max(1, byRoom), physicalMemoryBytes: memoryBytes)
        return max(tier, rows)
    }

    /// KV room one unknown-geometry row is planned at: a 4,000-token row
    /// (`minimumServeContext`) at 128 KiB per token, an 8B-class GQA model
    /// at bf16. Room for less than one such row plans a single row.
    static let unknownGeometryRowKVBytes: UInt64 = 512 * 1_048_576

    /// The most rows an unknown-geometry plan opens to: the tier and
    /// autotune bound of SPEC-023-R009 (`ProviderCapacity`), not a measured
    /// per-model number. The self-check ladder measures within it.
    static let unknownGeometryRowCeiling = 8

    /// The served pair when rows are paged: one row at `context`, every other
    /// row at `minimumServeContext`, plus fixed window bytes per row. The
    /// context gives way only when that reservation does not fit, never below
    /// `minimumServeContext`; then the slot count comes down. Unknown geometry
    /// leaves the pair unchanged.
    static func pagedBoundedServePair(
        context: Int,
        slots: Int,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> (context: Int, slots: Int) {
        let requested = max(1, slots)
        // A one-row plan keeps the caller's context. Shrinking it by the
        // 4,000-token floor made every 1-row Mac shorter than main.
        if requested < 2 {
            return (context, 1)
        }
        guard let verifiedConfigJSONData,
              let verifiedConfigSHA256,
              Data(SHA256.hash(data: verifiedConfigJSONData)).hexLower == verifiedConfigSHA256,
              let root = strictConfigRoot(verifiedConfigJSONData),
              let bytesPerToken = kvCacheBytesPerToken(in: root),
              bytesPerToken > 0
        else {
            return (context, requested)
        }
        let fixedBytes = recurrentStateBytesPerSequence(in: root)
        let budget = usableKVBytes(
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        )
        func fits(_ candidateContext: Int, _ candidateSlots: Int) -> Bool {
            guard candidateContext >= 1, candidateSlots >= 1,
                  let cost = pagedReservationBytes(
                    context: candidateContext,
                    slots: candidateSlots,
                    bytesPerToken: bytesPerToken,
                    fixedBytesPerRow: fixedBytes
                  )
            else {
                return false
            }
            return cost <= budget
        }
        if fits(context, requested) {
            return (context, requested)
        }
        let floorContext = min(max(context, 1), minimumServeContext)
        if context > minimumServeContext, fits(minimumServeContext, requested) {
            var low = minimumServeContext
            var high = context
            while high - low > 1 {
                let middle = low + (high - low) / 2
                if fits(middle, requested) {
                    low = middle
                } else {
                    high = middle
                }
            }
            return (low, requested)
        }
        var best = 1
        var low = 1
        var high = requested
        while low <= high {
            let middle = low + (high - low) / 2
            if fits(floorContext, middle) {
                best = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        // Dropping to one row must not keep the shortened floor context.
        if best < 2 {
            return (context, 1)
        }
        return (floorContext, best)
    }

    /// The pair `serve` runs after `plannedRowCount`. Two or more rows may
    /// lower the context until that reservation fits. One row keeps
    /// `context`, except an Inkling continuous-batching cache: it stores
    /// every visit's full history, so a context one row cannot hold becomes
    /// the largest context at which two rows fit, or one honest row when
    /// two do not. A revocation and a policy ceiling of 1 stay at one row.
    static func pagedServePlan(
        context: Int,
        tierConstant: Int,
        fullContextFit: Int?,
        pagedFit: Int?,
        policyCeiling: Int? = nil,
        withheld: Bool = false,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> (context: Int, slots: Int) {
        let planned = plannedRowCount(
            tierConstant: tierConstant,
            pagedFit: pagedFit,
            fullContextFit: fullContextFit,
            policyCeiling: policyCeiling,
            withheld: withheld,
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB
        )
        return pagedServedContext(
            context: context,
            slots: planned,
            allowInklingRaise: !withheld && policyCeiling != 1,
            verifiedConfigJSONData: verifiedConfigJSONData,
            verifiedConfigSHA256: verifiedConfigSHA256,
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        )
    }

    /// Context for a row count that is already decided (policy ceiling and
    /// the M1/M2 cap included). `allowInklingRaise` searches a shorter
    /// Inkling context that fits two continuous-batching rows when `slots`
    /// is 1.
    static func pagedServedContext(
        context: Int,
        slots: Int,
        allowInklingRaise: Bool = false,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int? = nil
    ) -> (context: Int, slots: Int) {
        let requested = max(1, slots)
        if requested >= 2 {
            let bounded = pagedBoundedServePair(
                context: context,
                slots: requested,
                verifiedConfigJSONData: verifiedConfigJSONData,
                verifiedConfigSHA256: verifiedConfigSHA256,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
            )
            if bounded.slots >= 2 {
                return bounded
            }
            return honestSingleRowContext(
                context: context,
                verifiedConfigJSONData: verifiedConfigJSONData,
                verifiedConfigSHA256: verifiedConfigSHA256,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
            )
        }
        if allowInklingRaise, isInklingPagedLayout(verifiedConfigJSONData, verifiedConfigSHA256: verifiedConfigSHA256) {
            let raised = pagedBoundedServePair(
                context: context,
                slots: 2,
                verifiedConfigJSONData: verifiedConfigJSONData,
                verifiedConfigSHA256: verifiedConfigSHA256,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
            )
            if raised.slots >= 2 {
                return raised
            }
        }
        return honestSingleRowContext(
            context: context,
            verifiedConfigJSONData: verifiedConfigJSONData,
            verifiedConfigSHA256: verifiedConfigSHA256,
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        )
    }

    /// Tokens the paged pool covers for the rows the planner promises: at
    /// least one row at `contextTokens` and every other row at the
    /// 4,000-token floor, raised to `memoryBudgetTokens` (what this Mac's
    /// KV memory envelope holds, `memoryBudgetPoolTokens`) when that is
    /// larger. The pool is a logical admission cap; KV buffers grow on
    /// demand and the scheduler's MLX memory admission check still defers
    /// a row that memory cannot hold, so concurrent long rows are bounded
    /// by memory, not by the 4,000-token floor.
    static func pagedPoolTokens(contextTokens: Int, rows: Int, memoryBudgetTokens: Int? = nil) -> Int {
        let context = max(0, contextTokens)
        let promised: Int
        if rows > 1 {
            let floor = min(context, minimumServeContext)
            let (extra, extraOverflow) = floor.multipliedReportingOverflow(by: rows - 1)
            let (total, totalOverflow) = context.addingReportingOverflow(extraOverflow ? Int.max : extra)
            promised = extraOverflow || totalOverflow ? Int.max : total
        } else {
            promised = context
        }
        return max(promised, memoryBudgetTokens ?? 0)
    }

    /// Tokens of KV this Mac's memory envelope holds for the model: the
    /// shared KV budget (`usableKVBytes`, 3/4 of RAM after weights and the
    /// safety margin) less each row's fixed state, over the per-token KV
    /// bytes. Nil when the config does not hash to `verifiedConfigSHA256`,
    /// its geometry is unreadable, or it keeps no per-token KV.
    /// `otherResidentSizesBytes` (#2548): the weights of the other models
    /// resident beside this one (a warm set); the envelope is then what is
    /// left after all of them, this model counted at its verified size or
    /// else its `min_ram_gb`.
    static func memoryBudgetPoolTokens(
        configData: Data,
        verifiedConfigSHA256: String,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        rows: Int,
        verifiedArtifactSizeBytes: Int? = nil,
        otherResidentSizesBytes: [Int] = []
    ) -> Int? {
        guard Data(SHA256.hash(data: configData)).hexLower == verifiedConfigSHA256,
              let root = strictConfigRoot(configData),
              let bytesPerToken = kvCacheBytesPerToken(in: root),
              bytesPerToken > 0,
              let fixed = checkedProduct([UInt64(max(1, rows)), UInt64(recurrentStateBytesPerSequence(in: root))])
        else {
            return nil
        }
        let budget: UInt64
        if otherResidentSizesBytes.isEmpty {
            budget = usableKVBytes(
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
            )
        } else {
            let catalogBytes = max(catalogMinRAMGB, 1).multipliedReportingOverflow(by: 1_073_741_824)
            let own = verifiedArtifactSizeBytes.flatMap { $0 > 0 ? $0 : nil }
                ?? (catalogBytes.overflow ? Int.max : catalogBytes.partialValue)
            budget = usableKVBytes(
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizesBytes: [own] + otherResidentSizesBytes
            )
        }
        guard budget > fixed else { return 0 }
        return Int(min((budget - fixed) / UInt64(bytesPerToken), UInt64(Int.max)))
    }

    /// The paged pool a serve builds its runtime with: `pagedPoolTokens`
    /// raised to the memory budget when the served model's facts are known.
    /// `verifiedConfigSHA256` is the bound artifact's config hash; without
    /// one the bytes are hashed as read, as `AutoServedSlots.pagedFitSlots`
    /// does. The budget needs the config bytes and a catalog min_ram_gb, or
    /// a verified artifact binding with its size; otherwise the pool is
    /// today's promise. `otherResidentWeightsBytes` (#2548): the weights of
    /// the other models resident beside this one (a warm member counts the
    /// boot model's); an unknown (0) size there keeps today's promise.
    static func servePagedPoolTokens(
        contextTokens: Int,
        rows: Int,
        configJSONData: Data?,
        verifiedConfigSHA256: String? = nil,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int?,
        weightsBytes: UInt64?,
        verifiedArtifactBinding: Bool,
        otherResidentWeightsBytes: [UInt64] = []
    ) -> Int {
        let artifactBytes = weightsBytes.flatMap { $0 > 0 && $0 <= UInt64(Int.max) ? Int($0) : nil }
        let others = otherResidentWeightsBytes.compactMap { $0 > 0 && $0 <= UInt64(Int.max) ? Int($0) : nil }
        var budget: Int?
        if let configJSONData,
           hardwareMemoryGB > 0,
           others.count == otherResidentWeightsBytes.count,
           catalogMinRAMGB != nil || (verifiedArtifactBinding && artifactBytes != nil) {
            budget = memoryBudgetPoolTokens(
                configData: configJSONData,
                verifiedConfigSHA256: verifiedConfigSHA256 ?? Data(SHA256.hash(data: configJSONData)).hexLower,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB ?? 1,
                rows: rows,
                verifiedArtifactSizeBytes: artifactBytes,
                otherResidentSizesBytes: others
            )
        }
        return pagedPoolTokens(contextTokens: contextTokens, rows: rows, memoryBudgetTokens: budget)
    }

    private static func honestSingleRowContext(
        context: Int,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int?
    ) -> (context: Int, slots: Int) {
        guard isInklingPagedLayout(verifiedConfigJSONData, verifiedConfigSHA256: verifiedConfigSHA256),
              !pagedReservationFits(
                context: context,
                slots: 1,
                verifiedConfigJSONData: verifiedConfigJSONData,
                verifiedConfigSHA256: verifiedConfigSHA256,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
              )
        else {
            return (context, 1)
        }
        if let honest = largestFittingPagedContext(
            context: context,
            slots: 1,
            verifiedConfigJSONData: verifiedConfigJSONData,
            verifiedConfigSHA256: verifiedConfigSHA256,
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        ) {
            return (honest, 1)
        }
        return (min(max(context, 1), minimumServeContext), 1)
    }

    private static func isInklingPagedLayout(_ data: Data?, verifiedConfigSHA256: String?) -> Bool {
        guard let data, let verifiedConfigSHA256,
              Data(SHA256.hash(data: data)).hexLower == verifiedConfigSHA256,
              let root = strictConfigRoot(data),
              PagedKVInkling2Layout(config: root) != nil,
              let bytesPerToken = kvCacheBytesPerToken(in: root),
              bytesPerToken > 0
        else { return false }
        return true
    }

    private static func pagedReservationFits(
        context: Int,
        slots: Int,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int?
    ) -> Bool {
        guard context >= 1, slots >= 1,
              let verifiedConfigJSONData, let verifiedConfigSHA256,
              Data(SHA256.hash(data: verifiedConfigJSONData)).hexLower == verifiedConfigSHA256,
              let root = strictConfigRoot(verifiedConfigJSONData),
              let bytesPerToken = kvCacheBytesPerToken(in: root),
              bytesPerToken > 0,
              let cost = pagedReservationBytes(
                context: context,
                slots: slots,
                bytesPerToken: bytesPerToken,
                fixedBytesPerRow: recurrentStateBytesPerSequence(in: root)
              )
        else { return false }
        let budget = usableKVBytes(
            hardwareMemoryGB: hardwareMemoryGB,
            catalogMinRAMGB: catalogMinRAMGB,
            verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
        )
        return cost <= budget
    }

    /// Largest context at or below `context`, and at least the 4,000-token
    /// floor, where `slots` paged rows fit. Nil when they do not fit at the floor.
    private static func largestFittingPagedContext(
        context: Int,
        slots: Int,
        verifiedConfigJSONData: Data?,
        verifiedConfigSHA256: String?,
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int?
    ) -> Int? {
        func fits(_ candidate: Int) -> Bool {
            pagedReservationFits(
                context: candidate,
                slots: slots,
                verifiedConfigJSONData: verifiedConfigJSONData,
                verifiedConfigSHA256: verifiedConfigSHA256,
                hardwareMemoryGB: hardwareMemoryGB,
                catalogMinRAMGB: catalogMinRAMGB,
                verifiedArtifactSizeBytes: verifiedArtifactSizeBytes
            )
        }
        if fits(context) { return context }
        let floor = min(max(context, 1), minimumServeContext)
        guard context > floor, fits(floor) else { return fits(floor) ? floor : nil }
        var low = floor
        var high = context
        while high - low > 1 {
            let middle = low + (high - low) / 2
            if fits(middle) { low = middle } else { high = middle }
        }
        return low
    }

    /// Bytes for one full context plus `slots - 1` rows at the 4,000-token
    /// floor, and the fixed window cost on every row.
    private static func pagedReservationBytes(
        context: Int,
        slots: Int,
        bytesPerToken: Int,
        fixedBytesPerRow: Int
    ) -> UInt64? {
        guard slots >= 1, context >= 1, bytesPerToken > 0, fixedBytesPerRow >= 0 else {
            return nil
        }
        let floorTokens = min(context, minimumServeContext)
        guard let full = checkedProduct([UInt64(bytesPerToken), UInt64(context)]),
              let eachFloor = checkedProduct([UInt64(bytesPerToken), UInt64(floorTokens)])
        else {
            return nil
        }
        let others: UInt64
        if slots == 1 {
            others = 0
        } else if let product = checkedProduct([UInt64(slots - 1), eachFloor]) {
            others = product
        } else {
            return nil
        }
        let tokenBytes = full.addingReportingOverflow(others)
        guard !tokenBytes.overflow,
              let fixedAll = checkedProduct([UInt64(slots), UInt64(fixedBytesPerRow)])
        else {
            return nil
        }
        let total = tokenBytes.partialValue.addingReportingOverflow(fixedAll)
        guard !total.overflow else {
            return nil
        }
        return total.partialValue
    }

    /// SPEC-051-R006: the SPEC-023 KV envelope of one shard stage, the same 3/4 of
    /// the RAM spare after weights and the safety margin, with the stage's own
    /// tensor bytes as the weights.
    static func shardStageKVBudgetBytes(hardwareMemoryGB: Int, stageWeightBytes: Int64) -> UInt64 {
        usableKVBytes(
            hardwareMemoryGB: hardwareMemoryGB, catalogMinRAMGB: 1,
            verifiedArtifactSizeBytes: Int(clamping: max(1, stageWeightBytes)))
    }

    /// SPEC-001-R017: the same envelope with several resident models: their
    /// verified artifact sizes, summed, are the weights, and the safety
    /// margin is counted once. One size gives exactly the single-model
    /// envelope; an empty list or an unknown size falls back to
    /// `catalogMinRAMGB` as that envelope does.
    static func usableKVBytes(
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizesBytes sizes: [Int]
    ) -> UInt64 {
        var total: Int? = sizes.isEmpty ? nil : 0
        for size in sizes {
            guard size > 0, let sum = total else { total = nil; break }
            let (next, overflow) = sum.addingReportingOverflow(size)
            total = overflow ? Int.max : next
        }
        return usableKVBytes(
            hardwareMemoryGB: hardwareMemoryGB, catalogMinRAMGB: catalogMinRAMGB, verifiedArtifactSizeBytes: total)
    }

    static func usableKVBytes(
        hardwareMemoryGB: Int,
        catalogMinRAMGB: Int,
        verifiedArtifactSizeBytes: Int?
    ) -> UInt64 {
        guard let hardwareBytes = checkedProduct([UInt64(max(hardwareMemoryGB, 0)), bytesPerGB]),
              let safetyBytes = checkedProduct([UInt64(AutotuneRecommendEngine.safetyMarginGB), bytesPerGB])
        else {
            return 0
        }
        let occupiedBytes: UInt64
        if let verifiedArtifactSizeBytes, verifiedArtifactSizeBytes > 0 {
            let artifactBytes = UInt64(verifiedArtifactSizeBytes)
            let sum = artifactBytes.addingReportingOverflow(safetyBytes)
            guard !sum.overflow else {
                return 0
            }
            occupiedBytes = sum.partialValue
        } else {
            let fallbackRAMGB = UInt64(max(catalogMinRAMGB, 1))
            let fallbackSum = fallbackRAMGB.addingReportingOverflow(UInt64(AutotuneRecommendEngine.safetyMarginGB))
            guard !fallbackSum.overflow else {
                return 0
            }
            guard let fallbackOccupiedBytes = checkedProduct([
                fallbackSum.partialValue,
                bytesPerGB
            ]) else {
                return 0
            }
            occupiedBytes = fallbackOccupiedBytes
        }
        guard hardwareBytes > occupiedBytes else {
            return 0
        }
        let spareBytes = hardwareBytes - occupiedBytes
        let numerator = UInt64(memorySafetyFractionNumerator)
        let denominator = UInt64(memorySafetyFractionDenominator)
        guard denominator > 0 else {
            return 0
        }
        let quotient = spareBytes / denominator
        let remainder = spareBytes % denominator
        let scaledQuotient = quotient.multipliedReportingOverflow(by: numerator)
        let scaledRemainder = remainder.multipliedReportingOverflow(by: numerator)
        guard !scaledQuotient.overflow, !scaledRemainder.overflow else {
            return UInt64.max
        }
        let scaledRemainderQuotient = scaledRemainder.partialValue / denominator
        let total = scaledQuotient.partialValue.addingReportingOverflow(scaledRemainderQuotient)
        guard !total.overflow else {
            return UInt64.max
        }
        return total.partialValue
    }

    private static func strictConfigRoot(_ configData: Data) -> [String: Any]? {
        guard (try? AutotuneStrictJSON.rejectDuplicateKeys(configData)) != nil,
              let root = try? JSONSerialization.jsonObject(with: configData) as? [String: Any]
        else {
            return nil
        }
        return root
    }

    private static func intValue(in object: [String: Any], path: [String]) -> Int? {
        var current: Any = object
        for key in path {
            guard let dictionary = current as? [String: Any],
                  let next = dictionary[key]
            else {
                return nil
            }
            current = next
        }
        if type(of: current) == Bool.self {
            return nil
        }
        if let number = current as? NSNumber,
           CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        if let value = current as? Int {
            return value
        }
        if let value = current as? Double,
           value.isFinite,
           value.rounded(.towardZero) == value,
           let exact = Int(exactly: value) {
            return exact
        }
        if let value = current as? String {
            return Int(value)
        }
        return nil
    }

    /// Per-token KV-cache bytes for one sequence (0 for a complete hybrid
    /// stack with no full-attention layer), or nil when the verified config's
    /// attention geometry is unreadable.
    static func kvCacheBytesPerToken(configData: Data) -> Int? {
        strictConfigRoot(configData).flatMap(kvCacheBytesPerToken(in:))
    }

    /// Row-local fixed state bytes for one sequence (0 when the config has no
    /// KDA `linear_attn_config`). SPEC-039 FR-PKV13 `glm5_next` sizing input:
    /// every `linear_attention` layer holds an fp32 recurrent state
    /// (`num_heads × head_dim²`) and a bf16 short-convolution state
    /// (`(short_conv_kernel_size − 1) × 3 × num_heads × head_dim`), whatever
    /// the context.
    static func recurrentStateBytesPerSequence(configData: Data) -> Int {
        strictConfigRoot(configData).map(recurrentStateBytesPerSequence(in:)) ?? 0
    }

    private static func recurrentStateBytesPerSequence(in root: [String: Any]) -> Int {
        // Inkling continuous batching stores every visit's full history, so
        // this fixed term is 0. The serial rotating cache prices its windows
        // separately and must not size a continuous-batching row. A layout
        // whose head geometry is unreadable contributes nothing here; the
        // per-token term is then unreadable too, so the memory fit stays unknown.
        if let pricing = inklingKVPricing(in: root) {
            return pricing.fixed
        }
        let text = root["text_config"] as? [String: Any] ?? root
        guard let linear = text["linear_attn_config"] as? [String: Any],
              let heads = firstInt(in: linear, paths: [["num_heads"]]),
              let headDim = firstInt(in: linear, paths: [["head_dim"]])
        else {
            return 0
        }
        let kernel = firstInt(in: linear, paths: [["short_conv_kernel_size"]]) ?? 1
        let layerTypes = (text["layer_types"] as? [Any])?.compactMap { $0 as? String }
        let layers = layerTypes?.filter { $0 == "linear_attention" }.count
            ?? (linear["kda_layers"] as? [Any])?.count
            ?? 0
        guard layers > 0,
              let recurrent = checkedProduct([UInt64(heads), UInt64(headDim), UInt64(headDim), 4]),
              let conv = checkedProduct([UInt64(kernel - 1), 3, UInt64(heads), UInt64(headDim), UInt64(bytesPerKVElement)]),
              case let perLayer = recurrent.addingReportingOverflow(conv), !perLayer.overflow,
              let total = checkedProduct([UInt64(layers), perLayer.partialValue]),
              total <= UInt64(Int.max)
        else {
            return 0
        }
        return Int(total)
    }

    /// Multi-head latent attention (`kv_lora_rank`): each attention layer
    /// caches one bf16 latent of `kv_lora_rank + qk_rope_head_dim` values per
    /// token, not per-head K/V. A sparse-attention indexer adds its bf16 key
    /// (`index_head_dim` values, pooled over `index_kpool` tokens when
    /// `index_kpool_compress` is set), and each next-N (MTP) layer carries the
    /// same cache (SPEC-039 FR-PKV13 `glm5_next`: 11 × 1,088 + 1,088 bytes).
    private static func latentKVCacheBytesPerToken(in root: [String: Any], kvLoraRank: Int) -> Int? {
        let text = root["text_config"] as? [String: Any] ?? root
        guard let declaredLayers = firstInt(in: text, paths: [["num_hidden_layers"], ["n_layer"], ["num_layers"]]) else {
            return nil
        }
        let ropeDim = intValue(in: text, path: ["qk_rope_head_dim"]) ?? 0
        let nextNLayers = intValue(in: text, path: ["num_nextn_predict_layers"]) ?? 0
        guard ropeDim >= 0, nextNLayers >= 0 else {
            return nil
        }
        let attentionTypes: Set<String> = ["full_attention", "deepseek_sparse_attention"]
        let layerTypes = (text["layer_types"] as? [Any])?.compactMap { $0 as? String }
        let layers = layerTypes?.count == declaredLayers
            ? layerTypes?.filter { attentionTypes.contains($0) }.count ?? 0
            : declaredLayers
        var indexerBytes: UInt64 = 0
        if let indexHeadDim = firstInt(in: text, paths: [["index_head_dim"]]) {
            let pooled = (text["index_kpool_compress"] as? Bool) == true
            let kpool = pooled ? firstInt(in: text, paths: [["index_kpool"]]) ?? 1 : 1
            let keyBytes = UInt64(indexHeadDim) * UInt64(bytesPerKVElement)
            indexerBytes = (keyBytes + UInt64(kpool) - 1) / UInt64(kpool)
        }
        guard let latentBytes = checkedProduct([UInt64(kvLoraRank + ropeDim), UInt64(bytesPerKVElement)]),
              let bytes = checkedProduct([UInt64(layers + nextNLayers), latentBytes + indexerBytes]),
              bytes <= UInt64(Int.max)
        else {
            return nil
        }
        return Int(bytes)
    }

    /// Inkling 2 (`PagedKVInkling2Layout`) as continuous batching stores it:
    /// every visit, paged-attention and sliding-window, keeps full history.
    /// Nil when the config is not that layout, or when it is but the head
    /// geometry cannot be read. Slot planning must not fall through to
    /// counting every declared layer as full attention.
    private static func inklingKVPricing(in root: [String: Any]) -> (perToken: Int, fixed: Int)? {
        inklingKVPricing(in: root, storage: .pagedFullHistory)
    }

    /// The serial `RotatingKVCache` price: global visits grow, each sliding
    /// visit is one fixed window. Not a continuous-batching row size.
    static func inklingSerialRotatingKVPricing(configData: Data) -> (perToken: Int, fixed: Int)? {
        strictConfigRoot(configData).flatMap { inklingKVPricing(in: $0, storage: .serialRotatingWindow) }
    }

    private enum InklingKVStorage {
        case pagedFullHistory
        case serialRotatingWindow
    }

    private static func inklingKVPricing(
        in root: [String: Any],
        storage: InklingKVStorage
    ) -> (perToken: Int, fixed: Int)? {
        guard let layout = PagedKVInkling2Layout(config: root),
              let perVisit = attentionKVBytesPerVisit(in: root)
        else { return nil }
        var visits = 0
        var fixed: UInt64 = 0
        for kind in layout.expectedCacheKinds {
            switch kind {
            case .pagedAttention:
                visits += 1
            case .slidingWindow(let windowTokens):
                switch storage {
                case .pagedFullHistory:
                    visits += 1
                case .serialRotatingWindow:
                    guard let windowBytes = checkedProduct([UInt64(windowTokens), UInt64(perVisit)]) else { return nil }
                    let sum = fixed.addingReportingOverflow(windowBytes)
                    guard !sum.overflow else { return nil }
                    fixed = sum.partialValue
                }
            case .recurrentMamba, .pagedMLA, .deepseekV4Pool, .pagedIndexedKV, .pagedQwen4ExpKV:
                break
            }
        }
        guard let growth = checkedProduct([UInt64(visits), UInt64(perVisit)]),
              growth <= UInt64(Int.max),
              fixed <= UInt64(Int.max)
        else { return nil }
        return (Int(growth), Int(fixed))
    }

    /// Bytes of one full-attention visit for one token: `kv_heads × head_dim × 2 × 2`.
    /// The same head geometry `kvCacheBytesPerToken` uses for every other family.
    private static func attentionKVBytesPerVisit(in root: [String: Any]) -> Int? {
        guard let hiddenSize = firstInt(in: root, paths: [
                ["hidden_size"], ["n_embd"], ["d_model"],
                ["text_config", "hidden_size"], ["text_config", "n_embd"], ["text_config", "d_model"]
            ]),
            let attentionHeads = firstInt(in: root, paths: [
                ["num_attention_heads"], ["n_head"],
                ["text_config", "num_attention_heads"], ["text_config", "n_head"]
            ])
        else { return nil }
        let kvHeads = firstInt(in: root, paths: [
            ["num_key_value_heads"], ["n_kv_head"],
            ["text_config", "num_key_value_heads"], ["text_config", "n_kv_head"]
        ]) ?? attentionHeads
        let declaredHeadDim = firstInt(in: root, paths: [["head_dim"], ["text_config", "head_dim"]])
        guard hiddenSize > 0, attentionHeads > 0, kvHeads > 0,
              declaredHeadDim != nil || hiddenSize % attentionHeads == 0
        else { return nil }
        let headDim = declaredHeadDim ?? (hiddenSize / attentionHeads)
        guard headDim > 0,
              let bytes = checkedProduct([
                  UInt64(kvHeads), UInt64(headDim), 2, UInt64(bytesPerKVElement)
              ]),
              bytes > 0, bytes <= UInt64(Int.max)
        else { return nil }
        return Int(bytes)
    }

    private static func kvCacheBytesPerToken(in root: [String: Any]) -> Int? {
        if PagedKVInkling2Layout(config: root) != nil {
            return inklingKVPricing(in: root)?.perToken
        }
        if let kvLoraRank = firstInt(in: root, paths: [["kv_lora_rank"], ["text_config", "kv_lora_rank"]]) {
            return latentKVCacheBytesPerToken(in: root, kvLoraRank: kvLoraRank)
        }
        let declaredCount = firstInt(in: root, paths: [
            ["num_hidden_layers"],
            ["n_layer"],
            ["num_layers"],
            ["text_config", "num_hidden_layers"],
            ["text_config", "n_layer"],
            ["text_config", "num_layers"]
        ])
        // nemotron_h_puzzle configs (Nemotron 3.5 Bolt, #2329) declare no
        // layer count; their stack is `layers_block_type`, and only its
        // `attention` entries hold a KV cache (top level or under
        // `text_config`). A declared count still wins.
        let blockTypes = declaredCount == nil
            ? ((root["layers_block_type"] ?? (root["text_config"] as? [String: Any])?["layers_block_type"]) as? [Any])?
                .compactMap { $0 as? String }
            : nil
        guard let declaredLayers = declaredCount ?? blockTypes?.count,
            let hiddenSize = firstInt(in: root, paths: [
                ["hidden_size"],
                ["n_embd"],
                ["d_model"],
                ["text_config", "hidden_size"],
                ["text_config", "n_embd"],
                ["text_config", "d_model"]
            ]),
            let attentionHeads = firstInt(in: root, paths: [
                ["num_attention_heads"],
                ["n_head"],
                ["text_config", "num_attention_heads"],
                ["text_config", "n_head"]
            ])
        else {
            return nil
        }
        let kvHeads = firstInt(in: root, paths: [
            ["num_key_value_heads"],
            ["n_kv_head"],
            ["text_config", "num_key_value_heads"],
            ["text_config", "n_kv_head"]
        ]) ?? attentionHeads
        let declaredHeadDim = firstInt(in: root, paths: [
            ["head_dim"],
            ["text_config", "head_dim"]
        ])
        // An explicit head_dim need not divide hidden_size (Qwen3.6-27B:
        // 24 x 256 over 5120); only a derived one must.
        guard declaredLayers > 0, hiddenSize > 0, attentionHeads > 0, kvHeads > 0,
              declaredHeadDim != nil || hiddenSize % attentionHeads == 0
        else {
            return nil
        }
        let headDim = declaredHeadDim ?? (hiddenSize / attentionHeads)
        // Hybrid stacks (layer_types) keep a per-token KV cache only in their
        // full-attention layers; linear-attention layers hold fixed-size state.
        // A complete stack counts only those layers, so zero of them is zero
        // per-token KV bytes (SPEC-023-R018 item 5).
        let layerTypes = ((root["layer_types"] ?? (root["text_config"] as? [String: Any])?["layer_types"]) as? [Any])?
            .compactMap { $0 as? String }
        let layers: Int
        if let blockTypes {
            layers = blockTypes.filter { $0 == "attention" }.count
        } else {
            layers = layerTypes?.count == declaredLayers
                ? layerTypes?.filter { $0 == "full_attention" }.count ?? 0
                : declaredLayers
        }
        guard headDim > 0 else {
            return nil
        }
        guard layers > 0 else {
            return 0
        }
        guard let bytes = checkedProduct([
            UInt64(layers),
            UInt64(kvHeads),
            UInt64(headDim),
            2,
            UInt64(bytesPerKVElement)
        ])
        else {
            return nil
        }
        guard bytes > 0, bytes <= UInt64(Int.max) else {
            return nil
        }
        return Int(bytes)
    }

    private static func checkedProduct(_ values: [UInt64]) -> UInt64? {
        var product: UInt64 = 1
        for value in values {
            let multiplied = product.multipliedReportingOverflow(by: value)
            guard multiplied.overflow == false else {
                return nil
            }
            product = multiplied.partialValue
        }
        return product
    }

    private static func firstInt(in root: [String: Any], paths: [[String]]) -> Int? {
        for path in paths {
            if let value = intValue(in: root, path: path), value > 0 {
                return value
            }
        }
        return nil
    }

    private static func saneContext(_ value: Int) -> Int? {
        guard value >= minimumAcceptedContext, value <= maximumAcceptedContext else {
            return nil
        }
        return value
    }

    private static func knownDeclaredMaxContextTokens(modelID: String) -> Int? {
        let normalized = modelID.lowercased()
        if normalized.contains("qwen2.5-coder-32b") {
            return 32_768
        }
        return nil
    }
}

struct HMACIdentity: Equatable {
    static let diversificationDomain = "macprovider-autotune-diversification-v1"
    static let cacheIdentityDomain = "macprovider-autotune-cache-identity-v1"

    var diversificationID: String
    var cacheIdentityHash: String

    static func derive(secret: Data, fingerprint: MachineFingerprint, providerID: String? = nil) -> HMACIdentity {
        let trimmedProviderID = providerID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stableIdentity = trimmedProviderID?.isEmpty == false
            ? "provider:\(trimmedProviderID!)"
            : "local:\(sha256Hex(secret))"
        let material = "\(stableIdentity)|\(fingerprint.ramGB)|\(fingerprint.chip)"
        return HMACIdentity(
            diversificationID: hmacHex(secret: secret, domain: diversificationDomain, material: material),
            cacheIdentityHash: hmacHex(secret: secret, domain: cacheIdentityDomain, material: material)
        )
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacHex(secret: Data, domain: String, material: String) -> String {
        let key = SymmetricKey(data: secret)
        let bytes = Data("\(domain)\n\(material)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: bytes, using: key)
        return Data(mac).map { String(format: "%02x", $0) }.joined()
    }
}

struct AutotuneHMACSecretStore {
    var path: URL
    var randomBytes: (Int) throws -> Data = Self.secureRandomBytes

    func loadOrCreate() throws -> Data {
        // Keychain path removed 2026-07-03: macOS binds the keychain-item ACL
        // to the specific creating binary's code-signature hash. Auto-update
        // replaces the binary with a new hash → ACL check fails → macOS
        // prompts every operator for the "login" keychain password on the
        // next interactive autotune run after each release. Under launchd
        // (non-interactive) the API returns errSecInteractionRequired and
        // the code silently falls through to file — so the keychain path
        // was already dead weight for the auto-updated background flow,
        // and pure UX drag for the interactive foreground flow.
        //
        // The file at ~/.config/macprovider/autotune-hmac-secret is created
        // at 0600 under a 0700 parent (see writeNewFileSecret + ensurePrivate
        // ParentDirectory). HMAC of autotune log integrity does not need
        // keychain-level protection — the threat model (someone with code
        // execution on this Mac forging autotune logs on the same Mac) is
        // already outside what keychain protects against.
        //
        // Existing operators: any legacy `live.malibu.provider.autotune`
        // keychain item is now orphaned but harmless — it is never read.
        // They can remove it with:
        //   security delete-generic-password -s "live.malibu.provider.autotune"
        // No automatic delete is attempted; SecItemDelete would also trip
        // the ACL prompt for the exact reason this fix exists.
        if FileManager.default.fileExists(atPath: path.path) {
            do {
                return try loadExistingFileSecret()
            } catch {
                return try rotateRecoverableFileSecret()
            }
        }
        return try createFileSecret()
    }

    private func createFileSecret() throws -> Data {
        let secret = try randomBytes(32)
        guard secret.count == 32 else { throw AutotuneRecommendError.noHMACSecret }
        try ensurePrivateParentDirectory()
        if try writeNewFileSecret(secret) {
            return secret
        }
        if errno == EEXIST {
            return try loadExistingFileSecret()
        }
        throw AutotuneRecommendError.noHMACSecret
    }

    static var defaultPath: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/macprovider/autotune-hmac-secret", isDirectory: false)
    }

    private var usesDefaultPath: Bool {
        path.standardizedFileURL.path == Self.defaultPath.standardizedFileURL.path
    }

    private func ensurePrivateParentDirectory() throws {
        let parent = path.deletingLastPathComponent()
        var st = stat()
        if lstat(parent.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == getuid()
            else {
                throw AutotuneRecommendError.noHMACSecret
            }
            return
        }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in parent.pathComponents.dropFirst() {
            current.appendPathComponent(component, isDirectory: true)
            if lstat(current.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFDIR else {
                    throw AutotuneRecommendError.noHMACSecret
                }
                continue
            }
            guard mkdir(current.path, 0o700) == 0 || errno == EEXIST else {
                throw AutotuneRecommendError.noHMACSecret
            }
        }
        guard lstat(parent.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid()
        else {
            throw AutotuneRecommendError.noHMACSecret
        }
    }

    private func loadExistingFileSecret() throws -> Data {
        var st = stat()
        guard lstat(path.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              (st.st_mode & 0o777) == 0o600
        else {
            throw AutotuneRecommendError.noHMACSecret
        }
        let data = try Data(contentsOf: path, options: [.mappedIfSafe])
        guard data.count == 32 else { throw AutotuneRecommendError.noHMACSecret }
        return data
    }

    private func rotateRecoverableFileSecret() throws -> Data {
        var st = stat()
        guard lstat(path.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid()
        else {
            throw AutotuneRecommendError.noHMACSecret
        }
        try ensurePrivateParentDirectory()
        let quarantine = path.deletingLastPathComponent()
            .appendingPathComponent("\(path.lastPathComponent).invalid-\(UUID().uuidString)")
        guard rename(path.path, quarantine.path) == 0 else {
            throw AutotuneRecommendError.noHMACSecret
        }
        do {
            return try createFileSecret()
        } catch {
            _ = rename(quarantine.path, path.path)
            throw error
        }
    }

    private func writeNewFileSecret(_ secret: Data) throws -> Bool {
        let fd = path.path.withCString { open($0, O_CREAT | O_EXCL | O_WRONLY, 0o600) }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        try secret.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < secret.count {
                let n = write(fd, base.advanced(by: written), secret.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AutotuneRecommendError.noHMACSecret
                }
                written += n
            }
        }
        return true
    }

    private static func secureRandomBytes(count: Int) throws -> Data {
        var data = Data(count: count)
        let rc = data.withUnsafeMutableBytes { raw in
            SecRandomCopyBytes(kSecRandomDefault, count, raw.baseAddress!)
        }
        guard rc == errSecSuccess else { throw AutotuneRecommendError.noHMACSecret }
        return data
    }
}

struct DemandRank: Decodable, Equatable {
    struct Row: Decodable, Equatable {
        var demandWeight: Double
        var rank: Int?
        var recommendable: Bool
        var minProviderTarget: Int
        var readyProviderCount: Int?
        var supplyDeficitMultiplier: Double?
        var minDwellHours: Int?

        enum CodingKeys: String, CodingKey {
            case demandWeight = "demand_weight"
            case rank
            case recommendable
            case minProviderTarget = "min_provider_target"
            case readyProviderCount = "ready_provider_count"
            case supplyDeficitMultiplier = "supply_deficit_multiplier"
            case minDwellHours = "min_dwell_hours"
        }

        var effectiveSupplyDeficitMultiplier: Double {
            if let supplyDeficitMultiplier {
                return min(2.0, max(0.5, supplyDeficitMultiplier))
            }
            guard let readyProviderCount, minProviderTarget > 0 else {
                return 1.0
            }
            let ratio = Double(minProviderTarget) / Double(max(readyProviderCount, 1))
            return min(2.0, max(0.5, ratio))
        }
    }

    var version: String
    var generatedAt: Date
    var source: String
    var policyVersion: String
    var coldStartFloor: Double
    var diversificationBand: Double
    var rows: [String: Row]

    enum CodingKeys: String, CodingKey {
        case version
        case generatedAt = "generated_at"
        case source
        case policyVersion = "policy_version"
        case coldStartFloor = "cold_start_floor"
        case diversificationBand = "diversification_band"
        case rows
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(String.self, forKey: .version)
        source = try c.decode(String.self, forKey: .source)
        policyVersion = try c.decodeIfPresent(String.self, forKey: .policyVersion) ?? "legacy-spec-023"
        coldStartFloor = try c.decode(Double.self, forKey: .coldStartFloor)
        diversificationBand = try c.decode(Double.self, forKey: .diversificationBand)
        rows = try c.decode([String: Row].self, forKey: .rows)
        let rawDate = try c.decode(String.self, forKey: .generatedAt)
        guard let date = ISO8601DateFormatter.autotuneInternet.date(from: rawDate) else {
            throw DecodingError.dataCorruptedError(forKey: .generatedAt, in: c, debugDescription: "generated_at must be RFC3339")
        }
        generatedAt = date
    }

    func validated() throws -> DemandRank {
        guard ["openrouter_completion_token_rank_operator_curated", "macprovider_buyer_supply_deficit_v1"].contains(source) else {
            throw AutotuneRecommendError.invalidStaticJSON("demand-rank source")
        }
        guard policyVersion == "autotune-policy-v1" else {
            throw AutotuneRecommendError.invalidStaticJSON("demand-rank policy_version")
        }
        guard coldStartFloor == 0.15, diversificationBand == 0.85 else {
            throw AutotuneRecommendError.invalidStaticJSON("demand-rank constants")
        }
        for (key, row) in rows {
            guard row.demandWeight.isFinite, (0.0...1.0).contains(row.demandWeight) else {
                throw AutotuneRecommendError.invalidStaticJSON("demand weight for \(key)")
            }
            if let rank = row.rank, rank <= 0 {
                throw AutotuneRecommendError.invalidStaticJSON("rank for \(key)")
            }
            guard row.minProviderTarget >= 0 else {
                throw AutotuneRecommendError.invalidStaticJSON("min_provider_target for \(key)")
            }
            if let ready = row.readyProviderCount, ready < 0 {
                throw AutotuneRecommendError.invalidStaticJSON("ready_provider_count for \(key)")
            }
            if let multiplier = row.supplyDeficitMultiplier,
               !multiplier.isFinite || !(0.5 ... 2.0).contains(multiplier) {
                throw AutotuneRecommendError.invalidStaticJSON("supply_deficit_multiplier for \(key)")
            }
            if let dwell = row.minDwellHours, !(0 ... 720).contains(dwell) {
                throw AutotuneRecommendError.invalidStaticJSON("min_dwell_hours for \(key)")
            }
        }
        return self
    }
}

struct CandidateCatalog: Decodable, Equatable {
    struct BenchGate: Decodable, Equatable {
        struct Provenance: Decodable, Equatable {
            var source: String
            var hardware: String?
            var measuredAt: String?
            var notes: String?

            init(source: String, hardware: String? = nil, measuredAt: String? = nil, notes: String? = nil) {
                self.source = source
                self.hardware = hardware
                self.measuredAt = measuredAt
                self.notes = notes
            }

            enum CodingKeys: String, CodingKey {
                case source
                case hardware
                case measuredAt = "measured_at"
                case notes
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                source = try c.decode(String.self, forKey: .source)
                hardware = try Self.decodeOptionalNonNullString(c, forKey: .hardware)
                measuredAt = try Self.decodeOptionalNonNullString(c, forKey: .measuredAt)
                notes = try Self.decodeOptionalNonNullString(c, forKey: .notes)
            }

            private static func decodeOptionalNonNullString(
                _ container: KeyedDecodingContainer<CodingKeys>,
                forKey key: CodingKeys
            ) throws -> String? {
                guard container.contains(key) else { return nil }
                return try container.decode(String.self, forKey: key)
            }
        }

        var minSustainedTPS: Double
        var max4KTTFTMS: Int
        var provenance: Provenance
        /// SPEC-023 v0.22.55 (#2530 1.4): an optional signed measured
        /// sustained decode TPS for the row. It only orders the R029 step 2
        /// download plan for rows with no cached probe on this Mac; it is
        /// never a gate, and it is not part of the row identity. Absent, the
        /// order uses `min_sustained_tps` as before.
        var measuredSustainedTPS: Double?

        init(
            minSustainedTPS: Double,
            max4KTTFTMS: Int,
            provenance: Provenance = Provenance(source: "legacy_unverified"),
            measuredSustainedTPS: Double? = nil
        ) {
            self.minSustainedTPS = minSustainedTPS
            self.max4KTTFTMS = max4KTTFTMS
            self.provenance = provenance
            self.measuredSustainedTPS = measuredSustainedTPS
        }

        enum CodingKeys: String, CodingKey {
            case minSustainedTPS = "min_sustained_tps"
            case max4KTTFTMS = "max_4k_ttft_ms"
            case provenance
            case measuredSustainedTPS = "measured_sustained_tps"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            minSustainedTPS = try c.decode(Double.self, forKey: .minSustainedTPS)
            max4KTTFTMS = try c.decode(Int.self, forKey: .max4KTTFTMS)
            provenance = try c.decode(Provenance.self, forKey: .provenance)
            // Present means a number: an explicit null is a schema error.
            measuredSustainedTPS = c.contains(.measuredSustainedTPS)
                ? try c.decode(Double.self, forKey: .measuredSustainedTPS)
                : nil
        }
    }

    struct WorkloadRecommended: Decodable, Equatable {
        var kvBits: Int
        var maxContextOverride: Int
        var maxConcurrencyOverride: Int
        var draftModel: String?
        var draftModelArtifactSHA256: String?
        var numDraftTokens: Int?

        enum CodingKeys: String, CodingKey {
            case kvBits = "kv_bits"
            case maxContextOverride = "max_context_override"
            case maxConcurrencyOverride = "max_concurrency_override"
            case draftModel = "draft_model"
            case draftModelArtifactSHA256 = "draft_model_artifact_sha256"
            case numDraftTokens = "num_draft_tokens"
        }
    }

    struct WorkloadGatePolicy: Decodable, Equatable {
        var minSamples: Int
        var maxP95TTFTMS: Int
        var maxStopTokenLeakRate: Double
        var minMedianTPS: Double?

        enum CodingKeys: String, CodingKey {
            case minSamples = "min_samples"
            case maxP95TTFTMS = "max_p95_ttft_ms"
            case maxStopTokenLeakRate = "max_stop_token_leak_rate"
            case minMedianTPS = "min_median_tps"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            for key in [CodingKeys.minSamples, .maxP95TTFTMS, .maxStopTokenLeakRate, .minMedianTPS] {
                guard c.contains(key) else {
                    throw AutotuneRecommendError.invalidStaticJSON("workload gate_policy \(key.stringValue)")
                }
            }
            minSamples = try c.decode(Int.self, forKey: .minSamples)
            maxP95TTFTMS = try c.decode(Int.self, forKey: .maxP95TTFTMS)
            maxStopTokenLeakRate = try c.decode(Double.self, forKey: .maxStopTokenLeakRate)
            minMedianTPS = try c.decodeIfPresent(Double.self, forKey: .minMedianTPS)
        }
    }

    struct WorkloadProfileMetrics: Decodable, Equatable {
        var medianTPS: Double?
        var p95TTFTMS: Double?
        var stopTokenLeakRate: Double?
        var specDecodeAcceptanceRate: Double?
        var sampleCount: Int

        enum CodingKeys: String, CodingKey {
            case medianTPS = "median_tps"
            case p95TTFTMS = "p95_ttft_ms"
            case stopTokenLeakRate = "stop_token_leak_rate"
            case specDecodeAcceptanceRate = "spec_decode_acceptance_rate"
            case sampleCount = "sample_count"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            for key in [CodingKeys.medianTPS, .p95TTFTMS, .stopTokenLeakRate, .specDecodeAcceptanceRate, .sampleCount] {
                guard c.contains(key) else {
                    throw AutotuneRecommendError.invalidStaticJSON("workload profile metric \(key.stringValue)")
                }
            }
            medianTPS = try c.decodeIfPresent(Double.self, forKey: .medianTPS)
            p95TTFTMS = try c.decodeIfPresent(Double.self, forKey: .p95TTFTMS)
            stopTokenLeakRate = try c.decodeIfPresent(Double.self, forKey: .stopTokenLeakRate)
            specDecodeAcceptanceRate = try c.decodeIfPresent(Double.self, forKey: .specDecodeAcceptanceRate)
            sampleCount = try c.decode(Int.self, forKey: .sampleCount)
        }
    }

    struct WorkloadProfile: Decodable, Equatable {
        var status: String?
        var noWinnerReason: String?
        var recommended: WorkloadRecommended?
        var gatePolicy: WorkloadGatePolicy
        var profileMetrics: WorkloadProfileMetrics
        var source: String
        var candidateSource: String?

        enum CodingKeys: String, CodingKey {
            case status
            case noWinnerReason = "no_winner_reason"
            case recommended
            case gatePolicy = "gate_policy"
            case profileMetrics = "profile_metrics"
            case source
            case candidateSource = "candidate_source"
        }
    }

    struct DraftCandidate: Decodable, Equatable {
        var draftModel: String
        var draftModelArtifactSHA256: String

        enum CodingKeys: String, CodingKey {
            case draftModel = "draft_model"
            case draftModelArtifactSHA256 = "draft_model_artifact_sha256"
        }
    }

    struct Row: Decodable, Equatable {
        var modelID: String
        var modelRevision: String?
        var modelSHA256: String?
        var minRAMGB: Int
        var minBandwidthTier: BandwidthTier
        var benchGate: BenchGate
        var runtimeStatus: String
        var notes: String?
        var draftCandidates: [DraftCandidate]?
        var workloadProfiles: [String: [String: WorkloadProfile]]?

        enum CodingKeys: String, CodingKey {
            case modelID = "model_id"
            case modelRevision = "model_revision"
            case modelSHA256 = "model_sha256"
            case minRAMGB = "min_ram_gb"
            case minBandwidthTier = "min_bandwidth_tier"
            case benchGate = "bench_gate"
            case runtimeStatus = "runtime_status"
            case notes
            case draftCandidates = "draft_candidates"
            case workloadProfiles = "workload_profiles"
            case perClass = "per_class"
        }

        init(
            modelID: String,
            modelRevision: String?,
            modelSHA256: String?,
            minRAMGB: Int,
            minBandwidthTier: BandwidthTier,
            benchGate: BenchGate,
            runtimeStatus: String,
            notes: String?,
            draftCandidates: [DraftCandidate]? = nil,
            workloadProfiles: [String: [String: WorkloadProfile]]? = nil
        ) {
            self.modelID = modelID
            self.modelRevision = modelRevision
            self.modelSHA256 = modelSHA256
            self.minRAMGB = minRAMGB
            self.minBandwidthTier = minBandwidthTier
            self.benchGate = benchGate
            self.runtimeStatus = runtimeStatus
            self.notes = notes
            self.draftCandidates = draftCandidates
            self.workloadProfiles = workloadProfiles
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if c.contains(.perClass) {
                throw AutotuneRecommendError.invalidStaticJSON("per_class alias is forbidden")
            }
            modelID = try c.decode(String.self, forKey: .modelID)
            modelRevision = try c.decodeIfPresent(String.self, forKey: .modelRevision)
            modelSHA256 = try c.decodeIfPresent(String.self, forKey: .modelSHA256)
            minRAMGB = try c.decode(Int.self, forKey: .minRAMGB)
            minBandwidthTier = try c.decode(BandwidthTier.self, forKey: .minBandwidthTier)
            benchGate = try c.decode(BenchGate.self, forKey: .benchGate)
            runtimeStatus = try c.decode(String.self, forKey: .runtimeStatus)
            notes = try c.decodeIfPresent(String.self, forKey: .notes)
            draftCandidates = try c.decodeIfPresent([DraftCandidate].self, forKey: .draftCandidates)
            workloadProfiles = try c.decodeIfPresent([String: [String: WorkloadProfile]].self, forKey: .workloadProfiles)
        }
    }

    var version: String
    var generatedAt: Date
    var source: String
    var policyVersion: String
    var rows: [String: Row]

    enum CodingKeys: String, CodingKey {
        case version
        case generatedAt = "generated_at"
        case source
        case policyVersion = "policy_version"
        case rows
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(String.self, forKey: .version)
        source = try c.decode(String.self, forKey: .source)
        policyVersion = try c.decodeIfPresent(String.self, forKey: .policyVersion) ?? "legacy-spec-023"
        rows = try c.decode([String: Row].self, forKey: .rows)
        let rawDate = try c.decode(String.self, forKey: .generatedAt)
        guard let date = ISO8601DateFormatter.autotuneInternet.date(from: rawDate) else {
            throw DecodingError.dataCorruptedError(forKey: .generatedAt, in: c, debugDescription: "generated_at must be RFC3339")
        }
        generatedAt = date
    }

    func validated() throws -> CandidateCatalog {
        guard source == "operator_curated_autotune_candidate_catalog" else {
            throw AutotuneRecommendError.invalidStaticJSON("candidate catalog source")
        }
        guard policyVersion == "autotune-policy-v1" else {
            throw AutotuneRecommendError.invalidStaticJSON("candidate catalog policy_version")
        }
        let allowedStatuses = Set(["candidate", "listed", "recommendable", "blocked"])
        let catalog = self
        for (key, originalRow) in catalog.rows {
            let row = originalRow
            guard allowedStatuses.contains(row.runtimeStatus) else {
                throw AutotuneRecommendError.invalidStaticJSON("runtime_status for \(key)")
            }
            guard row.minRAMGB >= 0,
                  row.benchGate.minSustainedTPS >= 0,
                  row.benchGate.minSustainedTPS.isFinite,
                  row.benchGate.max4KTTFTMS >= 0,
                  Self.allowedBenchGateProvenanceSources.contains(row.benchGate.provenance.source),
                  !row.benchGate.provenance.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  Self.nonEmptyIfPresent(row.benchGate.provenance.hardware),
                  Self.nonEmptyIfPresent(row.benchGate.provenance.measuredAt),
                  Self.nonEmptyIfPresent(row.benchGate.provenance.notes)
            else {
                throw AutotuneRecommendError.invalidStaticJSON("negative gate for \(key)")
            }
            if let measured = row.benchGate.measuredSustainedTPS, !(measured.isFinite && measured > 0) {
                throw AutotuneRecommendError.invalidStaticJSON("measured_sustained_tps for \(key)")
            }
            if row.runtimeStatus != "blocked" {
                guard let revision = row.modelRevision, Self.isHex(revision, count: 40) else {
                    throw AutotuneRecommendError.invalidStaticJSON("model_revision for \(key)")
                }
                guard let sha = row.modelSHA256, Self.isHex(sha, count: 64) else {
                    throw AutotuneRecommendError.invalidStaticJSON("model_sha256 for \(key)")
                }
            }
            try Self.validateWorkloadProfiles(row.workloadProfiles, rowKey: key, draftCandidates: row.draftCandidates)
        }
        return catalog
    }

    static let allowedBenchGateProvenanceSources = Set([
        "measured_single_host",
        "runtime_validated_only",
        "policy",
        "no_throughput_bench",
        "never_benched",
        "legacy_unverified",
    ])

    static func nonEmptyIfPresent(_ value: String?) -> Bool {
        guard let value else { return true }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func rowIdentity(for key: String) -> String? {
        guard let row = rows[key] else { return nil }
        var fields = [
            policyVersion,
            key,
            row.modelID,
            row.modelRevision ?? "",
            row.modelSHA256 ?? "",
            String(row.minRAMGB),
            row.minBandwidthTier.rawValue,
            String(format: "%.6f", row.benchGate.minSustainedTPS),
            String(row.benchGate.max4KTTFTMS),
            row.runtimeStatus,
        ]
        let policyDigest: String?
        do {
            policyDigest = try Self.policyDigest(for: row)
        } catch {
            return nil
        }
        if let policyDigest {
            fields.append("policy:\(policyDigest)")
        }
        let framed = fields.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
        return Data(SHA256.hash(data: Data(framed.utf8))).map { String(format: "%02x", $0) }.joined()
    }

    /// Bind cached benchmark evidence to runtime-selection policy while
    /// retaining historical identities for rows that predate these fields.
    /// The coordinator computes the same digest over RFC 8785 canonical JSON.
    private static func policyDigest(for row: Row) throws -> String? {
        var policy: [String: RFC8785JCS.Value] = [:]
        if let draftCandidates = row.draftCandidates {
            policy["draft_candidates"] = .array(draftCandidates.map { candidate in
                .object([
                    "draft_model": .string(candidate.draftModel),
                    "draft_model_artifact_sha256": .string(candidate.draftModelArtifactSHA256),
                ])
            })
        }
        if let workloadProfiles = row.workloadProfiles {
            policy["workload_profiles"] = .object(workloadProfiles.mapValues { tiers in
                .object(tiers.mapValues(workloadProfileCanonicalValue))
            })
        }
        guard !policy.isEmpty else { return nil }
        return try RFC8785JCS.sha256Hex(of: .object(policy))
    }

    private static func workloadProfileCanonicalValue(_ profile: WorkloadProfile) -> RFC8785JCS.Value {
        var value: [String: RFC8785JCS.Value] = [
            "gate_policy": .object([
                "min_samples": .int(profile.gatePolicy.minSamples),
                "max_p95_ttft_ms": .int(profile.gatePolicy.maxP95TTFTMS),
                "max_stop_token_leak_rate": .double(profile.gatePolicy.maxStopTokenLeakRate),
                "min_median_tps": profile.gatePolicy.minMedianTPS.map(RFC8785JCS.Value.double) ?? .null,
            ]),
            "profile_metrics": .object([
                "median_tps": profile.profileMetrics.medianTPS.map(RFC8785JCS.Value.double) ?? .null,
                "p95_ttft_ms": profile.profileMetrics.p95TTFTMS.map(RFC8785JCS.Value.double) ?? .null,
                "stop_token_leak_rate": profile.profileMetrics.stopTokenLeakRate.map(RFC8785JCS.Value.double) ?? .null,
                "spec_decode_acceptance_rate": profile.profileMetrics.specDecodeAcceptanceRate.map(RFC8785JCS.Value.double) ?? .null,
                "sample_count": .int(profile.profileMetrics.sampleCount),
            ]),
            "source": .string(profile.source),
        ]
        if let status = profile.status { value["status"] = .string(status) }
        if let reason = profile.noWinnerReason { value["no_winner_reason"] = .string(reason) }
        if let source = profile.candidateSource { value["candidate_source"] = .string(source) }
        if let recommended = profile.recommended {
            var recommendation: [String: RFC8785JCS.Value] = [
                "kv_bits": .int(recommended.kvBits),
                "max_context_override": .int(recommended.maxContextOverride),
                "max_concurrency_override": .int(recommended.maxConcurrencyOverride),
            ]
            if let model = recommended.draftModel { recommendation["draft_model"] = .string(model) }
            if let digest = recommended.draftModelArtifactSHA256 {
                recommendation["draft_model_artifact_sha256"] = .string(digest)
            }
            if let count = recommended.numDraftTokens { recommendation["num_draft_tokens"] = .int(count) }
            value["recommended"] = .object(recommendation)
        }
        return .object(value)
    }

    private static func validateWorkloadProfiles(
        _ workloadProfiles: [String: [String: WorkloadProfile]]?,
        rowKey: String,
        draftCandidates: [DraftCandidate]?
    ) throws {
        guard let workloadProfiles else { return }
        let allowedWorkloads = Set(["short_chat", "medium_with_system", "long_context", "code_completion", "agent_style"])
        let allowedTiers = Set(["8gb", "16gb", "32gb", "64gb_plus"])
        let allowedNoWinnerReasons = Set(["insufficient_samples", "gate_unmet", "hard_failure", "no_cells_evaluated"])
        let draftContextCaps = ["8gb": 8_192, "16gb": 20_000, "32gb": 50_000, "64gb_plus": 120_000]

        for (workload, tiers) in workloadProfiles {
            guard allowedWorkloads.contains(workload) else {
                throw AutotuneRecommendError.invalidStaticJSON("workload_profiles workload for \(rowKey)")
            }
            guard !tiers.isEmpty else {
                throw AutotuneRecommendError.invalidStaticJSON("workload_profiles tiers for \(rowKey)")
            }
            for (tier, profile) in tiers {
                guard allowedTiers.contains(tier) else {
                    throw AutotuneRecommendError.invalidStaticJSON("workload_profiles tier for \(rowKey)")
                }
                try validateWorkloadProfile(
                    profile,
                    workload: workload,
                    tier: tier,
                    rowKey: rowKey,
                    allowedNoWinnerReasons: allowedNoWinnerReasons,
                    draftContextCaps: draftContextCaps,
                    draftCandidates: draftCandidates
                )
            }
        }
    }

    private static func validateWorkloadProfile(
        _ profile: WorkloadProfile,
        workload: String,
        tier: String,
        rowKey: String,
        allowedNoWinnerReasons: Set<String>,
        draftContextCaps: [String: Int],
        draftCandidates: [DraftCandidate]?
    ) throws {
        guard !profile.source.isEmpty else {
            throw AutotuneRecommendError.invalidStaticJSON("workload profile source for \(rowKey)")
        }
        guard let expectedTTFT = spec029DefaultMaxP95TTFTMS[workload],
              profile.gatePolicy.minSamples == 20,
              profile.gatePolicy.maxP95TTFTMS == expectedTTFT,
              profile.gatePolicy.maxStopTokenLeakRate == 0,
              profile.gatePolicy.minMedianTPS == nil
        else {
            throw AutotuneRecommendError.invalidStaticJSON("workload gate_policy for \(rowKey)")
        }
        if let median = profile.profileMetrics.medianTPS, (!median.isFinite || median < 0) {
            throw AutotuneRecommendError.invalidStaticJSON("workload median_tps for \(rowKey)")
        }
        if let ttft = profile.profileMetrics.p95TTFTMS, (!ttft.isFinite || ttft < 0) {
            throw AutotuneRecommendError.invalidStaticJSON("workload p95_ttft_ms for \(rowKey)")
        }
        if let leak = profile.profileMetrics.stopTokenLeakRate, (!leak.isFinite || leak < 0 || leak > 1) {
            throw AutotuneRecommendError.invalidStaticJSON("workload stop_token_leak_rate for \(rowKey)")
        }
        if let acceptance = profile.profileMetrics.specDecodeAcceptanceRate, (!acceptance.isFinite || acceptance < 0 || acceptance > 1) {
            throw AutotuneRecommendError.invalidStaticJSON("workload spec_decode_acceptance_rate for \(rowKey)")
        }
        guard profile.profileMetrics.sampleCount >= 0 else {
            throw AutotuneRecommendError.invalidStaticJSON("workload sample_count for \(rowKey)")
        }

        if profile.status == "no_winner" {
            guard let reason = profile.noWinnerReason, allowedNoWinnerReasons.contains(reason) else {
                throw AutotuneRecommendError.invalidStaticJSON("workload no_winner_reason for \(rowKey)")
            }
            guard profile.recommended == nil,
                  profile.profileMetrics.medianTPS == nil,
                  profile.profileMetrics.p95TTFTMS == nil,
                  profile.profileMetrics.stopTokenLeakRate == nil,
                  profile.profileMetrics.specDecodeAcceptanceRate == nil
            else {
                throw AutotuneRecommendError.invalidStaticJSON("workload no_winner profile_metrics for \(rowKey)")
            }
            switch reason {
            case "no_cells_evaluated", "hard_failure":
                guard profile.profileMetrics.sampleCount == 0 else {
                    throw AutotuneRecommendError.invalidStaticJSON("workload no_winner sample_count for \(rowKey)")
                }
            case "insufficient_samples":
                guard profile.profileMetrics.sampleCount > 0,
                      profile.profileMetrics.sampleCount < profile.gatePolicy.minSamples
                else {
                    throw AutotuneRecommendError.invalidStaticJSON("workload no_winner sample_count for \(rowKey)")
                }
            case "gate_unmet":
                guard profile.profileMetrics.sampleCount >= profile.gatePolicy.minSamples else {
                    throw AutotuneRecommendError.invalidStaticJSON("workload no_winner sample_count for \(rowKey)")
                }
            default:
                throw AutotuneRecommendError.invalidStaticJSON("workload no_winner_reason for \(rowKey)")
            }
            return
        }

        guard profile.status == nil || profile.status == "winner" else {
            throw AutotuneRecommendError.invalidStaticJSON("workload status for \(rowKey)")
        }
        guard profile.noWinnerReason == nil, let recommended = profile.recommended else {
            throw AutotuneRecommendError.invalidStaticJSON("workload winner recommended for \(rowKey)")
        }
        guard recommended.kvBits >= 0,
              recommended.maxContextOverride > 0,
              recommended.maxConcurrencyOverride > 0,
              let p95TTFTMS = profile.profileMetrics.p95TTFTMS,
              p95TTFTMS <= Double(profile.gatePolicy.maxP95TTFTMS),
              let stopTokenLeakRate = profile.profileMetrics.stopTokenLeakRate,
              stopTokenLeakRate <= profile.gatePolicy.maxStopTokenLeakRate,
              profile.profileMetrics.sampleCount >= profile.gatePolicy.minSamples
        else {
            throw AutotuneRecommendError.invalidStaticJSON("workload winner metrics for \(rowKey)")
        }

        let hasAnyDraftField = recommended.draftModel != nil || recommended.draftModelArtifactSHA256 != nil || recommended.numDraftTokens != nil
        guard hasAnyDraftField else { return }
        guard recommended.draftModel != nil,
              let draftSHA = recommended.draftModelArtifactSHA256,
              isHex(draftSHA, count: 64),
              let numDraftTokens = recommended.numDraftTokens,
              (1 ... 16).contains(numDraftTokens),
              recommended.maxConcurrencyOverride <= 1,
              let cap = draftContextCaps[tier],
              recommended.maxContextOverride <= cap,
              let candidateSource = profile.candidateSource,
              isApprovedSpec029DraftSource(candidateSource),
              staticDraftCandidateBindingIsValid(
                  source: candidateSource,
                  recommended: recommended,
                  draftCandidates: draftCandidates
              )
        else {
            throw AutotuneRecommendError.invalidStaticJSON("workload speculative recommended for \(rowKey)")
        }
    }

    private static func staticDraftCandidateBindingIsValid(
        source: String,
        recommended: WorkloadRecommended,
        draftCandidates: [DraftCandidate]?
    ) -> Bool {
        guard source.hasPrefix("static_draft_candidates:") else { return true }
        guard let draftModel = recommended.draftModel,
              let draftSHA = recommended.draftModelArtifactSHA256,
              let draftCandidates
        else {
            return false
        }
        return draftCandidates.contains {
            $0.draftModel == draftModel && $0.draftModelArtifactSHA256 == draftSHA
        }
    }

    private static func isApprovedSpec029DraftSource(_ source: String) -> Bool {
        source.hasPrefix("static_draft_candidates:")
            || source.hasPrefix("research_fixture:")
            || source.hasPrefix("local_operator_override:")
    }

    private static func isHex(_ value: String, count: Int) -> Bool {
        value.count == count && value.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    private static let spec029DefaultMaxP95TTFTMS = [
        "short_chat": 8_000,
        "medium_with_system": 12_000,
        "long_context": 60_000,
        "code_completion": 12_000,
        "agent_style": 20_000,
    ]
}

struct RateCardProjection: Decodable, Equatable, Sendable {
    struct Row: Decodable, Equatable, Sendable {
        var promptRatePerMtok: Int64
        var promptCacheHitRatePerMtok: Int64
        var completionRatePerMtok: Int64
        var providerShareBPS: Int64
        var globalMultiplierPPM: Int64

        enum CodingKeys: String, CodingKey {
            case promptRatePerMtok = "prompt_rate_per_mtok"
            case promptCacheHitRatePerMtok = "prompt_cache_hit_rate_per_mtok"
            case completionRatePerMtok = "completion_rate_per_mtok"
            case providerShareBPS = "provider_share_bps"
            case globalMultiplierPPM = "global_multiplier_ppm"
        }

        init(
            promptRatePerMtok: Int64,
            promptCacheHitRatePerMtok: Int64? = nil,
            completionRatePerMtok: Int64,
            providerShareBPS: Int64,
            globalMultiplierPPM: Int64
        ) {
            self.promptRatePerMtok = promptRatePerMtok
            self.promptCacheHitRatePerMtok = promptCacheHitRatePerMtok ?? promptRatePerMtok
            self.completionRatePerMtok = completionRatePerMtok
            self.providerShareBPS = providerShareBPS
            self.globalMultiplierPPM = globalMultiplierPPM
        }
    }

    var version: String
    var policyVersion: String
    var generatedAt: Date
    var usdPerMillionCredits: Double
    var rows: [String: Row]

    enum CodingKeys: String, CodingKey {
        case version
        case policyVersion = "policy_version"
        case generatedAt = "generated_at"
        case usdPerMillionCredits = "usd_per_million_credits"
        case rows
    }

    init(
        version: String,
        policyVersion: String,
        generatedAt: Date,
        usdPerMillionCredits: Double,
        rows: [String: Row]
    ) {
        self.version = version
        self.policyVersion = policyVersion
        self.generatedAt = generatedAt
        self.usdPerMillionCredits = usdPerMillionCredits
        self.rows = rows
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(String.self, forKey: .version)
        policyVersion = try c.decode(String.self, forKey: .policyVersion)
        usdPerMillionCredits = try c.decode(Double.self, forKey: .usdPerMillionCredits)
        rows = try c.decode([String: Row].self, forKey: .rows)
        let rawDate = try c.decode(String.self, forKey: .generatedAt)
        guard let date = ISO8601DateFormatter.autotuneInternet.date(from: rawDate) else {
            throw DecodingError.dataCorruptedError(forKey: .generatedAt, in: c, debugDescription: "generated_at must be RFC3339")
        }
        generatedAt = date
    }

    func validated() throws -> RateCardProjection {
        guard !version.isEmpty, !policyVersion.isEmpty, !rows.isEmpty, rows["default"] != nil, usdPerMillionCredits.isFinite, usdPerMillionCredits >= 0 else {
            throw AutotuneRecommendError.invalidRateCard("version/usd_per_million_credits")
        }
        for (key, row) in rows {
            guard Self.validRateCardModelKey(key) else {
                throw AutotuneRecommendError.invalidRateCard("invalid model key \(key)")
            }
            guard row.promptRatePerMtok >= 0,
                  row.promptCacheHitRatePerMtok >= 0,
                  row.completionRatePerMtok >= 0,
                  row.providerShareBPS >= 0,
                  row.providerShareBPS <= 10_000,
                  row.globalMultiplierPPM >= 0
            else {
                throw AutotuneRecommendError.invalidRateCard("negative value for \(key)")
            }
        }
        guard version == projectionHash else {
            throw AutotuneRecommendError.invalidRateCard("version must equal projection hash")
        }
        return self
    }

    private static func validRateCardModelKey(_ key: String) -> Bool {
        if key == "default" {
            return true
        }
        let scalars = Array(key.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 128 else {
            return false
        }
        guard Self.isLowercaseASCIILetterOrDigit(scalars[0]) else {
            return false
        }
        return scalars.allSatisfy { scalar in
            Self.isLowercaseASCIILetterOrDigit(scalar)
                || scalar.value == 0x2e
                || scalar.value == 0x5f
                || scalar.value == 0x2f
                || scalar.value == 0x2d
        }
    }

    private static func isLowercaseASCIILetterOrDigit(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x61 && scalar.value <= 0x7a) || (scalar.value >= 0x30 && scalar.value <= 0x39)
    }

    var projectionHash: String {
        let defaultRow = rows["default"]
        let globalMultiplier = defaultRow?.globalMultiplierPPM ?? 0
        let providerShare = defaultRow?.providerShareBPS ?? 0
        var fields: [String] = [
            "\"global_multiplier_ppm\":\(globalMultiplier)",
            "\"provider_share_bps\":\(providerShare)",
        ]
        let rowsJSON = rows.keys.sorted().map { key -> String in
            let row = rows[key]!
            let encodedKey = key.jsonEscaped.replacingOccurrences(of: "\\/", with: "/")
            return "\(encodedKey):{\"completion_rate_per_mtok\":\(row.completionRatePerMtok),\"global_multiplier_ppm\":\(row.globalMultiplierPPM),\"prompt_cache_hit_rate_per_mtok\":\(row.promptCacheHitRatePerMtok),\"prompt_rate_per_mtok\":\(row.promptRatePerMtok),\"provider_share_bps\":\(row.providerShareBPS)}"
        }.joined(separator: ",")
        fields.append("\"rows\":{\(rowsJSON)}")
        fields.append("\"usd_per_million_credits\":\(usdPerMillionCredits.canonicalProjectionJSONNumber)")
        let body = "{\(fields.joined(separator: ","))}"
        return Data(SHA256.hash(data: Data(body.utf8))).hexLower
    }

    func rowForRecommendation(modelKey: String) -> (key: String, row: Row)? {
        if let row = rows[modelKey] {
            return (modelKey, row)
        }
        let normalized = AutotuneModelKeyNormalizer.normalize(modelKey)
        if normalized != modelKey, normalized != "default", let row = rows[normalized] {
            return (normalized, row)
        }
        // Match coordinator RateFor fallback semantics so a probe-feasible
        // fresh install does not drop to donor-only while the rate card catches
        // up to a newly recommendable catalog row.
        if let row = rows["default"] {
            return ("default", row)
        }
        return nil
    }

    func servedModelKey(modelKey: String, rateCardKey: String) -> String {
        if rateCardKey == "default", modelKey != "default" {
            return modelKey
        }
        if rateCardKey == AutotuneModelKeyNormalizer.normalize(modelKey),
           modelKey.contains("/"),
           !modelKey.lowercased().hasPrefix("mlx-community/") {
            return modelKey
        }
        return rateCardKey
    }
}

extension RateCardProjection.Row {
    func usdPerMillionPromptTokens(creditsPerMillion: Double) -> Double {
        usdPerMillionTokens(credits: promptRatePerMtok, creditsPerMillion: creditsPerMillion)
    }

    func usdPerMillionCompletionTokens(creditsPerMillion: Double) -> Double {
        usdPerMillionTokens(credits: completionRatePerMtok, creditsPerMillion: creditsPerMillion)
    }

    private func usdPerMillionTokens(credits: Int64, creditsPerMillion: Double) -> Double {
        Double(credits)
            * (Double(globalMultiplierPPM) / 1_000_000.0)
            * (creditsPerMillion / 1_000_000.0)
    }
}

enum AutotuneModelKeyNormalizer {
    static func normalize(_ model: String) -> String {
        var key = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var namespace = ""
        if let slash = key.firstIndex(of: "/") {
            namespace = String(key[..<slash])
            if knownNamespace(namespace) {
                key = String(key[key.index(after: slash)...])
            }
        }
        for suffix in ["-mxfp4-q8", "-4bit", "-8bit"] where key.hasSuffix(suffix) {
            key.removeLast(suffix.count)
        }
        if namespace == "meta-llama", key.hasPrefix("llama-") {
            return "meta-llama/\(key)"
        }
        if key.hasPrefix("meta-llama-") {
            return "meta-llama/\(key.dropFirst("meta-".count))"
        }
        if key.hasPrefix("nvidia-nemotron-") {
            return String(key.dropFirst("nvidia-".count))
        }
        if key.hasPrefix("gpt-oss-") {
            return "openai/\(key)"
        }
        if key.hasPrefix("glm-") {
            return "z-ai/\(key)"
        }
        return key
    }

    private static func knownNamespace(_ namespace: String) -> Bool {
        ["mlx-community", "openai", "google", "meta-llama", "nvidia", "qwen"].contains(namespace)
    }
}

struct AutotuneStaticSelection<T> {
    var value: T
    var selectedBytes: Data
    var warnings: Set<AutotuneRecommendWarning>
    var usedFallback: Bool
    var signerKeyID: String? = nil
}

struct AutotuneStaticInputs {
    // Static feed public keys are committed under phase3-binary/dist/static/keys.
    // Private keys stay off-repo at ~/.config/macprovider/keys/ with mode 0600.
    static let keyID = StaticFeedOrigin.labOverride?.keyID ?? bakedCatalogSignerKeyID ?? "streamvc-autotune-static-v5"
    static let publicKeyName = keyID == "streamvc-autotune-static-v4"
        ? "autotune_static_json_ed25519_v4"
        : "autotune_static_json_ed25519_v5"
    static let autotune_static_json_ed25519_v4 = "zTKDIdMmKKkO1Cgf5OdTzMOytVqW7U8SGsJ9XrzAltU="
    static let autotune_static_json_ed25519_v5 = "vpTgWfvvrnbc1QhdTAxULFisoDU7jQ4mB1yZIHIGjBA="
    static let publicKeyBase64 = defaultTrustedPublicKeys[keyID] ?? autotune_static_json_ed25519_v5
    /// The baked keyring; a lab build's static-feed override adds its test
    /// key (`StaticFeedOrigin`). Release builds are exactly the baked keys.
    static let defaultTrustedPublicKeys: [String: String] = {
        guard let override = StaticFeedOrigin.labOverride else { return generatedTrustedPublicKeys }
        var keys = generatedTrustedPublicKeys
        keys[override.keyID] = override.publicKeyBase64
        return keys
    }()
    static let transitionMissingProvenanceCandidateRelease = "published-2026-07-10-catalog-recovery-v1"
    static let transitionMissingProvenanceCandidateSHA256 = "776182f6230eff098345b188322dba0c7fce47a6da46447432991ffdc37eabda"
    static let transitionDemandRankSHA256 = "27cdfc12a43b78db32710926ee16699aadce0c4ddd9d8282baca2532f780c5e2"

    var fetch: (URL) async throws -> Data {
        // A replaced feed fetch carries the release manifest and the
        // cache-bypassing refetch too.
        didSet {
            releaseManifestFetch = nil
            fetchIgnoringCache = nil
        }
    }
    /// SPEC-023 §3.8 rule 4: the feed fetch that skips the local HTTP cache,
    /// used once when a cached feed body meets a fresher release manifest.
    /// Set only with the default `fetch`; nil routes the refetch through `fetch`.
    var fetchIgnoringCache: ((URL) async throws -> Data)?
    /// SPEC-023 §3.8: the streaming, size-capped, cache-bypassing fetch for
    /// `/v1/catalog-release` (+ `.sig`). Set only with the default `fetch`;
    /// nil routes the manifest through `fetch`.
    var releaseManifestFetch: NativeMTPAdmissionFeed.Fetcher?
    var trustedPublicKeys: [String: String]
    var verifySignature: ((Data, Data) -> Bool)?
    var now: () -> Date
    /// SPEC-023 §3.8: the verified release manifest, fetched once per load
    /// and shared by copies of these inputs.
    var releaseManifests = CatalogReleaseManifestSource()

    init(
        fetch: ((URL) async throws -> Data)? = nil,
        trustedPublicKeys: [String: String] = Self.defaultTrustedPublicKeys,
        verifySignature: ((Data, Data) -> Bool)? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        if let fetch {
            self.fetch = fetch
            self.releaseManifestFetch = nil
            self.fetchIgnoringCache = nil
        } else {
            self.fetch = { url in try await AutotuneStaticInputs.fetchHonoringRateLimit(url) }
            self.fetchIgnoringCache = { url in
                try await AutotuneStaticInputs.fetchHonoringRateLimit(url, load: { url in
                    var request = URLRequest(url: url)
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    return try await URLSession.shared.data(for: request)
                })
            }
            self.releaseManifestFetch = { url, maxBytes in
                try await NativeMTPAdmissionFeed.defaultFetch(url: url, maxBytes: maxBytes)
            }
        }
        self.trustedPublicKeys = trustedPublicKeys
        self.verifySignature = verifySignature
        self.now = now
    }

    /// SPEC-023 §3.8 rule 7: the inputs a serve start reads its feeds
    /// through. Every feed body and sidecar is fetched past the local HTTP
    /// cache, so a start just after a catalog activation never pairs the
    /// previous release's cached candidate catalog with a freshly fetched CB
    /// policy. The fetch still honours the feed rate limit. Inputs without
    /// the cache-bypassing fetch (an injected `fetch`) are returned as they are.
    func bypassingLocalCache() -> AutotuneStaticInputs {
        guard let fetchIgnoringCache else { return self }
        var inputs = self
        let releaseManifestFetch = inputs.releaseManifestFetch
        // Assigning `fetch` clears both companions (its `didSet`); keep them.
        inputs.fetch = fetchIgnoringCache
        inputs.fetchIgnoringCache = fetchIgnoringCache
        inputs.releaseManifestFetch = releaseManifestFetch
        return inputs
    }

    /// Every static feed shares the coordinator's per-client feed limiter
    /// (10 requests/s, burst 10). A serve start fetches more than ten feeds
    /// back to back (catalog, demand, rate card, artifact feed, CB policy,
    /// native-MTP set, revocations, each with its signature), so a 429 is
    /// retried after a one-second wait instead of falling back silently.
    static let rateLimitRetries = 3
    static let rateLimitRetryNanoseconds: UInt64 = 1_000_000_000

    static func fetchHonoringRateLimit(
        _ url: URL,
        load: (URL) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(from: $0) },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) async throws -> Data {
        var (data, response) = try await load(url)
        for _ in 0..<rateLimitRetries where (response as? HTTPURLResponse)?.statusCode == 429 {
            try await sleep(rateLimitRetryNanoseconds)
            (data, response) = try await load(url)
        }
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw AutotuneRecommendError.invalidStaticJSON("HTTP \(http.statusCode)")
        }
        return data
    }

    func loadDemandRank() async -> AutotuneStaticSelection<DemandRank> {
        await loadSignedStatic(
            name: "demand-rank",
            bakedBytes: Data(Self.bakedDemandRankJSON.utf8),
            fallbackWarning: .demandRankFallbackUsed,
            integrityWarning: .demandRankIntegrityFailure,
            updateWarning: .demandRankUpdateRequired,
            staleWarning: .demandRankStale,
            allowOlderFetchedBytes: Self.isPinnedTransitionDemandRank
        ) { try Self.decodeDemandRank($0) }
    }

    func loadCandidateCatalog() async -> AutotuneStaticSelection<CandidateCatalog> {
        await loadSignedStatic(
            name: "autotune-candidates",
            bakedBytes: Data(Self.bakedCandidateCatalogJSON.utf8),
            fallbackWarning: .candidateCatalogFallbackUsed,
            integrityWarning: .candidateCatalogIntegrityFailure,
            updateWarning: .candidateCatalogUpdateRequired,
            staleWarning: .candidateCatalogStale,
            allowOlderFetchedBytes: Self.isPinnedTransitionCandidateCatalog
        ) { try Self.decodeSignedStaticCandidateCatalog($0) }
    }

    func loadCatalogRelease() async -> (
        demand: AutotuneStaticSelection<DemandRank>,
        candidate: AutotuneStaticSelection<CandidateCatalog>
    ) {
        var demand = await loadDemandRank()
        var candidate = await loadCandidateCatalog()
        let paired = demand.value.version == candidate.value.version
            && demand.value.generatedAt == candidate.value.generatedAt
            && demand.value.policyVersion == candidate.value.policyVersion
        if !paired {
            demand.warnings.insert(.demandRankIntegrityFailure)
            candidate.warnings.insert(.candidateCatalogIntegrityFailure)
        }
        return (demand, candidate)
    }

    /// `includeArtifactFeed: false` is for callers that consume only the three
    /// v0.1 feeds (recommendation freshness, the serve preflight): they skip
    /// the artifact fetch entirely and get the rule-6 "absent feed" selection.
    func loadRecommendationInputs(includeArtifactFeed: Bool = true) async -> (
        demand: AutotuneStaticSelection<DemandRank>,
        candidate: AutotuneStaticSelection<CandidateCatalog>,
        rateCard: AutotuneStaticSelection<RateCardProjection>,
        artifactFeed: AutotuneStaticSelection<QualifiedArtifactFeed?>
    ) {
        var release = await loadCatalogRelease()
        var rateCard = await loadRateCard()
        let rateCardPaired = rateCard.value.generatedAt == release.candidate.value.generatedAt
            && rateCard.value.policyVersion == release.candidate.value.policyVersion
        if !rateCardPaired {
            rateCard.warnings.insert(.rateCardIntegrityFailure)
            release.demand.warnings.insert(.demandRankIntegrityFailure)
            release.candidate.warnings.insert(.candidateCatalogIntegrityFailure)
        }
        // SPEC-023 §3.7: the artifact feed is loaded for the SAME release as the
        // selected candidate catalog and bound to it; its warnings ride beside
        // the others but never block (§3.7.6 rule 6).
        let artifactFeed: AutotuneStaticSelection<QualifiedArtifactFeed?> = includeArtifactFeed
            ? await loadArtifactFeed(candidate: release.candidate)
            : AutotuneStaticSelection(value: nil, selectedBytes: Data(), warnings: [], usedFallback: false, signerKeyID: nil)
        return (release.demand, release.candidate, rateCard, artifactFeed)
    }

    func loadLiveArtifactFeed(
        candidate: AutotuneStaticSelection<CandidateCatalog>,
        baseURL: URL
    ) async -> AutotuneStaticSelection<QualifiedArtifactFeed?> {
        let feedURL = Self.staticFeedURL(baseURL: baseURL, name: "catalog-artifacts")
        var feedBytes: Data
        do {
            feedBytes = try await fetch(feedURL)
        } catch {
            return AutotuneStaticSelection(
                value: nil,
                selectedBytes: Data(),
                warnings: [],
                usedFallback: false,
                signerKeyID: nil
            )
        }

        guard case let (signerKeyID, authenticatedBytes)? = await authenticatedSigner(name: "catalog-artifacts", body: feedBytes, baseURL: baseURL)
        else {
            return AutotuneStaticSelection(
                value: nil,
                selectedBytes: feedBytes,
                warnings: [.catalogArtifactFeedIntegrityFailure],
                usedFallback: false,
                signerKeyID: nil
            )
        }
        feedBytes = authenticatedBytes

        let feed: ArtifactFeed
        do {
            feed = try Self.decodeArtifactFeed(feedBytes)
        } catch {
            return AutotuneStaticSelection(
                value: nil,
                selectedBytes: feedBytes,
                warnings: [.catalogArtifactFeedIntegrityFailure],
                usedFallback: false,
                signerKeyID: signerKeyID
            )
        }

        var warnings = Self.artifactFeedFreshnessWarnings(generatedAt: feed.generatedAt, now: now())
        let qualified: QualifiedArtifactFeed?
        do {
            qualified = try Self.qualifyArtifactFeed(
                feed: feed,
                bytes: feedBytes,
                signerKeyID: signerKeyID,
                catalog: candidate.value,
                candidateBytes: candidate.selectedBytes,
                candidateSignerKeyID: candidate.signerKeyID
            )
        } catch ArtifactFeedError.integrity {
            warnings.insert(.catalogArtifactFeedIntegrityFailure)
            qualified = nil
        } catch {
            warnings.insert(.catalogArtifactFeedUpdateRequired)
            qualified = nil
        }
        let usable = warnings.isDisjoint(with: [
            .catalogArtifactFeedIntegrityFailure,
            .catalogArtifactFeedUpdateRequired,
        ])
        return AutotuneStaticSelection(
            value: usable ? qualified : nil,
            selectedBytes: feedBytes,
            warnings: warnings,
            usedFallback: false,
            signerKeyID: signerKeyID
        )
    }

    func loadRateCard() async -> AutotuneStaticSelection<RateCardProjection> {
        await loadSignedStatic(
            name: "rate-card",
            bakedBytes: Data(Self.bakedRateCardJSON.utf8),
            fallbackWarning: .rateCardFallbackUsed,
            integrityWarning: .rateCardIntegrityFailure,
            updateWarning: .rateCardUpdateRequired,
            staleWarning: .rateCardStale
        ) { try Self.decodeRateCard($0) }
    }

    static func staticFeedURL(baseURL: URL, name: String) -> URL {
        baseURL
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    func loadSignedStatic<T>(
        name: String,
        bakedBytes: Data,
        fallbackWarning: AutotuneRecommendWarning,
        integrityWarning: AutotuneRecommendWarning,
        updateWarning: AutotuneRecommendWarning,
        staleWarning: AutotuneRecommendWarning,
        allowOlderFetchedBytes: (Data, String) -> Bool = { _, _ in false },
        decode: (Data) throws -> T
    ) async -> AutotuneStaticSelection<T> {
        let bakedValue = (try? decode(bakedBytes))!
        let bakedGeneratedAt = generatedAt(in: bakedBytes) ?? .distantFuture
        var jsonBytes: Data
        do {
            let jsonURL = Self.staticFeedURL(baseURL: StaticFeedOrigin.base, name: name)
            jsonBytes = try await fetch(jsonURL)
        } catch {
            return AutotuneStaticSelection(
                value: bakedValue,
                selectedBytes: bakedBytes,
                warnings: [fallbackWarning],
                usedFallback: true,
                signerKeyID: Self.bakedCatalogSignerKeyID
            )
        }

        guard case let (signerKeyID, authenticatedBytes)? = await authenticatedSigner(name: name, body: jsonBytes, baseURL: StaticFeedOrigin.base)
        else {
            return AutotuneStaticSelection(
                value: bakedValue,
                selectedBytes: bakedBytes,
                warnings: [fallbackWarning, integrityWarning],
                usedFallback: true,
                signerKeyID: Self.bakedCatalogSignerKeyID
            )
        }
        jsonBytes = authenticatedBytes
        // §3.5 order: signature, then SCHEMA (an invalid document is an integrity
        // failure), then policy / timestamp validity (update-required). Checking policy on
        // loosely extracted text first would misclassify a schema-invalid feed.
        guard let value = try? decode(jsonBytes),
              let fetchedGeneratedAt = generatedAt(in: jsonBytes)
        else {
            return AutotuneStaticSelection(
                value: bakedValue,
                selectedBytes: bakedBytes,
                warnings: [fallbackWarning, integrityWarning],
                usedFallback: true,
                signerKeyID: Self.bakedCatalogSignerKeyID
            )
        }
        guard policyVersion(in: jsonBytes) == policyVersion(in: bakedBytes) else {
            return AutotuneStaticSelection(
                value: bakedValue,
                selectedBytes: bakedBytes,
                warnings: [fallbackWarning, updateWarning],
                usedFallback: true,
                signerKeyID: Self.bakedCatalogSignerKeyID
            )
        }
        let current = now()
        guard (fetchedGeneratedAt >= bakedGeneratedAt || allowOlderFetchedBytes(jsonBytes, signerKeyID)),
              fetchedGeneratedAt <= current.addingTimeInterval(10 * 60)
        else {
            return AutotuneStaticSelection(
                value: bakedValue,
                selectedBytes: bakedBytes,
                warnings: [fallbackWarning, updateWarning],
                usedFallback: true,
                signerKeyID: Self.bakedCatalogSignerKeyID
            )
        }
        var warnings = Set<AutotuneRecommendWarning>()
        if current.timeIntervalSince(fetchedGeneratedAt) >= 14 * 24 * 3600 {
            warnings.insert(staleWarning)
        }
        return AutotuneStaticSelection(value: value, selectedBytes: jsonBytes, warnings: warnings, usedFallback: false, signerKeyID: signerKeyID)
    }

    /// The signer and the exact bytes it authenticates, or nil when the feed
    /// is not authenticated. A verified release manifest (SPEC-023 §3.8)
    /// that binds the feed decides by digest; a body it binds to other bytes
    /// is refetched once past the local HTTP cache (§3.8 rule 4), and the
    /// returned bytes may be that refetched body. Otherwise the per-feed
    /// sidecar is fetched and verified (§3.5 steps 2-4).
    func authenticatedSigner(name: String, body: Data, baseURL: URL) async -> (signerKeyID: String, body: Data)? {
        let resolved = await resolveReleaseManifest(routeName: name, body: body, baseURL: baseURL)
        if let signerKeyID = resolved.manifestSignerKeyID {
            return (signerKeyID, resolved.body)
        }
        let sidecarURL = Self.staticFeedURL(baseURL: baseURL, name: "\(name).sig")
        guard let sigBytes = try? await fetchSidecar(sidecarURL, ignoringCache: resolved.refetched),
              let sidecar = parsedSidecar(sigBytes),
              signatureIsValid(jsonBytes: resolved.body, sidecarBytes: sigBytes, sidecar: sidecar)
        else {
            return nil
        }
        return (sidecar.keyID, resolved.body)
    }

    private struct SignatureSidecar {
        var keyID: String
        var signature: Data
    }

    private func parsedSidecar(_ data: Data) -> SignatureSidecar? {
        guard (try? AutotuneStrictJSON.rejectDuplicateKeys(data)) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == Set(["key_id", "alg", "signature"]),
              let keyID = object["key_id"] as? String,
              keyID == keyID.trimmingCharacters(in: .whitespacesAndNewlines),
              !keyID.isEmpty,
              trustedPublicKeys[keyID] != nil,
              object["alg"] as? String == "ed25519",
              let encodedSignature = object["signature"] as? String,
              let signature = Data(base64Encoded: encodedSignature),
              signature.count == 64,
              signature.base64EncodedString() == encodedSignature
        else {
            return nil
        }
        return SignatureSidecar(keyID: keyID, signature: signature)
    }

    private func signatureIsValid(jsonBytes: Data, sidecarBytes: Data, sidecar: SignatureSidecar) -> Bool {
        if let verifySignature {
            return verifySignature(jsonBytes, sidecarBytes)
        }
        guard let encodedPublicKey = trustedPublicKeys[sidecar.keyID],
              let publicKeyBytes = Data(base64Encoded: encodedPublicKey),
              publicKeyBytes.count == 32,
              publicKeyBytes.base64EncodedString() == encodedPublicKey,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyBytes)
        else {
            return false
        }
        return publicKey.isValidSignature(sidecar.signature, for: jsonBytes)
    }

    static func defaultSignatureVerifier(jsonBytes: Data, sidecarBytes: Data) -> Bool {
        guard (try? AutotuneStrictJSON.rejectDuplicateKeys(sidecarBytes)) != nil,
              let object = try? JSONSerialization.jsonObject(with: sidecarBytes) as? [String: Any],
              Set(object.keys) == Set(["key_id", "alg", "signature"]),
              let keyID = object["key_id"] as? String,
              object["alg"] as? String == "ed25519",
              let signature = object["signature"] as? String,
              let signatureBytes = Data(base64Encoded: signature),
              signatureBytes.count == 64,
              signatureBytes.base64EncodedString() == signature,
              let encodedPublicKey = defaultTrustedPublicKeys[keyID],
              let publicKeyBytes = Data(base64Encoded: encodedPublicKey),
              publicKeyBytes.count == 32,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyBytes)
        else {
            return false
        }
        return publicKey.isValidSignature(signatureBytes, for: jsonBytes)
    }

    static func decodeDemandRank(_ data: Data) throws -> DemandRank {
        try AutotuneStrictJSON.validate(data, kind: .demandRank)
        return try JSONDecoder.autotune.decode(DemandRank.self, from: data).validated()
    }

    static func decodeCandidateCatalog(_ data: Data) throws -> CandidateCatalog {
        try AutotuneStrictJSON.validate(data, kind: .candidateCatalog)
        return try JSONDecoder.autotune.decode(CandidateCatalog.self, from: data)
            .validated()
    }

    static func decodeSignedStaticCandidateCatalog(_ data: Data) throws -> CandidateCatalog {
        do {
            return try decodeCandidateCatalog(data)
        } catch {
            guard let transitionBytes = candidateCatalogWithPinnedTransitionProvenance(data) else {
                throw error
            }
            return try decodeCandidateCatalog(transitionBytes)
        }
    }

    static func decodeRateCard(_ data: Data) throws -> RateCardProjection {
        try AutotuneStrictJSON.validate(data, kind: .rateCard)
        return try JSONDecoder.autotune.decode(RateCardProjection.self, from: data).validated()
    }

    static func candidateCatalogSHA256(bytes: Data) -> String {
        sha256(bytes: bytes)
    }

    private static func sha256(bytes: Data) -> String {
        Data(SHA256.hash(data: bytes)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isPinnedTransitionDemandRank(_ data: Data, signerKeyID: String) -> Bool {
        guard signerKeyID == "streamvc-autotune-static-v4",
              sha256(bytes: data) == transitionDemandRankSHA256,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return false
        }
        return object["version"] as? String == transitionMissingProvenanceCandidateRelease
    }

    private static func isPinnedTransitionCandidateCatalog(_ data: Data, signerKeyID: String) -> Bool {
        guard signerKeyID == "streamvc-autotune-static-v4",
              sha256(bytes: data) == transitionMissingProvenanceCandidateSHA256,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return false
        }
        return object["version"] as? String == transitionMissingProvenanceCandidateRelease
    }

    private static func candidateCatalogWithPinnedTransitionProvenance(_ data: Data) -> Data? {
        guard sha256(bytes: data) == transitionMissingProvenanceCandidateSHA256,
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["version"] as? String == transitionMissingProvenanceCandidateRelease,
              var rows = root["rows"] as? [String: Any],
              let currentRoot = try? JSONSerialization.jsonObject(with: Data(bakedCandidateCatalogJSON.utf8)) as? [String: Any],
              let currentRows = currentRoot["rows"] as? [String: Any]
        else {
            return nil
        }
        for key in rows.keys {
            guard var row = rows[key] as? [String: Any],
                  var benchGate = row["bench_gate"] as? [String: Any],
                  benchGate["provenance"] == nil,
                  let currentRow = currentRows[key] as? [String: Any],
                  let currentBenchGate = currentRow["bench_gate"] as? [String: Any],
                  let provenance = currentBenchGate["provenance"] as? [String: Any]
            else {
                return nil
            }
            benchGate["provenance"] = provenance
            row["bench_gate"] = benchGate
            rows[key] = row
        }
        root["rows"] = rows
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private func generatedAt(in data: Data) -> Date? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["generated_at"] as? String
        else {
            return nil
        }
        return ISO8601DateFormatter.autotuneInternet.date(from: raw)
    }

    private func policyVersion(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["policy_version"] as? String
    }
}

struct CandidateBenchmark: Equatable {
    var modelKey: String
    var sustainedTPS: Double
    var ttftMS: Int
    var swapDetected: Bool
    var thermalThrottleDetected: Bool
    var artifactSHA256: String
    var modelArtifactPath: String
    var modelArtifactSizeBytes: Int? = nil
    var modelConfigJSONData: Data? = nil
    var modelConfigSHA256: String? = nil
    var benchmarkID: String?
    var generatedAt: Date
    var candidateCatalogSHA256: String
    var binaryVersion: String
    var modelID: String
    var hardwareIdentityHash: String
    var candidateRowIdentity: String = ""
}

struct AutotuneRecommendRequest {
    var hardware: AutotuneRecommendHardware
    var demandRank: DemandRank
    var candidateCatalog: CandidateCatalog
    var candidateCatalogSHA256: String
    var rateCard: RateCardProjection
    var benchmarks: [String: CandidateBenchmark]
    var warnings: Set<AutotuneRecommendWarning>
    var generatedAt: Date
    var donorMode: Bool
    var buyerTTFTCeilingMS: Int
    /// The on-device continuous-batching gain granted for each catalog key on
    /// this Mac's hardware class (`AutotuneContinuousBatchingGain`). A key
    /// without a stored grant scores at 1.0.
    var continuousBatchingGains: [String: Double] = [:]
}

/// Read-only view of the CB self-check store (`ContinuousBatchingSelfCheckStore`)
/// for recommendation ranking: the measured aggregate gain of each stored
/// grant, keyed by catalog row. Never writes the store.
enum AutotuneContinuousBatchingGain {
    /// One stored record decoded on its own (`readRecords`): a record this
    /// build cannot decode is skipped, not the whole store.
    private struct LenientRecord: Decodable {
        let record: ContinuousBatchingSelfCheckStore.Record?

        init(from decoder: any Decoder) throws {
            record = try? ContinuousBatchingSelfCheckStore.Record(from: decoder)
        }
    }

    private struct Document: Decodable {
        let schemaVersion: String
        let records: [LenientRecord]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case records
        }
    }

    /// Whether `record` was measured by the current probe
    /// (`ContinuousBatchingSelfCheck.probeVersion`, stamped into the key's
    /// runtime build). Gains from older probes measured something else
    /// (cb-probe-v2 timed 48 tokens end to end) and are not compared.
    static func measuredByCurrentProbe(_ record: ContinuousBatchingSelfCheckStore.Record) -> Bool {
        record.key.runtimeBuild.contains("+\(ContinuousBatchingSelfCheck.probeVersion)/")
    }

    /// The gain measured at a finished grant's slot count: the stored median
    /// gain, else aggregate over the record's serial baseline, clamped to at
    /// most the granted slot count (rows decoding together cannot exceed it).
    /// Nil for a refusal, an unfinished step, a non-finite gain, or a grant
    /// without a throughput measurement at its slot count.
    static func grantedGain(_ record: ContinuousBatchingSelfCheckStore.Record) -> Double? {
        guard let decision = record.decision, decision.slots > 1, record.inProgressSlots == nil,
              let measurement = record.measurements.last(where: {
                  $0.slots == decision.slots && $0.throughputMeasured && $0.conformant
              })
        else { return nil }
        let gain = measurement.gain > 0
            ? measurement.gain
            : (record.serialTPS > 0 ? measurement.aggregateTPS / record.serialTPS : 0)
        guard gain.isFinite, gain > 1 else { return nil }
        return min(gain, Double(decision.slots))
    }

    /// The gain a row without a current-probe result on this Mac scores at:
    /// the median of this Mac's current-probe granted gains, at least 1.0
    /// (1.0 when there are none), so a challenger nobody has measured here
    /// is not ranked below an incumbent only because the incumbent was.
    static func prior(_ granted: [Double]) -> Double {
        let sorted = granted.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return 1 }
        let middle = sorted.count / 2
        let median = sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
        return max(1, median)
    }

    /// Catalog key -> score gain for records on `hardwareClass` measured by
    /// the current probe, matched by the row's signed model artifact digest.
    /// For each model the newest decided record (by `decided_at`, then store
    /// order) counts: a grant gives its `grantedGain`, a refusal
    /// (`slots <= 1`) 1.0. A record mid-remeasure, or a grant with no
    /// throughput measurement at its slot count, is skipped, so the
    /// next-newest record or the prior applies. Every other row gets `prior`
    /// of the granted gains. Keys whose gain is 1.0 are omitted (the score
    /// reads a missing key as 1.0).
    static func gains(
        records: [ContinuousBatchingSelfCheckStore.Record],
        hardwareClass: String,
        catalog: CandidateCatalog
    ) -> [String: Double] {
        let formatter = ISO8601DateFormatter()
        var newest: [String: (date: Date, record: ContinuousBatchingSelfCheckStore.Record)] = [:]
        for record in records
        where record.key.hardwareClass == hardwareClass && measuredByCurrentProbe(record)
            && record.inProgressSlots == nil && record.remeasureInProgress != true {
            guard let decision = record.decision else { continue }
            if decision.slots > 1, !record.measurements.contains(where: {
                $0.slots == decision.slots && $0.throughputMeasured && $0.conformant
            }) { continue }
            let date = record.decidedAt.flatMap { formatter.date(from: $0) } ?? .distantPast
            if let current = newest[record.key.modelSHA256], current.date > date { continue }
            newest[record.key.modelSHA256] = (date, record)
        }
        let byModel = newest.mapValues { grantedGain($0.record) ?? 1 }
        let fallback = prior(byModel.values.filter { $0 > 1 })
        var gains: [String: Double] = [:]
        for (key, row) in catalog.rows {
            let measured = row.modelSHA256.flatMap { $0.isEmpty ? nil : byModel[$0] }
            let gain = measured ?? fallback
            if gain > 1 { gains[key] = gain }
        }
        return gains
    }

    /// The stored records, read under the store's own file rules (regular,
    /// owner-only, no symlink, size-bounded); a file failure reads as none
    /// and a record that does not decode is skipped.
    static func readRecords(url: URL) -> [ContinuousBatchingSelfCheckStore.Record] {
        let fd = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              (st.st_mode & 0o077) == 0,
              st.st_size <= ContinuousBatchingSelfCheckStore.maxFileBytes,
              let data = try? handle.readToEnd()
        else { return [] }
        return records(from: data)
    }

    /// The decodable records of a store document of a readable schema.
    static func records(from data: Data) -> [ContinuousBatchingSelfCheckStore.Record] {
        guard let document = try? JSONDecoder().decode(Document.self, from: data),
              ContinuousBatchingSelfCheckStore.readableSchemaVersions.contains(document.schemaVersion)
        else { return [] }
        return document.records.compactMap(\.record)
    }

    /// The gains for this Mac from the store next to `configPath`.
    static func load(
        configPath: String?,
        hardware: AutotuneRecommendHardware,
        catalog: CandidateCatalog
    ) -> [String: Double] {
        load(
            configPath: configPath,
            hardwareClass: ContinuousBatchingPolicySelection.hardwareClass(chip: hardware.chip, ramGB: hardware.memoryGB),
            catalog: catalog
        )
    }

    static func load(
        configPath: String?,
        hardwareClass: String,
        catalog: CandidateCatalog
    ) -> [String: Double] {
        let store = ContinuousBatchingSelfCheckStore(configPath: configPath ?? AppConfig.defaultConfigPath)
        return gains(records: readRecords(url: store.url), hardwareClass: hardwareClass, catalog: catalog)
    }
}

struct AutotuneCandidateScore: Equatable {
    var rank: Int
    var catalogKey: String
    var model: String
    var eligible: Bool
    var promptRateUSDPerMillionTokens: Double
    var completionRateUSDPerMillionTokens: Double
    var tokensPerSecond: Double
    var memoryHeadroomGB: Double
    var confidence: String
    var why: String
    var rawScore: Double
    // SPEC-023-R023: the UNROUNDED expected-earnings score used only for
    // deterministic ranking. `rawScore` above is the 6-decimal JSON-visible
    // value; ranking must not collapse two rows whose true economics differ by
    // less than 1e-6 into a rounded tie. Not encoded to JSON.
    var orderingScore: Double
    var benchGateProvenance: CandidateCatalog.BenchGate.Provenance
    var benchGateDrift: [String]
    var buyerTTFTCeilingExceeded: Bool
    var explanation: AutotuneCandidateExplanation
}

struct AutotuneCandidateExplanation: Equatable {
    var summary: String
    var warningState: String
    var measuredTPS: Double
    var throughputSource: String
    var memoryRequiredGB: Int
    var memoryTotalGB: Int
    var memorySafetyMarginGB: Int
    var memoryHeadroomGB: Double
    var demandRank: Int?
    var demandWeight: Double
    var demandRecommendable: Bool
    var minProviderTarget: Int
    var readyProviderCount: Int?
    var supplyDeficitMultiplier: Double
    var promptRateUSDPerMillionTokens: Double
    var completionRateUSDPerMillionTokens: Double
    var providerShareBPS: Int64
    var providerCompletionPayoutUSDPerMillionTokens: Double
    var expectedEarningPotentialScore: Double
    var localHealthWarnings: [String]
    var confidence: String
    var lostReason: String
}

struct AutotuneRecommendResult: Equatable {
    var generatedAt: Date
    var hardware: AutotuneRecommendHardware
    var rateCardVersion: String
    var demandRankVersion: String
    var candidateCatalogVersion: String
    var candidateCatalogSHA256: String
    var benchmarkID: String?
    var benchmarkGeneratedAt: Date?
    var recommendedModel: String?
    var promptRatePerMillionTokens: Double?
    var completionRatePerMillionTokens: Double?
    var selectedCandidate: AutotuneCandidateScore?
    var candidates: [AutotuneCandidateScore]
    var allCandidates: [AutotuneCandidateScore]
    var benchmarkedCount: Int = 0
    var defaultModel: String?
    var donorFallbackModel: String?
    var donorFallbackCandidate: AutotuneCandidateScore?
    var warnings: [AutotuneRecommendWarning]
    /// modelKey -> reason string for each candidate that did not produce a
    /// feasible probe. Populated by AutotuneRecommendationBenchmarker and
    /// attached by the CLI caller after engine.recommend() returns. Persisted
    /// into last-recommendation.json so post-hoc diagnosis explains WHY
    /// benchmark_id is null / no eligible model was found.
    var probeDiagnostics: [String: String] = [:]
    var contextCalibration: AutotuneContextCalibrationResult? = nil
    var concurrencyCalibration: AutotuneConcurrencyCalibrationResult? = nil
}

struct AutotuneRecommendEngine {
    static let safetyMarginGB = 4
    static let maxBenchmarkAge: TimeInterval = 7 * 24 * 3600
    // SPEC-023-R023 v0.20.2 full-economics payout ranking (#1734 Step 4/5).
    // The recommendation raw score ranks by the provider's full unrounded
    // payout economics, not completion-only throughput:
    //   payout = (completion_rate + R × effective_prompt_rate)
    //            × global_multiplier × provider_share
    // Active economics today are completion + prompt (× multiplier × share);
    // the cached-prompt term is present but DORMANT because C = 0.0 (see below),
    // so it contributes nothing until a measured cache-hit signal sets C > 0.
    // `payoutPromptCompletionRatio` (R) is a representative coding-agent
    // prompt:completion token ratio. Live 9-case coding-agent benchmark
    // measured prompt 14,472 : completion 26,880 tokens ≈ 0.538; rounded to a
    // stable documented 0.5. It is a compile-time constant so recommendation
    // stays deterministic, installed-only, and non-mutating — live per-run
    // benchmark numbers are never threaded into the score.
    static let payoutPromptCompletionRatio = 0.5
    // `payoutPromptCacheHitFraction` (C) blends the row's cached-prompt rate
    // into the effective prompt rate for agent traffic that reuses a
    // system-prompt prefix:
    //   effective_prompt_rate = (1 - C) × prompt_rate + C × prompt_cache_hit_rate
    // Set to 0.0 for this revision: the cached-prompt economics path is wired
    // and present, but conservatively weighted at zero pending a measured
    // cache-hit-rate signal, so effective_prompt_rate == prompt_rate today.
    static let payoutPromptCacheHitFraction = 0.0

    /// The throughput multiplier a stored CB grant gives a row's score. A
    /// missing, non-finite or sub-1.0 gain is 1.0: that row serves one stream.
    static func continuousBatchingGainMultiplier(_ gain: Double?) -> Double {
        guard let gain, gain.isFinite, gain > 1 else { return 1 }
        return gain
    }

    /// Integrity / update-required warnings that fail closed before paid
    /// recommend / prefetch. Baked-catalog transport fallback stays out of this
    /// set so SPEC-023 local diagnostics remain available offline (#582).
    static let paidTrustBlockingWarnings: Set<AutotuneRecommendWarning> = [
        .candidateCatalogIntegrityFailure,
        .candidateCatalogUpdateRequired,
        .demandRankIntegrityFailure,
        .demandRankUpdateRequired,
        .rateCardIntegrityFailure,
        .rateCardUpdateRequired,
    ]

    /// Warnings that must fail closed before network apply / evidence submit /
    /// freshness resubmit. Includes baked candidate-catalog fallback: Pearl's
    /// hello gate rejects that SHA class as `autotune_evidence_invalid` (#582).
    static let networkSubmissionBlockingWarnings: Set<AutotuneRecommendWarning> = paidTrustBlockingWarnings.union([
        .candidateCatalogFallbackUsed,
    ])

    static func paidTrustBlocks(_ warnings: Set<AutotuneRecommendWarning>) -> Bool {
        !warnings.isDisjoint(with: paidTrustBlockingWarnings)
    }

    static func networkSubmissionBlocks(_ warnings: Set<AutotuneRecommendWarning>) -> Bool {
        !warnings.isDisjoint(with: networkSubmissionBlockingWarnings)
    }

    /// True when recommend must abort before Stage-1 benchmarks because the
    /// caller enabled apply/submit and catalog evidence would be rejected.
    static func shouldFailClosedBeforeBenchmarks(
        _ warnings: Set<AutotuneRecommendWarning>,
        apply: Bool,
        submitHardwareEvidence: Bool,
        requireHardwareEvidence: Bool
    ) -> Bool {
        networkSubmissionBlocks(warnings)
            && (apply || submitHardwareEvidence || requireHardwareEvidence)
    }

    /// Operator-facing copy when network onboarding is blocked. Fallback uses
    /// stronger guidance because Pearl rejects that evidence class (#582).
    static func networkSubmissionBlockMessage(_ warnings: Set<AutotuneRecommendWarning>) -> String {
        let failures = warnings
            .intersection(networkSubmissionBlockingWarnings)
            .map(\.rawValue)
            .sorted()
            .joined(separator: ", ")
        if warnings.contains(.candidateCatalogFallbackUsed) {
            return "signed live catalog unavailable (\(failures)); reconnect and retry when the coordinator candidate catalog is reachable — baked-catalog evidence cannot be submitted"
        }
        return "autotune trust verification failed (\(failures)); upgrade macprovider or retry when the signed static inputs are available"
    }

    static func paidTrustBlockMessage(_ warnings: Set<AutotuneRecommendWarning>) -> String {
        networkSubmissionBlockMessage(warnings)
    }

    func recommend(_ request: AutotuneRecommendRequest) -> AutotuneRecommendResult {
        var warnings = request.warnings
        if request.hardware.bandwidthTier == .unknown {
            warnings.insert(.hardwareTierUnknown)
        }

        let scoredUnsorted = request.candidateCatalog.rows.keys.sorted().compactMap { modelKey -> AutotuneCandidateScore? in
            guard let candidate = request.candidateCatalog.rows[modelKey] else {
                return nil
            }
            let demandAvailable = request.demandRank.rows[modelKey] != nil
            let demand = request.demandRank.rows[modelKey] ?? DemandRank.Row(
                demandWeight: 0,
                rank: nil,
                recommendable: false,
                minProviderTarget: 0,
                readyProviderCount: nil,
                supplyDeficitMultiplier: nil,
                minDwellHours: nil
            )
            let rateMatch = request.rateCard.rowForRecommendation(modelKey: modelKey)
            let benchmark = request.benchmarks[modelKey]
            let eligible = isEligible(
                modelKey: modelKey,
                candidate: candidate,
                demand: demand,
                rateCardRow: rateMatch?.row,
                benchmark: benchmark,
                request: request
            )
            let measuredTPS = benchmark?.sustainedTPS ?? 0
            let tps = measuredTPS.isFinite ? measuredTPS : 0
            let throughputSource = Self.throughputSource(benchmark)
            let benchGateDrift = benchmark.map {
                Self.advisoryBenchmarkWarnings($0, candidate: candidate)
                    .map(\.rawValue)
                    .sorted()
            } ?? []
            let buyerTTFTCeilingExceeded = Self.buyerTTFTCeilingExceeded(
                benchmark,
                request: request
            )
            let rateRow = rateMatch?.row
            let promptUSD = rateRow?.usdPerMillionPromptTokens(creditsPerMillion: request.rateCard.usdPerMillionCredits) ?? 0
            let completionUSD = rateRow?.usdPerMillionCompletionTokens(creditsPerMillion: request.rateCard.usdPerMillionCredits) ?? 0
            let providerShareBPS = rateRow?.providerShareBPS ?? 0
            let providerShare = Double(providerShareBPS) / 10_000.0
            // SPEC-023-R023 v0.20.2: rank on the full unrounded provider
            // economics (completion + prompt now; cached-prompt term wired but
            // dormant while C = 0.0) with BOTH global_multiplier and
            // provider_share applied. See constants above for R (prompt:
            // completion ratio) and C (cache-hit fraction). Kept unrounded here;
            // rounding happens only at the .rounded6 score sinks.
            let completionRatePerMtok = Double(rateRow?.completionRatePerMtok ?? 0)
            let promptRatePerMtok = Double(rateRow?.promptRatePerMtok ?? 0)
            let promptCacheHitRatePerMtok = Double(rateRow?.promptCacheHitRatePerMtok ?? 0)
            let effectivePromptRate =
                (1.0 - Self.payoutPromptCacheHitFraction) * promptRatePerMtok
                + Self.payoutPromptCacheHitFraction * promptCacheHitRatePerMtok
            let globalMultiplierPPM = rateRow?.globalMultiplierPPM ?? 0
            let globalMultiplier = Double(globalMultiplierPPM) / 1_000_000.0
            let payoutScore =
                (completionRatePerMtok + Self.payoutPromptCompletionRatio * effectivePromptRate)
                * globalMultiplier
                * providerShare
            let demandScore = demandAvailable ? max(demand.demandWeight, request.demandRank.coldStartFloor) : 0
            let shortageScore = demandAvailable ? demand.effectiveSupplyDeficitMultiplier : 0
            // Sessions served at once: the stored on-device CB gain for this
            // model and hardware class, else 1.0 (one stream).
            let batchingGain = Self.continuousBatchingGainMultiplier(request.continuousBatchingGains[modelKey])
            let expectedEarningsScore = payoutScore * max(tps, 0) * batchingGain * demandScore * shortageScore
            let headroom = Double(request.hardware.memoryGB - Self.safetyMarginGB - candidate.minRAMGB)
            let servedModel = rateMatch.map {
                request.rateCard.servedModelKey(modelKey: modelKey, rateCardKey: $0.key)
            } ?? modelKey
            var candidateWarnings = warnings
            if rateMatch?.key == "default", modelKey != "default" {
                candidateWarnings.insert(.rateCardDefaultTierUsed)
            }
            let confidence = confidence(warnings: candidateWarnings, benchmark: benchmark, benchGateDrift: benchGateDrift)
            let localHealthWarnings = Self.localHealthWarnings(
                benchmark: benchmark,
                buyerTTFTCeilingExceeded: buyerTTFTCeilingExceeded
            )
            let lostReason = Self.lostReason(
                modelKey: modelKey,
                candidate: candidate,
                demand: demand,
                rateCardRow: rateRow,
                benchmark: benchmark,
                request: request,
                buyerTTFTCeilingExceeded: buyerTTFTCeilingExceeded,
                eligible: eligible,
                demandAvailable: demandAvailable
            )
            // SPEC-023 §3.7.6 rule 6: an artifact-feed class rides in
            // `warnings[]` but leaves the v0.1 per-candidate state untouched.
            let warningState = Self.warningState(
                eligible: eligible,
                confidence: confidence,
                localHealthWarnings: localHealthWarnings,
                candidateWarnings: candidateWarnings.subtracting(Self.artifactFeedWarnings)
            )
            let summary = Self.explanationSummary(
                modelKey: modelKey,
                eligible: eligible,
                lostReason: lostReason
            )
            return AutotuneCandidateScore(
                rank: 0,
                catalogKey: modelKey,
                model: servedModel,
                eligible: eligible,
                promptRateUSDPerMillionTokens: promptUSD.rounded6,
                completionRateUSDPerMillionTokens: completionUSD.rounded6,
                tokensPerSecond: tps.rounded6,
                memoryHeadroomGB: headroom.rounded6,
                confidence: confidence,
                why: why(
                    modelKey: modelKey,
                    candidate: candidate,
                    benchmark: benchmark,
                    eligible: eligible,
                    buyerTTFTCeilingMS: request.buyerTTFTCeilingMS
                ),
                rawScore: expectedEarningsScore.rounded6,
                orderingScore: expectedEarningsScore,
                benchGateProvenance: candidate.benchGate.provenance,
                benchGateDrift: benchGateDrift,
                buyerTTFTCeilingExceeded: buyerTTFTCeilingExceeded,
                explanation: AutotuneCandidateExplanation(
                    summary: summary,
                    warningState: warningState,
                    measuredTPS: tps.rounded6,
                    throughputSource: throughputSource,
                    memoryRequiredGB: candidate.minRAMGB,
                    memoryTotalGB: request.hardware.memoryGB,
                    memorySafetyMarginGB: Self.safetyMarginGB,
                    memoryHeadroomGB: headroom.rounded6,
                    demandRank: demand.rank,
                    demandWeight: demand.demandWeight.rounded6,
                    demandRecommendable: demand.recommendable,
                    minProviderTarget: demand.minProviderTarget,
                    readyProviderCount: demand.readyProviderCount,
                    supplyDeficitMultiplier: shortageScore.rounded6,
                    promptRateUSDPerMillionTokens: promptUSD.rounded6,
                    completionRateUSDPerMillionTokens: completionUSD.rounded6,
                    providerShareBPS: providerShareBPS,
                    providerCompletionPayoutUSDPerMillionTokens: (completionUSD * providerShare).rounded6,
                    expectedEarningPotentialScore: expectedEarningsScore.rounded6,
                    localHealthWarnings: localHealthWarnings,
                    confidence: confidence,
                    lostReason: lostReason
                )
            )
        }
        // SPEC-023 §4.1: eligibility remains authoritative; this exact
        // catalog identity is preferred only on the 8 GB tier.
        func preferred8GBModel(_ score: AutotuneCandidateScore) -> Bool {
            request.hardware.memoryGB == 8 && score.eligible
                && score.catalogKey.lowercased() == "prism-ml/ternary-bonsai-2-2b-mlx-2bit"
        }
        let eightGBPreferenceActive = scoredUnsorted.contains(where: preferred8GBModel)
        // The earning-potential tiebreakers shared by the sort and, below, the
        // §6 transcript. Kept identical so the two never diverge.
        func rawScoreOrdering(_ a: AutotuneCandidateScore, _ b: AutotuneCandidateScore) -> Bool {
            // SPEC-023-R023: rank on the UNROUNDED economics, not the 6-decimal
            // JSON-visible `rawScore`, so two rows whose true scores differ by
            // less than 1e-6 do not collapse into a rounded tie and fall through
            // to the tps/demand/model tiebreakers.
            if a.orderingScore != b.orderingScore { return a.orderingScore > b.orderingScore }
            if a.tokensPerSecond != b.tokensPerSecond { return a.tokensPerSecond > b.tokensPerSecond }
            let demandA = max(request.demandRank.rows[a.catalogKey]?.demandWeight ?? 0, request.demandRank.coldStartFloor)
            let demandB = max(request.demandRank.rows[b.catalogKey]?.demandWeight ?? 0, request.demandRank.coldStartFloor)
            if demandA != demandB { return demandA > demandB }
            return a.model < b.model
        }

        let scored = scoredUnsorted
        .sorted { a, b in
            if a.eligible != b.eligible { return a.eligible && !b.eligible }
            let preferA = preferred8GBModel(a)
            let preferB = preferred8GBModel(b)
            if preferA != preferB { return preferA }
            return rawScoreOrdering(a, b)
        }
        .enumerated()
        .map { offset, value in
            var next = value
            next.rank = offset + 1
            if next.eligible {
                // The selected row keeps the stable
                // `selected_best_expected_earning_potential` slug (the Malibu
                // app validates the pick against it). Human summaries and
                // displaced-row reasons describe policy overrides truthfully.
                if eightGBPreferenceActive {
                    if preferred8GBModel(next) {
                        next.explanation.lostReason = "selected_best_expected_earning_potential"
                        next.explanation.summary = "Selected by the 8 GB model-tier preference after paid eligibility checks."
                    } else {
                        next.explanation.lostReason = "deprioritized_8gb_model_tier_preference"
                        next.explanation.summary = "Eligible, but the 8 GB policy prefers Bonsai-2 2B on this Mac."
                    }
                    next.why = next.explanation.summary
                } else if offset == 0 {
                    next.explanation.lostReason = "selected_best_expected_earning_potential"
                    next.explanation.summary = "Selected for the best estimated earning potential on this Mac."
                } else {
                    next.explanation.lostReason = "lower_expected_earning_potential"
                    next.explanation.summary = "Eligible, but another model has stronger estimated earning potential on this Mac."
                }
            }
            return next
        }

        let eligible = scored.filter(\.eligible)
        let recommended = eligible.first
        let donorFallback = recommended == nil ? scored.first { score in
            Self.donorModeCompatible(
                modelKey: score.catalogKey,
                candidate: request.candidateCatalog.rows[score.catalogKey],
                request: request
            )
        } : nil
        if eligible.isEmpty {
            warnings.insert(.noEligibleModel)
            if scored.contains(where: \.buyerTTFTCeilingExceeded) {
                warnings.insert(.buyerTTFTCeilingExceeded)
            }
        }

        let defaultModel = scored.first?.model
        let selectedBenchmark = recommended.flatMap { request.benchmarks[$0.catalogKey] } ?? eligible.compactMap { request.benchmarks[$0.catalogKey] }.first
        // v1.7.6 Track A1/A2a: only surface default-tier and swap warnings when
        // they apply to the ACTUALLY-recommended candidate (or donor fallback
        // when no paid recommendation lands). Prior placement inside the score
        // loop would warn based on any lower-ranked eligible candidate — false
        // positive per codex CODE-LOW-1.
        let attachTargets: [(catalogKey: String, model: String)] = [
            recommended.map { ($0.catalogKey, $0.model) },
            recommended == nil ? donorFallback.map { ($0.catalogKey, $0.model) } : nil,
        ].compactMap { $0 }
        for target in attachTargets {
            let rateMatch = request.rateCard.rowForRecommendation(modelKey: target.catalogKey)
            if rateMatch?.key == "default", target.catalogKey != "default" {
                warnings.insert(.rateCardDefaultTierUsed)
            }
            if let benchmark = request.benchmarks[target.catalogKey],
               let candidate = request.candidateCatalog.rows[target.catalogKey] {
                warnings.formUnion(Self.advisoryBenchmarkWarnings(benchmark, candidate: candidate))
            }
        }
        // #742: paid path hard-vetoes swap. Surface the warning when swap is why
        // no paid row landed (donor fallthrough / no-eligible), including the case
        // where no donor candidate exists. Do not warn on a clean paid pick just
        // because a lower-ranked ineligible row swapped.
        if recommended == nil,
           request.benchmarks.values.contains(where: \.swapDetected) {
            warnings.insert(.swapObservedUnderLoad)
        }

        var resultCandidates = eligible.isEmpty ? Array(scored.prefix(5)) : Array(eligible.prefix(5))
        if let donorFallback,
           !resultCandidates.contains(where: { $0.catalogKey == donorFallback.catalogKey }) {
            resultCandidates.append(donorFallback)
        }
        let benchmarkedCount = scored.reduce(0) { count, score in
            request.benchmarks[score.catalogKey] == nil ? count : count + 1
        }

        return AutotuneRecommendResult(
            generatedAt: request.generatedAt,
            hardware: request.hardware,
            rateCardVersion: request.rateCard.version,
            demandRankVersion: request.demandRank.version,
            candidateCatalogVersion: request.candidateCatalog.version,
            candidateCatalogSHA256: request.candidateCatalogSHA256,
            benchmarkID: selectedBenchmark?.benchmarkID,
            benchmarkGeneratedAt: selectedBenchmark?.generatedAt,
            recommendedModel: recommended?.model,
            promptRatePerMillionTokens: recommended?.promptRateUSDPerMillionTokens,
            completionRatePerMillionTokens: recommended?.completionRateUSDPerMillionTokens,
            selectedCandidate: recommended,
            candidates: resultCandidates,
            allCandidates: scored,
            benchmarkedCount: benchmarkedCount,
            defaultModel: defaultModel,
            donorFallbackModel: donorFallback?.model,
            donorFallbackCandidate: donorFallback,
            warnings: warnings.map(\.rawValue).sorted().compactMap(AutotuneRecommendWarning.init(rawValue:))
        )
    }

    func isEligible(
        modelKey: String,
        candidate: CandidateCatalog.Row,
        demand: DemandRank.Row,
        rateCardRow: RateCardProjection.Row?,
        benchmark: CandidateBenchmark?,
        request: AutotuneRecommendRequest
    ) -> Bool {
        if !Self.paidTrustBlockingWarnings.isDisjoint(with: request.warnings) { return false }
        if !demand.recommendable { return false }
        if candidate.runtimeStatus != "recommendable" { return false }
        guard rateCardRow != nil else { return false }
        guard candidate.modelRevision != nil, candidate.modelSHA256 != nil else { return false }
        guard candidate.minRAMGB <= request.hardware.memoryGB - Self.safetyMarginGB else { return false }
        guard request.hardware.bandwidthTier.satisfies(minimum: candidate.minBandwidthTier) else { return false }
        guard let benchmark else { return false }
        // SPEC-023 v0.7 (#742): swap is a paid-path hard veto — a locally
        // measured fact that needs no catalog threshold. Signed TPS/TTFT gates
        // remain advisory QoS warnings. The buyer TTFT ceiling is separate
        // operator policy and vetoes paid recommendations only. Thermal
        // throttling stays a hard block. Donor-mode keeps swap advisory (see
        // donorModeCompatible).
        return !benchmark.thermalThrottleDetected
            && !benchmark.swapDetected
            && !Self.buyerTTFTCeilingExceeded(benchmark, request: request)
            && Self.cachedBenchmarkAdmitted(benchmark, request: request, modelKey: modelKey)
    }

    /// The §5 paid gates that need no benchmark, the same checks `isEligible`
    /// applies before it reads the benchmark. Keep the two in step. The
    /// SPEC-023-R029 upgrade plans its prefetch set with this predicate.
    static func passesPreBenchmarkGates(
        candidate: CandidateCatalog.Row,
        demand: DemandRank.Row,
        rateCardRow: RateCardProjection.Row?,
        hardware: AutotuneRecommendHardware
    ) -> Bool {
        demand.recommendable
            && candidate.runtimeStatus == "recommendable"
            && rateCardRow != nil
            && candidate.modelRevision != nil
            && candidate.modelSHA256 != nil
            && candidate.minRAMGB <= hardware.memoryGB - safetyMarginGB
            && hardware.bandwidthTier.satisfies(minimum: candidate.minBandwidthTier)
    }

    static func buyerTTFTCeilingExceeded(
        _ benchmark: CandidateBenchmark?,
        request: AutotuneRecommendRequest
    ) -> Bool {
        guard request.buyerTTFTCeilingMS > 0, let benchmark else { return false }
        return benchmark.ttftMS > request.buyerTTFTCeilingMS
    }

    static func donorModeAdmitted(
        modelKey: String,
        candidate: CandidateCatalog.Row?,
        request: AutotuneRecommendRequest
    ) -> Bool {
        request.donorMode && donorModeCompatible(modelKey: modelKey, candidate: candidate, request: request)
    }

    private static func donorModeCompatible(
        modelKey: String,
        candidate: CandidateCatalog.Row?,
        request: AutotuneRecommendRequest
    ) -> Bool {
        guard let candidate,
              ["candidate", "listed", "recommendable"].contains(candidate.runtimeStatus),
              candidate.modelRevision != nil,
              candidate.modelSHA256 != nil,
              candidate.minRAMGB <= request.hardware.memoryGB - safetyMarginGB,
              request.hardware.bandwidthTier.satisfies(minimum: candidate.minBandwidthTier),
              let benchmark = request.benchmarks[modelKey],
              !benchmark.thermalThrottleDetected
        else {
            return false
        }
        return cachedBenchmarkAdmitted(benchmark, request: request, modelKey: modelKey)
    }

    static func advisoryBenchmarkWarnings(
        _ benchmark: CandidateBenchmark,
        candidate: CandidateCatalog.Row
    ) -> Set<AutotuneRecommendWarning> {
        var warnings = Set<AutotuneRecommendWarning>()
        if !benchmark.sustainedTPS.isFinite || benchmark.sustainedTPS < candidate.benchGate.minSustainedTPS {
            warnings.insert(.tpsBelowGate)
        }
        if benchmark.ttftMS > candidate.benchGate.max4KTTFTMS {
            warnings.insert(.ttftAboveGate)
        }
        return warnings
    }

    private static func advisoryBenchmarkWarningReasons(
        _ benchmark: CandidateBenchmark,
        candidate: CandidateCatalog.Row
    ) -> [String] {
        var reasons: [String] = []
        if !benchmark.sustainedTPS.isFinite {
            reasons.append("TPS evidence is non-finite")
        } else if benchmark.sustainedTPS < candidate.benchGate.minSustainedTPS {
            reasons.append(
                String(
                    format: "TPS %.3f is below advisory catalog target %.3f",
                    benchmark.sustainedTPS,
                    candidate.benchGate.minSustainedTPS
                )
            )
        }
        if benchmark.ttftMS > candidate.benchGate.max4KTTFTMS {
            reasons.append(
                "TTFT \(benchmark.ttftMS)ms exceeds advisory catalog target \(candidate.benchGate.max4KTTFTMS)ms"
            )
        }
        return reasons
    }

    static func cachedBenchmarkAdmitted(_ benchmark: CandidateBenchmark, request: AutotuneRecommendRequest, modelKey: String) -> Bool {
        let catalogEvidenceMatches: Bool
        if benchmark.candidateRowIdentity.isEmpty {
            catalogEvidenceMatches = benchmark.candidateCatalogSHA256 == request.candidateCatalogSHA256
        } else {
            catalogEvidenceMatches = benchmark.candidateRowIdentity == request.candidateCatalog.rowIdentity(for: modelKey)
        }
        // SPEC-023 treats the CLI binary version as part of benchmark evidence
        // compatibility; do not reuse probes across a changed runtime binary.
        guard catalogEvidenceMatches,
              benchmark.binaryVersion == request.hardware.binaryVersion,
              benchmark.modelID == request.candidateCatalog.rows[modelKey]?.modelID,
              benchmark.artifactSHA256 == request.candidateCatalog.rows[modelKey]?.modelSHA256,
              benchmark.hardwareIdentityHash == request.hardware.hardwareIdentityHash,
              benchmark.modelArtifactPath.hasPrefix("/")
        else {
            return false
        }
        return request.generatedAt.timeIntervalSince(benchmark.generatedAt) <= maxBenchmarkAge
    }

    private func confidence(
        warnings: Set<AutotuneRecommendWarning>,
        benchmark: CandidateBenchmark?,
        benchGateDrift: [String]
    ) -> String {
        if !Self.paidTrustBlockingWarnings.isDisjoint(with: warnings)
            || (warnings.contains(.rateCardFallbackUsed) && warnings.contains(.demandRankFallbackUsed))
            || warnings.contains(.hardwareTierUnknown)
            || warnings.contains(.demandRankStale)
            || warnings.contains(.candidateCatalogStale)
            || warnings.contains(.rateCardDefaultTierUsed)
            || !benchGateDrift.isEmpty {
            return "low"
        }
        if warnings.contains(.rateCardFallbackUsed) || warnings.contains(.demandRankFallbackUsed) || warnings.contains(.candidateCatalogFallbackUsed) || benchmark == nil {
            return "medium"
        }
        return "high"
    }

    private static func localHealthWarnings(
        benchmark: CandidateBenchmark?,
        buyerTTFTCeilingExceeded: Bool
    ) -> [String] {
        var warnings: [String] = []
        if benchmark?.thermalThrottleDetected == true {
            warnings.append("thermal_throttle_detected")
        }
        if benchmark?.swapDetected == true {
            warnings.append("swap_observed_under_load")
        }
        if buyerTTFTCeilingExceeded {
            warnings.append("buyer_ttft_ceiling_exceeded")
        }
        return warnings
    }

    private static func throughputSource(_ benchmark: CandidateBenchmark?) -> String {
        guard let benchmark else { return "unavailable" }
        if benchmark.benchmarkID?.hasPrefix("installed-only-") == true {
            return "catalog_estimate"
        }
        return "measured"
    }

    static let artifactFeedWarnings: Set<AutotuneRecommendWarning> = [
        .catalogArtifactFeedFallbackUsed, .catalogArtifactFeedIntegrityFailure,
        .catalogArtifactFeedUpdateRequired, .catalogArtifactFeedStale,
    ]

    static func warningState(
        eligible: Bool,
        confidence: String,
        localHealthWarnings: [String],
        candidateWarnings: Set<AutotuneRecommendWarning>
    ) -> String {
        if !eligible { return "blocked" }
        if !localHealthWarnings.isEmpty || confidence != "high" || !candidateWarnings.isEmpty {
            return "advisory"
        }
        return "ready"
    }

    private static func explanationSummary(
        modelKey: String,
        eligible: Bool,
        lostReason: String
    ) -> String {
        if eligible {
            return "\(modelKey) is eligible and will be ranked by earning potential.".prefixString(160)
        }
        switch lostReason {
        case "paid_trust_blocked":
            return "Paid recommendation is unavailable until signed inputs are trusted.".prefixString(160)
        case "demand_not_recommendable":
            return "\(modelKey) is not currently marked recommendable by demand signal.".prefixString(160)
        case "demand_signal_unavailable":
            return "\(modelKey) has no trusted demand signal for earning estimates.".prefixString(160)
        case "runtime_not_recommendable":
            return "\(modelKey) is not in recommendable runtime status.".prefixString(160)
        case "rate_card_unavailable":
            return "\(modelKey) has no trusted rate-card row for earning estimates.".prefixString(160)
        case "missing_model_artifact_identity":
            return "\(modelKey) is missing release-pinned model artifact identity.".prefixString(160)
        case "insufficient_memory_headroom":
            return "\(modelKey) does not fit with the local memory safety margin.".prefixString(160)
        case "bandwidth_tier_below_minimum":
            return "\(modelKey) needs a higher memory-bandwidth tier than this Mac advertises.".prefixString(160)
        case "benchmark_unavailable":
            return "\(modelKey) has no current local throughput benchmark.".prefixString(160)
        case "thermal_throttle_detected":
            return "\(modelKey) was blocked by thermal throttling during the probe.".prefixString(160)
        case "swap_observed_under_load":
            return "\(modelKey) was blocked because swap was observed under probe load.".prefixString(160)
        case "buyer_ttft_ceiling_exceeded":
            return "\(modelKey) was blocked by the buyer latency ceiling.".prefixString(160)
        case "benchmark_evidence_stale_or_mismatched":
            return "\(modelKey) needs fresh local benchmark evidence.".prefixString(160)
        default:
            return "\(modelKey) did not clear one or more recommendation gates.".prefixString(160)
        }
    }

    private static func lostReason(
        modelKey: String,
        candidate: CandidateCatalog.Row,
        demand: DemandRank.Row,
        rateCardRow: RateCardProjection.Row?,
        benchmark: CandidateBenchmark?,
        request: AutotuneRecommendRequest,
        buyerTTFTCeilingExceeded: Bool,
        eligible: Bool,
        demandAvailable: Bool
    ) -> String {
        if eligible { return "selected_or_lower_expected_earning_potential" }
        if !paidTrustBlockingWarnings.isDisjoint(with: request.warnings) { return "paid_trust_blocked" }
        if !demandAvailable { return "demand_signal_unavailable" }
        if !demand.recommendable { return "demand_not_recommendable" }
        if candidate.runtimeStatus != "recommendable" { return "runtime_not_recommendable" }
        if rateCardRow == nil { return "rate_card_unavailable" }
        if candidate.modelRevision == nil || candidate.modelSHA256 == nil { return "missing_model_artifact_identity" }
        if candidate.minRAMGB > request.hardware.memoryGB - safetyMarginGB { return "insufficient_memory_headroom" }
        if !request.hardware.bandwidthTier.satisfies(minimum: candidate.minBandwidthTier) { return "bandwidth_tier_below_minimum" }
        guard let benchmark else { return "benchmark_unavailable" }
        if benchmark.thermalThrottleDetected { return "thermal_throttle_detected" }
        if benchmark.swapDetected { return "swap_observed_under_load" }
        if buyerTTFTCeilingExceeded { return "buyer_ttft_ceiling_exceeded" }
        if !cachedBenchmarkAdmitted(benchmark, request: request, modelKey: modelKey) {
            return "benchmark_evidence_stale_or_mismatched"
        }
        return "unknown_recommendation_gate"
    }

    private func why(
        modelKey: String,
        candidate: CandidateCatalog.Row,
        benchmark: CandidateBenchmark?,
        eligible: Bool,
        buyerTTFTCeilingMS: Int
    ) -> String {
        if eligible {
            if let benchmark {
                let advisoryReasons = Self.advisoryBenchmarkWarningReasons(benchmark, candidate: candidate)
                if !advisoryReasons.isEmpty {
                    return ("\(modelKey) eligible with advisory QoS warning: " + advisoryReasons.joined(separator: "; ")).prefixString(140)
                }
            }
            return "\(modelKey) has the best expected provider earnings after measured throughput, buyer demand, and supply deficit.".prefixString(140)
        }
        if benchmark?.thermalThrottleDetected == true {
            return "\(modelKey) did not clear the thermal throttle recommendation gate.".prefixString(140)
        }
        if benchmark?.swapDetected == true {
            return "\(modelKey) did not clear the swap recommendation gate (swap detected under probe load).".prefixString(140)
        }
        if buyerTTFTCeilingMS > 0, let benchmark, benchmark.ttftMS > buyerTTFTCeilingMS {
            return "\(modelKey) did not clear the buyer TTFT ceiling (\(benchmark.ttftMS)ms > \(buyerTTFTCeilingMS)ms).".prefixString(140)
        }
        return "\(modelKey) did not clear one or more recommendation gates.".prefixString(140)
    }
}

extension AutotuneRecommendResult {
    func jsonString(serveConfig: RecommendationCore? = nil, donorMode: Bool = false) -> String {
        let warningsJSON = warnings.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        let candidatesJSON = candidates.map(Self.candidateJSON).joined(separator: ",")
        let serveConfigJSON = serveConfig.map { Self.serveConfigJSON($0, donorMode: donorMode) } ?? "null"
        let contextCalibrationField = contextCalibration.map {
            ",\"context_calibration\":\($0.jsonString)"
        } ?? ""
        // SPEC-023-R009 §6: concurrency_calibration immediately follows
        // context_calibration (or serve_config when context calibration was not
        // requested), present only when --calibrate-concurrency succeeded.
        let concurrencyCalibrationField = concurrencyCalibration.map {
            ",\"concurrency_calibration\":\($0.jsonString)"
        } ?? ""
        let selectedExplanationJSON = selectedCandidate.map { Self.explanationJSON($0.explanation) } ?? "null"
        let alternativeExplanations = candidates
            .filter { candidate in
                guard let recommendedModel else { return true }
                return candidate.model != recommendedModel
            }
            .map(Self.alternativeExplanationJSON)
            .joined(separator: ",")
        let donorFallbackExplanationJSON = donorFallbackCandidate.map { Self.explanationJSON($0.explanation) } ?? "null"
        return """
        {"schema_version":"autotune_recommend.v1","generated_at":\(ISO8601DateFormatter.autotuneInternet.string(from: generatedAt).jsonEscaped),"hardware":{"machine":\(hardware.machine?.jsonEscaped ?? "null"),"chip":\(hardware.chip.jsonEscaped),"memory_gb":\(hardware.memoryGB),"bandwidth_tier":\(hardware.bandwidthTier.rawValue.jsonEscaped),"detected":\(hardware.detected),"os_version":\(hardware.osVersion.jsonEscaped),"binary_version":\(hardware.binaryVersion.jsonEscaped)},"inputs":{"rate_card_version":\(rateCardVersion.jsonEscaped),"demand_rank_version":\(demandRankVersion.jsonEscaped),"candidate_catalog_version":\(candidateCatalogVersion.jsonEscaped)},"recommended_model":\(recommendedModel?.jsonEscaped ?? "null"),"prompt_rate_usd_per_million_tokens":\(promptRatePerMillionTokens?.jsonNumber ?? "null"),"completion_rate_usd_per_million_tokens":\(completionRatePerMillionTokens?.jsonNumber ?? "null"),"serve_config":\(serveConfigJSON)\(contextCalibrationField)\(concurrencyCalibrationField),"candidates":[\(candidatesJSON)],"warnings":[\(warningsJSON)],"selected_explanation":\(selectedExplanationJSON),"alternative_explanations":[\(alternativeExplanations)],"donor_fallback_explanation":\(donorFallbackExplanationJSON)}
        """
    }

    func simulatorJSON() -> String {
        let base = jsonString()
        let allCandidatesJSON = allCandidates.map(Self.candidateJSON).joined(separator: ",")
        return String(base.dropLast()) + ",\"all_candidates\":[\(allCandidatesJSON)]}"
    }

    private static func candidateJSON(_ candidate: AutotuneCandidateScore) -> String {
        let driftJSON = candidate.benchGateDrift.map(\.jsonEscaped).joined(separator: ",")
        return """
        {"rank":\(candidate.rank),"model":\(candidate.model.jsonEscaped),"eligible":\(candidate.eligible),"prompt_rate_usd_per_million_tokens":\(candidate.promptRateUSDPerMillionTokens.jsonNumber),"completion_rate_usd_per_million_tokens":\(candidate.completionRateUSDPerMillionTokens.jsonNumber),"tokens_per_second":\(candidate.tokensPerSecond.jsonNumber),"memory_headroom_gb":\(candidate.memoryHeadroomGB.jsonNumber),"confidence":\(candidate.confidence.jsonEscaped),"why":\(candidate.why.jsonEscaped),"raw_score":\(candidate.rawScore.jsonNumber),"explanation":\(explanationJSON(candidate.explanation)),"bench_gate_provenance":\(benchGateProvenanceJSON(candidate.benchGateProvenance)),"bench_gate_drift":[\(driftJSON)],"buyer_ttft_ceiling_exceeded":\(candidate.buyerTTFTCeilingExceeded)}
        """
    }

    private static func alternativeExplanationJSON(_ candidate: AutotuneCandidateScore) -> String {
        """
        {"rank":\(candidate.rank),"model":\(candidate.model.jsonEscaped),"eligible":\(candidate.eligible),"lost_reason":\(candidate.explanation.lostReason.jsonEscaped),"summary":\(candidate.explanation.summary.jsonEscaped),"expected_earning_potential_score":\(candidate.explanation.expectedEarningPotentialScore.jsonNumber)}
        """
    }

    private static func explanationJSON(_ explanation: AutotuneCandidateExplanation) -> String {
        let rankJSON = explanation.demandRank.map(String.init) ?? "null"
        let readyJSON = explanation.readyProviderCount.map(String.init) ?? "null"
        let localWarningsJSON = explanation.localHealthWarnings.map(\.jsonEscaped).joined(separator: ",")
        return """
        {"summary":\(explanation.summary.jsonEscaped),"warning_state":\(explanation.warningState.jsonEscaped),"measured_tps":\(explanation.measuredTPS.jsonNumber),"throughput_source":\(explanation.throughputSource.jsonEscaped),"memory_fit":{"required_gb":\(explanation.memoryRequiredGB),"total_gb":\(explanation.memoryTotalGB),"safety_margin_gb":\(explanation.memorySafetyMarginGB),"headroom_gb":\(explanation.memoryHeadroomGB.jsonNumber)},"demand_signal":{"rank":\(rankJSON),"weight":\(explanation.demandWeight.jsonNumber),"recommendable":\(explanation.demandRecommendable),"min_provider_target":\(explanation.minProviderTarget),"ready_provider_count":\(readyJSON),"supply_deficit_multiplier":\(explanation.supplyDeficitMultiplier.jsonNumber)},"rate_signal":{"prompt_rate_usd_per_million_tokens":\(explanation.promptRateUSDPerMillionTokens.jsonNumber),"completion_rate_usd_per_million_tokens":\(explanation.completionRateUSDPerMillionTokens.jsonNumber),"provider_share_bps":\(explanation.providerShareBPS),"provider_completion_payout_usd_per_million_tokens":\(explanation.providerCompletionPayoutUSDPerMillionTokens.jsonNumber)},"earning_potential":{"score":\(explanation.expectedEarningPotentialScore.jsonNumber),"kind":"relative_ranking_score","note":"Estimated earning potential only; actual rewards depend on buyer demand, uptime, accepted work, and settlement."},"local_health":{"warnings":[\(localWarningsJSON)]},"confidence":\(explanation.confidence.jsonEscaped),"lost_reason":\(explanation.lostReason.jsonEscaped)}
        """
    }

    private static func benchGateProvenanceJSON(_ provenance: CandidateCatalog.BenchGate.Provenance) -> String {
        var fields = ["\"source\":\(provenance.source.jsonEscaped)"]
        if let hardware = provenance.hardware {
            fields.append("\"hardware\":\(hardware.jsonEscaped)")
        }
        if let measuredAt = provenance.measuredAt {
            fields.append("\"measured_at\":\(measuredAt.jsonEscaped)")
        }
        if let notes = provenance.notes {
            fields.append("\"notes\":\(notes.jsonEscaped)")
        }
        return "{\(fields.joined(separator: ","))}"
    }

    private static func humanBenchGateProvenance(_ provenance: CandidateCatalog.BenchGate.Provenance) -> String {
        var fields = ["source=\(humanSingleLine(provenance.source))"]
        if let hardware = provenance.hardware {
            fields.append("hardware=\(humanSingleLine(hardware))")
        }
        if let measuredAt = provenance.measuredAt {
            fields.append("measured_at=\(humanSingleLine(measuredAt))")
        }
        if let notes = provenance.notes {
            fields.append("notes=\(humanSingleLine(notes))")
        }
        return fields.joined(separator: ", ")
    }

    private static func humanSingleLine(_ value: String) -> String {
        let scalars = value.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : String(scalar)
        }.joined()
        let collapsed = scalars
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")
        return String(collapsed.prefix(200))
    }

    private static func humanBenchGateDrift(_ drift: [String]) -> String {
        drift.isEmpty ? "none" : drift.joined(separator: ", ")
    }

    private static func serveConfigJSON(_ core: RecommendationCore, donorMode: Bool) -> String {
        let kvBits = core.knobs.kvBits.map(String.init) ?? "null"
        return """
        {"model":\(core.model.jsonEscaped),"model_artifact_path":\((core.modelArtifactPath ?? "").jsonEscaped),"model_artifact_sha256":\((core.modelArtifactSHA256 ?? "").jsonEscaped),"model_catalog_key":\((core.modelCatalogKey ?? "").jsonEscaped),"model_catalog_model_id":\((core.modelCatalogModelID ?? "").jsonEscaped),"model_catalog_revision":\((core.modelCatalogRevision ?? "").jsonEscaped),"model_catalog_sha256":\((core.modelCatalogSHA256 ?? "").jsonEscaped),"model_catalog_version":\((core.modelCatalogVersion ?? "").jsonEscaped),"model_catalog_hash":\((core.modelCatalogHash ?? "").jsonEscaped),"kv_bits":\(kvBits),"max_context_override":\(core.knobs.maxContext),"max_concurrency_override":\(core.knobs.maxBatch),"donor_mode":\(donorMode)}
        """
    }

    func storedStateJSON(hardwareEvidence: AutotuneHardwareEvidenceSnapshot? = nil) -> String {
        let diagnosticsJSON = probeDiagnostics.keys.sorted().map { key in
            "\(key.jsonEscaped):\(probeDiagnostics[key]!.jsonEscaped)"
        }.joined(separator: ",")
        let evidenceJSON: String
        let contextCalibrationField = contextCalibration.map {
            ",\"context_calibration\":\($0.jsonString)"
        } ?? ""
        let concurrencyCalibrationField = concurrencyCalibration.map {
            ",\"concurrency_calibration\":\($0.jsonString)"
        } ?? ""
        if let hardwareEvidence {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(hardwareEvidence),
               let encoded = String(data: data, encoding: .utf8) {
                evidenceJSON = encoded
            } else {
                evidenceJSON = "null"
            }
        } else {
            evidenceJSON = "null"
        }
        return """
        {"generated_at":\(ISO8601DateFormatter.autotuneInternet.string(from: generatedAt).jsonEscaped),"rate_card_version":\(rateCardVersion.jsonEscaped),"demand_rank_version":\(demandRankVersion.jsonEscaped),"candidate_catalog_version":\(candidateCatalogVersion.jsonEscaped),"candidate_catalog_sha256":\(candidateCatalogSHA256.jsonEscaped),"benchmark_id":\(benchmarkID?.jsonEscaped ?? "null"),"benchmark_generated_at":\(benchmarkGeneratedAt.map { ISO8601DateFormatter.autotuneInternet.string(from: $0).jsonEscaped } ?? "null"),"binary_version":\(hardware.binaryVersion.jsonEscaped),"hardware_identity_hash":\(hardware.hardwareIdentityHash.jsonEscaped),"recommended_model":\(recommendedModel?.jsonEscaped ?? "null"),"probe_diagnostics":{\(diagnosticsJSON)}\(contextCalibrationField)\(concurrencyCalibrationField),"hardware_evidence":\(evidenceJSON)}
        """
    }

    func humanTranscript(configurationApplied: Bool = false) -> String {
        let machineOrChip = hardware.machine ?? hardware.chip
        if let recommendedModel,
           let candidate = selectedCandidate ?? candidates.first(where: { $0.model == recommendedModel }) {
            let nextStep = configurationApplied
                ? "Configuration applied. Start the provider with:\n              macprovider-cli serve"
                : "To apply this recommendation, rerun with --apply. Then start the provider with:\n              macprovider-cli serve"
            return """
            Detected \(machineOrChip), \(hardware.memoryGB) GB unified memory, Tier \(hardware.bandwidthTier.rawValue).
            Benchmarked \(benchmarkedCount) local benchmark results against rate card \(rateCardVersion) and demand rank \(demandRankVersion).

            Recommended: \(recommendedModel)
            Rate: \(formatPerTokenRate(candidate.promptRateUSDPerMillionTokens)) per million prompt tokens
                  \(formatPerTokenRate(candidate.completionRateUSDPerMillionTokens)) per million completion tokens
            Confidence: \(candidate.confidence)
            Bench gate provenance: \(Self.humanBenchGateProvenance(candidate.benchGateProvenance))
            Bench gate drift: \(Self.humanBenchGateDrift(candidate.benchGateDrift))
            Real earnings scale with buyer demand and your uptime.

            \(nextStep)
            """
        }
        let best = donorFallbackModel ?? "none"
        let swapReason: String
        if warnings.contains(.swapObservedUnderLoad) {
            swapReason = "\nAt least one candidate was disqualified because swap was detected under probe load.\n"
        } else {
            swapReason = ""
        }
        return """
        Detected \(machineOrChip), \(hardware.memoryGB) GB unified memory, Tier \(hardware.bandwidthTier.rawValue).
        No catalog model currently fits this Mac for network serving.
        \(swapReason)
        Best compatible option: \(best)
        Recommendation: donor mode only

        You can keep this Mac configured for donor-mode testing, but it is not expected to earn meaningful revenue on the current rate card.
        Enable donor mode? [y/N]
        """
    }

    private func formatPerTokenRate(_ value: Double) -> String {
        String(format: "$%.3f", value)
    }

    private func formatUSD(_ value: Double) -> String {
        String(format: "$%.4f", value)
    }
}

struct LastRecommendationState: Decodable, Equatable {
    var generatedAt: Date
    var rateCardVersion: String
    var demandRankVersion: String
    var candidateCatalogVersion: String
    var candidateCatalogSHA256: String
    var benchmarkID: String?
    var benchmarkGeneratedAt: Date?
    var binaryVersion: String
    var hardwareIdentityHash: String
    var recommendedModel: String?
    var probeDiagnostics: [String: String]
    var contextCalibration: AutotuneContextCalibrationResult?
    var concurrencyCalibration: AutotuneConcurrencyCalibrationResult?
    var hardwareEvidence: AutotuneHardwareEvidenceSnapshot?

    enum CodingKeys: String, CodingKey {
        case generatedAt = "generated_at"
        case rateCardVersion = "rate_card_version"
        case demandRankVersion = "demand_rank_version"
        case candidateCatalogVersion = "candidate_catalog_version"
        case candidateCatalogSHA256 = "candidate_catalog_sha256"
        case benchmarkID = "benchmark_id"
        case benchmarkGeneratedAt = "benchmark_generated_at"
        case binaryVersion = "binary_version"
        case hardwareIdentityHash = "hardware_identity_hash"
        case recommendedModel = "recommended_model"
        case probeDiagnostics = "probe_diagnostics"
        case contextCalibration = "context_calibration"
        case concurrencyCalibration = "concurrency_calibration"
        case hardwareEvidence = "hardware_evidence"
    }

    init(
        generatedAt: Date,
        rateCardVersion: String,
        demandRankVersion: String,
        candidateCatalogVersion: String,
        candidateCatalogSHA256: String,
        benchmarkID: String?,
        benchmarkGeneratedAt: Date?,
        binaryVersion: String,
        hardwareIdentityHash: String,
        recommendedModel: String?,
        probeDiagnostics: [String: String] = [:],
        contextCalibration: AutotuneContextCalibrationResult? = nil,
        concurrencyCalibration: AutotuneConcurrencyCalibrationResult? = nil,
        hardwareEvidence: AutotuneHardwareEvidenceSnapshot? = nil
    ) {
        self.generatedAt = generatedAt
        self.rateCardVersion = rateCardVersion
        self.demandRankVersion = demandRankVersion
        self.candidateCatalogVersion = candidateCatalogVersion
        self.candidateCatalogSHA256 = candidateCatalogSHA256
        self.benchmarkID = benchmarkID
        self.benchmarkGeneratedAt = benchmarkGeneratedAt
        self.binaryVersion = binaryVersion
        self.hardwareIdentityHash = hardwareIdentityHash
        self.recommendedModel = recommendedModel
        self.probeDiagnostics = probeDiagnostics
        self.contextCalibration = contextCalibration
        self.concurrencyCalibration = concurrencyCalibration
        self.hardwareEvidence = hardwareEvidence
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let generated = try c.decode(String.self, forKey: .generatedAt)
        generatedAt = ISO8601DateFormatter.autotuneInternet.date(from: generated) ?? .distantPast
        rateCardVersion = try c.decode(String.self, forKey: .rateCardVersion)
        demandRankVersion = try c.decode(String.self, forKey: .demandRankVersion)
        candidateCatalogVersion = try c.decode(String.self, forKey: .candidateCatalogVersion)
        candidateCatalogSHA256 = try c.decode(String.self, forKey: .candidateCatalogSHA256)
        benchmarkID = try c.decodeIfPresent(String.self, forKey: .benchmarkID)
        if let raw = try c.decodeIfPresent(String.self, forKey: .benchmarkGeneratedAt) {
            benchmarkGeneratedAt = ISO8601DateFormatter.autotuneInternet.date(from: raw)
        } else {
            benchmarkGeneratedAt = nil
        }
        binaryVersion = try c.decode(String.self, forKey: .binaryVersion)
        hardwareIdentityHash = try c.decode(String.self, forKey: .hardwareIdentityHash)
        recommendedModel = try c.decodeIfPresent(String.self, forKey: .recommendedModel)
        probeDiagnostics = try c.decodeIfPresent([String: String].self, forKey: .probeDiagnostics) ?? [:]
        contextCalibration = try c.decodeIfPresent(
            AutotuneContextCalibrationResult.self,
            forKey: .contextCalibration
        )
        concurrencyCalibration = try c.decodeIfPresent(
            AutotuneConcurrencyCalibrationResult.self,
            forKey: .concurrencyCalibration
        )
        hardwareEvidence = try c.decodeIfPresent(AutotuneHardwareEvidenceSnapshot.self, forKey: .hardwareEvidence)
    }
}

enum RecommendationStateStore {
    private enum StoreError: Error {
        case unsafePath
        case ioFailure
    }

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/macprovider/last-recommendation.json")
    }

    static func write(
        _ result: AutotuneRecommendResult,
        benchmarks: [String: CandidateBenchmark],
        to url: URL = defaultURL
    ) throws {
        try ensurePrivateParentDirectory(for: url, create: true)
        let evidence = AutotuneHardwareEvidenceSnapshot(result: result, benchmarks: benchmarks)
        guard let data = result.storedStateJSON(hardwareEvidence: evidence).data(using: .utf8) else {
            throw StoreError.ioFailure
        }
        try writePrivateFile(data, to: url)
    }

    static func read(from url: URL = defaultURL) throws -> LastRecommendationState {
        try ensurePrivateParentDirectory(for: url, create: false)
        let fd = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW) }
        guard fd >= 0 else { throw StoreError.unsafePath }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              (st.st_mode & 0o022) == 0
        else {
            try? handle.close()
            throw StoreError.unsafePath
        }
        // Migrate the legacy atomic-write mode (typically 0644) only after an
        // O_NOFOLLOW open and owner/regular-file check. Group/world-writable
        // state is rejected rather than trusted or repaired.
        guard fchmod(fd, 0o600) == 0 else {
            try? handle.close()
            throw StoreError.ioFailure
        }
        let data = try handle.readToEnd() ?? Data()
        try handle.close()
        return try JSONDecoder.autotune.decode(LastRecommendationState.self, from: data)
    }

    private static func ensurePrivateParentDirectory(for url: URL, create: Bool) throws {
        let parent = url.deletingLastPathComponent()
        var st = stat()
        if lstat(parent.path, &st) != 0 {
            guard create else { throw StoreError.unsafePath }
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            guard lstat(parent.path, &st) == 0 else { throw StoreError.ioFailure }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            throw StoreError.unsafePath
        }
        guard chmod(parent.path, 0o700) == 0 else { throw StoreError.ioFailure }
    }

    private static func writePrivateFile(_ data: Data, to url: URL) throws {
        var existing = stat()
        if lstat(url.path, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFREG, existing.st_uid == getuid() else {
                throw StoreError.unsafePath
            }
        } else if errno != ENOENT {
            throw StoreError.ioFailure
        }

        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = temporary.path.withCString { open($0, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { throw StoreError.ioFailure }
        var closed = false
        defer {
            if !closed { close(fd) }
            _ = unlink(temporary.path)
        }
        guard fchmod(fd, 0o600) == 0 else { throw StoreError.ioFailure }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let count = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw StoreError.ioFailure
                }
                written += count
            }
        }
        guard fsync(fd) == 0 else { throw StoreError.ioFailure }
        guard close(fd) == 0 else { throw StoreError.ioFailure }
        closed = true
        guard rename(temporary.path, url.path) == 0 else { throw StoreError.ioFailure }
    }

    static func isStale(stored: LastRecommendationState, current: LastRecommendationState, now: Date) -> Bool {
        // SPEC-023 binds recommendation freshness to the binary that produced
        // the benchmark evidence; a version change requires fresh admission.
        if stored.rateCardVersion != current.rateCardVersion { return true }
        if stored.demandRankVersion != current.demandRankVersion { return true }
        if stored.candidateCatalogVersion != current.candidateCatalogVersion { return true }
        if stored.candidateCatalogSHA256 != current.candidateCatalogSHA256 { return true }
        if stored.binaryVersion != current.binaryVersion { return true }
        if stored.hardwareIdentityHash != current.hardwareIdentityHash { return true }
        guard let benchmarkGeneratedAt = stored.benchmarkGeneratedAt else { return true }
        return now.timeIntervalSince(benchmarkGeneratedAt) > AutotuneRecommendEngine.maxBenchmarkAge
    }
}

struct RecommendationFreshnessChecker {
    var staticInputs: AutotuneStaticInputs = AutotuneStaticInputs()
    var fingerprint: MachineFingerprint = MachineFingerprinter().sample()
    var providerID: String?
    var hmacSecretURL: URL = AutotuneHMACSecretStore.defaultPath
    var stateURL: URL = RecommendationStateStore.defaultURL
    var now: Date = Date()

    enum Status: Equatable {
        case missing
        case fresh
        case stale(Date)
        case trustBlocked(Date?, Set<AutotuneRecommendWarning>)
    }

    func status() async -> Status {
        let stored = try? RecommendationStateStore.read(from: stateURL)
        let inputs = await staticInputs.loadRecommendationInputs(includeArtifactFeed: false)
        let demand = inputs.demand
        let catalog = inputs.candidate
        let rateCard = inputs.rateCard
        let trustWarnings = demand.warnings.union(catalog.warnings).union(rateCard.warnings)
        // Freshness gates network evidence resubmit, so include catalog fallback
        // even though offline recommend diagnostics remain allowed (#582).
        let blockingWarnings = trustWarnings.intersection(AutotuneRecommendEngine.networkSubmissionBlockingWarnings)
        if !blockingWarnings.isEmpty {
            return .trustBlocked(stored?.generatedAt, blockingWarnings)
        }
        guard let stored else { return .missing }
        let secret: Data
        do {
            secret = try AutotuneHMACSecretStore(path: hmacSecretURL).loadOrCreate()
        } catch {
            return .stale(stored.generatedAt)
        }

        let identity = HMACIdentity.derive(secret: secret, fingerprint: fingerprint, providerID: providerID)
        let current = LastRecommendationState(
            generatedAt: now,
            rateCardVersion: rateCard.value.version,
            demandRankVersion: demand.value.version,
            candidateCatalogVersion: catalog.value.version,
            candidateCatalogSHA256: AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalog.selectedBytes),
            benchmarkID: stored.benchmarkID,
            benchmarkGeneratedAt: stored.benchmarkGeneratedAt,
            binaryVersion: fingerprint.binaryVersion,
            hardwareIdentityHash: identity.cacheIdentityHash,
            recommendedModel: stored.recommendedModel
        )
        return RecommendationStateStore.isStale(stored: stored, current: current, now: now)
            ? .stale(stored.generatedAt)
            : .fresh
    }

    func staleRecommendationSince() async -> Date? {
        switch await status() {
        case let .stale(generatedAt):
            return generatedAt
        case let .trustBlocked(generatedAt, _):
            return generatedAt
        case .missing, .fresh:
            return nil
        }
    }
}

struct VerifiedModelArtifact {
    var modelArgument: String
    var sha256: String
    var sizeBytes: Int = 0
    var configJSONData: Data?
    var configSHA256: String?
}

/// macOS kernel memory-pressure verdict, read in-process from
/// `kern.memorystatus_vm_pressure_level`. This is the OS's own thrash signal
/// (the `vm_pressure_level` constants), unlike the machine-wide cumulative
/// `Pageouts` counter it replaces (#742 fix): on Apple Silicon `Pageouts`
/// counts healthy memory compression and is not process-scoped, so any
/// incidental system paging during a probe flipped the old swap flag and
/// false-rejected legitimate 8 GB providers.
enum MemoryPressureLevel: Equatable {
    case normal
    case warning
    case critical
    case unknown

    /// Reads the current pressure level via `sysctlbyname`. The kernel returns
    /// the `vm_pressure_level` bitmask: 1 = Normal, 2 = Warning, 4 = Critical.
    /// Any read failure or unrecognized value maps to `.unknown`.
    static func current() -> MemoryPressureLevel {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
            return .unknown
        }
        switch level {
        case 1: return .normal
        case 2: return .warning
        case 4: return .critical
        default: return .unknown
        }
    }
}

struct ProbeSafetySample: Equatable {
    var pressureLevel: MemoryPressureLevel
    var thermalState: ProcessInfo.ThermalState?
}

protocol ProbeSafetySampling: Sendable {
    func sample() -> ProbeSafetySample
}

struct ProbeSafetyAssessment: Equatable {
    var swapDetected: Bool
    var thermalThrottleDetected: Bool
    /// Advisory, non-blocking: sustained WARNING-level memory pressure was seen
    /// across the probe but not enough CRITICAL samples to veto the paid path.
    /// Surfaced only to local telemetry/diagnostics — never a wire/schema field.
    var swapObservedUnderLoad: Bool = false

    /// #742 fix: `swapDetected` now means "sustained memory-pressure thrash",
    /// not "any pageout". Computed over the interval series sampled across the
    /// probe:
    /// - TRUE only when at least 2 samples are `.critical` AND `.critical`
    ///   readings are >= 50% of the READABLE (non-`.unknown`) samples.
    /// - Advisory WARNING-majority (>= 2 `.warning`, >= 50% of readable, not a
    ///   critical majority) sets `swapDetected = false` but flags
    ///   `swapObservedUnderLoad` so operators can see it without being blocked.
    /// - Fail-closed to TRUE only when the pressure level could not be read for
    ///   the ENTIRE series (every sample `.unknown`, or an empty series),
    ///   matching the prior nil-fail-closed behavior. A single transient
    ///   unknown/warning must never veto the paid path.
    static func assess(samples: [ProbeSafetySample]) -> ProbeSafetyAssessment {
        let pressureLevels = samples.map(\.pressureLevel)
        let readable = pressureLevels.filter { $0 != .unknown }
        let criticalCount = pressureLevels.filter { $0 == .critical }.count
        let warningCount = pressureLevels.filter { $0 == .warning }.count
        let swapDetected: Bool
        if readable.isEmpty {
            // No usable pressure reading for the whole series: fail closed.
            swapDetected = true
        } else {
            // Sustained CRITICAL memory pressure: at least two CRITICAL
            // observations AND a majority of the READABLE samples critical.
            // Requiring >= 2 rejects a lone incidental spike; using the readable
            // count (not the raw sample count) as the denominator stops
            // transient .unknown readings from diluting a real majority and
            // removes the round-1 fail-open where a short probe with < 3 total
            // samples could never trip the veto.
            swapDetected = criticalCount >= 2 && criticalCount * 2 >= readable.count
        }
        let swapObservedUnderLoad = !swapDetected
            && warningCount >= 2
            && warningCount * 2 >= readable.count

        // #1269 fix: `thermalThrottleDetected` now means "sustained thermal
        // throttle", not "any single throttling sample". The install-time probe
        // runs while the Mac is hot from unpacking/verifying/signing, so a lone
        // transient throttle (the observed thermal fair/nominal oscillation) used
        // to trip the hard veto and sink every candidate — rolling back an
        // otherwise-capable Mac. This mirrors the #742 swap_detected sustained
        // rule exactly, computed over the same interval series:
        // - TRUE only when at least 2 readable samples throttle AND throttling
        //   samples are >= 50% of the READABLE (non-nil) thermal samples, so a
        //   genuinely throttled node still hard-blocks.
        // - Fail-closed to TRUE only when the thermal state could not be read for
        //   the ENTIRE series (every sample nil, or an empty series), matching the
        //   prior nil-fail-closed intent. A single transient unreadable/throttling
        //   sample must never veto the paid path.
        let readableThermal = samples.compactMap(\.thermalState)
        let throttleCount = readableThermal.filter { ThermalGate.shouldThrottle($0) }.count
        let thermalThrottleDetected: Bool
        if readableThermal.isEmpty {
            thermalThrottleDetected = true
        } else {
            thermalThrottleDetected = throttleCount >= 2 && throttleCount * 2 >= readableThermal.count
        }
        return ProbeSafetyAssessment(
            swapDetected: swapDetected,
            thermalThrottleDetected: thermalThrottleDetected,
            swapObservedUnderLoad: swapObservedUnderLoad
        )
    }
}

struct SystemProbeSafetySampler: ProbeSafetySampling {
    func sample() -> ProbeSafetySample {
        ProbeSafetySample(
            pressureLevel: MemoryPressureLevel.current(),
            thermalState: ProcessInfo.processInfo.thermalState
        )
    }
}

/// Thread-safe collector for the interval-sampled probe-safety series. Mirrors
/// the `ProcessOutputTail` locking style used elsewhere in the CLI.
final class ProbeSafetySampleBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [ProbeSafetySample] = []

    func append(_ sample: ProbeSafetySample) {
        lock.lock()
        samples.append(sample)
        lock.unlock()
    }

    func snapshot() -> [ProbeSafetySample] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }
}

/// SPEC-023-R029: the byte budget of one model-upgrade run. A snapshot's whole
/// advertised size is charged before its first byte is fetched; a refused
/// snapshot charges nothing. When one source fails and the next source is
/// tried for the same snapshot, the failed source's charge is returned first,
/// so a snapshot is charged once; the last failure keeps its charge. A run
/// fetches its snapshots one at a time.
final class RunDownloadBudget: @unchecked Sendable {
    let limitBytes: Int64
    private var spentBytes_: Int64 = 0
    private let lock = NSLock()

    init(limitBytes: Int64) {
        self.limitBytes = max(0, limitBytes)
    }

    var remainingBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return limitBytes - spentBytes_
    }

    static func total(_ sizes: [Int64]) -> Int64 {
        sizes.reduce(Int64(0)) { sum, size in
            let next = sum.addingReportingOverflow(max(size, 0))
            return next.overflow ? .max : next.partialValue
        }
    }

    var spentBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return spentBytes_
    }

    /// Returns every charge made after `mark` (a `spentBytes` reading).
    func refund(toSpent mark: Int64) {
        lock.lock()
        spentBytes_ = min(spentBytes_, max(0, mark))
        lock.unlock()
    }

    func reserve(bytes: Int64, modelID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let remaining = limitBytes - spentBytes_
        guard bytes <= remaining else {
            throw AutotuneRecommendError.downloadBudgetExceeded(
                modelID: modelID,
                requiredBytes: bytes,
                remainingBytes: remaining
            )
        }
        spentBytes_ += bytes
    }
}

struct HuggingFaceSnapshotDownloader {
    struct ModelInfo: Decodable {
        var siblings: [Sibling]
        /// The Hub's parse of the repo's `config.json`, when it has one.
        /// Unsigned and advisory: it only lets a run skip a row before its
        /// download, and a missing or malformed value skips nothing.
        var modelType: String?

        private enum CodingKeys: String, CodingKey {
            case siblings
            case config
        }

        private struct HubConfig: Decodable {
            var modelType: String?

            private enum CodingKeys: String, CodingKey {
                case modelType = "model_type"
            }
        }

        init(siblings: [Sibling], modelType: String? = nil) {
            self.siblings = siblings
            self.modelType = modelType
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            siblings = try c.decode([Sibling].self, forKey: .siblings)
            modelType = (try? c.decodeIfPresent(HubConfig.self, forKey: .config))?.modelType
        }
    }

    struct Sibling: Decodable {
        var rfilename: String
        /// Present because apiURL requests `blobs=true`.
        var size: Int64?
    }

    /// Free space that must remain after a snapshot download, so an
    /// autotune sweep cannot fill the disk of the Mac it runs on.
    static let downloadFreeSpaceReserveBytes: Int64 = 5 * 1024 * 1024 * 1024

    /// nil disables the check, for callers that enforce their own disk
    /// budget (SPEC-044 `models prepare`).
    var freeSpaceReserveBytes: Int64? = HuggingFaceSnapshotDownloader.downloadFreeSpaceReserveBytes

    /// SPEC-023-R029: total bytes one model-upgrade run may download, shared
    /// by every snapshot that run fetches. nil means no per-run cap.
    var runDownloadBudget: RunDownloadBudget? = nil

    /// SPEC-023-R029 (#2485): whether this build's probe can load a
    /// `model_type`. When set, a Hugging Face snapshot whose Hub metadata
    /// names a type it rejects is refused before any byte is written. nil
    /// checks nothing.
    var loadableModelType: (@Sendable (_ modelType: String, _ modelID: String) async -> Bool)? = nil

    /// Bytes available for important use (APFS purgeable space included, as
    /// in `quarantineHasRoom`) on the volume holding `url`, or nil when it
    /// cannot be read.
    var availableDiskBytes: @Sendable (URL) -> Int64? = { url in
        var probe = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        return (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }
    /// URLSession download tasks write to this volume before the caller moves
    /// the completed file into the Hugging Face cache.
    var temporaryDownloadDirectory: @Sendable () -> URL = {
        FileManager.default.temporaryDirectory
    }

    private struct FetchResponseBox: @unchecked Sendable {
        var data: Data
        var response: URLResponse
    }

    private struct DownloadResponseBox: @unchecked Sendable {
        var url: URL
        var response: URLResponse
    }

    private static let guardedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        return URLSession(configuration: config)
    }()

    // Retry-with-resume policy for the transient network errors that URLSession
    // serializes into NSURLSessionDownloadTaskResumeData on -1005 / -1001 /
    // -1009 / -1004 / -1006 (network connection lost, timeout, offline, host
    // routing failure, DNS lookup failure). Multi-GB HF safetensors shards
    // reliably trip these over ~10-30 min continuous transfers on residential
    // links; without resume, one drop wipes gigabytes of prior progress and
    // fails install with die 6.
    struct DownloadRetryPolicy {
        var maxAttempts: Int
        var baseDelaySeconds: Double
        var backoffMultiplier: Double
        var sleep: @Sendable (UInt64) async throws -> Void

        static let production = DownloadRetryPolicy(
            maxAttempts: 3,
            baseDelaySeconds: 5.0,
            backoffMultiplier: 4.0,
            sleep: { ns in try await Task.sleep(nanoseconds: ns) }
        )
    }

    var fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
        try await HuggingFaceSnapshotDownloader.guardedSession.data(for: request, delegate: HFRedirectGuard())
    }
    var download: @Sendable (URLRequest, Date?, UInt64) async throws -> (URL, URLResponse)
    /// Metadata fetch for fallback sources (mirror manifest, HF_ENDPOINT API).
    /// Unlike `fetch`, it may follow a redirect to another HTTPS host (a CDN
    /// in front of object storage); nothing it returns is trusted before the
    /// signed-hash check. Test initializers reuse `fetch`.
    var mirrorFetch: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    /// Mirror artifact transfer bounded by the signed manifest size. Production
    /// streams at most `maximumBytes`; test initializers adapt their injected
    /// downloader and verify the resulting temporary file before returning it.
    var boundedMirrorDownload: @Sendable (URLRequest, Date?, UInt64) async throws -> (URL, URLResponse)
    /// Byte sources tried in order after huggingface.co fails. The signed
    /// row hash stays the only authority, so none of these hosts is trusted
    /// (SPEC-023 §3.2 artifact byte sources, #1737). Test initializers leave
    /// this empty so a failure keeps its original error.
    var fallbackSources: [ModelArtifactSource] = []
    /// Invalid operator mirror entries are retained as sanitized diagnostics
    /// so a final source-walk failure does not imply they were attempted.
    var fallbackConfigurationDiagnostics: [String] = []
    /// Shared by every copy of this downloader (one recommend run): once
    /// huggingface.co fails at the transport level, later snapshots try the
    /// fallback sources first instead of waiting on the same timeout again.
    let reachability = SourceReachability()

    final class SourceReachability: @unchecked Sendable {
        private let lock = NSLock()
        private var huggingFaceUnreachable = false

        var preferFallbacks: Bool {
            lock.lock()
            defer { lock.unlock() }
            return huggingFaceUnreachable
        }

        func markHuggingFaceUnreachable() {
            lock.lock()
            huggingFaceUnreachable = true
            lock.unlock()
        }
    }

    init() {
        fetch = {
            try await HuggingFaceSnapshotDownloader.guardedSession.data(for: $0, delegate: HFRedirectGuard())
        }
        download = {
            try await HuggingFaceSnapshotDownloader.defaultDownload($0, deadline: $1, maximumBytes: $2)
        }
        mirrorFetch = {
            try await HuggingFaceSnapshotDownloader.defaultBoundedFetch(
                $0,
                maximumBytes: UInt64(ContentAddressedManifest.maxManifestBytes)
            )
        }
        boundedMirrorDownload = {
            try await HuggingFaceSnapshotDownloader.defaultBoundedDownload(
                $0,
                deadline: $1,
                maximumBytes: $2
            )
        }
        let configuration = ModelArtifactSource.productionConfiguration(
            environment: ProcessInfo.processInfo.environment
        )
        fallbackSources = configuration.sources
        fallbackConfigurationDiagnostics = configuration.diagnostics
    }

    init(
        fetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await HuggingFaceSnapshotDownloader.guardedSession.data(for: $0, delegate: HFRedirectGuard())
        },
        download: @escaping @Sendable (URLRequest) async throws -> (URL, URLResponse) = {
            try await HuggingFaceSnapshotDownloader.defaultDownload($0, deadline: nil, maximumBytes: .max)
        }
    ) {
        self.fetch = fetch
        self.mirrorFetch = fetch
        self.download = { request, _, maximumBytes in
            let result = try await download(request)
            try HuggingFaceSnapshotDownloader.enforceDownloadedSize(result.0, maximumBytes: maximumBytes)
            return result
        }
        self.boundedMirrorDownload = { request, _, maximumBytes in
            let result = try await download(request)
            try HuggingFaceSnapshotDownloader.enforceDownloadedSize(result.0, maximumBytes: maximumBytes)
            return result
        }
    }

    init(
        fetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await HuggingFaceSnapshotDownloader.guardedSession.data(for: $0, delegate: HFRedirectGuard())
        },
        downloadWithDeadline: @escaping @Sendable (URLRequest, Date?) async throws -> (URL, URLResponse)
    ) {
        self.fetch = fetch
        self.mirrorFetch = fetch
        self.download = { request, deadline, maximumBytes in
            let result = try await downloadWithDeadline(request, deadline)
            try HuggingFaceSnapshotDownloader.enforceDownloadedSize(result.0, maximumBytes: maximumBytes)
            return result
        }
        self.boundedMirrorDownload = { request, deadline, maximumBytes in
            let result = try await downloadWithDeadline(request, deadline)
            try HuggingFaceSnapshotDownloader.enforceDownloadedSize(result.0, maximumBytes: maximumBytes)
            return result
        }
    }

    private static func defaultBoundedFetch(
        _ request: URLRequest,
        maximumBytes: UInt64
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await guardedSession.bytes(for: request, delegate: HFAssetRedirectGuard())
        try rejectOversizedContentLength(response, maximumBytes: maximumBytes, description: "mirror manifest")
        var data = Data()
        data.reserveCapacity(Int(min(maximumBytes, 64 * 1024)))
        for try await byte in bytes {
            guard UInt64(data.count) < maximumBytes else {
                throw AutotuneRecommendError.invalidArtifact("mirror manifest too large")
            }
            data.append(byte)
        }
        return (data, response)
    }

    private static func defaultBoundedDownload(
        _ request: URLRequest,
        deadline: Date?,
        maximumBytes: UInt64
    ) async throws -> (URL, URLResponse) {
        let delegate = BoundedHFAssetDownloadDelegate(maximumBytes: maximumBytes)
        do {
            let result = try await guardedSession.download(for: request, delegate: delegate)
            if delegate.exceededLimit {
                try? FileManager.default.removeItem(at: result.0)
                throw AutotuneRecommendError.invalidArtifact("mirror file exceeds signed size")
            }
            try enforceDownloadedSize(result.0, maximumBytes: maximumBytes)
            try assertDeadlineActive(deadline)
            return result
        } catch {
            if delegate.exceededLimit {
                throw AutotuneRecommendError.invalidArtifact("mirror file exceeds signed size")
            }
            throw error
        }
    }

    private static func rejectOversizedContentLength(
        _ response: URLResponse,
        maximumBytes: UInt64,
        description: String
    ) throws {
        let declared = response.expectedContentLength
        if declared >= 0, UInt64(declared) > maximumBytes {
            throw AutotuneRecommendError.invalidArtifact("\(description) exceeds its allowed size")
        }
    }

    static func enforceDownloadedSize(_ url: URL, maximumBytes: UInt64) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size >= 0, UInt64(size) <= maximumBytes else {
            try? FileManager.default.removeItem(at: url)
            throw AutotuneRecommendError.invalidArtifact("downloaded file exceeds allowed size")
        }
    }

    private static func defaultDownload(
        _ request: URLRequest,
        deadline: Date?,
        maximumBytes: UInt64
    ) async throws -> (URL, URLResponse) {
        try await HuggingFaceSnapshotDownloader.downloadWithResume(
            request: request,
            policy: .production,
            deadline: deadline,
            initialDownload: { req in
                try await HuggingFaceSnapshotDownloader.boundedHuggingFaceDownload(
                    request: req,
                    maximumBytes: maximumBytes
                )
            },
            resumeDownload: { data in
                try await HuggingFaceSnapshotDownloader.boundedHuggingFaceDownload(
                    resumeData: data,
                    maximumBytes: maximumBytes
                )
            }
        )
    }

    private static func boundedHuggingFaceDownload(
        request: URLRequest? = nil,
        resumeData: Data? = nil,
        maximumBytes: UInt64
    ) async throws -> (URL, URLResponse) {
        let delegate = BoundedHFAssetDownloadDelegate(maximumBytes: maximumBytes)
        do {
            let result: (URL, URLResponse)
            if let request {
                result = try await guardedSession.download(for: request, delegate: delegate)
            } else if let resumeData {
                result = try await guardedSession.download(resumeFrom: resumeData, delegate: delegate)
            } else {
                throw AutotuneRecommendError.invalidArtifact("missing Hugging Face download request")
            }
            if delegate.exceededLimit {
                try? FileManager.default.removeItem(at: result.0)
                throw AutotuneRecommendError.invalidArtifact("Hugging Face file exceeds advertised size")
            }
            try enforceDownloadedSize(result.0, maximumBytes: maximumBytes)
            return result
        } catch {
            if delegate.exceededLimit {
                throw AutotuneRecommendError.invalidArtifact("Hugging Face file exceeds advertised size")
            }
            throw error
        }
    }

    // Retry-with-resume shell. Delegates the actual network operation to
    // injectable closures so unit tests can drive the retry state machine
    // without a live URLSession or real backoff delays.
    //
    // Loop invariants:
    //  - resumeData starts nil (first attempt is a fresh download).
    //  - On transient URLError, capture resume data from userInfo (may be nil
    //    if the failure was too early for URLSession to serialize state).
    //  - On next attempt, if resumeData is non-nil use resumeDownload; else
    //    fall back to initialDownload (fresh start).
    //  - Non-transient URLError or non-URLError bubbles up immediately.
    //  - After maxAttempts failures, throw the last recorded error.
    //  - Cancellation cooperates through policy.sleep (Task.sleep participates
    //    in Swift structured concurrency cancellation).
    static func downloadWithResume(
        request: URLRequest,
        policy: DownloadRetryPolicy,
        deadline: Date? = nil,
        initialDownload: @escaping @Sendable (URLRequest) async throws -> (URL, URLResponse),
        resumeDownload: @escaping @Sendable (Data) async throws -> (URL, URLResponse)
    ) async throws -> (URL, URLResponse) {
        var lastError: Error?
        var resumeData: Data?
        for attempt in 0..<max(1, policy.maxAttempts) {
            try Self.assertDeadlineActive(deadline)
            do {
                if let data = resumeData {
                    let result = try await Self.withDeadline(deadline) {
                        let (url, response) = try await resumeDownload(data)
                        return DownloadResponseBox(url: url, response: response)
                    }
                    return (result.url, result.response)
                }
                let result = try await Self.withDeadline(deadline) {
                    let (url, response) = try await initialDownload(request)
                    return DownloadResponseBox(url: url, response: response)
                }
                return (result.url, result.response)
            } catch let error as URLError where isTransientDownloadError(error) {
                lastError = error
                if let extracted = extractResumeData(from: error) {
                    resumeData = extracted
                }
                if attempt + 1 < policy.maxAttempts {
                    let delaySeconds = policy.baseDelaySeconds
                        * pow(policy.backoffMultiplier, Double(attempt))
                    let boundedDelay = try boundedInterval(delaySeconds, deadline: deadline)
                    let delayNanoseconds = UInt64(boundedDelay * 1_000_000_000)
                    try await policy.sleep(delayNanoseconds)
                }
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    static func isTransientDownloadError(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost,
             .timedOut,
             .notConnectedToInternet,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .resourceUnavailable:
            return true
        default:
            return false
        }
    }

    static func extractResumeData(from error: URLError) -> Data? {
        error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
    }

    func downloadSnapshot(modelID: String, revision: String, to snapshot: URL, deadline: Date? = nil) async throws {
        try await downloadSnapshot(
            modelID: modelID,
            revision: revision,
            expectedSHA256: nil,
            to: snapshot,
            deadline: deadline
        )
    }

    /// Fetch the pinned snapshot from huggingface.co, then from each fallback
    /// source in order. Content-addressed mirrors need `expectedSHA256` (the
    /// signed row's snapshot-manifest.v1 hash) and are skipped without it.
    /// Deadline and cancellation stop the walk; any other source failure moves
    /// to the next source. With no fallback sources the Hugging Face error is
    /// rethrown unchanged.
    func downloadSnapshot(
        modelID: String,
        revision: String,
        expectedSHA256: String?,
        to snapshot: URL,
        deadline: Date? = nil
    ) async throws {
        try Self.assertDeadlineActive(deadline)
        var failures = fallbackConfigurationDiagnostics
        let huggingFaceLast = !fallbackSources.isEmpty && reachability.preferFallbacks
        // A source that fails before the next one is tried returns its
        // budget charge, so the fallback does not charge the snapshot twice.
        let budgetMark = runDownloadBudget?.spentBytes
        func refundFailedSource() {
            if let budgetMark { runDownloadBudget?.refund(toSpent: budgetMark) }
        }
        // A content-addressed source without the signed hash is skipped, so
        // it is never "the next source" a refund is made for.
        func willTry(_ source: ModelArtifactSource) -> Bool {
            if case .contentAddressed = source { return expectedSHA256 != nil }
            return true
        }
        if !huggingFaceLast {
            do {
                try await downloadHuggingFaceSnapshot(
                    endpoint: Self.huggingFaceOrigin,
                    modelID: modelID,
                    revision: revision,
                    to: snapshot,
                    deadline: deadline
                )
                return
            } catch {
                if fallbackSources.isEmpty || Self.stopsSourceWalk(error) {
                    throw error
                }
                if error is URLError {
                    reachability.markHuggingFaceUnreachable()
                }
                if fallbackSources.contains(where: willTry) {
                    refundFailedSource()
                }
                failures.append("huggingface.co: \(Self.sourceFailureSummary(error))")
            }
        }
        for (index, source) in fallbackSources.enumerated() {
            try Self.assertDeadlineActive(deadline)
            do {
                switch source {
                case .contentAddressed(let base):
                    guard let expectedSHA256 else {
                        failures.append("\(source.label): skipped, no signed artifact hash")
                        continue
                    }
                    try await downloadContentAddressedSnapshot(
                        base: base,
                        modelID: modelID,
                        expectedSHA256: expectedSHA256,
                        revision: revision,
                        to: snapshot,
                        deadline: deadline
                    )
                case .huggingFaceCompatible(let endpoint):
                    try await downloadHuggingFaceSnapshot(
                        endpoint: endpoint,
                        modelID: modelID,
                        revision: revision,
                        to: snapshot,
                        deadline: deadline
                    )
                }
                return
            } catch {
                if Self.stopsSourceWalk(error) {
                    throw error
                }
                if huggingFaceLast || fallbackSources[(index + 1)...].contains(where: willTry) {
                    refundFailedSource()
                }
                failures.append("\(source.label): \(Self.sourceFailureSummary(error))")
            }
        }
        if huggingFaceLast {
            do {
                try await downloadHuggingFaceSnapshot(
                    endpoint: Self.huggingFaceOrigin,
                    modelID: modelID,
                    revision: revision,
                    to: snapshot,
                    deadline: deadline
                )
                return
            } catch {
                if Self.stopsSourceWalk(error) {
                    throw error
                }
                failures.append("huggingface.co: \(Self.sourceFailureSummary(error))")
            }
        }
        throw AutotuneRecommendError.invalidArtifact(
            "no artifact source delivered \(modelID)@\(revision): " + failures.joined(separator: "; ")
        )
    }

    static let huggingFaceOrigin = URL(string: "https://huggingface.co")!

    static func stopsSourceWalk(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled {
            return true
        }
        // Every source writes to the same volume, so trying the next one
        // cannot help and would bury the typed error in a string summary.
        if case .insufficientDiskSpace? = error as? AutotuneRecommendError {
            return true
        }
        // Every source draws on the same per-run download budget.
        if case .downloadBudgetExceeded? = error as? AutotuneRecommendError {
            return true
        }
        // Every source serves the same signed bytes, so the same model type.
        if case .unsupportedModelType? = error as? AutotuneRecommendError {
            return true
        }
        if let calibration = error as? AutotuneContextCalibrationError, calibration == .deadlineExceeded {
            return true
        }
        return false
    }

    static func sourceFailureSummary(_ error: Error) -> String {
        if let urlError = error as? URLError {
            return "transport error (URLError code \(urlError.code.rawValue))"
        }
        return String(describing: error)
    }

    private func downloadHuggingFaceSnapshot(
        endpoint: URL,
        modelID: String,
        revision: String,
        to snapshot: URL,
        deadline: Date?
    ) async throws {
        // Only the real Hugging Face origin may receive HF_TOKEN.
        let sendToken = endpoint == Self.huggingFaceOrigin
        let info = try await modelInfo(
            endpoint: endpoint,
            sendToken: sendToken,
            modelID: modelID,
            revision: revision,
            deadline: deadline
        )
        let siblings = info.siblings
        try Self.assertDeadlineActive(deadline)
        if let loadable = self.loadableModelType, let modelType = info.modelType, !(await loadable(modelType, modelID)) {
            throw AutotuneRecommendError.unsupportedModelType(modelID: modelID, modelType: modelType)
        }
        guard !siblings.isEmpty else {
            throw AutotuneRecommendError.invalidArtifact("empty HuggingFace snapshot \(modelID)@\(revision)")
        }
        for sibling in siblings {
            try validateRelativeHFPath(sibling.rfilename)
        }
        let sizes = try siblings.map { sibling -> Int64 in
            guard let size = sibling.size, size >= 0 else {
                throw AutotuneRecommendError.invalidArtifact(
                    "missing or invalid advertised size for \(sibling.rfilename) in \(modelID)@\(revision)"
                )
            }
            return size
        }
        try requireDiskSpace(bytes: sizes, modelID: modelID, destination: snapshot)
        try await populateStaging(revision: revision, snapshot: snapshot) { staging in
            for (sibling, advertisedSize) in zip(siblings, sizes) {
                try Self.assertDeadlineActive(deadline)
                var request = URLRequest(
                    url: resolveURL(endpoint: endpoint, modelID: modelID, revision: revision, filename: sibling.rfilename)
                )
                request.timeoutInterval = try Self.boundedInterval(60, deadline: deadline)
                if sendToken {
                    addTokenHeader(&request)
                }
                let downloaded = try await downloadFile(
                    request,
                    deadline: deadline,
                    maximumBytes: UInt64(advertisedSize)
                )
                // Covers a bad status or failed placement; a no-op once the
                // file has been moved into staging.
                defer { try? FileManager.default.removeItem(at: downloaded.url) }
                guard (downloaded.response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else {
                    throw AutotuneRecommendError.invalidArtifact("download failed \(sibling.rfilename)")
                }
                try place(downloaded.url, at: sibling.rfilename, in: staging)
            }
        }
    }

    /// Content-addressed mirror layout: `<base>/<model_sha256>/manifest` holds
    /// the exact snapshot-manifest.v1 bytes (`path\nsize\nsha256\n` per file,
    /// sorted), and `<base>/<model_sha256>/files/<path>` holds each file. The
    /// manifest must hash to the signed row hash before any file is fetched,
    /// and every file must match its manifest size and sha256.
    private func downloadContentAddressedSnapshot(
        base: URL,
        modelID: String,
        expectedSHA256: String,
        revision: String,
        to snapshot: URL,
        deadline: Date?
    ) async throws {
        let manifest = try await fetchContentAddressedManifest(
            base: base,
            expectedSHA256: expectedSHA256,
            deadline: deadline
        )
        try requireDiskSpace(
            bytes: manifest.map { Int64(clamping: $0.size) },
            modelID: modelID,
            destination: snapshot
        )
        try await populateStaging(revision: revision, snapshot: snapshot) { staging in
            for entry in manifest {
                try Self.assertDeadlineActive(deadline)
                var request = URLRequest(
                    url: ModelArtifactSource.contentAddressedFileURL(base: base, sha256: expectedSHA256, path: entry.path)
                )
                request.timeoutInterval = try Self.boundedInterval(60, deadline: deadline)
                let downloaded = try await downloadMirrorFile(
                    request,
                    deadline: deadline,
                    maximumBytes: entry.size
                )
                guard (downloaded.response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else {
                    try? FileManager.default.removeItem(at: downloaded.url)
                    throw AutotuneRecommendError.invalidArtifact("mirror download failed \(entry.path)")
                }
                let actual: (size: UInt64, sha256: String)
                do {
                    actual = try ModelArtifactVerifier.sizeAndSHA256(of: downloaded.url, deadline: deadline)
                } catch {
                    try? FileManager.default.removeItem(at: downloaded.url)
                    throw error
                }
                guard actual.size == entry.size, actual.sha256 == entry.sha256 else {
                    try? FileManager.default.removeItem(at: downloaded.url)
                    throw AutotuneRecommendError.invalidArtifact("mirror file does not match its manifest \(entry.path)")
                }
                try place(downloaded.url, at: entry.path, in: staging)
            }
        }
    }

    private func fetchContentAddressedManifest(
        base: URL,
        expectedSHA256: String,
        deadline: Date?
    ) async throws -> [ContentAddressedManifest.Entry] {
        guard ContentAddressedManifest.isSHA256Hex(expectedSHA256) else {
            throw AutotuneRecommendError.invalidArtifact("signed artifact hash is not a sha256 digest")
        }
        var request = URLRequest(url: ModelArtifactSource.contentAddressedManifestURL(base: base, sha256: expectedSHA256))
        request.timeoutInterval = try Self.boundedInterval(30, deadline: deadline)
        let manifestRequest = request
        let fetch = self.mirrorFetch
        let result = try await Self.withDeadline(deadline) {
            let (data, response) = try await fetch(manifestRequest)
            return FetchResponseBox(data: data, response: response)
        }
        try Self.assertDeadlineActive(deadline)
        guard let http = result.response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AutotuneRecommendError.invalidArtifact("mirror manifest unavailable")
        }
        return try ContentAddressedManifest.parse(result.data, expectedSHA256: expectedSHA256)
    }

    /// Refuses a download that would leave less than `freeSpaceReserveBytes`
    /// free on either the URLSession temporary volume or final destination.
    func requireDiskSpace(bytes sizes: [Int64], modelID: String, destination: URL) throws {
        guard let reserve = freeSpaceReserveBytes else {
            try runDownloadBudget?.reserve(bytes: RunDownloadBudget.total(sizes), modelID: modelID)
            return
        }
        guard !sizes.isEmpty else {
            throw AutotuneRecommendError.invalidArtifact("missing advertised download size for \(modelID)")
        }
        var total: Int64 = 0
        for size in sizes {
            guard size >= 0 else {
                throw AutotuneRecommendError.invalidArtifact("missing or invalid advertised size for \(modelID)")
            }
            let sum = total.addingReportingOverflow(size)
            total = sum.overflow ? .max : sum.partialValue
        }
        let largestFile = sizes.max() ?? total
        let temporaryNeeded = largestFile.addingReportingOverflow(reserve)
        let destinationNeeded = total.addingReportingOverflow(reserve)
        let volumes = [
            ("URLSession temporary", temporaryDownloadDirectory(), temporaryNeeded.overflow ? Int64.max : temporaryNeeded.partialValue),
            ("destination", destination, destinationNeeded.overflow ? Int64.max : destinationNeeded.partialValue),
        ]
        for (name, volumeURL, requiredBytes) in volumes {
            guard let availableBytes = availableDiskBytes(volumeURL) else {
                throw AutotuneRecommendError.invalidArtifact(
                    "could not determine free space on \(name) volume for \(modelID)"
                )
            }
            guard availableBytes >= requiredBytes else {
                throw AutotuneRecommendError.insufficientDiskSpace(
                    modelID: modelID,
                    requiredBytes: requiredBytes,
                    availableBytes: availableBytes
                )
            }
        }
        try runDownloadBudget?.reserve(bytes: total, modelID: modelID)
    }

    private func populateStaging(
        revision: String,
        snapshot: URL,
        _ fill: (URL) async throws -> Void
    ) async throws {
        let staging = snapshot.deletingLastPathComponent()
            .appendingPathComponent(".download-\(revision)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try await fill(staging)
            try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: snapshot)
            try FileManager.default.moveItem(at: staging, to: snapshot)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private func downloadFile(
        _ request: URLRequest,
        deadline: Date?,
        maximumBytes: UInt64
    ) async throws -> DownloadResponseBox {
        let download = self.download
        let result = try await Self.withDeadline(deadline) {
            let (temporary, response) = try await download(request, deadline, maximumBytes)
            return DownloadResponseBox(url: temporary, response: response)
        }
        try Self.assertDeadlineActive(deadline)
        return result
    }

    private func downloadMirrorFile(
        _ request: URLRequest,
        deadline: Date?,
        maximumBytes: UInt64
    ) async throws -> DownloadResponseBox {
        let download = self.boundedMirrorDownload
        let result = try await Self.withDeadline(deadline) {
            let (temporary, response) = try await download(request, deadline, maximumBytes)
            return DownloadResponseBox(url: temporary, response: response)
        }
        try Self.assertDeadlineActive(deadline)
        return result
    }

    private func place(_ temporary: URL, at relativePath: String, in staging: URL) throws {
        let destination = staging.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
        _ = chmod(destination.path, 0o600)
    }

    private func modelInfo(
        endpoint: URL,
        sendToken: Bool,
        modelID: String,
        revision: String,
        deadline: Date?
    ) async throws -> ModelInfo {
        try Self.assertDeadlineActive(deadline)
        var request = URLRequest(url: apiURL(endpoint: endpoint, modelID: modelID, revision: revision))
        request.timeoutInterval = try Self.boundedInterval(30, deadline: deadline)
        if sendToken {
            addTokenHeader(&request)
        }
        let metadataRequest = request
        let fetch = sendToken ? self.fetch : self.mirrorFetch
        let result = try await Self.withDeadline(deadline) {
            let (data, response) = try await fetch(metadataRequest)
            return FetchResponseBox(data: data, response: response)
        }
        try Self.assertDeadlineActive(deadline)
        guard let http = result.response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AutotuneRecommendError.invalidArtifact("HuggingFace API failed \(modelID)@\(revision)")
        }
        return try JSONDecoder.autotune.decode(ModelInfo.self, from: result.data)
    }

    static func assertDeadlineActive(_ deadline: Date?) throws {
        guard let deadline else { return }
        guard Date() < deadline else {
            throw AutotuneContextCalibrationError.deadlineExceeded
        }
    }

    static func boundedInterval(_ interval: TimeInterval, deadline: Date?) throws -> TimeInterval {
        guard let deadline else { return interval }
        let remaining = deadline.timeIntervalSince(Date())
        guard remaining > 0 else {
            throw AutotuneContextCalibrationError.deadlineExceeded
        }
        return max(0.001, min(interval, remaining))
    }

    private static func withDeadline<T: Sendable>(
        _ deadline: Date?,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let deadline else {
            return try await operation()
        }
        let remaining = deadline.timeIntervalSince(Date())
        guard remaining > 0 else {
            throw AutotuneContextCalibrationError.deadlineExceeded
        }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                let nanoseconds = UInt64(max(0.001, remaining) * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanoseconds)
                throw AutotuneContextCalibrationError.deadlineExceeded
            }
            do {
                guard let result = try await group.next() else {
                    throw AutotuneContextCalibrationError.deadlineExceeded
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                if Date() >= deadline {
                    throw AutotuneContextCalibrationError.deadlineExceeded
                }
                throw error
            }
        }
    }

    private func apiURL(endpoint: URL, modelID: String, revision: String) -> URL {
        var components = Self.endpointComponents(endpoint)
        components.path += "/api/models/\(modelID)/revision/\(revision)"
        components.queryItems = [URLQueryItem(name: "blobs", value: "true")]
        return components.url!
    }

    private func resolveURL(endpoint: URL, modelID: String, revision: String, filename: String) -> URL {
        var components = Self.endpointComponents(endpoint)
        components.path += "/\(modelID)/resolve/\(revision)/\(filename)"
        return components.url!
    }

    private static func endpointComponents(_ endpoint: URL) -> URLComponents {
        var components = URLComponents()
        components.scheme = "https"
        components.host = endpoint.host
        components.port = endpoint.port
        var path = endpoint.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path
        return components
    }

    private func addTokenHeader(_ request: inout URLRequest) {
        guard let token = ProcessInfo.processInfo.environment["HF_TOKEN"], !token.isEmpty else { return }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    private func validateRelativeHFPath(_ path: String) throws {
        try ModelArtifactRelativePathPolicy.validate(path, context: "unsafe HuggingFace path")
    }
}

enum ModelArtifactRelativePathPolicy {
    static func validate(_ path: String, context: String = "unsafe path") throws {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.split(separator: "/").contains(".."),
              !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            throw AutotuneRecommendError.invalidArtifact(context)
        }
    }
}

final class HFAssetRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let originalURL = task.originalRequest?.url,
              let newURL = request.url,
              originalURL.scheme == "https",
              newURL.scheme == "https",
              let originalHost = originalURL.host,
              let newHost = newURL.host
        else {
            completionHandler(nil)
            return
        }
        if originalHost == newHost {
            completionHandler(request)
            return
        }
        // A Hugging Face origin may hop only to its own CDN. A fallback
        // mirror may hop to any HTTPS host (for example CDN to object
        // storage): its bytes are checked against the signed hash, and it
        // is never sent a token.
        guard originalHost != "huggingface.co" || Self.allowedAssetHost(newHost) else {
            completionHandler(nil)
            return
        }
        var stripped = request
        stripped.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(stripped)
    }

    private static func allowedAssetHost(_ host: String) -> Bool {
        host == "cdn-lfs.huggingface.co"
            || host == "cas-bridge.xethub.hf.co"
            || host == "transfer.xethub.hf.co"
            || host.hasSuffix(".aws.cdn.hf.co")
    }
}

/// Bytes this process's in-flight Hugging Face transfers have written so far.
/// A transfer writes to a CFNetwork temporary file until it completes, so a
/// progress report that only counts staged files shows nothing while a
/// multi-GB shard downloads (the Malibu bar sat at 35 KB of 16.87 GB).
final class HFDownloadInFlightBytes: @unchecked Sendable {
    static let shared = HFDownloadInFlightBytes()
    private let lock = NSLock()
    private var bytes: [ObjectIdentifier: Int64] = [:]

    func record(_ key: ObjectIdentifier, totalBytesWritten: Int64) {
        lock.lock()
        defer { lock.unlock() }
        bytes[key] = max(0, totalBytesWritten)
    }

    func clear(_ key: ObjectIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        bytes[key] = nil
    }

    var total: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return bytes.values.reduce(0) { $0.addingReportingOverflow($1).overflow ? Int64.max : $0 + $1 }
    }
}

/// Cancels an untrusted mirror transfer as soon as either the declared or
/// observed byte count exceeds the size authorized by the signed manifest.
final class BoundedHFAssetDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let maximumBytes: Int64
    private let lock = NSLock()
    private var limitExceeded = false
    private let inFlight: HFDownloadInFlightBytes

    init(maximumBytes: UInt64, inFlight: HFDownloadInFlightBytes = .shared) {
        self.maximumBytes = maximumBytes > UInt64(Int64.max) ? Int64.max : Int64(maximumBytes)
        self.inFlight = inFlight
    }

    deinit {
        inFlight.clear(ObjectIdentifier(self))
    }

    var exceededLimit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return limitExceeded
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let originalURL = task.originalRequest?.url,
              let newURL = request.url,
              originalURL.scheme == "https",
              newURL.scheme == "https",
              let originalHost = originalURL.host,
              let newHost = newURL.host
        else {
            completionHandler(nil)
            return
        }
        if originalHost == newHost {
            completionHandler(request)
            return
        }
        guard originalHost != "huggingface.co" || Self.allowedAssetHost(newHost) else {
            completionHandler(nil)
            return
        }
        var stripped = request
        stripped.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(stripped)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        inFlight.record(ObjectIdentifier(self), totalBytesWritten: min(totalBytesWritten, maximumBytes))
        guard totalBytesWritten > maximumBytes
            || (totalBytesExpectedToWrite >= 0 && totalBytesExpectedToWrite > maximumBytes)
        else { return }
        lock.lock()
        limitExceeded = true
        lock.unlock()
        downloadTask.cancel()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {}

    private static func allowedAssetHost(_ host: String) -> Bool {
        host == "cdn-lfs.huggingface.co"
            || host == "cas-bridge.xethub.hf.co"
            || host == "transfer.xethub.hf.co"
            || host.hasSuffix(".aws.cdn.hf.co")
    }
}

struct CachedModelArtifactResolver {
    var hubRoot: URL = defaultHubRoot
    var durableRoot: URL
    var downloader: HuggingFaceSnapshotDownloader = HuggingFaceSnapshotDownloader()

    var durableStore: DurableModelArtifactStore {
        DurableModelArtifactStore(root: durableRoot)
    }

    init(
        hubRoot: URL = defaultHubRoot,
        durableRoot: URL? = nil,
        downloader: HuggingFaceSnapshotDownloader = HuggingFaceSnapshotDownloader()
    ) {
        self.hubRoot = hubRoot
        self.downloader = downloader
        if let durableRoot {
            self.durableRoot = durableRoot.standardizedFileURL
        } else if hubRoot.standardizedFileURL.path == Self.defaultHubRoot.standardizedFileURL.path {
            self.durableRoot = DurableModelArtifactStore.defaultRoot
        } else {
            self.durableRoot = hubRoot
                .appendingPathComponent("macprovider-durable-models", isDirectory: true)
                .standardizedFileURL
        }
    }

    /// Overlay `model_artifact_root` from yaml/env the same way serve preflight does.
    static func forConfig(_ config: AppConfig?) -> CachedModelArtifactResolver {
        var resolver = CachedModelArtifactResolver()
        if let root = config?.modelArtifactRoot, root.hasPrefix("/") {
            resolver.durableRoot = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        }
        return resolver
    }

    static var defaultHubRoot: URL {
        if let hfHome = ProcessInfo.processInfo.environment["HF_HOME"], !hfHome.isEmpty {
            return URL(fileURLWithPath: hfHome).appendingPathComponent("hub", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    /// A first preparation run may point `HF_HOME` at a new private campaign
    /// directory. Create that missing cache root through the same no-symlink,
    /// owner-only filesystem path used by private preparation state before the
    /// downloader is allowed to create repository children beneath it.
    func ensureSafeCacheRoot() throws {
        let opened = try ModelPreparationSecureFilesystem.openOrCreatePrivateDirectory(at: hubRoot)
        opened.close()
        try validateNoSymlinkCachePath(of: hubRoot, requireComplete: true)
    }

    func verifiedArtifact(for row: CandidateCatalog.Row, deadline: Date? = nil) async throws -> VerifiedModelArtifact {
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        guard let revision = row.modelRevision, let expectedSHA256 = row.modelSHA256 else {
            throw AutotuneRecommendError.invalidArtifact("missing revision/hash")
        }
        // A verified durable copy is what serve loads; it needs no Hugging
        // Face cache snapshot and no download (#1737). A failing durable copy
        // falls through and is overwritten on the next verified adopt.
        let durable = try durableStore.artifactURL(modelID: row.modelID, revision: revision, sha256: expectedSHA256)
        var durableInfo = stat()
        if lstat(durable.path, &durableInfo) == 0, (durableInfo.st_mode & S_IFMT) == S_IFDIR {
            _ = try durableStore.validatedContainedDirectory(durable.path)
            do {
                return try verifiedExistingArtifact(for: row, at: durable, deadline: deadline)
            } catch let error as AutotuneRecommendError {
                guard case .invalidArtifact = error else { throw error }
            }
        }
        let snapshot = snapshotURL(modelID: row.modelID, revision: revision)
        var st = stat()
        if lstat(snapshot.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
            do {
                return try verifiedExistingArtifact(for: row, deadline: deadline)
            } catch let error as AutotuneRecommendError {
                guard case .invalidArtifact(let message) = error else { throw error }
                try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)

                // A snapshot directory can survive a catalog republish with
                // an old manifest, or be left corrupted by an interrupted
                // external cache operation. Do not keep rejecting it forever:
                // move only this pinned revision aside and rebuild it through
                // the downloader's staging-directory/atomic-move path. When the
                // volume has room for the old copy plus a fresh download and
                // its durable adoption, the bytes are kept in one bounded
                // quarantine slot per model, because a host that cannot reach
                // any source would otherwise lose the only copy it has (#1737).
                // Without that room they are deleted as before, so repair on
                // a nearly full disk still succeeds.
                do {
                    if quarantineHasRoom(for: snapshot) {
                        try quarantineSnapshot(snapshot, modelID: row.modelID)
                    } else {
                        try FileManager.default.removeItem(at: snapshot)
                    }
                } catch {
                    throw AutotuneRecommendError.invalidArtifact(
                        message + "; automatic repair could not move cached snapshot aside: " + String(describing: error)
                    )
                }

                do {
                    try await downloader.downloadSnapshot(
                        modelID: row.modelID,
                        revision: revision,
                        expectedSHA256: expectedSHA256,
                        to: snapshot,
                        deadline: deadline
                    )
                } catch {
                    if HuggingFaceSnapshotDownloader.stopsSourceWalk(error) {
                        throw error
                    }
                    if case .insufficientDiskSpace? = error as? AutotuneRecommendError { throw error }
                    if case .downloadBudgetExceeded? = error as? AutotuneRecommendError { throw error }
                    throw AutotuneRecommendError.invalidArtifact(
                        message + "; automatic repair failed: " + String(describing: error)
                    )
                }

                let verified = try verifiedExistingArtifact(for: row, deadline: deadline)
                try? FileManager.default.removeItem(at: quarantineURL(modelID: row.modelID))
                return verified
            }
        }

        do {
            try await downloader.downloadSnapshot(
                modelID: row.modelID,
                revision: revision,
                expectedSHA256: expectedSHA256,
                to: snapshot,
                deadline: deadline
            )
        } catch {
            // A source that cannot be reached makes this one candidate
            // unavailable; recommend skips it instead of failing the whole
            // run (#1737). Deadline and cancellation still stop the run.
            if HuggingFaceSnapshotDownloader.stopsSourceWalk(error) {
                throw error
            }
            if let recommendError = error as? AutotuneRecommendError {
                throw recommendError
            }
            throw AutotuneRecommendError.invalidArtifact(
                "artifact download failed \(row.modelID)@\(revision): "
                    + HuggingFaceSnapshotDownloader.sourceFailureSummary(error)
            )
        }
        return try verifiedExistingArtifact(for: row, deadline: deadline)
    }

    /// One slot per model repository. A newer quarantine replaces the older.
    func quarantineURL(modelID: String) -> URL {
        snapshotURL(modelID: modelID, revision: "unused")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("macprovider-quarantine", isDirectory: true)
    }

    /// Room for the kept copy plus a same-size download and its durable
    /// adoption: three times the snapshot's bytes free on its volume.
    func quarantineHasRoom(for snapshot: URL) -> Bool {
        var total: UInt64 = 0
        if let enumerator = FileManager.default.enumerator(
            at: snapshot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) {
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if values?.isRegularFile == true {
                    total += UInt64(max(0, values?.fileSize ?? 0))
                }
            }
        }
        guard let values = try? snapshot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage,
              available > 0
        else {
            return false
        }
        let (needed, overflow) = total.multipliedReportingOverflow(by: 3)
        return !overflow && UInt64(available) >= needed
    }

    private func quarantineSnapshot(_ snapshot: URL, modelID: String) throws {
        let slot = quarantineURL(modelID: modelID)
        if FileManager.default.fileExists(atPath: slot.path) {
            try FileManager.default.removeItem(at: slot)
        }
        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: snapshot,
            to: slot.appendingPathComponent(snapshot.lastPathComponent, isDirectory: true)
        )
    }

    /// Acquire a signed artifact without deleting or replacing the incumbent
    /// snapshot. If the canonical revision no longer matches the active
    /// catalog, download into a hash-qualified sibling and leave the prior
    /// provider's restart/rollback path untouched.
    func prefetchedArtifactPreservingExisting(for row: CandidateCatalog.Row) async throws -> VerifiedModelArtifact {
        do {
            return try verifiedExistingArtifact(for: row)
        } catch let error as AutotuneRecommendError {
            guard case .invalidArtifact = error else { throw error }
        }

        guard let revision = row.modelRevision, let expectedSHA256 = row.modelSHA256 else {
            throw AutotuneRecommendError.invalidArtifact("missing revision/hash")
        }
        let prefetched = prefetchSnapshotURL(
            modelID: row.modelID,
            revision: revision,
            sha256: expectedSHA256
        )
        var info = stat()
        if lstat(prefetched.path, &info) == 0 {
            do {
                return try verifiedExistingArtifact(for: row, at: prefetched)
            } catch let error as AutotuneRecommendError {
                guard case .invalidArtifact(let message) = error else { throw error }
                do {
                    try FileManager.default.removeItem(at: prefetched)
                } catch {
                    throw AutotuneRecommendError.invalidArtifact(
                        message + "; automatic prefetch repair could not remove its isolated staging snapshot: "
                            + String(describing: error)
                    )
                }
            }
        }

        do {
            try await downloader.downloadSnapshot(
                modelID: row.modelID,
                revision: revision,
                expectedSHA256: expectedSHA256,
                to: prefetched
            )
        } catch {
            if case .insufficientDiskSpace? = error as? AutotuneRecommendError { throw error }
            if case .downloadBudgetExceeded? = error as? AutotuneRecommendError { throw error }
            if case .unsupportedModelType? = error as? AutotuneRecommendError { throw error }
            throw AutotuneRecommendError.invalidArtifact(
                "isolated artifact prefetch failed: " + String(describing: error)
            )
        }
        return try verifiedExistingArtifact(for: row, at: prefetched)
    }

    /// Verify a hash-qualified staging snapshot without adopting it into the
    /// durable MacProvider artifact store.
    func verifiedStagedArtifactPreservingExisting(
        for row: CandidateCatalog.Row,
        deadline: Date? = nil
    ) throws -> VerifiedModelArtifact {
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        guard let revision = row.modelRevision, let expectedSHA256 = row.modelSHA256 else {
            throw AutotuneRecommendError.invalidArtifact("missing revision/hash")
        }
        let staged = prefetchSnapshotURL(
            modelID: row.modelID,
            revision: revision,
            sha256: expectedSHA256
        )
        return try verifiedStagedArtifact(for: row, at: staged, deadline: deadline)
    }

    /// The pinned artifact verified where it already is (a valid durable
    /// copy, else the Hugging Face snapshot) without adopting, replacing,
    /// deleting, or downloading anything. Paths that must not populate shared
    /// caches (background check-only runs, adoption validation before its
    /// checks pass) read identity here (#1689 F7).
    func inspectedExistingArtifact(for row: CandidateCatalog.Row) throws -> VerifiedModelArtifact {
        guard let revision = row.modelRevision, let expected = row.modelSHA256 else {
            throw AutotuneRecommendError.invalidArtifact("missing revision/hash")
        }
        func inspected(_ directory: URL) throws -> VerifiedModelArtifact? {
            var st = stat()
            guard lstat(directory.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: directory)
            guard inspection.sha256 == expected else { return nil }
            return VerifiedModelArtifact(
                modelArgument: directory.standardizedFileURL.path,
                sha256: inspection.sha256,
                sizeBytes: inspection.sizeBytes,
                configJSONData: inspection.configJSONData,
                configSHA256: inspection.configSHA256
            )
        }
        let durable = try durableStore.artifactURL(modelID: row.modelID, revision: revision, sha256: expected)
        if FileManager.default.fileExists(atPath: durable.path) {
            _ = try durableStore.validatedContainedDirectory(durable.path)
            if let artifact = try? inspected(durable) {
                return artifact
            }
        }
        if let artifact = try inspected(snapshotURL(modelID: row.modelID, revision: revision)) {
            return artifact
        }
        throw AutotuneRecommendError.invalidArtifact("missing verified pinned snapshot \(row.modelID)@\(revision)")
    }

    func verifiedExistingArtifact(for row: CandidateCatalog.Row, deadline: Date? = nil) throws -> VerifiedModelArtifact {
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        guard let revision = row.modelRevision, let expected = row.modelSHA256 else {
            throw AutotuneRecommendError.invalidArtifact("missing revision/hash")
        }
        let durable = try durableStore.artifactURL(
            modelID: row.modelID,
            revision: revision,
            sha256: expected
        )
        var durableStat = stat()
        if lstat(durable.path, &durableStat) == 0, (durableStat.st_mode & S_IFMT) == S_IFDIR {
            _ = try durableStore.validatedContainedDirectory(durable.path)
            do {
                return try verifiedExistingArtifact(for: row, at: durable, deadline: deadline)
            } catch let error as AutotuneRecommendError {
                guard case .invalidArtifact = error else { throw error }
                // Stale durable bytes for a republished catalog hash: fall
                // through to Hugging Face staging and overwrite on adopt.
            }
        }
        let staging = snapshotURL(modelID: row.modelID, revision: revision)
        var st = stat()
        if lstat(staging.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
            return try verifiedExistingArtifact(for: row, at: staging, deadline: deadline)
        }
        return try verifiedExistingArtifact(for: row, at: durable, deadline: deadline)
    }

    func verifiedExistingArtifact(
        for row: CandidateCatalog.Row,
        at snapshot: URL,
        deadline: Date? = nil
    ) throws -> VerifiedModelArtifact {
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        guard let revision = row.modelRevision, let expected = row.modelSHA256 else {
            throw AutotuneRecommendError.invalidArtifact("missing revision/hash")
        }
        var st = stat()
        guard lstat(snapshot.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR
        else {
            throw AutotuneRecommendError.invalidArtifact("missing pinned snapshot \(row.modelID)@\(revision)")
        }
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: snapshot, deadline: deadline)
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        guard inspection.sha256 == expected else {
            throw AutotuneRecommendError.invalidArtifact(
                "hash mismatch \(row.modelID)@\(revision) expected=\(expected) actual=\(inspection.sha256)"
            )
        }
        if durableStore.contains(snapshot.path) {
            return VerifiedModelArtifact(
                modelArgument: URL(fileURLWithPath: snapshot.path).standardizedFileURL.path,
                sha256: inspection.sha256,
                sizeBytes: inspection.sizeBytes,
                configJSONData: inspection.configJSONData,
                configSHA256: inspection.configSHA256
            )
        }
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        let durable = try durableStore.adoptVerifiedStaging(
            staging: snapshot,
            modelID: row.modelID,
            revision: revision,
            sha256: inspection.sha256
        )
        let durableInspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: durable, deadline: deadline)
        return VerifiedModelArtifact(
            modelArgument: durable.path,
            sha256: durableInspection.sha256,
            sizeBytes: durableInspection.sizeBytes,
            configJSONData: durableInspection.configJSONData,
            configSHA256: durableInspection.configSHA256
        )
    }

    private func verifiedStagedArtifact(
        for row: CandidateCatalog.Row,
        at snapshot: URL,
        deadline: Date? = nil
    ) throws -> VerifiedModelArtifact {
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        guard let revision = row.modelRevision, let expected = row.modelSHA256 else {
            throw AutotuneRecommendError.invalidArtifact("missing revision/hash")
        }
        try validateNoSymlinkCachePath(of: snapshot, requireComplete: true)
        var st = stat()
        guard lstat(snapshot.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR
        else {
            throw AutotuneRecommendError.invalidArtifact("missing pinned staging snapshot \(row.modelID)@\(revision)")
        }
        let inspection = try ModelArtifactVerifier.inspectCanonicalArtifact(directory: snapshot, deadline: deadline)
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        guard inspection.sha256 == expected else {
            throw AutotuneRecommendError.invalidArtifact(
                "hash mismatch \(row.modelID)@\(revision) expected=\(expected) actual=\(inspection.sha256)"
            )
        }
        return VerifiedModelArtifact(
            modelArgument: URL(fileURLWithPath: snapshot.path).standardizedFileURL.path,
            sha256: inspection.sha256,
            sizeBytes: inspection.sizeBytes,
            configJSONData: inspection.configJSONData,
            configSHA256: inspection.configSHA256
        )
    }

    func validateNoSymlinkCachePath(of url: URL, requireComplete: Bool) throws {
        let root = hubRoot.standardizedFileURL
        let target = url.standardizedFileURL
        guard target.path == root.path || target.path.hasPrefix(root.path + "/") else {
            throw AutotuneRecommendError.invalidArtifact("Hugging Face staging path escapes cache root")
        }

        var current = root
        var rootInfo = stat()
        guard lstat(current.path, &rootInfo) == 0,
              (rootInfo.st_mode & S_IFMT) == S_IFDIR,
              (rootInfo.st_mode & S_IFMT) != S_IFLNK
        else {
            throw AutotuneRecommendError.invalidArtifact("Hugging Face cache root is not a safe directory")
        }

        let relative = target.path.dropFirst(root.path.count).split(separator: "/").map(String.init)
        for component in relative where !component.isEmpty {
            current.appendPathComponent(component)
            var info = stat()
            if lstat(current.path, &info) != 0 {
                if requireComplete {
                    throw AutotuneRecommendError.invalidArtifact("Hugging Face staging path is missing")
                }
                return
            }
            if (info.st_mode & S_IFMT) == S_IFLNK {
                throw AutotuneRecommendError.invalidArtifact("symlink in Hugging Face cache path")
            }
        }
    }

    func snapshotURL(modelID: String, revision: String) -> URL {
        let repoDirectory = "models--" + modelID.replacingOccurrences(of: "/", with: "--")
        return hubRoot
            .appendingPathComponent(repoDirectory, isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
    }

    func prefetchSnapshotURL(modelID: String, revision: String, sha256: String) -> URL {
        snapshotURL(modelID: modelID, revision: revision)
            .deletingLastPathComponent()
            .appendingPathComponent("\(revision).macprovider-prefetch.\(sha256)", isDirectory: true)
    }
}

/// Outcome of running Stage 1 probes across every eligible candidate row.
///
/// `benchmarks` contains only feasible probes (rows admitted into eligibility);
/// `diagnostics` contains a modelKey -> reason string for every candidate that
/// returned .infeasible OR was skipped by runtime-status/RAM/tier gates OR failed
/// artifact verification before Stage 1. This is
/// what the SPEC-023 caller emits to stderr + persists into
/// last-recommendation.json so the user can see WHY no eligible paid model was
/// found. Prior to v1.7.5 the .infeasible(reason:nErr:) string was silently
/// dropped, leaving users with `benchmark_id: null` and no root-cause path.
struct BenchmarkOutcomes: Equatable {
    var benchmarks: [String: CandidateBenchmark]
    /// Ordered modelKey -> single-line diagnostic reason. Deterministic key
    /// ordering (see `benchmarks(request:...)` iteration) so persisted JSON is
    /// byte-stable across runs with identical inputs.
    var diagnostics: [String: String]
}

struct PrefetchedModelArtifact: Codable, Equatable {
    let modelKey: String
    let modelID: String
    let modelRevision: String
    let candidateRowIdentity: String
    let path: String
    let sha256: String
    /// SPEC-023-R029: true when this run downloaded the artifact (no copy
    /// existed before) and it now sits at its durable content-addressed path,
    /// so the upgrade can remove it exactly if it is not selected.
    /// Absent in older receipts, which never authorize a removal.
    var downloadedByRun: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case modelKey = "model_key"
        case modelID = "model_id"
        case modelRevision = "model_revision"
        case candidateRowIdentity = "candidate_row_identity"
        case path
        case sha256
        case downloadedByRun = "downloaded_by_run"
    }
}

struct AutotuneArtifactPrefetchReceipt: Codable, Equatable {
    static let currentSchemaVersion = "macprovider.autotune-prefetch-receipt.v1"

    let schemaVersion: String
    let candidateCatalogSHA256: String
    let candidateCatalogVersion: String
    let candidateCatalogPolicyVersion: String
    let artifacts: [PrefetchedModelArtifact]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case candidateCatalogSHA256 = "candidate_catalog_sha256"
        case candidateCatalogVersion = "candidate_catalog_version"
        case candidateCatalogPolicyVersion = "candidate_catalog_policy_version"
        case artifacts
    }

    func write(to url: URL) throws {
        var data = try JSONEncoder.autotunePrefetch.encode(self)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
        guard chmod(url.path, 0o600) == 0 else {
            throw AutotuneRecommendError.invalidArtifact("could not secure prefetch receipt")
        }
    }

    static func load(from url: URL) throws -> Self {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_nlink == 1,
              info.st_mode & (S_IWGRP | S_IWOTH) == 0,
              info.st_size > 0,
              info.st_size <= 65_536
        else {
            throw AutotuneRecommendError.invalidArtifact("prefetch receipt is not a private owned regular file")
        }
        return try JSONDecoder.autotune.decode(Self.self, from: Data(contentsOf: url))
    }

    func validatedArtifacts(
        candidateCatalog: CandidateCatalog,
        candidateCatalogSHA256: String
    ) throws -> [String: PrefetchedModelArtifact] {
        guard schemaVersion == Self.currentSchemaVersion,
              self.candidateCatalogSHA256 == candidateCatalogSHA256,
              candidateCatalogVersion == candidateCatalog.version,
              candidateCatalogPolicyVersion == candidateCatalog.policyVersion,
              !artifacts.isEmpty,
              artifacts.count <= 64
        else {
            throw AutotuneRecommendError.invalidArtifact("prefetch receipt does not match the active signed catalog")
        }
        var validated: [String: PrefetchedModelArtifact] = [:]
        for artifact in artifacts {
            guard validated[artifact.modelKey] == nil,
                  let row = candidateCatalog.rows[artifact.modelKey],
                  row.modelID == artifact.modelID,
                  row.modelRevision == artifact.modelRevision,
                  row.modelSHA256 == artifact.sha256,
                  candidateCatalog.rowIdentity(for: artifact.modelKey) == artifact.candidateRowIdentity,
                  artifact.path.hasPrefix("/"),
                  URL(fileURLWithPath: artifact.path).standardizedFileURL.path == artifact.path
            else {
                throw AutotuneRecommendError.invalidArtifact(
                    "prefetch receipt row no longer matches the active signed catalog"
                )
            }
            validated[artifact.modelKey] = artifact
        }
        return validated
    }
}

struct PrefetchDiagnostic: Equatable {
    let modelID: String
    let reason: String
}

struct ArtifactPrefetchOutcomes: Equatable {
    var artifacts: [PrefetchedModelArtifact]
    var diagnostics: [PrefetchDiagnostic]
    var matchedModelIDs: Set<String>

    var prefetchedModelIDs: Set<String> {
        Set(artifacts.map(\.modelID))
    }
}

struct AutotuneRecommendationBenchmarker {
    var artifactResolver: CachedModelArtifactResolver = CachedModelArtifactResolver()
    var runnerFactory: () throws -> CandidateProviderRunner = { try CandidateProviderRunner() }
    var prober: any Stage1Probing = Stage1Prober()
    var safetySampler: ProbeSafetySampling = SystemProbeSafetySampler()
    var clock: () -> Date = Date.init
    var progress: (String) -> Void = { _ in }
    var probeCache: AutotuneProbeCacheStore? = nil

    /// `modelKeyOrder` sets the download order (rows it omits follow in key
    /// order). Every download keeps the downloader's free-space reserve.
    /// With `removeRunDownloadsOnFailureKeeping` (a model upgrade), an error
    /// that ends the prefetch first removes what this call downloaded, under
    /// the R029 cleanup rules, except the model keys the closure returns.
    /// With `stopAtDiskFloor` (a model upgrade, #2485), a row refused for
    /// free disk space ends the prefetch: the rows already fetched are kept
    /// and no later row is downloaded.
    func prefetchArtifacts(
        candidateCatalog: CandidateCatalog,
        hardware: AutotuneRecommendHardware,
        candidateModelIDs: Set<String>,
        modelKeyOrder: [String] = [],
        removeRunDownloadsOnFailureKeeping: (() -> Set<String>)? = nil,
        stopAtDiskFloor: Bool = false
    ) async throws -> ArtifactPrefetchOutcomes {
        var matchedModelKeysByID: [String: [String]] = [:]
        for modelKey in candidateCatalog.rows.keys.sorted() {
            guard let row = candidateCatalog.rows[modelKey], candidateModelIDs.contains(row.modelID) else {
                continue
            }
            matchedModelKeysByID[row.modelID, default: []].append(modelKey)
        }
        let ambiguousMatches = matchedModelKeysByID
            .filter { $0.value.count > 1 }
            .sorted { $0.key < $1.key }
            .map { modelID, modelKeys in
                "\(modelID) [\(modelKeys.joined(separator: ", "))]"
            }
        guard ambiguousMatches.isEmpty else {
            throw AutotuneRecommendError.invalidArtifact(
                "each prefetch model must match exactly one signed catalog row; duplicate matches: "
                    + ambiguousMatches.joined(separator: "; ")
            )
        }

        var artifacts: [PrefetchedModelArtifact] = []
        var diagnostics: [PrefetchDiagnostic] = []
        var matchedModelIDs = Set<String>()
        var completed = false
        defer {
            if !completed, let keep = removeRunDownloadsOnFailureKeeping {
                AutotuneModelUpgrade.removeUnselectedRunDownloads(
                    artifacts,
                    keepModelKeys: keep(),
                    catalog: candidateCatalog,
                    resolver: artifactResolver
                )
            }
        }
        let ordered = modelKeyOrder.filter { candidateCatalog.rows[$0] != nil }
        let orderedSet = Set(ordered)
        let modelKeys = ordered + candidateCatalog.rows.keys.sorted().filter { !orderedSet.contains($0) }
        var stoppedAtDiskFloor = false
        for modelKey in modelKeys {
            guard let row = candidateCatalog.rows[modelKey], candidateModelIDs.contains(row.modelID) else {
                continue
            }
            matchedModelIDs.insert(row.modelID)
            if let reason = Self.ineligibilityReason(row: row, hardware: hardware) {
                diagnostics.append(PrefetchDiagnostic(modelID: row.modelID, reason: reason))
                continue
            }
            do {
                guard let revision = row.modelRevision,
                      let rowIdentity = candidateCatalog.rowIdentity(for: modelKey)
                else {
                    diagnostics.append(PrefetchDiagnostic(modelID: row.modelID, reason: "missing signed artifact identity"))
                    continue
                }
                // A fresh download lands in the hash-qualified staging
                // snapshot and is adopted into the durable store. It counts
                // as this run's only when no copy existed in any location.
                let staging = row.modelSHA256.map {
                    artifactResolver.prefetchSnapshotURL(modelID: row.modelID, revision: revision, sha256: $0)
                        .standardizedFileURL
                }
                let durable = row.modelSHA256.flatMap {
                    try? artifactResolver.durableStore.artifactURL(modelID: row.modelID, revision: revision, sha256: $0)
                        .standardizedFileURL
                }
                let locations = [staging, durable, artifactResolver.snapshotURL(modelID: row.modelID, revision: revision)]
                var locationInfo = stat()
                let preexisted = staging == nil || durable == nil
                    || locations.contains { $0.map { lstat($0.path, &locationInfo) == 0 } ?? false }
                // Past the floor, a row already on disk is still verified;
                // only a new download is not started.
                if stoppedAtDiskFloor, !preexisted {
                    diagnostics.append(PrefetchDiagnostic(
                        modelID: row.modelID,
                        reason: "not downloaded: an earlier row reached the free disk space floor"
                    ))
                    continue
                }
                let artifact: VerifiedModelArtifact
                do {
                    artifact = try await artifactResolver.prefetchedArtifactPreservingExisting(for: row)
                } catch {
                    // A snapshot this run created that then failed is useless:
                    // remove it rather than leave it consuming disk.
                    if !preexisted, let staging {
                        try? FileManager.default.removeItem(at: staging)
                    }
                    throw error
                }
                artifacts.append(PrefetchedModelArtifact(
                    modelKey: modelKey,
                    modelID: row.modelID,
                    modelRevision: revision,
                    candidateRowIdentity: rowIdentity,
                    path: artifact.modelArgument,
                    sha256: artifact.sha256,
                    downloadedByRun: !preexisted && artifact.modelArgument == durable?.path
                ))
            } catch let error as AutotuneRecommendError {
                guard let reason = error.perCandidateSkipReason else { throw error }
                diagnostics.append(PrefetchDiagnostic(modelID: row.modelID, reason: reason))
                if stopAtDiskFloor, case .insufficientDiskSpace = error {
                    stoppedAtDiskFloor = true
                }
            }
        }
        completed = true
        return ArtifactPrefetchOutcomes(
            artifacts: artifacts,
            diagnostics: diagnostics,
            matchedModelIDs: matchedModelIDs
        )
    }

    func benchmarks(
        request: AutotuneRecommendRequest,
        targetContext: Int,
        gateTTFTMS: Int,
        replicates: Int,
        port: Int,
        interruptFlag: AutotuneInterruptFlag? = nil,
        deadline: Date? = nil,
        candidateModelIDs: Set<String>? = nil,
        prefetchedArtifacts: [String: PrefetchedModelArtifact]? = nil,
        requiredModelKeys: Set<String>? = nil,
        onCandidateDropped: ((String) -> Void)? = nil
    ) async throws -> BenchmarkOutcomes {
        // A receipt-bound run fails closed on a probe failure of a required
        // row: the incumbent of a model upgrade, or the single row of a
        // single-row (#585) receipt. Every other row is dropped with a
        // diagnostic and the run keeps probing (#2485, #2494). nil makes
        // every receipt row required.
        func dropsFailure(_ modelKey: String) -> Bool {
            guard let requiredModelKeys else { return false }
            return !requiredModelKeys.contains(modelKey)
        }
        var results: [String: CandidateBenchmark] = [:]
        var diagnostics: [String: String] = [:]
        var planned: [String] = []
        for modelKey in request.candidateCatalog.rows.keys.sorted() {
            guard let row = request.candidateCatalog.rows[modelKey] else {
                continue
            }
            if let candidateModelIDs, !candidateModelIDs.contains(row.modelID) {
                continue
            }
            if let reason = Self.ineligibilityReason(row: row, hardware: request.hardware) {
                diagnostics[modelKey] = reason
                continue
            }
            planned.append(modelKey)
        }
        let plannedCount = planned.count
        progress("paid-yield: starting \(plannedCount) eligible candidate(s); re-runs reuse cached probes")
        for (index, modelKey) in planned.enumerated() {
            // ARCH-M-1: Between candidates, honor SIGTERM/SIGINT so we don't
            // race into a fresh subprocess spawn after the App has torn the
            // group down. The cascading signal handler will already have sent
            // SIGTERM to any currently-running `serve --no-join` child.
            if interruptFlag?.isSet() == true {
                diagnostics[modelKey] = "interrupted before probe"
                break
            }
            try Self.assertDeadlineActive(deadline)
            guard let row = request.candidateCatalog.rows[modelKey] else {
                continue
            }
            let step = "[\(index + 1)/\(plannedCount)]"
            if let cached = try? reuseCachedProbe(
                modelKey: modelKey,
                row: row,
                request: request,
                prefetchedArtifacts: prefetchedArtifacts,
                deadline: deadline
            ) {
                results[modelKey] = cached
                progress("paid-yield: \(step) reused cached probe for \(row.modelID)")
                continue
            }
            progress("paid-yield: \(step) downloading+benchmarking \(row.modelID) (min_ram \(row.minRAMGB)GB)")
            do {
                let artifact: VerifiedModelArtifact
                if let prefetchedArtifacts {
                    guard let prefetched = prefetchedArtifacts[modelKey] else {
                        throw AutotuneRecommendError.invalidArtifact(
                            "prefetch receipt is missing the selected catalog row \(modelKey)"
                        )
                    }
                    artifact = try artifactResolver.verifiedExistingArtifact(
                        for: row,
                        at: URL(fileURLWithPath: prefetched.path),
                        deadline: deadline
                    )
                    guard artifact.sha256 == prefetched.sha256,
                          artifact.modelArgument == prefetched.path
                    else {
                        throw AutotuneRecommendError.invalidArtifact(
                            "prefetched artifact binding changed for \(modelKey)"
                        )
                    }
                } else {
                    try Self.assertDeadlineActive(deadline)
                    artifact = try await artifactResolver.verifiedArtifact(for: row, deadline: deadline)
                    try Self.assertDeadlineActive(deadline)
                }
                let runner = try runnerFactory()
                // #742 fix: sample the kernel memory-pressure verdict as a
                // SERIES across the probe (~500 ms interval) instead of a single
                // before/after pair, so a sustained-thrash veto can't be tripped
                // (or missed) by one incidental reading. Always take one
                // synchronous sample first so the series is never empty.
                let safetyBuffer = ProbeSafetySampleBuffer()
                safetyBuffer.append(safetySampler.sample())
                let sampler = safetySampler
                let samplingTask = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        if Task.isCancelled { break }
                        safetyBuffer.append(sampler.sample())
                    }
                }
                // Cancel the sampler even if the probe throws.
                defer { samplingTask.cancel() }
                let binding = CandidateArtifactBinding(
                    path: artifact.modelArgument,
                    sha256: artifact.sha256,
                    sizeBytes: artifact.sizeBytes,
                    minRAMGB: row.minRAMGB,
                    catalogModelID: row.modelID
                )
                var probe = try await prober.probe(
                    model: artifact.modelArgument,
                    port: port,
                    runner: runner,
                    targetContext: targetContext,
                    gateTTFTMS: gateTTFTMS,
                    replicates: replicates,
                    artifactBinding: binding,
                    deadline: deadline
                )
                // #2530 item 1.3: the probe's TTFT and TPS are one warm
                // sample, and a miss of the row's bench gate is hard for an
                // automatic switch and keeps the row out of later downloads
                // while the cached probe stays admitted. A miss is measured
                // once more with a fresh provider before it decides; the
                // re-measure replaces it only when it is itself feasible.
                if Self.missesBenchGate(probe, row: row) {
                    progress("paid-yield: \(step) re-measuring \(row.modelID): first probe missed the catalog bench gate")
                    let confirmRunner = try runnerFactory()
                    let confirm = try await prober.probe(
                        model: artifact.modelArgument,
                        port: port,
                        runner: confirmRunner,
                        targetContext: targetContext,
                        gateTTFTMS: gateTTFTMS,
                        replicates: replicates,
                        artifactBinding: binding,
                        deadline: deadline
                    )
                    if case .feasible = confirm {
                        probe = confirm
                    }
                }
                // Round-1 audit fix (MEDIUM): stop the sampler and WAIT for its
                // loop to finish so no in-flight boundary sample races the
                // snapshot, then take one final synchronous sample. This
                // guarantees at least two samples (probe start + end) for even a
                // sub-interval probe, closing the fail-open where a short but
                // genuinely pressured probe could never reach the veto.
                samplingTask.cancel()
                _ = await samplingTask.value
                safetyBuffer.append(sampler.sample())
                let safetySamples = safetyBuffer.snapshot()
                let safety = ProbeSafetyAssessment.assess(samples: safetySamples)
                switch probe {
                case .feasible(let medianTPS, let p95TTFTMS):
                    if let invalidDiagnostic = Self.invalidFeasibleDiagnostic(
                        medianTPS: medianTPS,
                        p95TTFTMS: p95TTFTMS
                    ) {
                        if prefetchedArtifacts != nil, !dropsFailure(modelKey) {
                            throw AutotuneRecommendError.candidateProbeFailed(
                                modelKey: modelKey,
                                reason: invalidDiagnostic
                            )
                        }
                        diagnostics[modelKey] = invalidDiagnostic
                        progress("paid-yield: \(step) skipped \(row.modelID): \(invalidDiagnostic)")
                        if dropsFailure(modelKey) { onCandidateDropped?(modelKey) }
                        continue
                    }
                    let generatedAt = clock()
                    let recorded = CandidateBenchmark(
                        modelKey: modelKey,
                        sustainedTPS: medianTPS,
                        ttftMS: Int(p95TTFTMS.rounded(.up)),
                        swapDetected: safety.swapDetected,
                        thermalThrottleDetected: safety.thermalThrottleDetected,
                        artifactSHA256: artifact.sha256,
                        modelArtifactPath: artifact.modelArgument,
                        modelArtifactSizeBytes: artifact.sizeBytes,
                        modelConfigJSONData: artifact.configJSONData,
                        modelConfigSHA256: artifact.configSHA256,
                        benchmarkID: "spec-023-\(modelKey)-\(Int(generatedAt.timeIntervalSince1970))",
                        generatedAt: generatedAt,
                        candidateCatalogSHA256: request.candidateCatalogSHA256,
                        binaryVersion: request.hardware.binaryVersion,
                        modelID: row.modelID,
                        hardwareIdentityHash: request.hardware.hardwareIdentityHash,
                        candidateRowIdentity: request.candidateCatalog.rowIdentity(for: modelKey) ?? ""
                    )
                    results[modelKey] = recorded
                    probeCache?.store(recorded)
                    Self.appendProbeSafetyTelemetry(
                        modelKey: modelKey,
                        samples: safetySamples,
                        assessment: safety,
                        tps: medianTPS,
                        ttftMS: p95TTFTMS
                    )
                    if safety.swapDetected || safety.thermalThrottleDetected || safety.swapObservedUnderLoad {
                        var flags: [String] = []
                        if safety.swapDetected { flags.append("swap detected") }
                        if safety.thermalThrottleDetected { flags.append("thermal throttle detected") }
                        if safety.swapObservedUnderLoad { flags.append("swap observed under load (advisory)") }
                        diagnostics[modelKey] = "feasible but " + flags.joined(separator: ", ")
                    }
                    progress("paid-yield: \(step) done \(row.modelID) (tps=\(medianTPS.rounded6), ttft=\(recorded.ttftMS)ms)")
                case .infeasible(let reason, let nErr):
                    let diagnostic = "\(reason) (n_err=\(nErr))"
                    if prefetchedArtifacts != nil, !dropsFailure(modelKey) {
                        throw AutotuneRecommendError.candidateProbeFailed(
                            modelKey: modelKey,
                            reason: diagnostic
                        )
                    }
                    diagnostics[modelKey] = diagnostic
                    progress("paid-yield: \(step) skipped \(row.modelID): \(diagnostic)")
                    if dropsFailure(modelKey) { onCandidateDropped?(modelKey) }
                }
            } catch let error as AutotuneRecommendError {
                if prefetchedArtifacts != nil, !dropsFailure(modelKey) {
                    throw error
                }
                if let reason = error.perCandidateSkipReason {
                    diagnostics[modelKey] = reason
                    progress("paid-yield: \(step) skipped \(row.modelID): \(reason)")
                    if dropsFailure(modelKey) { onCandidateDropped?(modelKey) }
                    continue
                }
                throw error
            }
        }
        return BenchmarkOutcomes(benchmarks: results, diagnostics: diagnostics)
    }

    private func reuseCachedProbe(
        modelKey: String,
        row: CandidateCatalog.Row,
        request: AutotuneRecommendRequest,
        prefetchedArtifacts: [String: PrefetchedModelArtifact]?,
        deadline: Date?
    ) throws -> CandidateBenchmark? {
        guard let cached = probeCache?.loadAdmitted(modelKey: modelKey, request: request) else {
            return nil
        }
        if let prefetchedArtifacts {
            guard let prefetched = prefetchedArtifacts[modelKey],
                  prefetched.sha256 == cached.artifactSHA256
            else {
                return nil
            }
        }
        let artifact = try artifactResolver.verifiedExistingArtifact(
            for: row,
            at: URL(fileURLWithPath: cached.modelArtifactPath),
            deadline: deadline
        )
        guard artifact.sha256 == cached.artifactSHA256 else {
            return nil
        }
        var reused = cached
        reused.modelArtifactPath = artifact.modelArgument
        reused.modelArtifactSizeBytes = artifact.sizeBytes
        reused.modelConfigJSONData = artifact.configJSONData
        reused.modelConfigSHA256 = artifact.configSHA256
        return reused
    }

    private static func assertDeadlineActive(_ deadline: Date?) throws {
        guard let deadline else { return }
        guard Date() < deadline else {
            throw AutotuneContextCalibrationError.deadlineExceeded
        }
    }

    private static func ineligibilityReason(
        row: CandidateCatalog.Row,
        hardware: AutotuneRecommendHardware
    ) -> String? {
        if row.runtimeStatus == "blocked" {
            return "catalog row blocked pending migration validation/rate-card rollout"
        }
        if row.minRAMGB > hardware.memoryGB - AutotuneRecommendEngine.safetyMarginGB {
            return "min_ram \(row.minRAMGB)GB exceeds \(hardware.memoryGB)GB - \(AutotuneRecommendEngine.safetyMarginGB)GB safety margin"
        }
        if !hardware.bandwidthTier.satisfies(minimum: row.minBandwidthTier) {
            return "bandwidth tier \(hardware.bandwidthTier.rawValue) below minimum \(row.minBandwidthTier.rawValue)"
        }
        return nil
    }

    /// #2530 item 1.3: a valid feasible probe whose TPS is below the row's
    /// hard gate (or runtime SLA floor for unmeasured advisory rows) or whose
    /// TTFT, recorded as `ttftMS`, is above its ceiling. Infeasible and invalid
    /// probes are not gate misses.
    static func missesBenchGate(_ probe: Stage1ProbeResult, row: CandidateCatalog.Row) -> Bool {
        guard case let .feasible(medianTPS, p95TTFTMS) = probe,
              invalidFeasibleDiagnostic(medianTPS: medianTPS, p95TTFTMS: p95TTFTMS) == nil
        else { return false }
        if AutotuneModelUpgrade.unmeasuredBenchGateProvenanceSources.contains(row.benchGate.provenance.source) {
            return medianTPS < AutotuneModelUpgrade.unmeasuredSLAFloorMinSustainedTPS
                || Int(p95TTFTMS.rounded(.up)) > AutotuneModelUpgrade.unmeasuredSLAFloorMax4KTTFTMS
        }
        return medianTPS < row.benchGate.minSustainedTPS
            || Int(p95TTFTMS.rounded(.up)) > row.benchGate.max4KTTFTMS
    }

    private static func invalidFeasibleDiagnostic(
        medianTPS: Double,
        p95TTFTMS: Double
    ) -> String? {
        guard medianTPS.isFinite, medianTPS > 0 else {
            return "Stage 1 probe produced invalid feasible throughput \(diagnosticNumber(medianTPS))"
        }
        guard p95TTFTMS.isFinite, p95TTFTMS >= 0, p95TTFTMS <= Double(Int32.max) else {
            return "Stage 1 probe produced invalid feasible TTFT \(diagnosticNumber(p95TTFTMS))ms"
        }
        return nil
    }

    /// #742 fix: local-only telemetry for later memory-pressure threshold
    /// calibration. One line per probed candidate into the existing autotune log
    /// directory. Best-effort — never affects recommendation output — and adds
    /// NO wire/coordinator/evidence field.
    static func appendProbeSafetyTelemetry(
        modelKey: String,
        samples: [ProbeSafetySample],
        assessment: ProbeSafetyAssessment,
        tps: Double,
        ttftMS: Double
    ) {
        let levels = samples.map(\.pressureLevel)
        let normal = levels.filter { $0 == .normal }.count
        let warning = levels.filter { $0 == .warning }.count
        let critical = levels.filter { $0 == .critical }.count
        let unknown = levels.filter { $0 == .unknown }.count
        let line = "probe-safety model=\(modelKey) samples=\(levels.count)"
            + " normal=\(normal) warning=\(warning) critical=\(critical) unknown=\(unknown)"
            + " swap_detected=\(assessment.swapDetected)"
            + " swap_observed_under_load=\(assessment.swapObservedUnderLoad)"
            + " tps=\(diagnosticNumber(tps)) ttft_ms=\(diagnosticNumber(ttftMS))"
        let dir = CandidateProviderRunner.defaultLogDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("probe-safety.log")
        // Round-1 audit fix (LOW): cap the local log so repeated recommendation
        // runs can't exhaust the cache/home volume. Rotate to a single .1 backup
        // once the active log passes ~5 MiB.
        let sizeCapBytes = 5 * 1024 * 1024
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > sizeCapBytes {
            let rotated = dir.appendingPathComponent("probe-safety.log.1")
            try? FileManager.default.removeItem(at: rotated)
            try? FileManager.default.moveItem(at: url, to: rotated)
        }
        let stamped = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        guard let data = stamped.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    private static func diagnosticNumber(_ value: Double) -> String {
        if value.isNaN {
            return "nan"
        }
        if value == .infinity {
            return "infinity"
        }
        if value == -.infinity {
            return "-infinity"
        }
        return value.jsonNumber
    }
}

enum ModelArtifactVerifier {
    struct CanonicalArtifactInspection {
        var sha256: String
        var scopedSHA256: String?
        var sizeBytes: Int
        var configJSONData: Data?
        var configSHA256: String?
        /// Every hashed file, sorted by relative path (the manifest order).
        var files: [CanonicalFileRecord] = []
    }

    /// The open file's identity, taken by fstat on the fd that was hashed.
    /// ctime is kept as well: resetting mtime with utimes moves ctime.
    struct FileIdentity: Equatable, Sendable {
        var device: Int64
        var inode: UInt64
        var size: Int64
        var mtimeNanoseconds: Int64
        var ctimeNanoseconds: Int64

        init(_ st: stat) {
            device = Int64(st.st_dev)
            inode = UInt64(st.st_ino)
            size = Int64(st.st_size)
            mtimeNanoseconds = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
            ctimeNanoseconds = Int64(st.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(st.st_ctimespec.tv_nsec)
        }
    }

    struct CanonicalFileRecord: Equatable, Sendable {
        var relativePath: String
        var size: UInt64
        var sha256: String
        var identity: FileIdentity
    }

    private struct FileHashResult {
        var size: UInt64
        var sha256: String
        var capturedData: Data?
        var identity: FileIdentity
        /// True when mtime or ctime lies within 1 ms of (or after) the wall
        /// time the hash finished: a later write could keep the same stamps.
        var racyClean: Bool
    }

    /// Per-file records of inspections made with `recordForReuse`, keyed by
    /// the resolved root path. Later start-up steps reuse them only after a
    /// fresh stat of every file matches the recorded identity.
    private final class InspectionRecordStore: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [String: [CanonicalFileRecord]] = [:]

        func set(_ files: [CanonicalFileRecord], for root: String) {
            lock.lock(); defer { lock.unlock() }
            records[root] = files
        }

        func snapshot() -> [String: [CanonicalFileRecord]] {
            lock.lock(); defer { lock.unlock() }
            return records
        }
    }

    private static let recordStore = InspectionRecordStore()

    static let defaultHashConcurrency = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))

    static func canonicalArtifactHash(directory: URL, deadline: Date? = nil) throws -> String {
        try inspectCanonicalArtifact(directory: directory, deadline: deadline).sha256
    }

    /// The canonical manifest digest over `files` (paths relative to the root
    /// being hashed). The single place the manifest text is formed.
    static func canonicalHash(of files: [CanonicalFileRecord]) -> String {
        let manifest = files.sorted { $0.relativePath < $1.relativePath }
            .map { "\($0.relativePath)\n\($0.size)\n\($0.sha256)\n" }
            .joined()
        return Data(SHA256.hash(data: Data(manifest.utf8))).hexLower
    }

    static func logStartupPhase(_ phase: String, since start: ContinuousClock.Instant, detail: String = "") {
        let elapsed = (ContinuousClock.now - start).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        FileHandle.standardError.write(Data("event=startup_phase phase=\(phase) ms=\(ms)\(detail)\n".utf8))
    }

    /// Recorded files for `directory`: the record of that root, or the
    /// subtree of the nearest recorded ancestor with paths made relative to
    /// `directory`. Nil when nothing was recorded or the subtree is empty.
    static func recordedFiles(forDirectory directory: URL) -> [CanonicalFileRecord]? {
        let path = directory.resolvingSymlinksInPath().path
        let records = recordStore.snapshot()
        if let exact = records[path] { return exact }
        guard let root = records.keys.filter({ path.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }),
              let all = records[root]
        else { return nil }
        let prefix = String(path.dropFirst(root.count + 1)) + "/"
        let scoped = all.compactMap { record -> CanonicalFileRecord? in
            guard record.relativePath.hasPrefix(prefix) else { return nil }
            var copy = record
            copy.relativePath = String(record.relativePath.dropFirst(prefix.count))
            return copy
        }
        return scoped.isEmpty ? nil : scoped
    }

    /// The recorded files for `directory` if a fresh lstat of its whole tree
    /// shows exactly the recorded files with unchanged identities; nil (the
    /// caller re-hashes) on any missing, extra or changed file.
    static func identityVerifiedRecordedFiles(directory: URL) -> [CanonicalFileRecord]? {
        guard isLocalAPFS(directory),
              let recorded = recordedFiles(forDirectory: directory),
              treeMatches(recorded, directory: directory)
        else { return nil }
        return recorded
    }

    /// True when a fresh lstat of `directory` shows exactly `files`, each with
    /// the identity it had when it was hashed.
    static func treeMatches(_ files: [CanonicalFileRecord], directory: URL) -> Bool {
        guard let current = try? currentFileIdentities(directory: directory), current.count == files.count else {
            return false
        }
        return files.allSatisfy { current[$0.relativePath] == $0.identity }
    }

    /// Test seam: replaces the filesystem check so tests can force a refusal.
    nonisolated(unsafe) static var localAPFSCheckOverride: ((URL) -> Bool)?

    /// Identity reuse is sound only on a local APFS volume (fine timestamps,
    /// no remote or network-mapped files).
    private static func isLocalAPFS(_ directory: URL) -> Bool {
        if let override = localAPFSCheckOverride { return override(directory) }
        var fs = statfs()
        guard statfs(directory.path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        return withUnsafePointer(to: &fs.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
        } == "apfs"
    }

    private static func currentFileIdentities(directory: URL) throws -> [String: FileIdentity] {
        var root = stat()
        guard lstat(directory.path, &root) == 0, (root.st_mode & S_IFMT) == S_IFDIR,
              let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: [])
        else {
            throw AutotuneRecommendError.invalidArtifact("cannot enumerate")
        }
        let basePath = directory.resolvingSymlinksInPath().path
        var identities: [String: FileIdentity] = [:]
        for case let url as URL in enumerator {
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(basePath + "/") else {
                throw AutotuneRecommendError.invalidArtifact("path escape")
            }
            let rel = String(path.dropFirst(basePath.count + 1))
            try ModelArtifactRelativePathPolicy.validate(rel)
            var statbuf = stat()
            guard lstat(url.path, &statbuf) == 0 else {
                throw AutotuneRecommendError.invalidArtifact("lstat")
            }
            if (statbuf.st_mode & S_IFMT) == S_IFDIR { continue }
            guard (statbuf.st_mode & S_IFMT) == S_IFREG, statbuf.st_nlink <= 1 else {
                throw AutotuneRecommendError.invalidArtifact("non-regular")
            }
            identities[rel] = FileIdentity(statbuf)
        }
        return identities
    }

    static func inspectCanonicalArtifact(
        directory: URL,
        deadline: Date? = nil,
        scopedSubdirectory: String? = nil,
        recordForReuse: Bool = false,
        hashConcurrency: Int = defaultHashConcurrency
    ) throws -> CanonicalArtifactInspection {
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        let fm = FileManager.default
        var root = stat()
        guard lstat(directory.path, &root) == 0,
              (root.st_mode & S_IFMT) == S_IFDIR
        else {
            throw AutotuneRecommendError.invalidArtifact("root is not a directory")
        }
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: []) else {
            throw AutotuneRecommendError.invalidArtifact("cannot enumerate")
        }
        let basePath = directory.resolvingSymlinksInPath().path
        var candidates: [(url: URL, rel: String)] = []
        for case let url as URL in enumerator {
            try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(basePath + "/") else {
                throw AutotuneRecommendError.invalidArtifact("path escape \(url.lastPathComponent)")
            }
            let rel = String(path.dropFirst(basePath.count + 1))
            try ModelArtifactRelativePathPolicy.validate(rel)
            var statbuf = stat()
            guard lstat(url.path, &statbuf) == 0 else {
                throw AutotuneRecommendError.invalidArtifact("lstat \(rel)")
            }
            if (statbuf.st_mode & S_IFMT) == S_IFLNK {
                throw AutotuneRecommendError.invalidArtifact("symlink \(rel)")
            }
            if (statbuf.st_mode & S_IFMT) == S_IFDIR {
                continue
            }
            guard (statbuf.st_mode & S_IFMT) == S_IFREG else {
                throw AutotuneRecommendError.invalidArtifact("non-regular \(rel)")
            }
            guard statbuf.st_nlink <= 1 else {
                throw AutotuneRecommendError.invalidArtifact("hardlink \(rel)")
            }
            candidates.append((url, rel))
        }
        let hashes = try hashFilesConcurrently(candidates, deadline: deadline, concurrency: hashConcurrency)
        let fileHashes = hashes
        var records: [CanonicalFileRecord] = []
        var totalSize: UInt64 = 0
        var configJSONData: Data?
        var configSHA256: String?
        for (candidate, fileHash) in zip(candidates, hashes) {
            if candidate.rel == "config.json" {
                configJSONData = fileHash.capturedData
                configSHA256 = fileHash.sha256
            }
            let summed = totalSize.addingReportingOverflow(fileHash.size)
            guard !summed.overflow else {
                throw AutotuneRecommendError.invalidArtifact("artifact size exceeds supported range")
            }
            totalSize = summed.partialValue
            records.append(CanonicalFileRecord(
                relativePath: candidate.rel, size: fileHash.size, sha256: fileHash.sha256, identity: fileHash.identity))
        }
        guard totalSize <= UInt64(Int.max) else {
            throw AutotuneRecommendError.invalidArtifact("artifact size exceeds supported range")
        }
        records.sort { $0.relativePath < $1.relativePath }
        let scopedSHA256 = scopedSubdirectory.map { scope in
            let prefix = scope + "/"
            return canonicalHash(of: records.compactMap { record -> CanonicalFileRecord? in
                guard record.relativePath.hasPrefix(prefix) else { return nil }
                var copy = record
                copy.relativePath = String(record.relativePath.dropFirst(prefix.count))
                return copy
            })
        }
        if recordForReuse, !fileHashes.contains(where: \.racyClean) {
            recordStore.set(records, for: basePath)
        }
        return CanonicalArtifactInspection(
            sha256: canonicalHash(of: records),
            scopedSHA256: scopedSHA256,
            sizeBytes: Int(totalSize),
            configJSONData: configJSONData,
            configSHA256: configSHA256,
            files: records
        )
    }

    private static func hashFilesConcurrently(
        _ candidates: [(url: URL, rel: String)],
        deadline: Date?,
        concurrency: Int
    ) throws -> [FileHashResult] {
        try concurrentMap(candidates, concurrency: concurrency) { candidate in
            try hashFile(at: candidate.url, captureData: candidate.rel == "config.json", deadline: deadline)
        }
    }

    private final class ConcurrentMapState<Output>: @unchecked Sendable {
        let lock = NSLock()
        var next = 0
        var results: [Output?]
        var firstError: (index: Int, error: Error)?
        init(count: Int) { results = Array(repeating: nil, count: count) }
    }

    /// Runs `transform` over `inputs` on up to `concurrency` threads and
    /// returns the results in input order. Work is handed out in index order,
    /// so when an input fails every lower-indexed one has already started; the
    /// error thrown is the lowest-indexed one, the same input a serial pass
    /// would have stopped on.
    static func concurrentMap<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        concurrency: Int = defaultHashConcurrency,
        _ transform: @Sendable (Input) throws -> Output
    ) throws -> [Output] {
        let state = ConcurrentMapState<Output>(count: inputs.count)
        let workers = max(1, min(concurrency, inputs.count))
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while true {
                state.lock.lock()
                guard state.firstError == nil, state.next < inputs.count else {
                    state.lock.unlock()
                    return
                }
                let index = state.next
                state.next += 1
                state.lock.unlock()
                do {
                    let result = try transform(inputs[index])
                    state.lock.lock()
                    state.results[index] = result
                    state.lock.unlock()
                } catch {
                    state.lock.lock()
                    if state.firstError.map({ index < $0.index }) ?? true {
                        state.firstError = (index, error)
                    }
                    state.lock.unlock()
                }
            }
        }
        if let firstError = state.firstError {
            throw firstError.error
        }
        return state.results.map { $0! }
    }

    private static func hashFile(at url: URL, captureData: Bool, deadline: Date?) throws -> FileHashResult {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw AutotuneRecommendError.invalidArtifact("open \(url.lastPathComponent)")
        }
        defer { Darwin.close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0,
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_nlink <= 1
        else {
            throw AutotuneRecommendError.invalidArtifact("not a regular single-link file \(url.lastPathComponent)")
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
        var size: UInt64 = 0
        var capturedData = captureData ? Data() : nil
        while true {
            try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw AutotuneRecommendError.invalidArtifact("read \(url.lastPathComponent)")
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw[0..<count]))
            }
            size += UInt64(count)
            if captureData { capturedData?.append(contentsOf: buffer[0..<count]) }
        }
        try HuggingFaceSnapshotDownloader.assertDeadlineActive(deadline)
        var closed = stat()
        guard fstat(fd, &closed) == 0,
              closed.st_dev == opened.st_dev,
              closed.st_ino == opened.st_ino,
              closed.st_size == opened.st_size,
              UInt64(closed.st_size) == size,
              FileIdentity(closed) == FileIdentity(opened)
        else {
            throw AutotuneRecommendError.invalidArtifact("file changed while hashing \(url.lastPathComponent)")
        }
        var closeTime = timespec()
        clock_gettime(CLOCK_REALTIME, &closeTime)
        let closeNanoseconds = Int64(closeTime.tv_sec) * 1_000_000_000 + Int64(closeTime.tv_nsec)
        return FileHashResult(
            size: size,
            sha256: Data(hasher.finalize()).hexLower,
            capturedData: capturedData,
            identity: FileIdentity(closed),
            racyClean: closeNanoseconds - max(FileIdentity(closed).mtimeNanoseconds, FileIdentity(closed).ctimeNanoseconds) <= 1_000_000
        )
    }
}

extension ISO8601DateFormatter {
    static var autotuneInternet: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }
}

private extension JSONDecoder {
    static let autotune: JSONDecoder = JSONDecoder()
}

private extension JSONEncoder {
    static var autotunePrefetch: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private extension Data {
    var hexLower: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

private extension Double {
    var rounded6: Double {
        (self * 1_000_000).rounded() / 1_000_000
    }

    var jsonNumber: String {
        if isFinite {
            return String(format: "%.6f", self).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        }
        return "0"
    }

    var canonicalProjectionJSONNumber: String {
        if isFinite {
            if rounded() == self, self >= Double(Int64.min), self <= Double(Int64.max) {
                return String(Int64(self))
            }
            return String(format: "%.15f", self).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        }
        return "0"
    }
}

private extension String {
    var jsonEscaped: String {
        let data = try! JSONSerialization.data(withJSONObject: [self], options: [])
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    func prefixString(_ count: Int) -> String {
        String(prefix(count))
    }
}
