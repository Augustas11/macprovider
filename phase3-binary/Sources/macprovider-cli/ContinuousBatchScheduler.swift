import Foundation
import CryptoKit
import MLXLMCommon
import MacProviderCore
#if canImport(Darwin)
import Darwin
#endif

struct NativeMTPRoundSystemMemorySample: Sendable, Equatable {
    let availableBytes: Int
    let physicalBytes: Int
}

struct NativeMTPRoundSystemMemoryProbe: Sendable, Equatable {
    let identity: String
    private let sampleProvider: @Sendable () -> NativeMTPRoundSystemMemorySample?

    init(
        identity: String = "system",
        sampleProvider: @escaping @Sendable () -> NativeMTPRoundSystemMemorySample?
    ) {
        self.identity = identity
        self.sampleProvider = sampleProvider
    }

    func sample() -> NativeMTPRoundSystemMemorySample? {
        sampleProvider()
    }

    static let system = NativeMTPRoundSystemMemoryProbe {
        Self.systemSample()
    }

    static func == (lhs: NativeMTPRoundSystemMemoryProbe, rhs: NativeMTPRoundSystemMemoryProbe) -> Bool {
        lhs.identity == rhs.identity
    }

    private static func systemSample() -> NativeMTPRoundSystemMemorySample? {
#if canImport(Darwin)
        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS, pageSize > 0 else {
            return nil
        }
        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard status == KERN_SUCCESS else {
            return nil
        }
        let pages = UInt64(statistics.free_count)
            + UInt64(statistics.inactive_count)
            + UInt64(statistics.purgeable_count)
        let pageBytes = UInt64(pageSize)
        let (available, availableOverflow) = pages.multipliedReportingOverflow(by: pageBytes)
        guard !availableOverflow, available <= UInt64(Int.max) else {
            return nil
        }
        let physical = min(ProcessInfo.processInfo.physicalMemory, UInt64(Int.max))
        return NativeMTPRoundSystemMemorySample(
            availableBytes: Int(available),
            physicalBytes: Int(physical)
        )
#else
        return nil
#endif
    }
}

enum ContinuousBatchSchedulerTerminalStatus: String, Sendable, Equatable {
    case stop
    case length
    case cancelled
    case requestFailed
    case batchFailed
    case rejected
}

enum ContinuousBatchSchedulerDiagnostic: String, Sendable, Equatable {
    case accepted
    case backpressureRejected = "backpressure_rejected"
    case batchForwardFailed = "batch_forward_failed"
    case cancelled
    case decodeFirstStep = "decode_first_step"
    case drained
    case forcedDrainStarted = "forced_drain_started"
    case joinedDecode = "joined_decode"
    case localCapabilityMissing = "local_capability_missing"
    case localPreparationFailed = "local_preparation_failed"
    case localExtensionFailed = "local_extension_failed"
    case extensionSuspended = "extension_suspended"
    case rowPreempted = "row_preempted"
    case memoryLimitDeferred = "memory_limit_deferred"
    case memoryLimitIdleAdmitted = "memory_limit_idle_admitted"
    case cleanupFailed = "cleanup_failed"
    case poolCapacityRejected = "pool_capacity_rejected"
    case prefillFailed = "prefill_failed"
    case promptHeadroomReserved = "prompt_headroom_reserved"
    case queueWaitTimedOut = "queue_wait_timed_out"
    case stickyCacheUnsupported = "sticky_cache_unsupported"
    case stopped
}

struct ContinuousBatchSchedulerSnapshot: Sendable, Equatable {
    let modelID: String
    let modelSHA256: String
    let weightsGeneration: Int
}

/// Which prefill chunks may share one forward with other rows.
///
/// A grouped prefill forward must give every row the kernels it would get
/// alone; otherwise a row's numerics depend on its batch neighbours. A shared
/// prefill feeds `[rows, chunk]` tokens, and every quantized projection
/// flattens that to `M = rows x chunk` (`QuantizedMatmul::eval_gpu`,
/// `mlx/backend/metal/quantized.cpp`, MLX core fork `v0.32.4-macprovider.4`):
/// `M < vector_limit` takes `qmv` (or `qmv_quad` at K 64/128), else `qmm`,
/// with `vector_limit = get_qmv_batch_limit(K, N, device)` for transposed
/// weights and 4 otherwise. Within each route a row's result does not depend
/// on M (the fork removed `qmv_wide` and `qmm_splitk`), but a chunk below
/// `vector_limit` takes `qmv` alone and `qmm` beside a neighbour. So every
/// chunk that co-batches must be at least the largest `vector_limit` of any
/// projection: `get_qmv_batch_limit` returns at most 33 for any shape and
/// device (`quantizedMatmulVectorLimitBound`), which also keeps grouped
/// chunks off the M-dependent `gemv_wide` and `sdpa_vector` routes.
///
/// Sorted-gather MoE expert projections add a second bound:
/// `GatherQMM::eval_gpu` takes `gather_qmm_rhs` when `M == 1`, `B >= 16`, the
/// gather is right-sorted and `B / E >= 4` (B = expert selections in the
/// call, E = experts), else `gather_qmv`. mlx-swift-lm's `SwitchGLU` (fork
/// `3.32.3-macprovider.9.4`) sorts, and Qwen3.5 then takes the direct weighted
/// reduction, once a call carries 64 selections. A grouped call carries the
/// selections of every row (A3B, 256 experts, top-8: a 32-127-token chunk
/// takes `gather_qmv` alone, `gather_qmm_rhs` beside a second row). The fused
/// Qwen3.5 MoE kernels select per row (at most 7 tokens per row) and are
/// batch invariant, so they need no bound of their own.
///
/// A chunk co-batches only when it already takes every grouped route by
/// itself; any other chunk prefills alone. Unquantized matmuls are not
/// covered: steel GEMM picks split-K partitions from M, so a model whose
/// configuration does not declare quantization, or excludes a layer from it,
/// never groups.
struct ContinuousBatchPrefillGroupingRule: Sendable, Equatable {
    /// Smallest chunk (tokens per row) that may share a prefill forward.
    let minimumGroupedChunkTokens: Int

    /// No neighbour-dependent route: test backends that run no MLX kernels.
    static let unconstrained = ContinuousBatchPrefillGroupingRule(minimumGroupedChunkTokens: 1)
    /// Fail safe: every chunk prefills alone (unreadable or unquantized
    /// configuration, MoE with unreadable expert counts).
    static let ungrouped = ContinuousBatchPrefillGroupingRule(minimumGroupedChunkTokens: Int.max)

    /// Maximum of `get_qmv_batch_limit` over every branch (architecture
    /// generation, device class, K and N) in the core fork. A chunk this long
    /// takes `qmm` alone for every quantized projection of any shape.
    static let quantizedMatmulVectorLimitBound = 33
    /// A dense quantized model: only the `qmv`/`qmm` bound applies.
    static let denseQuantized = ContinuousBatchPrefillGroupingRule(
        minimumGroupedChunkTokens: quantizedMatmulVectorLimitBound
    )

    // `GatherQMM` `gather_qmm_rhs` bounds and the `SwitchGLU` sort bound.
    static let gatherQMMRHSMinimumSelections = 16
    static let gatherQMMRHSMinimumSelectionsPerExpert = 4
    static let switchGLUSortMinimumSelections = 64

    /// An MoE model: the sorted-gather bound, and never below the bound its
    /// dense projections (attention, shared expert, router) need.
    static func sortedGatherMoE(numExperts: Int, topK: Int) -> ContinuousBatchPrefillGroupingRule {
        guard numExperts > 0, topK > 0 else { return .ungrouped }
        let (perExpert, overflow) = numExperts.multipliedReportingOverflow(
            by: gatherQMMRHSMinimumSelectionsPerExpert
        )
        guard !overflow else { return .ungrouped }
        let selections = max(gatherQMMRHSMinimumSelections, switchGLUSortMinimumSelections, perExpert)
        return ContinuousBatchPrefillGroupingRule(
            minimumGroupedChunkTokens: max(
                (selections + topK - 1) / topK,
                quantizedMatmulVectorLimitBound
            )
        )
    }

    /// Derives the rule from the loaded model's `config.json` (top level or
    /// `text_config`). A configuration that cannot be read, declares no
    /// `quantization` (or `quantization_config`) object, or excludes a layer
    /// from quantization is `.ungrouped`; so is a model that reads as MoE
    /// without both an expert count and a top-k.
    static func fromModelConfiguration(_ data: Data?, modelID: String?) -> ContinuousBatchPrefillGroupingRule {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .ungrouped }
        let scopes = [root] + ((root["text_config"] as? [String: Any]).map { [$0] } ?? [])
        let quantization = scopes.flatMap { scope in
            ["quantization", "quantization_config"].compactMap { scope[$0] as? [String: Any] }
        }
        let excludesLayer = quantization.contains { entries in
            entries.values.contains { value in (value as? NSNumber).map(Self.isFalse) ?? false }
        }
        guard !quantization.isEmpty, !excludesLayer else { return .ungrouped }
        func integer(_ keys: [String]) -> Int? {
            for scope in scopes {
                for key in keys {
                    if let value = scope[key] as? NSNumber, !(value is Bool) { return value.intValue }
                }
            }
            return nil
        }
        let numExperts = integer(["num_experts", "n_routed_experts", "num_local_experts"])
        let topK = integer(["num_experts_per_tok", "experts_per_token", "top_k_experts"])
        if let numExperts, numExperts > 1 {
            guard let topK else { return .ungrouped }
            return sortedGatherMoE(numExperts: numExperts, topK: topK)
        }
        var labels: [String] = modelID.map { [$0] } ?? []
        for scope in scopes {
            if let modelType = scope["model_type"] as? String { labels.append(modelType) }
            if let architectures = scope["architectures"] as? [String] { labels.append(contentsOf: architectures) }
        }
        let looksLikeMoE = labels.contains { $0.localizedCaseInsensitiveContains("moe") }
            || topK != nil
            || integer(["moe_intermediate_size"]) != nil
        return looksLikeMoE ? .ungrouped : .denseQuantized
    }

    /// A JSON `false` (a per-layer "do not quantize" entry).
    private static func isFalse(_ value: NSNumber) -> Bool {
        CFGetTypeID(value) == CFBooleanGetTypeID() && !value.boolValue
    }

    func allowsGrouping(chunkTokens: Int) -> Bool {
        chunkTokens >= minimumGroupedChunkTokens
    }
}

/// Decode carries one token per row, so every quantized projection of a
/// decode forward multiplies `M` = decode rows. `QuantizedMatmul` takes `qmv`
/// below `get_qmv_batch_limit(K, N, device)` and `qmm` at or above it, so a
/// row decoded beside enough neighbours would switch kernels and reduction
/// order. A decode forward carries at most `vector limit - 1` rows, where the
/// limit is the smallest `get_qmv_batch_limit` of the device over every K and
/// N (core `v0.32.4-macprovider.4`, `mlx/backend/metal/quantized.cpp`). The
/// smallest value belongs to the K or N above 4096 branch, which every served
/// model reaches through its output head. M3 Ultra: 12, so 11 rows; M1 Pro
/// (`g13s`): 7, so 6 rows; other M1/M2 non-Ultra: 6, so 5 rows; M3-M5
/// non-Ultra: 13, so 12 rows.
enum ContinuousBatchDecodeRouteBound {
    /// Port of core `get_qmv_batch_limit` for transposed quantized weights.
    /// `architecture` is the Metal architecture name (`applegpu_g15d`), or
    /// `MLX_METAL_GPU_ARCH` when set, exactly what core reads.
    static func quantizedMatmulVectorLimit(inputDims: Int, outputDims: Int, architecture: String) -> Int {
        let bytes = Array(architecture.utf8)
        func digit(_ index: Int) -> Int {
            guard index >= 0, index < bytes.count else { return 0 }
            let value = Int(bytes[index]) - 48
            return (0 ..< 10).contains(value) ? value : 0
        }
        let generation = bytes.count >= 3 ? digit(bytes.count - 3) * 10 + digit(bytes.count - 2) : 0
        let isUltra = bytes.last == UInt8(ascii: "d")
        let small = inputDims <= 2048 && outputDims <= 2048
        let medium = inputDims <= 4096 && outputDims <= 4096
        if generation >= 17 && !isUltra {
            return small ? 33 : (medium ? 25 : 13)
        } else if generation >= 15 && !isUltra {
            return small ? 13 : (medium ? 15 : 13)
        } else if generation >= 13 {
            let large = generation == 13 && bytes.last == UInt8(ascii: "s") ? 7 : 6
            return isUltra ? (small ? 32 : (medium ? 18 : 12)) : (small ? 14 : (medium ? 10 : large))
        } else {
            return isUltra ? (small ? 32 : (medium ? 18 : 12)) : (small ? 18 : (medium ? 12 : 10))
        }
    }

    /// Smallest vector limit of the device over every K and N.
    static func smallestQuantizedMatmulVectorLimit(architecture: String) -> Int {
        [2048, 4096, 8192].map {
            quantizedMatmulVectorLimit(inputDims: $0, outputDims: $0, architecture: architecture)
        }.min() ?? 1
    }

    static func maxDecodeRowsPerForward(architecture: String) -> Int {
        max(1, smallestQuantizedMatmulVectorLimit(architecture: architecture) - 1)
    }
}

struct ContinuousBatchSchedulerConfiguration: Sendable, Equatable {
    let descriptor: PagedKVDescriptor
    let tuple: ContinuousBatchingRequestedTuple
    let moePromotionEvidenceAvailable: Bool
    let maxActiveRows: Int
    let queueLimit: Int
    let decodeHeadroomTokens: Int
    let maxPrefillRowsPerIteration: Int
    let prefillGrouping: ContinuousBatchPrefillGroupingRule
    let maxPrefillTokensPerIteration: Int
    let maxPromptChunkTokens: Int
    /// Chunk the idle prefill cohort (`prefillTurnTokenBudget`) is sized by
    /// when below the prompt chunk; nil sizes it by the prompt chunk. Never
    /// changes a row's chunks (SPEC-038 FR-CB2, hybrid Qwen MoE: 512).
    let idlePrefillCohortChunkTokens: Int?
    /// Fixed per-row reference partition, independent of generic token budgets.
    let referencePrefillStepSize: Int?
    /// Prefill each row in chunks of exactly the chunk limit from its cursor
    /// (the serial path's legacy-remainder stride) instead of balanced
    /// chunks. A MiniMax M3 chunk that crosses the block-selection threshold
    /// selects blocks for every query in it (as does a Qwen4-Exp chunk past
    /// its QSA `indexer_budget`), so where a chunk starts changes the row's
    /// numerics; the serial stride keeps its partition the serial one.
    let serialPrefillStride: Bool
    /// With `serialPrefillStride`: the stride covers every prompt token but
    /// the last, which prefills alone, as a model that reserves the logits
    /// position in its serial `prepare` does (Inkling 2: 512-token strides
    /// over `prompt[..<n-1]`, then the last token as the first decode step).
    /// Chunk boundaries change the row's floating-point result, so a CB row
    /// matches the serial run token for token only on the serial partition
    /// (#2505: a 1500-token row on balanced 3 x 500 chunks diverged at token 3).
    let serialPrefillReservesLastToken: Bool
    /// Wide prefill (#2451): with no row decoding, a prompt row's forward may
    /// cover up to this many tokens of its consecutive balanced chunks, which
    /// the backend then runs as one forward with each chunk an exact slice
    /// (`ContinuousBatchPrefillInput.prefillSliceTokens`): the row's chunk
    /// partition, and so its numerics, stay the balanced one. Nil: off. Only
    /// a backend whose model runs the slices bit-identically sets it
    /// (`glm5_next`, `ModelRuntime.schedulerWidePrefillChunkTokens`).
    let widePrefillChunkTokens: Int?
    /// The decode time-share, the wide-forward time bound and the preparation
    /// hold (SPEC-038 FR-CB2). Set only for GLM pagedMLA (`glm5_next`,
    /// `ModelRuntime.schedulerPrefillTimeShare`), the one family they were
    /// measured on; every other family schedules prefill and decode as before.
    let prefillTimeShare: Bool
    /// Whether one prefill group may hold rows at different prompt offsets
    /// (SPEC-038 FR-CB2 ragged shared prefill). Set only when the backend runs
    /// that shape in one forward (`PagedKVSharedForwardBackend
    /// .supportsRaggedPrefillOffsets`); otherwise a ragged group would only
    /// run serially inside one iteration and stall decode for longer.
    let allowsRaggedPrefillOffsets: Bool
    /// Whether a native-MTP prompt row may join a ragged prefill group
    /// (SPEC-038 v0.3.24 FR-CB2). Set for a backend whose grouped rows prefill
    /// alone, or for an explicitly admitted family whose shared target
    /// forward and per-row drafter seeding support different offsets.
    let nativeMTPPromptRowsJoinRaggedPrefill: Bool
    /// Prompt columns the backend's native-MTP drafter prefills: the last
    /// this many (SPEC-048, GLM-5-Next head), or nil for the whole prompt.
    /// Prompt chunks wholly before that window skip drafter work.
    let nativeMTPDrafterPromptWindow: Int?
    let drainTimeoutNanoseconds: UInt64
    let drainCancellationGraceNanoseconds: UInt64
    let terminalResultLimit: Int
    let dedupeTombstoneLimit: Int
    let duplicateWaiterLimit: Int
    let tokenDeliveryBufferLimit: Int
    let tokenDeliveryTaskLimit: Int
    let tokenDeliveryTimeoutNanoseconds: UInt64
    /// Bounded admission wait. A request that has not reached a slot within
    /// this window is rejected pre-admission with `.queueWaitTimedOut` rather
    /// than waiting forever behind a saturated batch. `0` disables the bound.
    let queueWaitTimeoutNanoseconds: UInt64
    let diagnosticLimit: Int
    let vocabularySize: Int
    let maxRequestIDBytes: Int
    let maxRequestTokens: Int
    let maxQueuedTokens: Int
    let maxStopSequences: Int
    let maxStopSequenceTokens: Int
    let maxTotalStopTokens: Int
    let snapshot: ContinuousBatchSchedulerSnapshot
    /// Tokens generated inside one backend hop when nothing is waiting to join.
    /// `1` preserves per-token decode (tests, join-pending). Production uses
    /// `defaultDecodeLockstepWindow` so compiled contiguous decode can amortize
    /// the model-container hop. FR-CB5 still inserts at the next hop boundary.
    let maxDecodeLockstepWindow: Int
    /// Decode tokens per hop while a prompt is mid-prefill and nothing else is
    /// waiting to join. `1` is strict one-token-per-prefill-chunk alternation,
    /// which starves active rows behind a long prompt: one 512-token chunk
    /// costs about as much as 30-50 decode steps. Production uses
    /// `defaultDecodeStepsWhilePrefilling` (SPEC-038 FR-CB2).
    let maxDecodeStepsWhilePrefilling: Int
    /// Most rows one ordinary decode forward carries
    /// (`ContinuousBatchDecodeRouteBound`); more active rows decode in
    /// consecutive forwards of at most this many. `Int.max` for test
    /// backends that run no MLX kernels.
    let maxDecodeRowsPerForward: Int
    /// Signed admission/static bound for all in-flight native-MTP complete
    /// windows. This is a contract ceiling, not proof that the host currently
    /// has the unified-memory headroom; `nativeMTPRoundSystemMemoryProbe`
    /// supplies that independent live gate before every proposal.
    let nativeMTPRoundByteCapacity: Int
    let nativeMTPRoundSystemMemoryProbe: NativeMTPRoundSystemMemoryProbe
    let nativeMTPStatusSink: NativeMTPStatusSink?
    /// SPEC-038 FR-CB2 (v0.3.36): MLX's applied memory limit. Prompt
    /// admission and native-MTP round reservations stay under it.
    let mlxMemoryAdmissionProbe: MLXMemoryAdmissionProbe
    /// Maximum number of times a single row may be preempted under paged-pool
    /// pressure before failing closed, preventing livelock.
    let maxPreemptionsPerRow: Int

    init(
        descriptor: PagedKVDescriptor,
        tuple: ContinuousBatchingRequestedTuple,
        moePromotionEvidenceAvailable: Bool = false,
        maxActiveRows: Int,
        queueLimit: Int? = nil,
        decodeHeadroomTokens: Int,
        maxPrefillRowsPerIteration: Int = 1,
        prefillGrouping: ContinuousBatchPrefillGroupingRule = .unconstrained,
        maxPrefillTokensPerIteration: Int? = nil,
        maxPromptChunkTokens: Int = 256,
        idlePrefillCohortChunkTokens: Int? = nil,
        referencePrefillStepSize: Int? = nil,
        serialPrefillStride: Bool = false,
        serialPrefillReservesLastToken: Bool = false,
        widePrefillChunkTokens: Int? = nil,
        prefillTimeShare: Bool = false,
        allowsRaggedPrefillOffsets: Bool = false,
        nativeMTPPromptRowsJoinRaggedPrefill: Bool = false,
        nativeMTPDrafterPromptWindow: Int? = nil,
        drainTimeoutNanoseconds: UInt64 = 30_000_000_000,
        drainCancellationGraceNanoseconds: UInt64 = 5_000_000_000,
        terminalResultLimit: Int? = nil,
        dedupeTombstoneLimit: Int? = nil,
        duplicateWaiterLimit: Int = 4,
        tokenDeliveryBufferLimit: Int = 16,
        tokenDeliveryTaskLimit: Int? = nil,
        tokenDeliveryTimeoutNanoseconds: UInt64 = 5_000_000_000,
        queueWaitTimeoutNanoseconds: UInt64 = ContinuousBatchSchedulerConfiguration.defaultQueueWaitTimeoutNanoseconds,
        diagnosticLimit: Int = 512,
        vocabularySize: Int = Int.max,
        maxRequestIDBytes: Int = 256,
        maxRequestTokens: Int = 131_072,
        maxQueuedTokens: Int = 1_048_576,
        maxStopSequences: Int = 16,
        maxStopSequenceTokens: Int = 64,
        maxTotalStopTokens: Int = 256,
        snapshot: ContinuousBatchSchedulerSnapshot,
        maxDecodeLockstepWindow: Int = 1,
        maxDecodeStepsWhilePrefilling: Int = 1,
        maxDecodeRowsPerForward: Int = Int.max,
        nativeMTPRoundByteCapacity: Int? = nil,
        nativeMTPRoundSystemMemoryProbe: NativeMTPRoundSystemMemoryProbe = .system,
        nativeMTPStatusSink: NativeMTPStatusSink? = nil,
        mlxMemoryAdmissionProbe: MLXMemoryAdmissionProbe = .system,
        maxPreemptionsPerRow: Int = 8
    ) {
        self.descriptor = descriptor
        self.tuple = tuple
        self.moePromotionEvidenceAvailable = moePromotionEvidenceAvailable
        self.maxActiveRows = max(1, maxActiveRows)
        self.queueLimit = ContinuousBatchingPolicy.queueLimit(
            configured: queueLimit,
            maxActiveRows: self.maxActiveRows
        )
        self.decodeHeadroomTokens = max(0, decodeHeadroomTokens)
        self.referencePrefillStepSize = referencePrefillStepSize.map { max(1, $0) }
        self.serialPrefillStride = serialPrefillStride
        self.serialPrefillReservesLastToken = serialPrefillStride && serialPrefillReservesLastToken
        // The balanced partition is the one wide prefill keeps; the serial
        // stride and the reference partition keep their own.
        self.widePrefillChunkTokens = serialPrefillStride || referencePrefillStepSize != nil
            ? nil : widePrefillChunkTokens.map { max(1, $0) }
        self.prefillTimeShare = prefillTimeShare
        self.maxPrefillRowsPerIteration = referencePrefillStepSize == nil ? max(1, maxPrefillRowsPerIteration) : 1
        self.prefillGrouping = prefillGrouping
        self.maxPromptChunkTokens = max(1, maxPromptChunkTokens)
        self.idlePrefillCohortChunkTokens = idlePrefillCohortChunkTokens.map { max(1, $0) }
        // Ragged grouping may shorten chunks to fit its generic token budget.
        // Reference pooling partitions must instead prefill each row alone.
        self.allowsRaggedPrefillOffsets = referencePrefillStepSize == nil && allowsRaggedPrefillOffsets
        self.nativeMTPPromptRowsJoinRaggedPrefill = self.allowsRaggedPrefillOffsets
            && nativeMTPPromptRowsJoinRaggedPrefill
        self.nativeMTPDrafterPromptWindow = nativeMTPDrafterPromptWindow.map { max(1, $0) }
        // A serial-stride row must prefill whole serial chunks: a smaller
        // per-iteration budget would shrink them and change the partition
        // the row must match token for token (MiniMax M3 and Qwen4-Exp QSA
        // block selection).
        self.maxPrefillTokensPerIteration = max(
            serialPrefillStride && referencePrefillStepSize == nil ? self.maxPromptChunkTokens : 1,
            maxPrefillTokensPerIteration ?? self.maxPromptChunkTokens
        )
        self.drainTimeoutNanoseconds = drainTimeoutNanoseconds
        self.drainCancellationGraceNanoseconds = drainCancellationGraceNanoseconds
        let (scaledTerminalLimit, terminalOverflow) = self.queueLimit.multipliedReportingOverflow(by: 2)
        self.terminalResultLimit = max(
            1,
            terminalResultLimit ?? max(16, terminalOverflow ? Int.max : scaledTerminalLimit)
        )
        let (scaledTombstoneLimit, tombstoneOverflow) = self.terminalResultLimit.multipliedReportingOverflow(by: 8)
        self.dedupeTombstoneLimit = max(
            self.terminalResultLimit,
            dedupeTombstoneLimit ?? (tombstoneOverflow ? Int.max : scaledTombstoneLimit)
        )
        self.duplicateWaiterLimit = max(1, duplicateWaiterLimit)
        self.tokenDeliveryBufferLimit = max(1, tokenDeliveryBufferLimit)
        let (scaledDeliveryLimit, deliveryLimitOverflow) = self.maxActiveRows.multipliedReportingOverflow(
            by: self.duplicateWaiterLimit
        )
        self.tokenDeliveryTaskLimit = max(
            1,
            min(64, tokenDeliveryTaskLimit ?? (deliveryLimitOverflow ? 64 : scaledDeliveryLimit))
        )
        self.tokenDeliveryTimeoutNanoseconds = tokenDeliveryTimeoutNanoseconds
        self.queueWaitTimeoutNanoseconds = min(
            queueWaitTimeoutNanoseconds,
            ContinuousBatchSchedulerConfiguration.maximumQueueWaitTimeoutNanoseconds
        )
        self.diagnosticLimit = max(1, diagnosticLimit)
        self.vocabularySize = max(1, vocabularySize)
        self.maxRequestIDBytes = max(1, maxRequestIDBytes)
        self.maxRequestTokens = max(1, maxRequestTokens)
        self.maxQueuedTokens = max(self.maxRequestTokens, maxQueuedTokens)
        self.maxStopSequences = max(1, maxStopSequences)
        self.maxStopSequenceTokens = max(1, maxStopSequenceTokens)
        self.maxTotalStopTokens = max(1, maxTotalStopTokens)
        self.snapshot = snapshot
        self.maxDecodeLockstepWindow = max(1, maxDecodeLockstepWindow)
        self.maxDecodeStepsWhilePrefilling = max(1, maxDecodeStepsWhilePrefilling)
        self.maxDecodeRowsPerForward = max(1, maxDecodeRowsPerForward)
        self.nativeMTPRoundByteCapacity = max(
            0,
            nativeMTPRoundByteCapacity ?? Int.max
        )
        self.nativeMTPRoundSystemMemoryProbe = nativeMTPRoundSystemMemoryProbe
        self.nativeMTPStatusSink = nativeMTPStatusSink
        self.mlxMemoryAdmissionProbe = mlxMemoryAdmissionProbe
        self.maxPreemptionsPerRow = max(0, maxPreemptionsPerRow)
    }

    /// Production serve-path lockstep burst. Join/leave still happens between
    /// hops (FR-CB5); a queued row forces the scheduler back to one token.
    static let defaultDecodeLockstepWindow = 16

    /// Production decode tokens per hop while a 512-token prompt chunk
    /// prefills. On the M3 Ultra a 512-token Qwen3.6 chunk is about 1.7 s and
    /// a 4-row decode step about 60 ms, so 8 steps give active rows about
    /// 4 tok/s instead of about 0.6 behind a long prompt. Staggered
    /// 1K/5K/10K/20K Qwen3-8B rows on the M3 Ultra: 2 steps gave running rows
    /// 308 ms per token while a prompt prefilled, against 100 ms at 8.
    /// Larger chunks scale in `ModelRuntime.decodeStepsWhilePrefilling`.
    static let defaultDecodeStepsWhilePrefilling = 8

    /// Decode time owed to rows already decoding per unit of prefill time a
    /// turn spent while they waited, as numerator / denominator: after a
    /// prefill turn of T the decoding rows run decode windows for at least
    /// T / 2 before the next prefill turn, so a long prompt keeps about two
    /// thirds of the GPU and the decoding rows about one third. Before this a
    /// 2048-token GLM-5.3-Flash chunk at a 100K+ offset (about 6.5 s on the
    /// M3 Ultra) was followed by one 16-step window (about 0.5 s): running
    /// rows got about 3 tok/s. Every share ends in a prefill turn, so the
    /// prompt still advances at least one chunk per period.
    /// `prefillTimeShare` families only.
    static let decodeSharePerPrefillTimeNumerator: UInt64 = 1
    static let decodeSharePerPrefillTimeDenominator: UInt64 = 2
    /// Bound on decode time owed after one prefill turn, so a slow or stalled
    /// prefill measurement never holds the prompt back longer than this.
    static let maxDecodeShareNanoseconds: UInt64 = 30_000_000_000
    /// A wide prefill forward (#2451) is taken only when the row's measured
    /// chunk time predicts it ends within this bound. A request that arrives
    /// mid-forward waits for the forward to end; a 4096-token GLM forward at
    /// a long offset is about 13 s, a single chunk half of that.
    static let widePrefillForwardBoundNanoseconds: UInt64 = 2_000_000_000
    /// With no chunk time measured yet, a row's forward may be wide only
    /// below this prompt offset: a cached turn or a resumed row starting
    /// deep in its prompt runs one measured chunk first.
    static let widePrefillUnmeasuredCursorLimit = 4_096
    /// A short arrival (`shortPromptLeadsPrefill`) prefills below this prompt
    /// offset only: one chunk at a deep offset (a long cached follow-up) is
    /// a long forward and waits for the decode share like any other.
    static let shortArrivalPrefillOffsetLimit = 4_096
    /// Longest a long prompt's next prefill turn waits for requests still in
    /// runtime preparation (`ContinuousBatchArrivalGauge`) to submit. They
    /// need the model container for a few milliseconds, which the next
    /// forward would hold for seconds.
    static let arrivalPreparationWaitNanoseconds: UInt64 = 1_000_000_000
    static let defaultDecodeHeadroomTokens = 128
    static let defaultPrefillRowsPerIteration = 4
    // Prefill per-iteration token budget when the operator sets no
    // `continuous_batch_prefill_tokens_per_iteration` (SPEC-038). With ragged
    // shared prefill (v0.3.9) the budget decides how many prompt rows share
    // one forward. 2048 lets four balanced ~400-token chunks of 1.5k prompts
    // share it; 1024 holds two. Studio M3 Ultra, Qwen3.6-35B-A3B, 1536-token
    // prompts, ragged sharing on: 8 rows 132 vs 122 tok/s with ITL p95 74 vs
    // 272 ms (TTFT p95 5.5 vs 3.6 s); 16 rows 137 vs 130 tok/s (TTFT p95 8.1
    // vs 7.5 s). Single-stream prefill is unaffected: one row never exceeds
    // the per-row chunk. Operator-tunable up to
    // `maximumPrefillTokensPerIteration`.
    static let defaultPrefillTokensPerIteration = 2_048
    // Upper bound for `continuous_batch_prefill_tokens_per_iteration`. Serve
    // startup rejects a larger value rather than letting one prefill iteration
    // monopolize the backend hop.
    static let maximumPrefillTokensPerIteration = 65_536
    static let defaultPromptChunkTokens = 512

    /// Stream token delivery is non-blocking on the scheduler actor. Compiled
    /// lockstep offers a full window per hop, and the next hop can start while
    /// the waiter is still in tokenizer/SSE work, so production must absorb
    /// more than one window. Tests that want fail-closed backpressure keep the
    /// initializer default of 16.
    static let productionTokenDeliveryBufferLimit = 8_192

    /// Production token delivery worker limit and stall timeout. Higher than test
    /// defaults so concurrent active streams draining long replies do not hit
    /// delivery backpressure or spurious 5s timeouts under load.
    static let productionTokenDeliveryTaskLimit = 64
    static let productionTokenDeliveryTimeoutNanoseconds: UInt64 = 30_000_000_000

    /// SPEC-038 AC-25 bounded admission wait. An unbounded queue wait has no
    /// API-visible terminal outcome at all, so the serve path defaults to 30s
    /// unless the operator sets `continuous_batch_queue_wait_timeout_ms`.
    static let defaultQueueWaitTimeoutNanoseconds: UInt64 = 30_000_000_000

    /// Upper bound (1 hour) for `continuous_batch_queue_wait_timeout_ms`. A
    /// longer wait is not a bounded admission outcome in any useful sense.
    static let maximumQueueWaitTimeoutMS = 3_600_000
    static let maximumQueueWaitTimeoutNanoseconds = UInt64(maximumQueueWaitTimeoutMS) * 1_000_000
}

/// An FR-CB10 exactness-probe cohort: `size` self-check rows submitted
/// together under one `id` (`ContinuousBatchSchedulerRequest.selfCheckCohort`).
struct ContinuousBatchSelfCheckCohort: Sendable, Equatable {
    let id: String
    let size: Int
}

struct ContinuousBatchSchedulerRequest: Sendable, Equatable, Encodable {
    let id: String
    let conversationKey: String
    let promptTokens: [Int]
    let maxOutputTokens: Int
    let stopTokenSequences: [[Int]]
    let modelStopTokenIDs: [Int]
    let samplerSeed: Int
    let temperature: Double
    let topP: Double
    let presencePenalty: Double
    let frequencyPenalty: Double
    private(set) var cachedPromptTokens: Int
    private(set) var retainedPagedKVSequence: PagedKVRetainedSequence?
    /// Prompt positions (`ConversationCache.recurrentCheckpointPositions`) at which
    /// a keyed hybrid row snapshots its recurrent state during prefill. A
    /// reply-end checkpoint is added at terminal when cache is retained or
    /// materialized. Derived
    /// from `promptTokens`, so it stays out of the idempotency fingerprint.
    let recurrentCheckpointPositions: [Int]
    /// Runtime-only model cache shape. Hybrid recurrent rows need a terminal
    /// reply-end checkpoint even when no prompt checkpoint was eligible.
    /// Excluded from the idempotency fingerprint like the checkpoint positions.
    let modelHasRecurrentLayers: Bool
    /// SPEC-024 FR-CI2a: the prompt length at which a keyed row of a snapshot
    /// family (DeepSeek V4, GLM-5-Next) deep-copies its cache for extend-only
    /// reuse; prefill stops on it. Runtime-only and derived from
    /// `promptTokens`, so it stays out of the idempotency fingerprint.
    let promptSnapshotTokenCount: Int?
    /// SPEC-024-R005: a keyed GLM-5-Next row under the AC-26 cached-turns
    /// grant publishes only its prompt snapshot, as a snapshot-family row
    /// does, even when its prompt is too short to carry one: it then publishes
    /// nothing, never a retained or decoded cache. Runtime-only.
    let publishesPromptSnapshotOnly: Bool
    /// SPEC-024-R005: prompt positions every prefill chunk of this row ends
    /// at, besides its snapshot and checkpoints (a keyed GLM-5-Next row: each
    /// position an earlier turn may have snapshotted at), so a row resumed
    /// from such a snapshot and a cold row of the same prompt prefill the
    /// same chunks. Derived from `promptTokens`; runtime-only.
    let promptResumeBoundaries: [Int]
    /// SPEC-038 AC-26 hybrid cached turn: the retained entry's recurrent
    /// checkpoints at or below `cachedPromptTokens`. The one at exactly
    /// `cachedPromptTokens` is installed with the retained paged KV; any others
    /// that sit on this prompt's checkpoint positions carry forward into the
    /// row's own checkpoints. Empty for every non-hybrid request.
    private(set) var retainedRecurrentCheckpoints: [RecurrentStateCheckpoint]
    /// SPEC-024-R005 / SPEC-038 AC-26: the GLM-5-Next prompt snapshot a
    /// positive-cached turn resumes from (`tokenCount == cachedPromptTokens`).
    /// The row installs it at admission and prefills the rest of the prompt.
    /// Runtime-only; excluded from the idempotency fingerprint.
    let promptSnapshotCache: ContinuousBatchSerialConversationCache?
    /// SPEC-048-R009 (0.1.118): on a native row resuming a retained hybrid
    /// entry, the MTP head state at exactly `cachedPromptTokens`, installed
    /// with the retained paged KV. Runtime-only; excluded from the
    /// idempotency fingerprint.
    let retainedNativeMTPDrafter: NativeMTPDrafterPrefixSnapshot?
    /// SPEC-001-R013 (v1.9.50): receives this row's prompt snapshot when the
    /// row joins decode, so a caller that cancels it during decode can keep
    /// the snapshot. Runtime-only; excluded from the idempotency fingerprint.
    let promptSnapshotHandoff: ContinuousBatchPromptSnapshotHandoff?
    /// Runtime-only token grammar; excluded from the wire fingerprint.
    let grammarConstraint: GrammarConstraintState?
    /// Stable grammar/tokenizer identity fences replay across distinct constraints.
    let grammarFingerprint: String?
    /// Runtime-only row observer. It is deliberately excluded from the
    /// idempotency fingerprint: duplicate waiters reuse the canonical row's
    /// observer and receive its boundary in the retained result.
    let serialToolStopObserver: ContinuousBatchCanonicalStopObserver?
    /// Runtime-only decode path selected before scheduler admission. Ordinary
    /// remains the default; native MTP rows stay distinguishable even when a
    /// directive forces their proposal depth to zero.
    let decodePath: DecodePath
    let nativeMTPMaximumProposalDepth: Int
    /// Runtime-only signed/loaded complete-window byte ceiling for native MTP,
    /// indexed by proposal depth `0...nativeMTPMaximumProposalDepth`. Excluded
    /// from the idempotency fingerprint like other runtime-only native-MTP
    /// selection metadata.
    let nativeMTPCompleteWindowBytesByDepth: [Int]
    /// Runtime-only: the tuple's family adapter. A round reserves the larger of
    /// the signed ceiling and the bytes this family stages at the row's own
    /// context (`NativeMTPStagedRoundBytes`), so a row longer than the context
    /// the signed ceiling was derived at is never under-reserved.
    let nativeMTPFamilyAdapter: String?
    /// Runtime-only signed SPEC-048-R007 load bound: while more rows than
    /// this are active, native rows of this tuple verify at depth zero.
    let nativeMTPMaximumActiveRows: Int
    let nativeMTPTupleFence: NativeMTPTupleFence?
    let nativeMTPIntegrityProbe: Bool
    /// Test-only/request-fixture proposal source. Production native MTP rows
    /// ask the backend drafter for proposals; empty native rows still use
    /// packed target verification at depth zero.
    let nativeMTPProposalTokens: [Int]
    let nativeMTPAdaptationDirective: NativeMTPAdaptationDirective?
    let nativeMTPAdaptationConfig: NativeMTPAdaptationConfig?
    /// Runtime-only: an on-device self-check row (SPEC-038 FR-CB10). Buyer
    /// rows are capped at the served slot count and are not admitted beside
    /// self-check rows; self-check rows may use every scheduler row. Excluded
    /// from the idempotency fingerprint.
    let selfCheckProbe: Bool
    /// Runtime-only (SPEC-038 FR-CB10 exactness probe): the self-check rows
    /// submitted together, nil for every other row. No row of a cohort is
    /// admitted before all of them are queued, or beside a buyer row, and
    /// none decodes while another is still waiting or prefilling, so all of
    /// them decode in the same forwards (split by the decode row bound
    /// exactly as served). Each result counts the decode tokens the row
    /// generated while its whole cohort, and nothing else, was decoding.
    let selfCheckCohort: ContinuousBatchSelfCheckCohort?
    /// Runtime-only ingest boundary. It selects where the replay claim lives
    /// (SPEC-049-R010: a privacy-class claim stays in process memory) and is
    /// excluded from the idempotency fingerprint, so ordinary fingerprints
    /// are unchanged.
    let ingestProvenance: KVIngestProvenance
    /// SPEC-038 FR-CB9 (v0.3.61): the small-row route every forward of this
    /// request is built on, fixed at admission (`SmallMRoute.requestRoute`).
    /// A forward never holds rows of two routes. Runtime-only; excluded from
    /// the idempotency fingerprint.
    let smallMRoute: SmallMRoute
    /// SPEC-001-R011: set on a local request, nil on every buyer row. A local
    /// row waits while a buyer runs native MTP. Runtime-only; excluded from
    /// the idempotency fingerprint.
    let localLease: LocalPreemptionLease?
    /// SPEC-018 §3.12 (v0.3.30): the GLM reasoning loop guard, nil when the
    /// request has no open think block. Every committed token passes through
    /// the row's copy. Runtime-only; excluded from the idempotency fingerprint.
    let reasoningLoopGuard: ReasoningLoopGuard?

    init(
        id: String,
        conversationKey: String,
        promptTokens: [Int],
        maxOutputTokens: Int,
        stopTokenSequences: [[Int]] = [],
        modelStopTokenIDs: [Int] = [],
        samplerSeed: Int = 0,
        temperature: Double = 1.0,
        topP: Double = 1.0,
        presencePenalty: Double = 0.0,
        frequencyPenalty: Double = 0.0,
        cachedPromptTokens: Int = 0,
        retainedPagedKVSequence: PagedKVRetainedSequence? = nil,
        recurrentCheckpointPositions: [Int] = [],
        modelHasRecurrentLayers: Bool = false,
        promptSnapshotTokenCount: Int? = nil,
        retainedRecurrentCheckpoints: [RecurrentStateCheckpoint] = [],
        promptSnapshotCache: ContinuousBatchSerialConversationCache? = nil,
        retainedNativeMTPDrafter: NativeMTPDrafterPrefixSnapshot? = nil,
        promptSnapshotHandoff: ContinuousBatchPromptSnapshotHandoff? = nil,
        publishesPromptSnapshotOnly: Bool = false,
        promptResumeBoundaries: [Int] = [],
        grammarConstraint: GrammarConstraintState? = nil,
        serialToolStopObserver: ContinuousBatchCanonicalStopObserver? = nil,
        decodePath: DecodePath = .ordinary,
        nativeMTPMaximumProposalDepth: Int = 0,
        nativeMTPCompleteWindowBytesByDepth: [Int] = [],
        nativeMTPFamilyAdapter: String? = nil,
        nativeMTPMaximumActiveRows: Int = Int.max,
        nativeMTPTupleFence: NativeMTPTupleFence? = nil,
        nativeMTPIntegrityProbe: Bool = false,
        nativeMTPProposalTokens: [Int] = [],
        nativeMTPAdaptationDirective: NativeMTPAdaptationDirective? = nil,
        nativeMTPAdaptationConfig: NativeMTPAdaptationConfig? = nil,
        selfCheckProbe: Bool = false,
        selfCheckCohort: ContinuousBatchSelfCheckCohort? = nil,
        ingestProvenance: KVIngestProvenance = .unknown,
        smallMRoute: SmallMRoute? = nil,
        localLease: LocalPreemptionLease? = nil,
        reasoningLoopGuard: ReasoningLoopGuard? = nil
    ) {
        self.id = id
        self.conversationKey = conversationKey
        self.promptTokens = promptTokens
        self.maxOutputTokens = max(0, maxOutputTokens)
        self.stopTokenSequences = stopTokenSequences
        self.modelStopTokenIDs = modelStopTokenIDs
        self.samplerSeed = samplerSeed
        self.temperature = temperature
        self.topP = topP
        self.presencePenalty = presencePenalty
        self.frequencyPenalty = frequencyPenalty
        self.cachedPromptTokens = max(0, cachedPromptTokens)
        self.retainedPagedKVSequence = retainedPagedKVSequence
        self.recurrentCheckpointPositions = recurrentCheckpointPositions
        self.modelHasRecurrentLayers = modelHasRecurrentLayers
        self.promptSnapshotTokenCount = promptSnapshotTokenCount.flatMap {
            $0 >= ConversationCache.lcpThreshold && $0 < promptTokens.count ? $0 : nil
        }
        self.publishesPromptSnapshotOnly = publishesPromptSnapshotOnly
            && !conversationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.promptResumeBoundaries = Set(promptResumeBoundaries.filter { $0 > 0 && $0 < promptTokens.count }).sorted()
        self.retainedRecurrentCheckpoints = retainedRecurrentCheckpoints
        self.promptSnapshotCache = promptSnapshotCache?.promptSnapshot == true ? promptSnapshotCache : nil
        self.promptSnapshotHandoff = promptSnapshotHandoff
        self.grammarConstraint = grammarConstraint
        self.grammarFingerprint = grammarConstraint?.fingerprint
        self.serialToolStopObserver = serialToolStopObserver
        self.decodePath = grammarConstraint == nil ? decodePath : .ordinary
        self.nativeMTPMaximumProposalDepth = max(0, nativeMTPMaximumProposalDepth)
        self.nativeMTPCompleteWindowBytesByDepth = nativeMTPCompleteWindowBytesByDepth
        self.nativeMTPFamilyAdapter = nativeMTPFamilyAdapter
        self.nativeMTPMaximumActiveRows = max(1, nativeMTPMaximumActiveRows)
        self.nativeMTPTupleFence = self.decodePath == .nativeMTP ? nativeMTPTupleFence : nil
        self.retainedNativeMTPDrafter = self.decodePath == .nativeMTP && retainedPagedKVSequence != nil
            ? retainedNativeMTPDrafter : nil
        self.nativeMTPIntegrityProbe = self.decodePath == .nativeMTP && nativeMTPIntegrityProbe
        self.nativeMTPProposalTokens = nativeMTPProposalTokens
        self.nativeMTPAdaptationDirective = nativeMTPAdaptationDirective
        self.nativeMTPAdaptationConfig = nativeMTPAdaptationConfig
        self.selfCheckProbe = selfCheckProbe
        self.selfCheckCohort = selfCheckProbe ? selfCheckCohort : nil
        self.ingestProvenance = ingestProvenance
        self.smallMRoute = smallMRoute ?? SmallMRoute.requestRoute(nativeAdmitted: self.decodePath == .nativeMTP)
        self.localLease = localLease
        self.reasoningLoopGuard = reasoningLoopGuard
    }

    /// The caller releases the retained blocks; the request then runs cold.
    mutating func takeRetainedPagedKV() -> PagedKVRetainedSequence? {
        guard let retained = retainedPagedKVSequence else { return nil }
        retainedPagedKVSequence = nil
        retainedRecurrentCheckpoints = []
        cachedPromptTokens = 0
        return retained
    }

    enum CodingKeys: String, CodingKey {
        case id
        case conversationKey
        case promptTokens
        case maxOutputTokens
        case stopTokenSequences
        case modelStopTokenIDs
        case samplerSeed
        case temperature
        case topP
        case presencePenalty
        case frequencyPenalty
        case cachedPromptTokens
        case grammarFingerprint
    }
}

enum ContinuousBatchSchedulerStopCause: String, Sendable, Equatable {
    case modelStop = "model_stop"
    case requestStop = "request_stop"
}

/// SPEC-001-R013 (v1.9.50): hands a row's prompt snapshot to its caller once
/// the row joins decode, that is once its whole prompt is prefilled. A caller
/// whose row is then cut or cancelled keeps the snapshot (prompt tokens only)
/// instead of losing the conversation's cache entry. A row cancelled during
/// prefill never publishes one. Equality ignores identity, like the stop
/// observer: it is not part of request semantics.
final class ContinuousBatchPromptSnapshotHandoff: @unchecked Sendable, Equatable {
    private let lock = NSLock()
    private var snapshot: ContinuousBatchSerialConversationCache?

    func publish(_ snapshot: ContinuousBatchSerialConversationCache) {
        guard snapshot.promptSnapshot else { return }
        lock.lock()
        self.snapshot = snapshot
        lock.unlock()
    }

    /// The decoding row's prompt snapshot, once; nil when none was published.
    func take() -> ContinuousBatchSerialConversationCache? {
        lock.lock()
        defer { lock.unlock() }
        let taken = snapshot
        snapshot = nil
        return taken
    }

    static func == (lhs: ContinuousBatchPromptSnapshotHandoff, rhs: ContinuousBatchPromptSnapshotHandoff) -> Bool {
        true
    }
}

/// Thread-safe runtime-only observer owned by the canonical scheduler row.
/// Its handler consumes one newly visible token at a time and therefore never
/// replays a generated prefix. Equality intentionally ignores identity/state
/// because the observer is not part of request semantics or dedupe identity.
/// Issue #2404: resumes an integrity probe's caller exactly once, with the
/// probe's own outcome or with `CancellationError` when the caller is
/// cancelled first; cancelling also cancels the inner submit task.
final class NativeMTPIntegrityProbeRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ContinuousBatchSchedulerResult, Error>?
    private var inner: Task<Void, Never>?
    private var cancelled = false
    private var finished = false

    /// False when the caller was already cancelled; the caller is then
    /// resumed with `CancellationError` here.
    func install(_ continuation: CheckedContinuation<ContinuousBatchSchedulerResult, Error>) -> Bool {
        lock.lock()
        if cancelled {
            finished = true
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func setInner(_ task: Task<Void, Never>) {
        lock.lock()
        let cancelNow = cancelled
        inner = task
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    func resume(_ outcome: Result<ContinuousBatchSchedulerResult, Error>) {
        lock.lock()
        guard !finished, let continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(with: outcome)
    }

    /// True when this call ended the wait (the caller sees cancellation).
    func cancel() -> Bool {
        lock.lock()
        cancelled = true
        let task = inner
        guard !finished, let continuation else {
            lock.unlock()
            task?.cancel()
            return false
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        task?.cancel()
        continuation.resume(throwing: CancellationError())
        return true
    }
}

final class ContinuousBatchCanonicalStopObserver: @unchecked Sendable, Equatable {
    private let lock = NSLock()
    private let handler: @Sendable (Int) -> Bool
    private var observedTokenCount = 0
    private var stopTokenCountValue: Int?

    init(handler: @escaping @Sendable (Int) -> Bool) {
        self.handler = handler
    }

    func observe(_ tokens: [Int]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard stopTokenCountValue == nil else { return false }
        for token in tokens {
            observedTokenCount += 1
            if handler(token) {
                stopTokenCountValue = observedTokenCount
                return true
            }
        }
        return false
    }

    var stopTokenCount: Int? {
        lock.lock()
        defer { lock.unlock() }
        return stopTokenCountValue
    }

    static func == (
        lhs: ContinuousBatchCanonicalStopObserver,
        rhs: ContinuousBatchCanonicalStopObserver
    ) -> Bool {
        true
    }
}

enum ContinuousBatchSettlementDisposition: String, Sendable, Equatable {
    case eligibleOwner = "eligible_owner"
    case nonSettlingReplay = "non_settling_replay"
    case notEligible = "not_eligible"
    /// A loopback completion whose upstream did not report complete usage
    /// (`prompt_tokens` and `completion_tokens`). Its counts are not the
    /// upstream's, so it never signs a settlement receipt, even under a
    /// pool runtime authorization (SPEC-015 §N.12, SPEC-022 R-12).
    case usageUnattested = "usage_unattested"
}

struct ContinuousBatchSchedulerResult: Sendable, Equatable {
    let requestID: String
    let conversationKey: String
    /// Raw generated tokens, including stop tokens withheld from buyers.
    let generatedTokens: [Int]
    let outputTokens: [Int]
    let promptTokens: Int
    let completionTokens: Int
    let emittedTokens: Int
    let cachedPromptTokens: Int
    let terminalStatus: ContinuousBatchSchedulerTerminalStatus
    let errorCode: String?
    let snapshot: ContinuousBatchSchedulerSnapshot?
    let settlementDisposition: ContinuousBatchSettlementDisposition
    let retainedCache: ContinuousBatchRetainedCache?
    /// The explicit generation stop recognized by the scheduler before it
    /// removes the matched sequence from buyer-visible output.
    var stopCause: ContinuousBatchSchedulerStopCause? = nil
    /// Canonical serial-tool boundary computed once by the scheduler row.
    var serialToolStopTokenCount: Int? = nil
    /// Keyed hybrid rows only: the row's cache in the serial conversation-cache
    /// format, delivered to the settlement owner like `retainedCache`.
    var serialConversationCache: ContinuousBatchSerialConversationCache? = nil
    var nativeMTPCounters: NativeMTPSelfTestCounters? = nil
    /// Exactness-probe rows only (`selfCheckCohort` set): decode tokens this
    /// row generated while its whole cohort, and nothing else, was decoding.
    var selfCheckCohortDecodeTokens: Int? = nil
    /// Cohort rows only: wall seconds of the decode steps counted in
    /// `selfCheckCohortDecodeTokens` (SPEC-038 FR-CB10 v0.3.21 decode-only
    /// gain). Timing, not identity: not compared by `==`.
    var selfCheckCohortDecodeSeconds: Double? = nil
    /// Issue #2341: the row's served path and mean active rows. Load-dependent,
    /// not compared by `==`; nil on a replayed result.
    var servedPath: ServedPath? = nil
    /// Issue #2404: the row's decode path when it finished. A native row a
    /// tuple disable moved to ordinary mid-request reports `.ordinary`.
    /// Not compared by `==`.
    var finalDecodePath: DecodePath? = nil
    /// SPEC-018 §3.12 (v0.3.30): the output position where the reasoning
    /// loop guard replaced a sampled token with `</think>`; nil when it did
    /// not. Display-only (usage), not compared by `==`.
    var reasoningLoopCutPosition: Int? = nil

    func withSettlementDisposition(
        _ disposition: ContinuousBatchSettlementDisposition
    ) -> ContinuousBatchSchedulerResult {
        ContinuousBatchSchedulerResult(
            requestID: requestID,
            conversationKey: conversationKey,
            generatedTokens: generatedTokens,
            outputTokens: outputTokens,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            emittedTokens: emittedTokens,
            cachedPromptTokens: cachedPromptTokens,
            terminalStatus: terminalStatus,
            errorCode: errorCode,
            snapshot: snapshot,
            settlementDisposition: disposition,
            retainedCache: disposition == .eligibleOwner ? retainedCache : nil,
            stopCause: stopCause,
            serialToolStopTokenCount: serialToolStopTokenCount,
            serialConversationCache: disposition == .eligibleOwner ? serialConversationCache : nil,
            nativeMTPCounters: nativeMTPCounters,
            selfCheckCohortDecodeTokens: selfCheckCohortDecodeTokens,
            selfCheckCohortDecodeSeconds: selfCheckCohortDecodeSeconds,
            servedPath: servedPath,
            finalDecodePath: finalDecodePath,
            reasoningLoopCutPosition: reasoningLoopCutPosition
        )
    }

    func withRetainedCache(_ cache: ContinuousBatchRetainedCache?) -> ContinuousBatchSchedulerResult {
        ContinuousBatchSchedulerResult(
            requestID: requestID,
            conversationKey: conversationKey,
            generatedTokens: generatedTokens,
            outputTokens: outputTokens,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            emittedTokens: emittedTokens,
            cachedPromptTokens: cachedPromptTokens,
            terminalStatus: terminalStatus,
            errorCode: errorCode,
            snapshot: snapshot,
            settlementDisposition: settlementDisposition,
            retainedCache: cache,
            stopCause: stopCause,
            serialToolStopTokenCount: serialToolStopTokenCount,
            serialConversationCache: serialConversationCache,
            nativeMTPCounters: nativeMTPCounters,
            selfCheckCohortDecodeTokens: selfCheckCohortDecodeTokens,
            selfCheckCohortDecodeSeconds: selfCheckCohortDecodeSeconds,
            servedPath: servedPath,
            finalDecodePath: finalDecodePath,
            reasoningLoopCutPosition: reasoningLoopCutPosition
        )
    }

    static func == (lhs: ContinuousBatchSchedulerResult, rhs: ContinuousBatchSchedulerResult) -> Bool {
        lhs.requestID == rhs.requestID
            && lhs.conversationKey == rhs.conversationKey
            && lhs.generatedTokens == rhs.generatedTokens
            && lhs.outputTokens == rhs.outputTokens
            && lhs.promptTokens == rhs.promptTokens
            && lhs.completionTokens == rhs.completionTokens
            && lhs.emittedTokens == rhs.emittedTokens
            && lhs.cachedPromptTokens == rhs.cachedPromptTokens
            && lhs.terminalStatus == rhs.terminalStatus
            && lhs.errorCode == rhs.errorCode
            && lhs.snapshot == rhs.snapshot
            && lhs.settlementDisposition == rhs.settlementDisposition
            && lhs.stopCause == rhs.stopCause
            && lhs.serialToolStopTokenCount == rhs.serialToolStopTokenCount
            && lhs.nativeMTPCounters == rhs.nativeMTPCounters
            && lhs.selfCheckCohortDecodeTokens == rhs.selfCheckCohortDecodeTokens
            && lhs.retainedCache?.retainedSequence == rhs.retainedCache?.retainedSequence
    }
}

final class ContinuousBatchRetainedCache: @unchecked Sendable {
    let retainedSequence: PagedKVRetainedSequence
    let layers: [KVCache]
    let deliveryID: UUID?
    /// Keyed hybrid rows: recurrent state at each checkpoint the row reached, so
    /// the next cached turn can resume from one (SPEC-038 AC-26). Empty otherwise.
    let recurrentCheckpoints: [RecurrentStateCheckpoint]
    /// SPEC-048-R009 (0.1.118): a native hybrid row's committed MTP head
    /// state, so a later cached turn can resume natively. Nil otherwise.
    let nativeMTPDrafter: NativeMTPRetainedDrafter?

    init(
        retainedSequence: PagedKVRetainedSequence,
        layers: [KVCache],
        deliveryID: UUID? = nil,
        recurrentCheckpoints: [RecurrentStateCheckpoint] = [],
        nativeMTPDrafter: NativeMTPRetainedDrafter? = nil
    ) {
        self.retainedSequence = retainedSequence
        self.layers = layers
        self.deliveryID = deliveryID
        self.recurrentCheckpoints = recurrentCheckpoints
        self.nativeMTPDrafter = nativeMTPDrafter
    }

    func withDeliveryID(_ deliveryID: UUID?) -> ContinuousBatchRetainedCache {
        ContinuousBatchRetainedCache(
            retainedSequence: retainedSequence,
            layers: layers,
            deliveryID: deliveryID,
            recurrentCheckpoints: recurrentCheckpoints,
            nativeMTPDrafter: nativeMTPDrafter
        )
    }
}

/// SPEC-038 FR-CB4: a keyed hybrid row's cache in the serial conversation-cache
/// format. Attention layers are contiguous `KVCacheSimple` covering the first
/// `tokenCount` canonical tokens; recurrent layers are `MambaCache`s holding the
/// state of the checkpoint at exactly `tokenCount` (empty when there is none, so
/// SPEC-037 capture fails closed). Hot reuse always restores one of
/// `recurrentCheckpoints` into them (SPEC-024 FR-CI2).
final class ContinuousBatchSerialConversationCache: @unchecked Sendable {
    let layers: [KVCache]
    let recurrentCheckpoints: [RecurrentStateCheckpoint]
    let tokenCount: Int
    /// SPEC-024 FR-CI2a: `layers` are a deep copy taken when prefill reached
    /// exactly `tokenCount` prompt tokens; the entry is extend-only.
    let promptSnapshot: Bool
    /// SPEC-024-R005: on a native-MTP GLM-5-Next row, the MTP head state at
    /// the same prompt snapshot. Nil for every other cache.
    let nativeMTPDrafter: NativeMTPDrafterPrefixSnapshot?

    init(
        layers: [KVCache],
        recurrentCheckpoints: [RecurrentStateCheckpoint],
        tokenCount: Int,
        promptSnapshot: Bool = false,
        nativeMTPDrafter: NativeMTPDrafterPrefixSnapshot? = nil
    ) {
        self.layers = layers
        self.recurrentCheckpoints = recurrentCheckpoints
        self.tokenCount = tokenCount
        self.promptSnapshot = promptSnapshot
        self.nativeMTPDrafter = promptSnapshot ? nativeMTPDrafter : nil
    }
}

/// Identity equality, as `RecurrentStateCheckpoint`: a scheduler request that
/// carries a snapshot to install stays `Equatable` without comparing tensors.
extension ContinuousBatchSerialConversationCache: Equatable {
    static func == (lhs: ContinuousBatchSerialConversationCache, rhs: ContinuousBatchSerialConversationCache) -> Bool {
        lhs === rhs
    }
}

struct ContinuousBatchSchedulerTokenEvent: Sendable, Equatable {
    let requestID: String
    let tokenIndex: Int
    let token: Int
    /// Present only when a duplicate waiter attaches after visible output has
    /// already been delivered. Ordinary decode events are delta-only.
    let replayTokens: [Int]?
    let snapshot: ContinuousBatchSchedulerSnapshot
}

typealias ContinuousBatchSchedulerTokenSink = @Sendable (ContinuousBatchSchedulerTokenEvent) async -> Void

struct ContinuousBatchSchedulerMetrics: Sendable, Equatable {
    let slotsTotal: Int
    let slotsFree: Int
    let waitingCount: Int
    let activeDecodeRows: Int
    let activePromptRows: Int
    let sharedForwardCalls: Int
    let prefillCalls: Int
    let maxObservedBatchDepth: Int
    let retainedTerminalResults: Int
    let retainedDedupeTombstones: Int
    let attachedWaiters: Int
    let retainedDiagnostics: Int
    let diagnostics: [ContinuousBatchSchedulerDiagnostic]
}

/// Capability token for a generation swap. A runtime bridge must require this
/// value before replacing the scheduler's model snapshot; timeout paths never
/// produce one, so catching `drainTimedOut` cannot be mistaken for quiescence.
struct ContinuousBatchDrainPermit: Sendable, Equatable {
    fileprivate let schedulerID: UUID
    let snapshot: ContinuousBatchSchedulerSnapshot
}

/// One prompt row offered to a prefill group when ragged offsets are allowed
/// (SPEC-038 FR-CB2 ragged shared prefill).
struct ContinuousBatchPrefillCandidate: Sendable, Equatable {
    let requestID: String
    let promptOffset: Int
    /// The row's own next chunk: the balanced partition under the per-row
    /// chunk limit and the group token budget, the chunk the row prefills
    /// when it runs alone.
    let naturalChunkTokens: Int
    /// False for a row that may share a prefill group only with rows at its
    /// own offset (native-MTP prompt rows, unless
    /// `nativeMTPPromptRowsJoinRaggedPrefill`).
    let sharesRaggedOffsets: Bool
    /// Prompt tokens the row still has to prefill. A peer joins the group
    /// beyond the per-iteration budget only when it has as many left as the
    /// head (FR-CB2 v0.3.36).
    var remainingPromptTokens: Int = 0
}

/// Which prompt row leads the next prefill turn (SPEC-038 FR-CB2 v0.3.36).
///
/// The row with the fewest prompt tokens left leads, so a short prompt gets
/// its first token after its own prefill instead of after every longer
/// prompt that arrived with it. Ties keep the round-robin turn order. A row
/// passed over while it stood ahead of the head in that order counts one
/// bypass turn; after `maxBypassTurns` it is aged and leads, in round-robin
/// order with other aged rows. A row that leads a turn starts counting again
/// from zero (v0.3.55, #2366), so an aged long prompt leads one turn and then
/// yields to shorter prompts again: between two of its turns at most
/// `maxBypassTurns` later-queued rows pass it (rows queued ahead of it in
/// round-robin order still go first), and a short prompt that arrives during
/// its prefill waits at most one of its chunks instead of its whole remaining
/// prompt.
enum ContinuousBatchPrefillOrder {
    static let maxBypassTurns = 8

    struct Candidate: Sendable, Equatable {
        let requestID: String
        let remainingPromptTokens: Int
        let bypassTurns: Int
    }

    /// `candidates` arrive in round-robin turn order.
    static func order(_ candidates: [Candidate], maxBypassTurns: Int = maxBypassTurns) -> [String] {
        candidates.enumerated().sorted { lhs, rhs in
            let lhsAged = lhs.element.bypassTurns >= maxBypassTurns
            let rhsAged = rhs.element.bypassTurns >= maxBypassTurns
            if lhsAged != rhsAged { return lhsAged }
            if !lhsAged, lhs.element.remainingPromptTokens != rhs.element.remainingPromptTokens {
                return lhs.element.remainingPromptTokens < rhs.element.remainingPromptTokens
            }
            return lhs.offset < rhs.offset
        }.map(\.element.requestID)
    }

    /// Rows ahead of this turn's head in round-robin order that the turn did
    /// not select and that arrived before the head (lower `arrival`
    /// sequence): each is charged one bypass turn. A row passed by an
    /// earlier-arrived head is not charged, so a later, longer prompt never
    /// ages past an earlier one and takes the lead from it mid-prefill. A row
    /// without a known sequence is charged.
    static func bypassed(
        roundRobinOrder: [String],
        head: String,
        selected: Set<String>,
        arrival: [String: UInt64] = [:]
    ) -> [String] {
        guard let index = roundRobinOrder.firstIndex(of: head) else { return [] }
        return roundRobinOrder[..<index].filter { id in
            guard !selected.contains(id) else { return false }
            guard let rowArrival = arrival[id], let headArrival = arrival[head] else { return true }
            return rowArrival < headArrival
        }
    }
}

struct ContinuousBatchPrefillGroup: Sendable, Equatable {
    let chunkTokens: Int
    let requestIDs: [String]
}

enum ContinuousBatchPrefillGrouping {
    /// Bound on the key-length spread inside a ragged group. Keys are padded
    /// to the longest row, so every row pays attention and memory for
    /// `max offset + chunk` keys. A peer joins a ragged group only while
    /// `(max offset + chunk) <= maxRaggedKeySpreadFactor x (min offset +
    /// chunk)`: no row attends over more than twice the keys it needs, and
    /// one long prompt cannot inflate a group of short ones (SPEC-038 FR-CB2).
    static let maxRaggedKeySpreadFactor = 2

    /// Picks one group whose rows all prefill exactly `chunkTokens` tokens in
    /// one shared forward. The FCFS head always leads and sets the length:
    /// its own next chunk. A peer joins only when its own next chunk has that
    /// length, so no row's chunk partition differs from the one it takes
    /// alone (a shortened chunk would also move the row's later chunks, and
    /// a short remainder can take another kernel route). A peer at another
    /// offset joins only within the key-spread cap. A chunk shorter than
    /// `minimumGroupedChunkTokens` (`ContinuousBatchPrefillGroupingRule`)
    /// never shares a forward. Rows beyond `tokenBudget`, up to
    /// `cohortTokenBudget`, join only with as many prompt tokens left as the
    /// head, so the head's first token never waits for a longer prompt.
    /// (v0.3.46) The head's prompt comes first in the budget: it continues
    /// with its next chunks in the same turn when no row is decoding, so it
    /// holds up to `min(remaining, tokenBudget)` tokens. A peer with a different number
    /// of tokens left joins only within what that leaves.
    /// (v0.3.66, #2478) With `otherOffsetPeersFinishWithHead`, a peer at
    /// another offset joins only when it finishes with the head.
    static func select(
        _ candidates: [ContinuousBatchPrefillCandidate],
        maxRows: Int,
        tokenBudget: Int,
        cohortTokenBudget: Int? = nil,
        minimumGroupedChunkTokens: Int = 1,
        otherOffsetPeersFinishWithHead: Bool = false
    ) -> ContinuousBatchPrefillGroup? {
        guard let head = candidates.first, head.naturalChunkTokens > 0 else { return nil }
        let length = head.naturalChunkTokens
        let groups = length >= minimumGroupedChunkTokens
        let rowCap = groups ? max(1, min(maxRows, tokenBudget / length)) : 1
        let cohortCap = groups ? max(rowCap, min(maxRows, max(tokenBudget, cohortTokenBudget ?? 0) / length)) : 1
        var ids = [head.requestID]
        var sameOffset = true
        var allRagged = head.sharesRaggedOffsets
        var minOffset = head.promptOffset
        var maxOffset = head.promptOffset
        var leftoverTokens = tokenBudget - min(max(head.remainingPromptTokens, length), tokenBudget)
        for candidate in candidates.dropFirst() where ids.count < cohortCap {
            guard candidate.naturalChunkTokens == length else { continue }
            let finishesWithHead = candidate.remainingPromptTokens == head.remainingPromptTokens
            guard finishesWithHead || (ids.count < rowCap && length <= leftoverTokens) else {
                continue
            }
            let atHeadOffset = candidate.promptOffset == head.promptOffset
            if otherOffsetPeersFinishWithHead, !atHeadOffset, !finishesWithHead { continue }
            guard (sameOffset && atHeadOffset) || (allRagged && candidate.sharesRaggedOffsets) else {
                continue
            }
            let groupMin = min(minOffset, candidate.promptOffset)
            let groupMax = max(maxOffset, candidate.promptOffset)
            guard withinKeySpread(minOffset: groupMin, maxOffset: groupMax, chunkTokens: length) else {
                continue
            }
            ids.append(candidate.requestID)
            if !finishesWithHead { leftoverTokens -= length }
            sameOffset = sameOffset && atHeadOffset
            allRagged = allRagged && candidate.sharesRaggedOffsets
            minOffset = groupMin
            maxOffset = groupMax
        }
        return ContinuousBatchPrefillGroup(chunkTokens: length, requestIDs: ids)
    }

    static func withinKeySpread(minOffset: Int, maxOffset: Int, chunkTokens: Int) -> Bool {
        maxOffset + chunkTokens <= maxRaggedKeySpreadFactor * (minOffset + chunkTokens)
    }

}

struct ContinuousBatchPrefillInput: Sendable, Equatable {
    let requestID: String
    let promptTokens: [Int]
    let binding: PagedKVStorageBinding
    let promptTokenOffset: Int
    let committedKVTokenCount: Int
    let targetKVTokenCount: Int
    let isFinalChunk: Bool
    let sampleFirstToken: Bool
    let samplerSeed: Int
    let temperature: Double
    let topP: Double
    let samplerStep: Int
    let grammarConstraint: GrammarConstraintState?
    /// Native MTP drafters such as Qwen require target hidden states for the
    /// complete prompt. Every prefill chunk of a native row that reaches the
    /// drafter's prompt window sets this flag so the backend advances the
    /// row's drafter over the chunk's own hidden states; it never replays
    /// earlier chunks to synthesize them.
    let nativeMTPPromptPrefill: Bool
    /// For a native non-final chunk `[c, c+n)`, the prompt token at `c+n`:
    /// the drafter pairs hidden state `c+n-1` with the next token, which for
    /// a non-final chunk is still a prompt token. `nil` on the final chunk,
    /// whose last pair uses the sampled first token.
    let nativeMTPNextPromptToken: Int?
    /// The first prompt column the row's drafter prefills (SPEC-048): 0 for
    /// the whole prompt, else the start of the drafter's prompt window. The
    /// chunk holding it starts a fresh drafter state there.
    let nativeMTPPromptWindowStart: Int
    /// Wide prefill (#2451): the row's balanced chunks this forward covers,
    /// in order, summing to `promptTokens.count`; the backend runs each as
    /// an exact slice of one forward. Nil: one ordinary forward.
    let prefillSliceTokens: [Int]?

    init(
        requestID: String,
        promptTokens: [Int],
        binding: PagedKVStorageBinding,
        promptTokenOffset: Int,
        committedKVTokenCount: Int,
        targetKVTokenCount: Int,
        isFinalChunk: Bool,
        sampleFirstToken: Bool? = nil,
        samplerSeed: Int = 0,
        temperature: Double = 0,
        topP: Double = 1,
        samplerStep: Int = 0,
        grammarConstraint: GrammarConstraintState? = nil,
        nativeMTPPromptPrefill: Bool = false,
        nativeMTPNextPromptToken: Int? = nil,
        nativeMTPPromptWindowStart: Int = 0,
        prefillSliceTokens: [Int]? = nil
    ) {
        self.requestID = requestID
        self.promptTokens = promptTokens
        self.binding = binding
        self.promptTokenOffset = promptTokenOffset
        self.committedKVTokenCount = committedKVTokenCount
        self.targetKVTokenCount = targetKVTokenCount
        self.isFinalChunk = isFinalChunk
        self.sampleFirstToken = sampleFirstToken ?? isFinalChunk
        self.samplerSeed = samplerSeed
        self.temperature = temperature
        self.topP = topP
        self.samplerStep = samplerStep
        self.grammarConstraint = grammarConstraint
        self.nativeMTPPromptPrefill = nativeMTPPromptPrefill
        self.nativeMTPNextPromptToken = nativeMTPNextPromptToken
        self.nativeMTPPromptWindowStart = nativeMTPPromptWindowStart
        self.prefillSliceTokens = prefillSliceTokens
    }
}

struct ContinuousBatchPrefillOutput: Sendable, Equatable {
    let requestID: String
    /// The first generated token, sampled from the final prompt position.
    /// Required for a successful final chunk and absent for earlier chunks.
    let sampledToken: Int?
    /// Serial fallback can fail one row without coupling healthy rows to that
    /// failure. Shared-forward failures still throw and fail the whole group.
    let failureCode: String?

    init(requestID: String, sampledToken: Int? = nil, failureCode: String? = nil) {
        self.requestID = requestID
        self.sampledToken = sampledToken
        self.failureCode = failureCode
    }
}

struct ContinuousBatchDecodeInput: Sendable, Equatable {
    let requestID: String
    let currentToken: Int
    let generatedTokens: [Int]
    let promptTokens: [Int]
    let samplerSeed: Int
    let temperature: Double
    let topP: Double
    let presencePenalty: Double
    let frequencyPenalty: Double
    let binding: PagedKVStorageBinding
    let blockTable: PagedKVBlockTable
    let committedKVTokenCount: Int
    let targetKVTokenCount: Int
    /// Zero-based sampling step. Backends MUST sample as a pure function of
    /// this step, `samplerSeed`, the complete generated-token history, sampling
    /// parameters, and the row logits; hidden cross-row sampler state is
    /// forbidden.
    let samplerStep: Int
    /// Request-owned grammar, advanced by the row sampler after token selection.
    var grammarConstraint: GrammarConstraintState? = nil
    /// A native-MTP row riding the ordinary forward at load-gate depth zero.
    /// The backend keeps each sampled token and the target hidden state that
    /// produced it, and advances the row's drafter over them before the
    /// row's next native proposal (SPEC-048-R006/R007).
    var captureNativeMTPDrafterColumns: Bool = false
    /// The row's stop sequences. A hybrid backend checks them per window step
    /// so a row that stops mid-window keeps a recurrent checkpoint at its stop
    /// boundary: the rest of the window advances its recurrent state past the
    /// stop, and recurrent state cannot be trimmed (SPEC-038 FR-CB2).
    var stopTokenSequences: [[Int]] = []

    /// The same row one sampled token later. Pause steps carry this forward
    /// without refreshing the block table: the V4 backend reads row caches,
    /// and the scheduler extends the reservation when it applies the token.
    func advanced(token: Int) -> ContinuousBatchDecodeInput {
        ContinuousBatchDecodeInput(
            requestID: requestID,
            currentToken: token,
            generatedTokens: generatedTokens + [token],
            promptTokens: promptTokens,
            samplerSeed: samplerSeed,
            temperature: temperature,
            topP: topP,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            binding: binding,
            blockTable: blockTable,
            committedKVTokenCount: committedKVTokenCount + 1,
            targetKVTokenCount: targetKVTokenCount + 1,
            samplerStep: samplerStep + 1,
            grammarConstraint: nil,
            captureNativeMTPDrafterColumns: false,
            stopTokenSequences: stopTokenSequences
        )
    }
}

struct ContinuousBatchNativeMTPVerifyInput: Sendable, Equatable {
    let requestID: String
    let currentToken: Int
    let proposalTokens: [Int]
    let generatedTokens: [Int]
    let samplerSeed: Int
    let binding: PagedKVStorageBinding
    let blockTable: PagedKVBlockTable
    let committedKVTokenCount: Int
    /// Number of target-cache columns staged by packed verification. Native MTP
    /// verifies the current target column plus every proposal, while scheduler
    /// acceptance/visibility still reports proposal counts only.
    let verifiedInputTokenCount: Int
    let targetKVTokenCount: Int
    let packedRowIndex: Int
    let samplerStep: Int
    /// Row sampling parameters. Verification position `i` selects the target
    /// token exactly as ordinary decode would at step `samplerStep + i`.
    var temperature: Double = 0
    var topP: Double = 1
}

struct ContinuousBatchNativeMTPProposalInput: Sendable, Equatable {
    let requestID: String
    let currentToken: Int
    let generatedTokens: [Int]
    let samplerSeed: Int
    let maximumProposalDepth: Int
    let samplerStep: Int
}

struct ContinuousBatchNativeMTPFinalizeInput: Sendable, Equatable {
    let requestID: String
    let proposalTokenCount: Int
    let committedProposalTokenCount: Int
    /// Exact buyer-visible tokens selected from this packed round, after stop
    /// and max-token filters. The backend uses these to resolve row-local
    /// drafter state against the same accepted prefix as target KV.
    let acceptedTokenIDs: [Int]
    /// Number of staged target-cache columns the backend may make durable for
    /// this row. This is `1 + committedProposalTokenCount` on commit because
    /// the verified target column is part of the native transaction, and `0`
    /// on abort/cancel/invalid rows.
    let committedInputTokenCount: Int
    let shouldCommit: Bool
}

#if DEBUG || MACPROVIDER_LAB_HARNESS
enum NativeMTPLabPhaseTrapPhase: String, Sendable {
    case afterProposal = "after_proposal"
    case afterVerify = "after_verify"
    case beforeFinalize = "before_finalize"
}

final class NativeMTPLabPhaseTrap: @unchecked Sendable {
    struct Event: Equatable, Sendable {
        let phase: NativeMTPLabPhaseTrapPhase
        let requestIDs: [String]
        let cancelledRequestIDs: [String]
    }

    private let lock = NSLock()
    private var cancellations: [NativeMTPLabPhaseTrapPhase: Set<String>]
    private var events: [Event] = []

    init(cancellations: [NativeMTPLabPhaseTrapPhase: Set<String>]) {
        self.cancellations = cancellations
    }

    func trigger(phase: NativeMTPLabPhaseTrapPhase, requestIDs: [String]) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        let cancelled = (cancellations[phase] ?? []).intersection(requestIDs)
        if !cancelled.isEmpty {
            cancellations[phase]?.subtract(cancelled)
        }
        events.append(Event(
            phase: phase,
            requestIDs: requestIDs,
            cancelledRequestIDs: cancelled.sorted()
        ))
        return cancelled
    }

    func snapshot() -> [Event] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}


final class NativeMTPLabCommittedTokenTimingObserver: @unchecked Sendable {
    struct Event: Equatable, Sendable {
        let requestID: String
        let monotonicNanoseconds: UInt64
        /// Zero-based ordinal in the buyer-visible output token stream.
        let ordinal: Int
        /// Buyer-visible output token count after this commit is applied.
        let outputCount: Int
        var tokenID: Int? = nil
    }

    private let lock = NSLock()
    private var events: [Event] = []
    private let captureTokenIDs: Bool

    init(captureTokenIDs: Bool = false) {
        self.captureTokenIDs = captureTokenIDs
    }

    func record(requestID: String, ordinal: Int, outputCount: Int, tokenID: Int? = nil) {
        lock.lock()
        events.append(Event(
            requestID: requestID,
            monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
            ordinal: ordinal,
            outputCount: outputCount,
            tokenID: captureTokenIDs ? tokenID : nil
        ))
        lock.unlock()
    }

    func snapshot() -> [Event] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

final class NativeMTPLabDecodeOutputCap: @unchecked Sendable {
    private let lock = NSLock()
    private var capsByRequestID: [String: Int]

    init(capsByRequestID: [String: Int]) {
        self.capsByRequestID = capsByRequestID.mapValues { max(0, $0) }
    }

    func cap(requestID: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return capsByRequestID[requestID]
    }

    func setCap(_ cap: Int?, requestID: String) {
        lock.lock()
        if let cap {
            capsByRequestID[requestID] = max(0, cap)
        } else {
            capsByRequestID.removeValue(forKey: requestID)
        }
        lock.unlock()
    }
}

final class NativeMTPLabPostoutputFault: @unchecked Sendable {
    private let lock = NSLock()
    private var requestIDs: Set<String>
    private var fired: [String] = []

    init(requestIDs: Set<String>) {
        self.requestIDs = requestIDs
    }

    func shouldFault(requestIDs candidates: [String]) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        let faulted = requestIDs.intersection(candidates)
        requestIDs.subtract(faulted)
        fired += faulted.sorted()
        return faulted
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}
#endif

struct ContinuousBatchTerminalKVCommitInput: Sendable, Equatable {
    let requestID: String
    let currentToken: Int
    let binding: PagedKVStorageBinding
    let blockTable: PagedKVBlockTable
    let committedKVTokenCount: Int
    let targetKVTokenCount: Int
}

struct ContinuousBatchDecodeOutput: Sendable, Equatable {
    let requestID: String
    /// Last sampled token. Equal to `tokens.last` when `tokens` is non-empty.
    let token: Int
    /// Generation-order tokens for this backend call. One-token `decode(rows:)`
    /// yields `[token]`. A lockstep window yields every sampled token so the
    /// scheduler can apply stop/stream/receipt sequentially without dropping
    /// intermediates.
    let tokens: [Int]

    init(requestID: String, token: Int) {
        self.requestID = requestID
        self.token = token
        self.tokens = [token]
    }

    init(requestID: String, tokens: [Int]) {
        self.requestID = requestID
        self.tokens = tokens
        self.token = tokens.last ?? 0
    }
}

enum ContinuousBatchDecodeOutcome: Sendable, Equatable {
    case output(ContinuousBatchDecodeOutput)
    /// A fallible row-local sampler/logit-processing failure. Shared-forward
    /// failures still throw from `decode(rows:)` and fail the whole batch.
    case rowFailure(requestID: String)

    var requestID: String {
        switch self {
        case .output(let output): output.requestID
        case .rowFailure(let requestID): requestID
        }
    }
}

/// Tokens sampled by one step inside a lockstep window. `tokens[i]` belongs to
/// `rows[i]` of the window call. Streamed so buyers see each token when it is
/// sampled instead of in window-sized bursts; the window's returned outcomes
/// stay authoritative.
struct ContinuousBatchDecodeWindowStep: Sendable, Equatable {
    let stepIndex: Int
    let tokens: [Int]
}

/// Called synchronously after each window step's tokens are on the host.
/// Returning false means every row in the window is cancelled: the backend
/// may end the window after this step (every returned row then carries
/// `stepIndex + 1` tokens) and must not record those rows' state.
typealias ContinuousBatchDecodeWindowStepObserver = @Sendable (ContinuousBatchDecodeWindowStep) -> Bool

/// One ordinary decode token sampled while another row's reference prefill
/// still holds the model. The scheduler applies it before that prefill returns.
/// `failureCode` retires the row with no delivery: the backend has already
/// dropped that row's cache.
struct ContinuousBatchPrefillPauseStep: Sendable {
    var requestID: String
    var token: Int
    var failureCode: String? = nil
}

/// A running ordinary row the backend may decode once per prefill-tile pause.
/// `stepsLeft` is the row's remaining output budget, counted by the backend
/// so a later pause cannot sample past it before the scheduler runs.
struct ContinuousBatchPrefillPauseRow: Sendable {
    var input: ContinuousBatchDecodeInput
    var stepsLeft: Int
}

protocol ContinuousBatchSchedulerBackend: Sendable {
    /// Prefill commits the whole prompt. The final chunk samples the first
    /// generated token from its last-position logits so the prompt partition
    /// matches the serial `TokenIterator` path exactly.
    /// Optional upper bound on `committedKVTokenCount + verifyWidth` for exact
    /// native-MTP verification (e.g. Inkling 2's 1024-token sliding window,
    /// `MTPExactVerifyLimitModel`). Nil when no window wrap limits verify.
    var nativeMTPExactVerifyPositionLimit: Int? { get }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput]
    /// Each row's table describes the post-step target length; the backend
    /// writes `currentToken` at `committedKVTokenCount` and returns one sampled
    /// token without advancing any other row's cursor.
    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome]
    /// Lockstep decode of `steps` tokens. Implementations MAY keep the work
    /// inside one model-container hop. Returned `tokens` MUST contain every
    /// sampled token in generation order, not only the last. Each step's
    /// sampled tokens go to `onStep` as soon as they exist and MUST equal the
    /// returned `tokens` prefix. The backend MAY end the whole window early
    /// when `onStep` returns false, with the same token count for every row.
    /// A row may end at its supplied stop sequence; then its output ends at
    /// that stop and subsequent incomplete cohorts are not sent to `onStep`.
    func decodeLockstepWindow(
        rows: [ContinuousBatchDecodeInput],
        steps: Int,
        onStep: ContinuousBatchDecodeWindowStepObserver?
    ) async throws -> [ContinuousBatchDecodeOutcome]
    /// Return backend-owned native MTP proposal tokens by request ID. A nil
    /// return means this backend has no drafter source; the scheduler may use
    /// request-fixture proposals in tests. A non-nil empty proposal for a row
    /// means depth-zero target verification is required for that row.
    func proposeNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPProposalInput]
    ) async throws -> [String: [Int]]?
    func verifyNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPVerifyInput]
    ) async throws -> [NativeMTPVerifiedRow]
    func finalizeNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPFinalizeInput]
    ) async throws
    /// Install a same-conversation retained paged-KV handoff before the row resumes
    /// prefill at its serial LCP. Backends that cannot consume FR-PKV10 must fail
    /// closed instead of accepting positive cached-token credit. A hybrid backend
    /// restores its recurrent layers from `recurrentCheckpoint`, taken at exactly
    /// the handoff length, and must fail closed without one.
    func installRetainedPagedKVCache(
        requestID: String,
        handoff: PagedKVPagedCacheHandoff,
        binding: PagedKVStorageBinding,
        recurrentCheckpoint: RecurrentStateCheckpoint?
    ) async throws
    /// Commit the final buyer-visible token into row-local KV state when a row
    /// stops immediately after sampling it. Retention happens after this step so
    /// canonical prompt history and retained paged-KV length agree.
    func commitTerminalKV(_ input: ContinuousBatchTerminalKVCommitInput) async throws
    /// Snapshot the row's own recurrent-layer state right after prefill reached
    /// `tokenCount` prompt tokens. Nil when the backend has no recurrent layers.
    func snapshotRecurrentState(requestID: String, tokenCount: Int) async -> RecurrentStateCheckpoint?
    /// SPEC-024 FR-CI2a: a deep copy of the row's caches in the serial
    /// conversation-cache format, taken right after prefill reached exactly
    /// `tokenCount` prompt tokens. Nil when the backend cannot express it.
    func snapshotPromptCache(requestID: String, tokenCount: Int) async -> ContinuousBatchSerialConversationCache?
    /// SPEC-024-R005: as `snapshotPromptCache`, plus the native-MTP head state
    /// at `tokenCount` on a native row. `nextPromptToken` is prompt token
    /// `tokenCount`, the token the head's last entry consumed. The default
    /// takes no head state.
    func snapshotPromptCacheAndHead(
        requestID: String,
        tokenCount: Int,
        nextPromptToken: Int
    ) async -> ContinuousBatchSerialConversationCache?
    /// SPEC-024-R005 / SPEC-038 AC-26: install a GLM-5-Next prompt snapshot
    /// (`tokenCount == binding`'s logical length) as the row's caches before
    /// prefill resumes at `tokenCount`. With `restoreNativeMTPDrafter`, the
    /// row's native-MTP head state comes from `snapshot.nativeMTPDrafter`, and
    /// a snapshot without one fails admission. Backends that cannot express it
    /// MUST fail closed.
    func installPromptSnapshotCache(
        requestID: String,
        snapshot: ContinuousBatchSerialConversationCache,
        binding: PagedKVStorageBinding,
        restoreNativeMTPDrafter: Bool
    ) async throws
    /// SPEC-048-R009 (0.1.118): a native row's committed MTP head state at a
    /// normal terminal, before its state is released: the head after its last
    /// committed round, with no tentative proposal or buffered column, plus
    /// the committed token (from `committedTokens`) at each of
    /// `checkpointPositions` the head covers. Nil when the backend has no
    /// head state or it is not in that committed shape. The default takes none.
    func snapshotNativeMTPDrafter(
        requestID: String,
        committedTokens: [Int],
        checkpointPositions: [Int]
    ) async -> NativeMTPRetainedDrafter?
    /// SPEC-048-R009 (0.1.118): after `installRetainedPagedKVCache`, a native
    /// row's MTP head resumes from a copy of `snapshot` at its `nextPosition`.
    /// Backends that cannot express it MUST fail closed.
    func installNativeMTPDrafter(
        requestID: String,
        snapshot: NativeMTPDrafterPrefixSnapshot
    ) async throws
    /// Build the row's serial-format conversation cache at a normal terminal,
    /// before its blocks are released: attention KV materialized from `binding`
    /// and trimmed to `tokenCount`. Nil when the backend has no recurrent layers.
    func materializeSerialConversationCache(
        requestID: String,
        binding: PagedKVStorageBinding,
        tokenCount: Int,
        recurrentCheckpoints: [RecurrentStateCheckpoint]
    ) async throws -> ContinuousBatchSerialConversationCache?
    /// Row-local cleanup hook for backend state that is not owned by the
    /// scheduler/allocator. Called after the scheduler has reached a terminal
    /// result for the request. Implementations that keep no row-local state can
    /// rely on the default no-op.
    func finish(requestID: String)
    /// SPEC-018 §3.12 (v0.3.30): the scheduler committed `token` (the
    /// reasoning loop guard's `</think>`) at output `position` of a native
    /// row riding an ordinary decode step, in place of the token the step
    /// sampled. The drafter column buffered for that position MUST carry
    /// `token`, so the next catch-up advances the drafter on the committed
    /// prefix. Called on the scheduler actor, possibly before the window that
    /// sampled `position` has stored its columns. The default does nothing.
    func replaceNativeMTPDrafterColumnToken(requestID: String, position: Int, token: Int)
    /// Returns only after in-flight calls have stopped accessing row bindings.
    func cancelInFlight() async
    /// Arm ordinary rows that may take one decode step at a prefill-tile
    /// boundary inside the next `prefill`. An empty list clears the arm.
    /// The sink runs on the model thread, once per yielded step, while
    /// `prefill` is still in progress. The default does nothing.
    func armPrefillDecodePause(
        _ rows: [ContinuousBatchPrefillPauseRow],
        sink: @escaping @Sendable ([ContinuousBatchPrefillPauseStep]) -> Void
    ) async
    /// Flattened prompt tokens (rows x chunk) one shared prefill forward may
    /// carry, or nil for no bound. A prefill group past it runs each row in
    /// its own forward, back to back, and returns after the last one
    /// (`glm5_next` pagedMLA: 8 tokens, so every grouped row prefills alone).
    var prefillForwardTokenCap: Int? { get }
    /// SPEC-001-R018: the owning runtime's GPU turn participant. The scheduler
    /// marks its pump as pending work on it; the backend brackets each forward.
    var gpuTurnParticipant: GPUTurnParticipant? { get }
    #if DEBUG || MACPROVIDER_LAB_HARNESS
    func recordLabNativeMTPOrdinaryStateDigest(requestIDs: [String]) async throws
    func recordLabNativeMTPStateDigest(phase: NativeMTPStateDigestPhase, requestIDs: [String]) async throws
    #endif
}

protocol ContinuousBatchRetainedCacheBridge: Sendable {
    func reattachPagedKVCache(
        handle: PagedKVBlockTableHandle,
        table: PagedKVBlockTable
    ) throws -> PagedKVPagedCacheHandoff
}

extension ContinuousBatchSchedulerBackend {
    func armPrefillDecodePause(
        _ rows: [ContinuousBatchPrefillPauseRow],
        sink: @escaping @Sendable ([ContinuousBatchPrefillPauseStep]) -> Void
    ) async {}

    var prefillForwardTokenCap: Int? { nil }
    var nativeMTPExactVerifyPositionLimit: Int? { nil }
    var gpuTurnParticipant: GPUTurnParticipant? { nil }

    func replaceNativeMTPDrafterColumnToken(requestID: String, position: Int, token: Int) {}

    func proposeNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPProposalInput]
    ) async throws -> [String: [Int]]? {
        nil
    }

    func verifyNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPVerifyInput]
    ) async throws -> [NativeMTPVerifiedRow] {
        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_native_mtp_backend_unavailable")
    }

    func finalizeNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPFinalizeInput]
    ) async throws {
        guard rows.isEmpty else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_native_mtp_backend_unavailable")
        }
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    func recordLabNativeMTPOrdinaryStateDigest(requestIDs: [String]) async throws {}
    func recordLabNativeMTPStateDigest(phase: NativeMTPStateDigestPhase, requestIDs: [String]) async throws {}
    #endif

    func decodeLockstepWindow(
        rows: [ContinuousBatchDecodeInput],
        steps: Int
    ) async throws -> [ContinuousBatchDecodeOutcome] {
        try await decodeLockstepWindow(rows: rows, steps: steps, onStep: nil)
    }

    /// One `decode(rows:)` per step. Steps stream while every row is still
    /// producing; after a row fails the rest arrives with the window result.
    func decodeLockstepWindow(
        rows: [ContinuousBatchDecodeInput],
        steps: Int,
        onStep: ContinuousBatchDecodeWindowStepObserver?
    ) async throws -> [ContinuousBatchDecodeOutcome] {
        let window = max(1, steps)
        var tokensByID: [String: [Int]] = [:]
        var failed: Set<String> = []
        var current = rows
        // Step k streams only while every row has produced exactly k + 1
        // tokens, so streamed tokens stay a prefix of each row's result.
        var streaming = onStep != nil
        for stepIndex in 0..<window {
            guard !current.isEmpty else { break }
            let outcomes = try await decode(rows: current)
            var byID: [String: ContinuousBatchDecodeOutcome] = [:]
            for outcome in outcomes {
                byID[outcome.requestID] = outcome
            }
            var next: [ContinuousBatchDecodeInput] = []
            next.reserveCapacity(current.count)
            for input in current {
                guard let outcome = byID[input.requestID] else {
                    failed.insert(input.requestID)
                    continue
                }
                switch outcome {
                case .rowFailure(let requestID):
                    failed.insert(requestID)
                case .output(let output):
                    let sampled = output.tokens.isEmpty ? [output.token] : output.tokens
                    guard let last = sampled.last else {
                        failed.insert(input.requestID)
                        continue
                    }
                    if sampled.count != 1 {
                        streaming = false
                    }
                    tokensByID[output.requestID, default: []].append(contentsOf: sampled)
                    next.append(ContinuousBatchDecodeInput(
                        requestID: input.requestID,
                        currentToken: last,
                        generatedTokens: input.generatedTokens + sampled,
                        promptTokens: input.promptTokens,
                        samplerSeed: input.samplerSeed,
                        temperature: input.temperature,
                        topP: input.topP,
                        presencePenalty: input.presencePenalty,
                        frequencyPenalty: input.frequencyPenalty,
                        binding: input.binding,
                        blockTable: input.blockTable,
                        committedKVTokenCount: input.committedKVTokenCount + sampled.count,
                        targetKVTokenCount: input.targetKVTokenCount + sampled.count,
                        samplerStep: input.samplerStep + sampled.count
                    ))
                }
            }
            current = next
            guard streaming, failed.isEmpty, next.count == rows.count, let onStep else {
                streaming = false
                continue
            }
            if !onStep(ContinuousBatchDecodeWindowStep(stepIndex: stepIndex, tokens: next.map(\.currentToken))) {
                break
            }
        }
        return rows.map { row in
            if failed.contains(row.requestID) {
                return .rowFailure(requestID: row.requestID)
            }
            let tokens = tokensByID[row.requestID] ?? []
            guard !tokens.isEmpty else {
                return .rowFailure(requestID: row.requestID)
            }
            return .output(ContinuousBatchDecodeOutput(requestID: row.requestID, tokens: tokens))
        }
    }

    func installRetainedPagedKVCache(
        requestID: String,
        handoff: PagedKVPagedCacheHandoff,
        binding: PagedKVStorageBinding,
        recurrentCheckpoint: RecurrentStateCheckpoint?
    ) async throws {
        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_paged_kv_handoff_unavailable")
    }

    func commitTerminalKV(_ input: ContinuousBatchTerminalKVCommitInput) async throws {
        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_terminal_kv_commit_unavailable")
    }

    func snapshotRecurrentState(requestID: String, tokenCount: Int) async -> RecurrentStateCheckpoint? {
        nil
    }

    func snapshotPromptCache(requestID: String, tokenCount: Int) async -> ContinuousBatchSerialConversationCache? {
        nil
    }

    func snapshotPromptCacheAndHead(
        requestID: String,
        tokenCount: Int,
        nextPromptToken: Int
    ) async -> ContinuousBatchSerialConversationCache? {
        await snapshotPromptCache(requestID: requestID, tokenCount: tokenCount)
    }

    func installPromptSnapshotCache(
        requestID: String,
        snapshot: ContinuousBatchSerialConversationCache,
        binding: PagedKVStorageBinding,
        restoreNativeMTPDrafter: Bool
    ) async throws {
        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_prompt_snapshot_install_unavailable")
    }

    func snapshotNativeMTPDrafter(
        requestID: String,
        committedTokens: [Int],
        checkpointPositions: [Int]
    ) async -> NativeMTPRetainedDrafter? {
        nil
    }

    func installNativeMTPDrafter(
        requestID: String,
        snapshot: NativeMTPDrafterPrefixSnapshot
    ) async throws {
        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_retained_native_mtp_drafter_unavailable")
    }

    func materializeSerialConversationCache(
        requestID: String,
        binding: PagedKVStorageBinding,
        tokenCount: Int,
        recurrentCheckpoints: [RecurrentStateCheckpoint]
    ) async throws -> ContinuousBatchSerialConversationCache? {
        nil
    }

    func finish(requestID: String) {}
}

enum ContinuousBatchSchedulerReplayClaim: Sendable, Equatable {
    case claimed
    case duplicateSameRequest
    case duplicateMismatchedRequest
}

struct ContinuousBatchSchedulerReplayKey: Sendable, Equatable {
    let requestID: String
    let fingerprintSHA256: Data
    /// SPEC-049-R010: a key whose provenance may not persist request-derived
    /// state is claimed in process memory only and never reaches the disk.
    var ingestProvenance: KVIngestProvenance = .unknown
}

/// Durable request-log boundary for scheduler admission. Implementations must
/// atomically remember a non-secret canonical request fingerprint for at least
/// the settlement replay horizon; the scheduler's bounded local result caches
/// are an optimization, never the authority that permits re-execution. A key
/// whose provenance may not persist request-derived state (SPEC-049-R010, the
/// privacy class) is remembered for the process lifetime only and never
/// written to disk.
protocol ContinuousBatchSchedulerReplayAuthority: Sendable {
    func claim(_ key: ContinuousBatchSchedulerReplayKey) throws -> ContinuousBatchSchedulerReplayClaim
    /// Drops a claim taken for a request that never reached admission, so the
    /// same request ID can be re-sent. Only the pre-admission queue-wait
    /// expiry calls this: the request owns no slot, no result and no receipt,
    /// so releasing cannot permit a re-execution of work that already ran.
    /// Must be a no-op when the stored fingerprint no longer matches `key`,
    /// so a re-claim by a different body is never deleted. Best-effort: a
    /// release that fails leaves the claim standing, which is the safe side.
    func release(_ key: ContinuousBatchSchedulerReplayKey)
}

/// Lets a running lockstep window end once every row in it is cancelled.
/// `cancel(requestID:)` marks rows synchronously; the backend reads it from
/// inside the model hop after each step. Rows that stopped normally keep the
/// window running: its blocks were extended for the full window, and ending
/// early would leave their recorded KV shorter than their block table.
final class ContinuousBatchDecodeWindowControl: @unchecked Sendable {
    private let lock = NSLock()
    private let requestIDs: Set<String>
    private var cancelled: Set<String> = []
    private var ended = false

    init(requestIDs: [String]) {
        self.requestIDs = Set(requestIDs)
    }

    /// Ends the window at its next step; the tokens it produced still count.
    func end() {
        lock.lock()
        defer { lock.unlock() }
        ended = true
    }

    func markCancelled(_ requestID: String) {
        lock.lock()
        defer { lock.unlock() }
        guard requestIDs.contains(requestID) else { return }
        cancelled.insert(requestID)
    }

    var shouldContinue: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !ended && cancelled.count < requestIDs.count
    }
}

final class ContinuousBatchTokenDeliveryCapacity: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var inUse = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard inUse < limit else { return false }
        inUse += 1
        return true
    }

    func release() {
        lock.lock()
        precondition(inUse > 0, "token delivery capacity release must balance acquisition")
        inUse -= 1
        lock.unlock()
    }
}

final class ContinuousBatchTokenDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private let bufferLimit: Int
    private let timeoutNanoseconds: UInt64
    private let sink: ContinuousBatchSchedulerTokenSink
    private let onStarted: (@Sendable () -> Void)?
    private let capacity: ContinuousBatchTokenDeliveryCapacity
    private var queue: [ContinuousBatchSchedulerTokenEvent] = []
    private var drainCompletion: (@Sendable (Bool) -> Void)?
    private var accepting = true
    private var draining = false
    private var timedOut = false
    private var ownsCapacity = false
    private var drainGeneration: UUID?
    private var deliveryTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var lastProgressNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    /// Test seam: runs after the drain loop sees an empty queue and before it
    /// decides whether to finish, the window an `offer()` can land in.
    var afterDrainSawEmptyQueueForTest: (@Sendable () -> Void)?

    init(
        bufferLimit: Int,
        timeoutNanoseconds: UInt64,
        capacity: ContinuousBatchTokenDeliveryCapacity,
        sink: @escaping ContinuousBatchSchedulerTokenSink,
        onStarted: (@Sendable () -> Void)? = nil
    ) {
        self.bufferLimit = max(1, bufferLimit)
        self.timeoutNanoseconds = timeoutNanoseconds
        self.capacity = capacity
        self.sink = sink
        self.onStarted = onStarted
    }

    /// The waiter's request left the queue: its cache restore or prefill
    /// begins. Observation only; it never affects admission or delivery.
    func markStarted() {
        onStarted?()
    }

    /// Non-blocking offer. The scheduler fails only this waiter when its
    /// consumer cannot keep up with the bounded delivery buffer.
    func offer(_ event: ContinuousBatchSchedulerTokenEvent) -> Bool {
        var generationToStart: UUID?
        lock.lock()
        guard accepting, queue.count < bufferLimit else {
            lock.unlock()
            return false
        }
        if !draining {
            guard capacity.tryAcquire() else {
                lock.unlock()
                return false
            }
            ownsCapacity = true
            draining = true
            let generation = UUID()
            drainGeneration = generation
            generationToStart = generation
        }
        queue.append(event)
        lock.unlock()
        if let generationToStart {
            startDrain(generation: generationToStart)
        }
        return true
    }

    /// Stops new events while allowing the already-bounded queue to drain in
    /// order outside scheduler isolation.
    func finish() {
        stop(afterStopping: {})
    }

    /// Stops new delivery. Cooperative sinks acknowledge immediately; a sink
    /// that ignores cancellation is detached from scheduler state at the same
    /// hard deadline used by terminal delivery and completes this waiter as a
    /// non-settling failure. Its live-task capacity remains quarantined until
    /// the sink actually returns, preventing unbounded detached-task growth.
    func stop(afterStopping completion: @escaping @Sendable () -> Void) {
        lock.lock()
        accepting = false
        queue.removeAll()
        if draining {
            drainCompletion = { _ in completion() }
            let task = deliveryTask
            lock.unlock()
            task?.cancel()
            startTimeout()
            return
        }
        let task = deliveryTask
        lock.unlock()
        task?.cancel()
        completion()
    }

    /// Stops new events and invokes `completion` only after every accepted
    /// event has completed delivery. The callback runs outside the lock and
    /// outside scheduler actor isolation.
    func finish(afterDraining completion: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        accepting = false
        if draining || !queue.isEmpty {
            precondition(drainCompletion == nil, "token delivery may finish only once")
            drainCompletion = completion
            lock.unlock()
            startTimeout()
            return
        }
        lock.unlock()
        completion(true)
    }

    private func startDrain(generation: UUID) {
        let task = Task { await self.drain(generation: generation) }
        lock.lock()
        if drainGeneration == generation {
            deliveryTask = task
            lock.unlock()
        } else {
            lock.unlock()
            task.cancel()
        }
    }

    private enum TimeoutCheck {
        case done
        case sleepMore(UInt64)
        case fireTimeout
    }

    private func noteDeliveryProgress() {
        lock.lock()
        lastProgressNanoseconds = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    private func timeoutCheckResult() -> TimeoutCheck {
        lock.lock()
        defer { lock.unlock() }
        guard drainGeneration != nil, drainCompletion != nil, !timedOut else {
            return .done
        }
        guard timeoutNanoseconds > 0 else {
            return .fireTimeout
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now >= lastProgressNanoseconds ? now - lastProgressNanoseconds : 0
        if elapsed >= timeoutNanoseconds {
            return .fireTimeout
        }
        return .sleepMore(timeoutNanoseconds - elapsed)
    }

    private func startTimeout() {
        lock.lock()
        guard drainCompletion != nil, timeoutTask == nil else {
            lock.unlock()
            return
        }
        lastProgressNanoseconds = DispatchTime.now().uptimeNanoseconds
        let task = Task { [weak self, timeoutNanoseconds] in
            var waitNanoseconds = timeoutNanoseconds
            while true {
                do {
                    try await Task.sleep(nanoseconds: waitNanoseconds)
                } catch {
                    return
                }
                guard let self else { return }
                switch self.timeoutCheckResult() {
                case .done:
                    return
                case .sleepMore(let remaining):
                    waitNanoseconds = max(1, remaining)
                case .fireTimeout:
                    self.timeout()
                    return
                }
            }
        }
        timeoutTask = task
        lock.unlock()
    }

    private func drain(generation: UUID) async {
        while true {
            while let event = nextEvent(generation: generation) {
                await sink(event)
                noteDeliveryProgress()
                if Task.isCancelled { break }
            }
            afterDrainSawEmptyQueueForTest?()
            // An `offer()` between the empty check above and this call saw
            // `draining == true`, appended, and started no drain of its own;
            // finishing here would strand that event and the terminal
            // `finish(afterDraining:)` would wait forever. `finishDrain`
            // re-checks the queue under the same lock that clears `draining`.
            if finishDrain(generation: generation, keepDrainingIfQueued: !Task.isCancelled) {
                return
            }
        }
    }

    private func nextEvent(generation: UUID) -> ContinuousBatchSchedulerTokenEvent? {
        lock.lock()
        if drainGeneration == generation, !timedOut, !queue.isEmpty {
            let event = queue.removeFirst()
            lock.unlock()
            return event
        }
        lock.unlock()
        return nil
    }

    private func timeout() {
        lock.lock()
        guard drainGeneration != nil, let completion = drainCompletion else {
            lock.unlock()
            return
        }
        timedOut = true
        accepting = false
        queue.removeAll()
        let task = deliveryTask
        draining = false
        drainGeneration = nil
        deliveryTask = nil
        timeoutTask = nil
        drainCompletion = nil
        lock.unlock()
        task?.cancel()
        completion(false)
    }

    /// Returns `false` only when events were queued after the drain loop saw
    /// an empty queue; the caller keeps draining.
    private func finishDrain(generation: UUID, keepDrainingIfQueued: Bool) -> Bool {
        lock.lock()
        guard drainGeneration == generation else {
            let shouldReleaseDetachedCapacity = timedOut
                && drainGeneration == nil
                && ownsCapacity
            if shouldReleaseDetachedCapacity {
                ownsCapacity = false
            }
            lock.unlock()
            if shouldReleaseDetachedCapacity { capacity.release() }
            return true
        }
        if keepDrainingIfQueued, !timedOut, !queue.isEmpty {
            lock.unlock()
            return false
        }
        draining = false
        drainGeneration = nil
        deliveryTask = nil
        let timeout = timeoutTask
        timeoutTask = nil
        let completion = drainCompletion
        let completedBeforeTimeout = !timedOut
        drainCompletion = nil
        let shouldRelease = ownsCapacity
        ownsCapacity = false
        lock.unlock()
        timeout?.cancel()
        if shouldRelease { capacity.release() }
        completion?(completedBeforeTimeout)
        return true
    }
}

/// The first owner of a request ID chooses its admission deadline. Duplicate
/// waiters attach to that owner without changing its policy.
enum ContinuousBatchAdmissionWaitPolicy: Sendable {
    case configuredTimeout
    case callerBounded
}

enum ContinuousBatchSchedulerError: Error, Equatable {
    case unsupported(String)
    /// Pre-admission queue pressure: the request was refused before any
    /// inference ran, so nothing is on the wire and re-sending it once the
    /// queue drains is safe. Every throw site is in `submit()` / `enqueue()`
    /// and fires before the waiter's delivery has been offered a single
    /// event. Post-token delivery failure is `.deliveryBackpressure`, which
    /// is a different buyer-visible outcome — do not merge the two.
    case backpressure
    /// Post-token delivery backpressure: an *active decode row's* waiter
    /// would not accept a token event, so the row is torn down mid-stream.
    /// Inference ran and the buyer may already hold partial output, so this
    /// is `inferenceRan: true`, not retryable, and carries no `Retry-After`:
    /// telling the buyer to retry would invite a duplicate request for work
    /// that partly happened.
    case deliveryBackpressure
    /// Serve-path-unreachable today. `.drained` and `.drainTimedOut` are only
    /// thrown out of `ContinuousBatchScheduler.drain()`, whose sole caller in
    /// `Sources/` is `MSBThroughputCommand` — a benchmark harness, not the
    /// HTTP serve path. They are deliberately absent from `asAPIError()`:
    /// mapping them would ship buyer-visible code no request can reach. Wire
    /// `drain()` into the warm-swap path before adding a mapping here.
    case drained
    /// See `.drained`: harness-only, deliberately unmapped.
    case drainTimedOut
    case requestFailed(String)
    case duplicateRequestMismatch
    case idempotencyWindowExpired
    case idempotencyAuthorityUnavailable
    /// Admission wait exceeded `queueWaitTimeoutNanoseconds`. Distinct from
    /// `.backpressure`, which rejects at submit because the queue was already
    /// full; this request was queued and never reached a slot in time.
    case queueWaitTimedOut
    /// Prompt plus output budget exceeds the served context
    /// (`maxRequestTokens`). A property of the request, rejected before any
    /// inference, so it maps to the serial path's 413
    /// `context_length_exceeded` and the relay's `error_context_exceeded`
    /// (zero settlement; error receipt per SPEC-015 §7.6).
    case contextLengthExceeded(promptTokens: Int, maxOutputTokens: Int, contextTokens: Int)
}

extension ContinuousBatchSchedulerError {
    /// Buyer-visible code for post-token delivery backpressure, named once so
    /// the throw site, the terminal-result error code and the serve-path
    /// mapper cannot drift apart.
    static let deliveryBackpressureCode = "continuous_batching_stream_delivery_backpressure"

    /// SPEC-038 AC-25: the single scheduler-error → buyer-visible outcome map.
    /// Both the streaming and non-streaming serve paths call this so the two
    /// cannot drift. Returns `nil` only for the serve-unreachable cases
    /// (`.drained` / `.drainTimedOut`); the caller then rethrows unchanged.
    ///
    /// Every mapped case is a pre-admission or pre-inference rejection, so all
    /// of them are `inferenceRan: false, settlementRan: false` — non-settling,
    /// no receipt. The one exception is `.deliveryBackpressure`, which is
    /// raised against an already-decoding row: see its case below.
    func asAPIError() -> APIError? {
        switch self {
        case .backpressure:
            return APIError(
                status: 503,
                message: "Inference engine unavailable",
                type: "server_error",
                code: "continuous_batching_stream_backpressure",
                inferenceRan: false,
                settlementRan: false
            )
        case .deliveryBackpressure:
            // Not `continuous_batching_stream_backpressure`: that code is
            // marked retryable and carries a `Retry-After` bound, which is
            // correct for a pre-admission refusal and wrong here. This row
            // was decoding, tokens may already have reached the buyer, and a
            // retry would re-run work that partly happened. `retryable` is
            // pinned false at the call site so a later entry in
            // `APIError.retryableByCode` cannot silently flip it.
            return APIError(
                status: 503,
                message: "Inference engine unavailable",
                type: "server_error",
                code: Self.deliveryBackpressureCode,
                retryable: false,
                inferenceRan: true,
                settlementRan: false
            )
        case .queueWaitTimedOut:
            return APIError(
                status: 503,
                message: "Inference engine unavailable",
                type: "server_error",
                code: "continuous_batching_queue_wait_timeout",
                inferenceRan: false,
                settlementRan: false
            )
        case .duplicateRequestMismatch:
            return APIError(
                status: 409,
                message: "Request id was already used for a different request body",
                type: "invalid_request_error",
                code: "continuous_batching_duplicate_request_mismatch",
                inferenceRan: false,
                settlementRan: false
            )
        case .idempotencyWindowExpired:
            return APIError(
                status: 409,
                message: "Request id already ran on this provider, and its result is no longer kept for replay; send a new request id",
                type: "invalid_request_error",
                code: "continuous_batching_idempotency_window_expired",
                inferenceRan: false,
                settlementRan: false
            )
        case .idempotencyAuthorityUnavailable:
            return APIError(
                status: 503,
                message: "Idempotency authority unavailable",
                type: "server_error",
                code: "continuous_batching_idempotency_authority_unavailable",
                inferenceRan: false,
                settlementRan: false
            )
        case .unsupported(let code), .requestFailed(let code):
            // Both cases already carry a well-formed API code string, so the
            // carried string IS the buyer-visible code; only the status has to
            // be decided. Every one of these that can escape `submit()` is
            // raised before the request is enqueued or before it reaches a
            // slot, so none of them can be thrown after inference ran — the
            // decode/prefill-structure `.requestFailed` codes never propagate
            // to a caller, the pump converts them into a terminal
            // `ContinuousBatchSchedulerResult` instead.
            let status = Self.carriedCodeStatus(code)
            return APIError(
                status: status,
                message: status == 400
                    ? "Continuous batching rejected the request before admission"
                    : "Continuous batching is unavailable for this request",
                type: status == 400 ? "invalid_request_error" : "server_error",
                code: code,
                inferenceRan: false,
                settlementRan: false
            )
        case let .contextLengthExceeded(promptTokens, maxOutputTokens, contextTokens):
            return APIError(
                status: 413,
                message: "Prompt length (\(promptTokens) tokens) plus max_tokens (\(maxOutputTokens)) exceeds this provider's context window (\(contextTokens) tokens).",
                type: "context_length_exceeded",
                code: "context_length_exceeded",
                param: "max_tokens",
                inferenceRan: false,
                settlementRan: false
            )
        case .drained, .drainTimedOut:
            return nil
        }
    }

    /// Status for a code carried by `.unsupported` / `.requestFailed`.
    ///
    /// A code that `ContinuousBatchingUnsupportedReason` already publishes
    /// takes that reason's status, so the preflight surface and the runtime
    /// surface cannot disagree about the same string. The rest follow the same
    /// convention by shape: 400 when the rejection is a property of the
    /// request, 503 when it is a property of the provider's capability or
    /// availability. Unknown codes fail to 503 — an unrecognised scheduler
    /// rejection is a provider-side condition, not buyer error — but the
    /// fallback is a runtime safety net, not the classification: every code
    /// the scheduler can carry is listed in `carriedCodeStatuses`, and
    /// `ContinuousBatchSchedulerTests
    /// .testEveryCarriedSchedulerCodeIsClassified` fails on any new literal
    /// that is not, so a future serve-path code cannot silently inherit 503.
    static let carriedCodeStatuses: [String: Int] = [
        // 400 — a property of the request.
        ContinuousBatchingUnsupportedReason.stickyCacheHandoffUnavailable.apiCode: 400,
        // Mirrors `.tupleNotAdvertised` / `.moePromotionEvidenceUnavailable`,
        // which `localCapabilityReason` reports without the API prefix.
        "local_paged_kv_descriptor_mismatch": 400,
        "moe_promotion_evidence_unavailable": 400,
        "continuous_batching_cached_tokens_require_conversation_key": 400,
        "continuous_batching_invalid_cached_prompt_tokens": 400,
        "continuous_batching_invalid_request": 400,
        "continuous_batching_request_fingerprint_failed": 400,
        // 503 — a property of the provider's capability or availability.
        "continuous_batching_scheduler_failed_closed": 503,
        "continuous_batching_admission_sequence_exhausted": 503,
        "continuous_batching_local_binding_mismatch": 503,
        "continuous_batching_terminal_kv_commit_unavailable": 503,
        "continuous_batching_retained_hybrid_cache_unavailable": 503,
        "continuous_batching_retained_native_mtp_drafter_unavailable": 503,
        "continuous_batching_prompt_snapshot_install_unavailable": 503,
        "continuous_batching_native_mtp_backend_unavailable": 503,
        "continuous_batching_native_mtp_round_memory_exhausted": 503,
        "continuous_batching_native_mtp_tuple_disabled": 503,
        "continuous_batching_native_mtp_window_bytes_unavailable": 503,
        "continuous_batching_terminal_kv_commit_missing_token": 503,
        "continuous_batching_decode_row_mismatch": 503,
        "continuous_batching_decode_cursor_overflow": 503,
        "continuous_batching_duplicate_decode_row": 503,
        "continuous_batching_duplicate_prefill_row": 503,
        "continuous_batching_prefill_row_mismatch": 503,
        "continuous_batching_reservation_overflow": 503,
    ]

    private static func carriedCodeStatus(_ code: String) -> Int {
        carriedCodeStatuses[code] ?? 503
    }
}

/// The uptime clock the decode time-share, the wide-forward bound and the
/// preparation hold read and sleep on. Tests inject a manual clock.
struct ContinuousBatchSchedulerClock: Sendable {
    let now: @Sendable () -> UInt64
    let sleep: @Sendable (UInt64) async -> Void

    static let system = ContinuousBatchSchedulerClock(
        now: { DispatchTime.now().uptimeNanoseconds },
        sleep: { try? await Task.sleep(nanoseconds: $0) }
    )
}

/// Requests that can join the scheduler next but are still in runtime
/// preparation (rendering and tokenizing on the model container). A prefill
/// forward holds the container, so a request arriving during one waits for
/// it, and the pump would start the next long forward before the request
/// submits. The pump holds a long prompt's next turn briefly while one is
/// pending (`arrivalPreparationWaitNanoseconds`).
///
/// An entry counts only while its request holds its buyer permit on the
/// attached batched route: `begin` inside the permit, `handOff` when
/// preflight releases it (the entry then counts for `handOffGraceNanoseconds`
/// only, until the serving path begins again inside its own permit), `end`
/// at submit and on every exit. `entryLifetimeNanoseconds` bounds an entry
/// no exit ended. A disabled gauge (`prefillTimeShare` off) records nothing.
final class ContinuousBatchArrivalGauge: @unchecked Sendable {
    static let entryLifetimeNanoseconds: UInt64 = 30_000_000_000
    static let handOffGraceNanoseconds: UInt64 = 50_000_000
    let enabled: Bool
    private let clock: ContinuousBatchSchedulerClock
    private let lock = NSLock()
    private var deadlines: [String: UInt64] = [:]

    init(enabled: Bool, clock: ContinuousBatchSchedulerClock = .system) {
        self.enabled = enabled
        self.clock = clock
    }

    func begin(_ requestID: String) {
        guard enabled else { return }
        let deadline = clock.now() &+ Self.entryLifetimeNanoseconds
        lock.lock()
        deadlines[requestID] = deadline
        lock.unlock()
    }

    func handOff(_ requestID: String) {
        guard enabled else { return }
        let deadline = clock.now() &+ Self.handOffGraceNanoseconds
        lock.lock()
        if let current = deadlines[requestID] { deadlines[requestID] = min(current, deadline) }
        lock.unlock()
    }

    func end(_ requestID: String) {
        guard enabled else { return }
        lock.lock()
        deadlines.removeValue(forKey: requestID)
        lock.unlock()
    }

    var pending: Bool {
        guard enabled else { return false }
        let now = clock.now()
        lock.lock()
        defer { lock.unlock() }
        deadlines = deadlines.filter { $0.value > now }
        return !deadlines.isEmpty
    }
}

actor ContinuousBatchScheduler {
    /// Requests in runtime preparation, not yet submitted.
    nonisolated let arrivalGauge: ContinuousBatchArrivalGauge
    private let clock: ContinuousBatchSchedulerClock
    /// Operator log line for a submit-time context rejection; the relay
    /// collapses it into `error_context_exceeded`, so the numbers live here.
    /// The provider log is a file on disk, so a privacy-class request
    /// (SPEC-049-R010) logs the bounded code only.
    static func contextRejectedTelemetryLine(
        promptTokens: Int,
        maxOutputTokens: Int,
        cap: Int,
        provenance: KVIngestProvenance = .unknown
    ) -> String {
        guard provenance.mayPersistRequestDerivedState else {
            return "event=batching_rejected code=context_length_exceeded\n"
        }
        return "event=batching_rejected code=context_length_exceeded prompt_tokens=\(promptTokens) max_output_tokens=\(maxOutputTokens) cap=\(cap)\n"
    }

    /// Operator log line for a row the MLX memory limit defers or an idle
    /// scheduler admits past it. Request bytes are KV bytes per token (logged
    /// by `event=mlx_memory_limit`) times the row's tokens, so a privacy-class
    /// request (SPEC-049-R010) logs neither its ID nor its requested bytes,
    /// and the pending-prefill sum is dropped whenever it would be.
    /// `pendingPrefillBytes` is nil when a privacy-class row is in that sum.
    static func memoryLimitTelemetryLine(
        idle: Bool,
        requestID: String,
        requestedBytes: Int,
        activeBytes: Int,
        pendingPrefillBytes: Int?,
        limitBytes: Int,
        provenance: KVIngestProvenance
    ) -> String {
        let event = "event=batching_memory_limit_\(idle ? "idle_admitted" : "deferred") "
        guard provenance.mayPersistRequestDerivedState else {
            return event + "active_bytes=\(activeBytes) limit_bytes=\(limitBytes)\n"
        }
        let pendingField = pendingPrefillBytes.map { "pending_prefill_bytes=\($0) " } ?? ""
        return event + "request_id=\(requestID) requested_bytes=\(requestedBytes) active_bytes=\(activeBytes) "
            + pendingField + "limit_bytes=\(limitBytes)\n"
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<ContinuousBatchSchedulerResult, Error>
        let delivery: ContinuousBatchTokenDelivery
    }

    private struct RequestFingerprint: Sendable, Equatable {
        let sha256: Data
        /// Kept beside the digest, not hashed into it, so ordinary digests and
        /// their stored claims are unchanged while a same-ID request from the
        /// other persistence class is still a mismatch, never an attach.
        let mayPersistRequestDerivedState: Bool

        init?(_ request: ContinuousBatchSchedulerRequest) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let encoded = try? encoder.encode(request) else { return nil }
            sha256 = Data(SHA256.hash(data: encoded))
            mayPersistRequestDerivedState = request.ingestProvenance.mayPersistRequestDerivedState
        }
    }

    private struct Row: Sendable {
        var request: ContinuousBatchSchedulerRequest
        var handle: PagedKVBlockTableHandle
        var currentToken: Int
        /// All sampled tokens, including stop tokens held back from buyers.
        var generatedTokens: [Int]
        var outputTokens: [Int]
        var pendingOutputTokens: [Int]
        var stopCause: ContinuousBatchSchedulerStopCause? = nil
        var prefillCursor: Int
        /// Prefill turns a row with less prompt left led while this row stood
        /// ahead of it (`ContinuousBatchPrefillOrder`). Never reset.
        var prefillBypassTurns = 0
        /// Wall time per balanced chunk of this row's last prefill forward,
        /// nil before its first. Decides whether its next forward may be wide
        /// (`widePrefillFitsBound`).
        var lastPrefillChunkNanoseconds: UInt64?
        var snapshot: ContinuousBatchSchedulerSnapshot
        /// Keyed hybrid rows: recurrent state at each reached prompt checkpoint
        /// plus the terminal covered-token checkpoint.
        var recurrentCheckpoints: [RecurrentStateCheckpoint] = []
        /// SPEC-024 FR-CI2a: the keyed row's prompt snapshot, once prefill
        /// reached `request.promptSnapshotTokenCount`.
        var promptSnapshot: ContinuousBatchSerialConversationCache? = nil
        var decodePath: DecodePath = .ordinary
        var nativeMTPAdaptation: NativeMTPDepthAdaptationState?
        var nativeMTPFusedOrdinaryDecode = false
        var nativeMTPVerificationPositions: UInt64 = 0
        var nativeMTPDirective: NativeMTPAdaptationDirective?
        var nativeMTPTupleFence: NativeMTPTupleFence?
        var nativeMTPCounters: NativeMTPSelfTestCounters?
        var nativeMTPFixtureProposalsConsumed = false
        /// Exactness-probe cohort accounting (`selfCheckCohort`): decode
        /// tokens counted so far at full cohort width, and the generated
        /// count when the current full-width run began.
        var selfCheckCohortDecodeTokens = 0
        var selfCheckCohortRunStart: Int?
        /// Uptime nanoseconds spent in closed full-width runs, and when the
        /// open one began.
        var selfCheckCohortDecodeNanoseconds: UInt64 = 0
        var selfCheckCohortRunStartedAt: UInt64?
        /// Issue #2341: the scheduler's served-path counters when the row
        /// joined decode, and its decode steps that proposed native-MTP drafts.
        var servedPathDecodeStepsAtJoin: UInt64?
        var servedPathActiveRowSumAtJoin: UInt64 = 0
        var servedPathNativeMTPSteps: UInt64 = 0
        /// When non-nil, this row was preempted during decode and is
        /// recomputing its committed KV prefix (`prompt + generated.dropLast()`)
        /// before returning to decode without emitting duplicate tokens.
        var recomputePrefixTokens: [Int]? = nil
        var preemptionCount = 0
        /// The request's loop guard after the row's committed tokens; nil
        /// until the first one (`reasoningLoopGuard`).
        var reasoningLoopGuardState: ReasoningLoopGuard? = nil
        /// The output position where the guard replaced a sampled token
        /// (`ContinuousBatchSchedulerResult.reasoningLoopCutPosition`).
        var reasoningLoopCut: Int? = nil

        /// SPEC-018 §3.12 (v0.3.30): the guard every committed token of this
        /// row passes through.
        var reasoningLoopGuard: ReasoningLoopGuard? {
            reasoningLoopGuardState ?? request.reasoningLoopGuard
        }

        var isRecomputingDecodePrefix: Bool {
            recomputePrefixTokens != nil
        }

        var prefillTokens: [Int] {
            recomputePrefixTokens ?? request.promptTokens
        }

        var retainedLogicalTokenCount: Int {
            request.promptTokens.count + generatedTokens.count
        }

        var canonicalRetainedLogicalTokenCount: Int {
            retainedLogicalTokenCount - (stopCause == .modelStop ? 1 : 0)
        }

        var usesNativeMTP: Bool {
            decodePath == .nativeMTP
        }
    }

    /// Why a decoding row leaves `activeDecode` after its latest token.
    private enum DecodeRowCompletion {
        case terminal(ContinuousBatchSchedulerTerminalStatus)
        case failed(errorCode: String)
    }

    /// Per-row progress of the lockstep window that is currently running.
    /// Rows cannot be released mid-window (the backend still writes their
    /// blocks), so a completion reached while streaming waits for the window.
    private struct StreamedWindowRow {
        var tokens: [Int] = []
        var completion: DecodeRowCompletion?
        var halted = false
    }

    private struct PendingTerminalDelivery {
        let result: ContinuousBatchSchedulerResult
        var waiters: [Waiter]
        var remainingWaiterIDs: Set<UUID>
        var deliveryOutcomes: [UUID: Bool] = [:]
    }

    private struct StoppingActiveWaiter {
        let requestID: String
        let waiter: Waiter
        let error: any Error
    }

    private struct DeferredTerminalCompletion {
        let result: ContinuousBatchSchedulerResult
        let waiters: [Waiter]
    }

    private struct DeliveredRetainedOwner {
        let retained: PagedKVRetainedSequence
        let conversationKey: String
    }

    private let configuration: ContinuousBatchSchedulerConfiguration
    private let schedulerID = UUID()
    /// The longest decode lockstep window this scheduler runs (FR-CB2).
    nonisolated var maxDecodeLockstepWindow: Int { configuration.maxDecodeLockstepWindow }
    /// Most requests that may wait for a row at once (SPEC-038 FR-CB3); a
    /// submit beyond it is refused with `.backpressure`.
    nonisolated var queueLimit: Int { configuration.queueLimit }
    /// Per-request token cap and paged-KV pool size, which bound the FR-CB10
    /// exactness probe's shape.
    nonisolated var maxRequestTokens: Int { configuration.maxRequestTokens }
    nonisolated var blockSizeTokens: Int { configuration.descriptor.blockSizeTokens }
    /// The backend's flattened-token bound on one shared forward, beyond the
    /// device route bound (`glm5_next`: 8, SPEC-039 v0.1.19); nil when only
    /// the device bound applies.
    nonisolated var forwardTokenCap: Int? {
        backend is DeepseekV4ContinuousBatchBackend ? 8 : (backend as? PagedKVSharedForwardBackend)?.maxDecodeRowsPerForward
    }
    nonisolated var poolTokens: Int {
        configuration.descriptor.blockSizeTokens * configuration.descriptor.maxPhysicalBlocks
    }
    /// Inkling 2 (#2505): rows prefill `prompt[..<n-1]`, then the last token alone.
    nonisolated var serialPrefillReservesLastToken: Bool {
        configuration.serialPrefillReservesLastToken
    }
    /// The prompt chunk a hybrid Qwen MoE backend prefills in when it is
    /// above the 512-token default, which keys its FR-CB10 grant; nil for
    /// every other backend and chunk, whose keys are unchanged (#2402).
    nonisolated var selfCheckPromptChunkTokens: Int? {
        let chunk = min(configuration.maxPromptChunkTokens, configuration.maxPrefillTokensPerIteration)
        guard (backend as? PagedKVSharedForwardBackend)?.isHybridQwenMoE == true,
              chunk > ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens
        else { return nil }
        return chunk
    }
    private let allocator: PagedKVBlockAllocator
    private let backend: any ContinuousBatchSchedulerBackend
    private let replayAuthority: any ContinuousBatchSchedulerReplayAuthority
    private let contiguousCacheBridge: (any ContinuousBatchRetainedCacheBridge)?
    private let tokenDeliveryCapacity: ContinuousBatchTokenDeliveryCapacity

    private var waiting: [ContinuousBatchSchedulerRequest] = []
    /// Absolute uptime deadline per queued request, set once when the request
    /// enters `waiting` so a re-queued admission attempt keeps the original
    /// clock instead of restarting it.
    private var queueWaitDeadlines: [String: UInt64] = [:]
    /// Requests re-queued because pool or MLX memory was full. They wait on
    /// a saturated resource, so their admission clock never restarts.
    private var resourceDeferredRequests: Set<String> = []
    private var queueWaitTimeoutTasks: [String: Task<Void, Never>] = [:]
    private var pendingBindingChecks = 0
    private var pendingLocalBindingChecks = 0
    /// SPEC-001-R011: local rows wait until this uptime; see `refreshLocalHold`.
    private var localHoldUntilNanoseconds: UInt64 = 0
    private var localRowsHeld = false
    /// The last window ended early for a buyer: its rows' KV ends before their
    /// block tables, so they are parked, never decoded further or retained.
    private var localWindowEndedEarly = false
    private var localWakeTask: Task<Void, Never>?
    /// Back-to-back buyers do not each cost a local row its prefill.
    private static let localResumeCalmNanoseconds: UInt64 = 2_000_000_000
    private var pendingBindingTokenCount = 0
    private var nextAdmissionSequence: UInt64 = 0
    private var currentAdmissionSequence: UInt64 = 0
    private var admissionTurnWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    private var requestAdmissionSequences: [String: UInt64] = [:]
    private var admittingRequests: [String: ContinuousBatchSchedulerRequest] = [:]
    /// The queue head last logged as deferred for MLX's memory limit.
    private var lastMemoryDeferredRequestID: String?
    private var nativeMTPReservedRoundBytes = 0
    /// Bumped whenever a row applies a token or reaches a terminal result:
    /// the pump's no-progress guard compares it across passes.
    private var rowProgressEvents = 0
    /// Issue #2341: decode steps run, and the sum over them of active rows
    /// (prefilling plus decoding). Rows snapshot both at join and finish.
    private var servedPathDecodeSteps: UInt64 = 0
    private var servedPathActiveRowSum: UInt64 = 0
    /// Consecutive pump passes that ran a decode step yet applied no token
    /// and finished no row.
    private var decodePassesWithoutProgress = 0
    /// Decode time the decoding rows are still owed for the last prefill turn
    /// that ran while they waited (`decodeSharePerPrefillTimeNumerator`).
    private var decodeShareOwedNanoseconds: UInt64 = 0
    /// A pump that keeps stepping active rows without a token or terminal
    /// result for this many passes fails them instead of spinning.
    static let decodePassesWithoutProgressLimit = 64
    #if DEBUG
    private var testDecodeStepsAreNoOps = false
    func setTestDecodeStepsAreNoOps(_ value: Bool) { testDecodeStepsAreNoOps = value }
    /// Cancels this request after `beginDecodeStep` of its next pause token
    /// and before that token is delivered. Tests the in-flight release order.
    private var testCancelDuringPauseExtendRequestID: String?
    func setTestCancelDuringPauseExtend(_ requestID: String?) {
        testCancelDuringPauseExtendRequestID = requestID
    }
    /// Cancels this request inside `finishTerminal`, before block release.
    /// The pause fence must still be up across that await.
    private var testCancelAtTerminalReleaseRequestID: String?
    func setTestCancelAtTerminalRelease(_ requestID: String?) {
        testCancelAtTerminalReleaseRequestID = requestID
    }
    #endif
    private var nativeMTPRoundByteReservations: [UUID: Int] = [:]
    private var activePrompt: [String: Row] = [:]
    private var promptOrder: [String] = []
    private var activeDecode: [String: Row] = [:]
    /// Active rows whose last block-extension attempt hit `capacityExceeded`.
    /// Cleared whenever any row releases blocks; if every active row lands
    /// here, one row is preempted deterministically so the others finish.
    private var capacitySuspendedIDs: Set<String> = []
    /// Rows preempted under paged-pool deadlock, ordered by admission sequence
    /// so the oldest resumes first once blocks free. Already-emitted tokens
    /// stay intact and their KV prefix is recomputed on resume.
    private var preemptedRows: [Row] = []
    /// Terminal rows produced by a prefill-tile pause. Finished only after
    /// that prefill returns: completing one here would re-enter the model
    /// container the prefill still holds.
    private var prefillPauseCompletions: [(requestID: String, completion: DecodeRowCompletion)] = []
    private var requestWaiters: [String: [Waiter]] = [:]
    private var knownRequests: [String: RequestFingerprint] = [:]
    // Row dictionaries may lose an entry before its awaited native release.
    // Counts also cover rejected retained-cache cleanup and same-ID retries.
    private var requestRetirementCounts: [String: Int] = [:]
    private var terminalResults: [String: ContinuousBatchSchedulerResult] = [:]
    private var disabledNativeMTPTupleFences: Set<NativeMTPTupleFence> = []
    private var nativeMTPRowsWithStagedMutation: Set<String> = []
    private var nativeMTPIntegrityProbeInFlight = false
    /// Issue #2404: the production integrity probe (canary or self-check) now
    /// in flight. Buyer submits wait it out instead of being refused; the lab
    /// probe group keeps refusing them.
    private var activeNativeMTPIntegrityProbe: UInt64?
    private var nativeMTPIntegrityProbeCounter: UInt64 = 0
    /// SPEC-048-R007 in-flight load gate. Engages as soon as active rows exceed
    /// the smallest signed bound among native rows; releases only after
    /// `nativeMTPLoadGateReleaseRounds` consecutive decode rounds at or below
    /// it, so a row finishing and another arriving cannot flap the depth.
    private var nativeMTPLoadGateEngaged = false
    private var nativeMTPTupleBreakers: [NativeMTPTupleFence: NativeMTPTupleCircuitBreakerState] = [:]
    #if DEBUG || MACPROVIDER_LAB_HARNESS
    private var labJourneyResourceObserver: NativeMTPJourneyResourceObserver?
    private var labJourneyReservationContext: (requestID: String, generatedTokens: Int, depth: Int)?
    private var labNativeMTPLoadGateRecorder: NativeMTPLoadGateRecorder?
    private var labNativeMTPProposalOverride: NativeMTPLabProposalOverride?
    private var labNativeMTPPhaseTrap: NativeMTPLabPhaseTrap?
    private var labNativeMTPPostoutputFault: NativeMTPLabPostoutputFault?
    private var labNativeMTPCommitTimingObserver: NativeMTPLabCommittedTokenTimingObserver?
    private var labNativeMTPNumericalOracle: NativeMTPLabNumericalOracle.Binding?
    private var labNativeMTPDecodeOutputCap: NativeMTPLabDecodeOutputCap?
    /// Lab-only batch-composition fence. The journey harness installs the exact
    /// request order before submitting a batch; the pump stays stopped until
    /// every named row is queued, then consumes them in that order.
    private var labBatchComposition: [String]?
    /// Set by a request-named fence (`LabRequestFence`): when the fence
    /// releases, its rows also take admission sequences in fence order, so
    /// decode row order follows the fence and not HTTP arrival.
    private var labBatchCompositionOrdersAdmission = false
    private struct LabNativeMTPProbeGroup {
        let id = UUID()
        var pending: Set<String>
        var running: Set<String> = []
        var depth: Int?
    }
    private var labNativeMTPProbeGroup: LabNativeMTPProbeGroup?
    #endif
    #if !DEBUG && !MACPROVIDER_LAB_HARNESS
    private var labNativeMTPLoadGateRecorder: NativeMTPLoadGateRecorder?
    private var labNativeMTPCommitTimingObserver: NativeMTPLabCommittedTokenTimingObserver?
    private var labNativeMTPNumericalOracle: NativeMTPLabNumericalOracle.Binding?
    private var labNativeMTPDecodeOutputCap: NativeMTPLabDecodeOutputCap?
    #endif
    private var nativeMTPLoadGateCalmRounds = 0
    static let nativeMTPLoadGateReleaseRounds = 8
    private var pendingTerminalDeliveries: [String: PendingTerminalDelivery] = [:]
    private var stoppingWaiterIDs: Set<UUID> = []
    private var stoppingActiveWaiters: [UUID: StoppingActiveWaiter] = [:]
    private var deferredTerminalCompletions: [String: DeferredTerminalCompletion] = [:]
    private var deliveredRetainedOwners: [UUID: DeliveredRetainedOwner] = [:]
    private var terminalResultOrder: [String] = []
    private var dedupeTombstones: Set<String> = []
    private var dedupeTombstoneOrder: [String] = []
    private var cancelledIDs: Set<String> = []
    /// SPEC-038 AC-6c: decoding rows asked to end as a normal `.stop` at their
    /// next applied token (a serial tool turn completed its first tool call).
    private var earlyStopIDs: Set<String> = []
    private var decodeWindowControl: ContinuousBatchDecodeWindowControl?
    /// Row order of the running window; step tokens are positional to it.
    private var streamedWindowIDs: [String] = []
    private var nextStreamedWindowStep = 0
    /// Kept until the hop's outputs are applied so a completion decided while
    /// streaming still fences a later `cancel(requestID:)`.
    private var streamedWindowRows: [String: StreamedWindowRow] = [:]
    private var draining = false
    private var cleanupFailedClosed = false
    private var backendCancellationPending = false
    private var pumpRestartRequested = false
    private var pumpRunning = false
    private var diagnostics: [ContinuousBatchSchedulerDiagnostic] = []
    private var sharedForwardCalls = 0
    private var prefillCalls = 0
    private var maxObservedBatchDepth = 0

    typealias IdleRetainedPagedKVReclaimer = @Sendable (Set<String>) async -> Bool

    private let reclaimIdleRetainedPagedKV: IdleRetainedPagedKVReclaimer?

    init(
        configuration: ContinuousBatchSchedulerConfiguration,
        allocator: PagedKVBlockAllocator,
        backend: any ContinuousBatchSchedulerBackend,
        replayAuthority: any ContinuousBatchSchedulerReplayAuthority,
        contiguousCacheBridge: (any ContinuousBatchRetainedCacheBridge)? = nil,
        reclaimIdleRetainedPagedKV: IdleRetainedPagedKVReclaimer? = nil,
        clock: ContinuousBatchSchedulerClock = .system
    ) {
        // SPEC-038 FR-CB9: the one place every batching path passes through.
        // Serve and the lab commands refuse earlier with a clean error; this
        // stops any other caller from batching rows on the serial-only route.
        let refusal = SmallMRoute.batchingRefusal(route: SmallMRoute.processRoute, entry: "ContinuousBatchScheduler")
        precondition(refusal == nil, refusal ?? "")
        self.configuration = configuration
        self.tokenDeliveryCapacity = ContinuousBatchTokenDeliveryCapacity(
            limit: configuration.tokenDeliveryTaskLimit
        )
        self.allocator = allocator
        self.backend = backend
        self.replayAuthority = replayAuthority
        self.contiguousCacheBridge = contiguousCacheBridge
        self.reclaimIdleRetainedPagedKV = reclaimIdleRetainedPagedKV
        self.clock = clock
        self.arrivalGauge = ContinuousBatchArrivalGauge(enabled: configuration.prefillTimeShare, clock: clock)
    }

    static func localCapabilityReason(
        descriptor: PagedKVDescriptor,
        tuple: ContinuousBatchingRequestedTuple,
        moePromotionEvidenceAvailable: Bool = false
    ) -> String? {
        guard tuple.isAdmitted(by: descriptor) else {
            return "local_paged_kv_descriptor_mismatch"
        }
        if tuple.requiresMoE && !moePromotionEvidenceAvailable {
            return "moe_promotion_evidence_unavailable"
        }
        return nil
    }

    func submit(
        _ request: ContinuousBatchSchedulerRequest,
        admissionWaitPolicy: ContinuousBatchAdmissionWaitPolicy = .configuredTimeout,
        tokenSink: @escaping ContinuousBatchSchedulerTokenSink = { _ in },
        onStarted: (@Sendable () -> Void)? = nil
    ) async throws -> ContinuousBatchSchedulerResult {
        arrivalGauge.end(request.id)
        do {
            try Task.checkCancellation()
        } catch {
            await discardUnacceptedRetainedCache(for: request)
            throw error
        }
        if cleanupFailedClosed {
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_scheduler_failed_closed")
        }
        if !request.nativeMTPIntegrityProbe {
            do {
                try await waitOutNativeMTPIntegrityProbe()
            } catch {
                await discardUnacceptedRetainedCache(for: request)
                throw error
            }
        }
        if nativeMTPIntegrityProbeInFlight && !request.nativeMTPIntegrityProbe {
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.backpressure
        }
        if let reason = Self.localCapabilityReason(
            descriptor: configuration.descriptor,
            tuple: configuration.tuple,
            moePromotionEvidenceAvailable: configuration.moePromotionEvidenceAvailable
        ) {
            record(.localCapabilityMissing)
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.unsupported(reason)
        }
        if request.cachedPromptTokens > 0
            && request.retainedPagedKVSequence == nil
            && request.promptSnapshotCache?.tokenCount != request.cachedPromptTokens {
            record(.stickyCacheUnsupported)
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_paged_kv_handoff_unavailable")
        }
        let trimmedConversationKey = request.conversationKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.cachedPromptTokens > 0 && trimmedConversationKey.isEmpty {
            record(.stickyCacheUnsupported)
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_cached_tokens_require_conversation_key")
        }
        if request.cachedPromptTokens > 0 && request.cachedPromptTokens >= request.promptTokens.count {
            record(.stickyCacheUnsupported)
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_invalid_cached_prompt_tokens")
        }
        let (contextTokens, contextOverflow) = request.promptTokens.count.addingReportingOverflow(
            request.maxOutputTokens
        )
        if contextOverflow || contextTokens > configuration.maxRequestTokens {
            try? FileHandle.standardError.write(contentsOf: Data(Self.contextRejectedTelemetryLine(
                promptTokens: request.promptTokens.count,
                maxOutputTokens: request.maxOutputTokens,
                cap: configuration.maxRequestTokens,
                provenance: request.ingestProvenance
            ).utf8))
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.contextLengthExceeded(
                promptTokens: request.promptTokens.count,
                maxOutputTokens: request.maxOutputTokens,
                contextTokens: configuration.maxRequestTokens
            )
        }
        guard !request.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.id.lengthOfBytes(using: .utf8) <= configuration.maxRequestIDBytes,
              !request.promptTokens.isEmpty,
              request.promptTokens.allSatisfy({ (0..<configuration.vocabularySize).contains($0) }),
              request.stopTokenSequences.count <= configuration.maxStopSequences,
              request.stopTokenSequences.allSatisfy({ sequence in
                  !sequence.isEmpty
                      && sequence.count <= configuration.maxStopSequenceTokens
                      && sequence.allSatisfy { (0..<configuration.vocabularySize).contains($0) }
              }),
              let retainedTokenCost = validatedRetainedTokenCost(for: request),
              retainedTokenCost <= configuration.maxRequestTokens else {
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_invalid_request")
        }
        if let fence = request.nativeMTPTupleFence,
           disabledNativeMTPTupleFences.contains(fence) {
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.requestFailed(
                "continuous_batching_native_mtp_tuple_disabled"
            )
        }
        guard queueHasCapacity(addingTokenCost: retainedTokenCost) else {
            record(.backpressureRejected)
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.backpressure
        }
        guard nextAdmissionSequence < UInt64.max else {
            cleanupFailedClosed = true
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_admission_sequence_exhausted")
        }
        let admissionSequence = nextAdmissionSequence
        nextAdmissionSequence += 1
        // Local requests never use up the buyers' queue limits.
        let queuedTokenCost = request.localLease == nil ? retainedTokenCost : 0
        pendingBindingChecks += 1
        pendingLocalBindingChecks += request.localLease == nil ? 0 : 1
        pendingBindingTokenCount += queuedTokenCost
        CBTrace.log(request.id, "sch_submit seq=\(admissionSequence) cur=\(currentAdmissionSequence) active=\(activeDecode.count)")
        let bindingsAreValid = await localBindingsAreValid()
        CBTrace.log(request.id, "sch_bindings")
        await waitForAdmissionTurn(admissionSequence)
        CBTrace.log(request.id, "sch_turn")
        pendingBindingChecks -= 1
        pendingLocalBindingChecks -= request.localLease == nil ? 0 : 1
        pendingBindingTokenCount -= queuedTokenCost
        guard bindingsAreValid else {
            record(.localCapabilityMissing)
            finishAdmissionTurn(admissionSequence)
            await discardUnacceptedRetainedCache(for: request)
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_local_binding_mismatch")
        }
        do {
            try Task.checkCancellation()
        } catch {
            finishAdmissionTurn(admissionSequence)
            await discardUnacceptedRetainedCache(for: request)
            throw error
        }
        let waiterID = UUID()
        let delivery = ContinuousBatchTokenDelivery(
            bufferLimit: configuration.tokenDeliveryBufferLimit,
            timeoutNanoseconds: configuration.tokenDeliveryTimeoutNanoseconds,
            capacity: tokenDeliveryCapacity,
            sink: tokenSink,
            onStarted: onStarted
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(
                    request,
                    admissionSequence: admissionSequence,
                    admissionWaitPolicy: admissionWaitPolicy,
                    waiterID: waiterID,
                    continuation: continuation,
                    delivery: delivery
                )
                CBTrace.log(request.id, "sch_enqueued waiting=\(waiting.count) active=\(activeDecode.count)")
                finishAdmissionTurn(admissionSequence)
            }
        } onCancel: {
            Task { await self.cancelWaiter(requestID: request.id, waiterID: waiterID) }
        }
    }

    func cancel(requestID: String) {
        guard terminalResults[requestID] == nil, knownRequests[requestID] != nil else { return }
        // Once generation has produced its terminal result, accepted token
        // delivery owns completion ordering. Cancellation cannot overtake that
        // delivery fence and rewrite the already-decided terminal state.
        if pendingTerminalDeliveries[requestID] != nil {
            return
        }
        // A row that already reached its terminal or failure token inside the
        // running window has a decided outcome, as it would have had the token
        // been applied at a one-step hop boundary; the window boundary applies it.
        if streamedWindowRows[requestID]?.completion != nil {
            return
        }
        // A pause step that already decided length, stop, or failure is the
        // same fence. The token was delivered; the terminal is applied when
        // prefill returns. Recording a cancel here would rewrite it.
        if prefillPauseCompletions.contains(where: { $0.requestID == requestID }) {
            return
        }
        cancelledIDs.insert(requestID)
        RowLifecycleTrace.note(requestID, "cancel")
        decodeWindowControl?.markCancelled(requestID)
        ensurePump()
    }

    /// SPEC-038 AC-6c: end a decoding row as a normal `.stop` at its next
    /// applied token. The serial path stops a serial tool turn (SPEC-018,
    /// `parallel_tool_calls` omitted/false) once the first tool call is
    /// complete; the batched caller truncates the row's tokens back to that
    /// exact point, so this only bounds wasted decode. A row that is not
    /// decoding (queued, prefilling, or already terminal) is left alone.
    func stopEarly(requestID: String) {
        guard activeDecode[requestID] != nil
                || activePrompt[requestID]?.isRecomputingDecodePrefix == true
                || preemptedRows.contains(where: { $0.request.id == requestID }) else { return }
        earlyStopIDs.insert(requestID)
    }

    func disableNativeMTPTuple(_ fence: NativeMTPTupleFence) async {
        disabledNativeMTPTupleFences.insert(fence)
        var keptWaiting: [ContinuousBatchSchedulerRequest] = []
        for request in waiting {
            guard request.nativeMTPTupleFence == fence else {
                keptWaiting.append(request)
                continue
            }
            await finishQueued(
                request,
                status: .requestFailed,
                errorCode: "continuous_batching_native_mtp_tuple_disabled"
            )
        }
        waiting = keptWaiting
        let disabledPromptIDs = activePrompt.compactMap { requestID, row in
            row.request.nativeMTPTupleFence == fence ? requestID : nil
        }
        for requestID in disabledPromptIDs {
            guard var row = activePrompt[requestID] else { continue }
            row.decodePath = .ordinary
            row.nativeMTPAdaptation = nil
            row.nativeMTPDirective = nil
            activePrompt[requestID] = row
        }
        for index in preemptedRows.indices where preemptedRows[index].request.nativeMTPTupleFence == fence {
            preemptedRows[index].decodePath = .ordinary
            preemptedRows[index].nativeMTPAdaptation = nil
            preemptedRows[index].nativeMTPDirective = nil
            preemptedRows[index].nativeMTPFusedOrdinaryDecode = false
        }
        await fenceDisabledActiveNativeMTPRows()
        ensurePump()
    }

    /// Lifts the fence of a tuple the runtime re-admits after a coordinator
    /// `bank_mismatch` (SPEC-048-R016 v0.1.48). Rows already moved to ordinary
    /// decode stay ordinary; only later requests may take native MTP again.
    func enableNativeMTPTuple(_ fence: NativeMTPTupleFence) {
        disabledNativeMTPTupleFences.remove(fence)
    }

    func drain() async throws -> ContinuousBatchDrainPermit {
        guard !cleanupFailedClosed else {
            throw ContinuousBatchSchedulerError.unsupported(
                "continuous_batching_scheduler_failed_closed"
            )
        }
        draining = true
        record(.drained)
        while !waiting.isEmpty {
            let request = waiting.removeFirst()
            await finishQueued(
                request,
                status: .rejected,
                errorCode: "continuous_batching_draining"
            )
        }
        ensurePump()
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let (candidateDeadline, deadlineOverflow) = startedAt.addingReportingOverflow(
            configuration.drainTimeoutNanoseconds
        )
        var deadline = deadlineOverflow ? UInt64.max : candidateDeadline
        var forcedCancellation = false
        while pendingBindingChecks > 0 || !waiting.isEmpty || !admittingRequests.isEmpty
            || !activePrompt.isEmpty || !activeDecode.isEmpty || !preemptedRows.isEmpty
            || !pendingTerminalDeliveries.isEmpty
            || !stoppingActiveWaiters.isEmpty || !deferredTerminalCompletions.isEmpty
            || !requestRetirementCounts.isEmpty || pumpRunning || backendCancellationPending {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline {
                if forcedCancellation {
                    cleanupFailedClosed = true
                    throw ContinuousBatchSchedulerError.drainTimedOut
                }
                cleanupFailedClosed = true
                record(.forcedDrainStarted)
                forcedCancellation = true
                cancelledIDs.formUnion(admittingRequests.keys)
                cancelledIDs.formUnion(activePrompt.keys)
                cancelledIDs.formUnion(activeDecode.keys)
                cancelledIDs.formUnion(preemptedRows.map(\.request.id))
                stopPendingTerminalDeliveriesForDrain()
                startBackendCancellation()
                let (graceDeadline, graceOverflow) = now.addingReportingOverflow(
                    configuration.drainCancellationGraceNanoseconds
                )
                deadline = graceOverflow ? UInt64.max : graceDeadline
            }
            do {
                try await Task.sleep(nanoseconds: 10_000_000)
            } catch {
                throw error
            }
        }
        if forcedCancellation {
            cleanupFailedClosed = true
            throw ContinuousBatchSchedulerError.drainTimedOut
        }
        guard !cleanupFailedClosed else {
            throw ContinuousBatchSchedulerError.unsupported(
                "continuous_batching_scheduler_failed_closed"
            )
        }
        return ContinuousBatchDrainPermit(
            schedulerID: schedulerID,
            snapshot: configuration.snapshot
        )
    }

    func validatesQuiescentDrainPermit(_ permit: ContinuousBatchDrainPermit) -> Bool {
        !cleanupFailedClosed
            && permit.schedulerID == schedulerID
            && permit.snapshot == configuration.snapshot
            && pendingBindingChecks == 0
            && waiting.isEmpty
            && admittingRequests.isEmpty
            && activePrompt.isEmpty
            && activeDecode.isEmpty
            && preemptedRows.isEmpty
            && pendingTerminalDeliveries.isEmpty
            && stoppingActiveWaiters.isEmpty
            && deferredTerminalCompletions.isEmpty
            && requestRetirementCounts.isEmpty
            && !pumpRunning
            && !backendCancellationPending
    }

    /// Called from an uncancelled task before an errored buyer releases its
    /// inference permit. A surviving duplicate owns cancellation; this barrier
    /// neither cancels its row nor waits for unrelated scheduler work.
    func awaitRequestRetirement(requestID: String) async throws {
        while true {
            guard !cleanupFailedClosed else {
                throw ContinuousBatchSchedulerError.unsupported(
                    "continuous_batching_scheduler_failed_closed"
                )
            }
            guard requestRetirementCounts[requestID] != nil else { return }
            ensurePump()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func beginRequestRetirement(_ requestID: String) {
        requestRetirementCounts[requestID, default: 0] += 1
    }

    private func endRequestRetirement(_ requestID: String) {
        if let count = requestRetirementCounts[requestID], count > 1 {
            requestRetirementCounts[requestID] = count - 1
        } else {
            requestRetirementCounts.removeValue(forKey: requestID)
        }
    }

    /// The caller holds exclusive inference access and invokes this from an
    /// uncancelled task: finishing a canceled submit is not native retirement.
    /// Unlike drain(), this barrier leaves the scheduler available afterward.
    func cancelAndAwaitSelfCheckCleanup(requestIDs: [String]) async throws {
        for requestID in requestIDs {
            cancel(requestID: requestID)
        }
        if !isQuiescentForNativeMTPProbe() && !cleanupFailedClosed {
            startBackendCancellation()
            ensurePump()
        }
        while true {
            guard !cleanupFailedClosed else {
                throw ContinuousBatchSchedulerError.unsupported(
                    "continuous_batching_scheduler_failed_closed"
                )
            }
            if isQuiescentForNativeMTPProbe() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func isQuiescentForNativeMTPProbe() -> Bool {
        !nativeMTPIntegrityProbeInFlight && nativeMTPProbeWorkIsQuiescent()
    }

    private func nativeMTPProbeWorkIsQuiescent() -> Bool {
        !cleanupFailedClosed
            && pendingBindingChecks == 0
            && waiting.isEmpty
            && admittingRequests.isEmpty
            && activePrompt.isEmpty
            && activeDecode.isEmpty
            && preemptedRows.isEmpty
            && pendingTerminalDeliveries.isEmpty
            && stoppingActiveWaiters.isEmpty
            && deferredTerminalCompletions.isEmpty
            && requestRetirementCounts.isEmpty
            && !pumpRunning
            && !backendCancellationPending
    }

    func submitNativeMTPIntegrityProbe(
        _ request: ContinuousBatchSchedulerRequest
    ) async throws -> ContinuousBatchSchedulerResult {
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        if var group = labNativeMTPProbeGroup {
            guard request.nativeMTPIntegrityProbe, request.decodePath == .nativeMTP,
                  request.nativeMTPMaximumProposalDepth > 0,
                  group.pending.contains(request.id),
                  group.depth == nil || group.depth == request.nativeMTPMaximumProposalDepth else {
                throw ContinuousBatchSchedulerError.backpressure
            }
            group.pending.remove(request.id)
            group.running.insert(request.id)
            group.depth = request.nativeMTPMaximumProposalDepth
            labNativeMTPProbeGroup = group
            do {
                let result = try await submit(request)
                await finishLabNativeMTPProbe(requestID: request.id)
                return result
            } catch {
                // A missing row would leave the composition fence waiting forever.
                // Cancel peers before releasing the group-owned exclusion barrier.
                labBatchComposition = nil
                labNativeMTPProbeGroup?.pending.removeAll()
                for id in labNativeMTPProbeGroup?.running ?? [] { cancel(requestID: id) }
                await finishLabNativeMTPProbe(requestID: request.id)
                throw error
            }
        }
        #endif
        guard request.nativeMTPIntegrityProbe,
              request.decodePath == .nativeMTP,
              isQuiescentForNativeMTPProbe() else {
            throw ContinuousBatchSchedulerError.backpressure
        }
        nativeMTPIntegrityProbeInFlight = true
        nativeMTPIntegrityProbeCounter &+= 1
        let probeID = nativeMTPIntegrityProbeCounter
        activeNativeMTPIntegrityProbe = probeID
        // Issue #2404: the probe returns as soon as its caller is cancelled
        // (the canary deadline), wherever inside submit it is waiting, and
        // the exclusion ends on every exit path. The row itself is cancelled
        // and retires through the pump as any cancelled row does.
        let race = NativeMTPIntegrityProbeRace()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard race.install(continuation) else {
                    endNativeMTPIntegrityProbe(probeID, cancelRequestID: request.id)
                    return
                }
                race.setInner(Task {
                    let outcome: Result<ContinuousBatchSchedulerResult, Error>
                    do {
                        outcome = .success(try await self.submit(request))
                    } catch {
                        outcome = .failure(error)
                    }
                    await self.endNativeMTPIntegrityProbe(probeID, cancelRequestID: nil)
                    race.resume(outcome)
                })
            }
        } onCancel: {
            if race.cancel() {
                Task { await self.endNativeMTPIntegrityProbe(probeID, cancelRequestID: request.id) }
            }
        }
    }

    private func endNativeMTPIntegrityProbe(_ probeID: UInt64, cancelRequestID: String?) {
        if let cancelRequestID {
            cancel(requestID: cancelRequestID)
        }
        guard activeNativeMTPIntegrityProbe == probeID else { return }
        activeNativeMTPIntegrityProbe = nil
        nativeMTPIntegrityProbeInFlight = false
    }

    /// The longest a buyer submit waits for an integrity probe before the
    /// old `.backpressure` refusal. The canary deadline (50 s of its 60 s
    /// window) cancels the probe well before this.
    static let nativeMTPIntegrityProbeBuyerWaitNanoseconds: UInt64 = 60_000_000_000

    private func waitOutNativeMTPIntegrityProbe() async throws {
        guard activeNativeMTPIntegrityProbe != nil else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        while activeNativeMTPIntegrityProbe != nil {
            if DispatchTime.now().uptimeNanoseconds &- started >= Self.nativeMTPIntegrityProbeBuyerWaitNanoseconds {
                throw ContinuousBatchSchedulerError.backpressure
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func stopPendingTerminalDeliveriesForDrain() {
        for requestID in pendingTerminalDeliveries.keys.sorted() {
            guard let pending = pendingTerminalDeliveries[requestID] else { continue }
            for waiter in pending.waiters
            where pending.remainingWaiterIDs.contains(waiter.id)
                && stoppingWaiterIDs.insert(waiter.id).inserted {
                waiter.delivery.stop(afterStopping: {
                    Task { await self.finishStoppedWaiter(requestID: requestID, waiterID: waiter.id) }
                })
            }
        }
    }

    func metrics() -> ContinuousBatchSchedulerMetrics {
        ContinuousBatchSchedulerMetrics(
            slotsTotal: configuration.maxActiveRows,
            slotsFree: max(0, configuration.maxActiveRows - occupiedSlots),
            waitingCount: waiting.count + pendingBindingChecks,
            activeDecodeRows: activeDecode.count + preemptedBuyerRows.filter(\.isRecomputingDecodePrefix).count,
            activePromptRows: activePrompt.count + admittingRequests.count
                + preemptedBuyerRows.filter { !$0.isRecomputingDecodePrefix }.count,
            sharedForwardCalls: sharedForwardCalls,
            prefillCalls: prefillCalls,
            maxObservedBatchDepth: maxObservedBatchDepth,
            retainedTerminalResults: terminalResults.count,
            retainedDedupeTombstones: dedupeTombstones.count,
            attachedWaiters: requestWaiters.values.reduce(0) { $0 + $1.count }
                + pendingTerminalDeliveries.values.reduce(0) { $0 + $1.waiters.count }
                + stoppingActiveWaiters.count
                + deferredTerminalCompletions.values.reduce(0) { $0 + $1.waiters.count },
            retainedDiagnostics: diagnostics.count,
            diagnostics: diagnostics
        )
    }

    private func enqueue(
        _ request: ContinuousBatchSchedulerRequest,
        admissionSequence: UInt64,
        admissionWaitPolicy: ContinuousBatchAdmissionWaitPolicy,
        waiterID: UUID,
        continuation: CheckedContinuation<ContinuousBatchSchedulerResult, Error>,
        delivery: ContinuousBatchTokenDelivery
    ) {
        guard let requestFingerprint = RequestFingerprint(request) else {
            delivery.finish()
            scheduleDiscardUnacceptedRetainedCache(for: request)
            continuation.resume(throwing: ContinuousBatchSchedulerError.requestFailed(
                "continuous_batching_request_fingerprint_failed"
            ))
            return
        }
        if Task.isCancelled {
            delivery.finish()
            scheduleDiscardUnacceptedRetainedCache(for: request)
            continuation.resume(throwing: CancellationError())
            return
        }
        if let known = knownRequests[request.id], known != requestFingerprint {
            delivery.finish()
            scheduleDiscardUnacceptedRetainedCache(for: request)
            continuation.resume(throwing: ContinuousBatchSchedulerError.duplicateRequestMismatch)
            return
        }
        if let terminal = terminalResults[request.id] {
            delivery.finish()
            scheduleDiscardUnacceptedRetainedCache(for: request)
            continuation.resume(returning: terminal.withSettlementDisposition(.nonSettlingReplay))
            return
        }
        if var pending = pendingTerminalDeliveries[request.id] {
            // Pre-admission for *this* caller: a duplicate that could not be
            // attached to the in-flight terminal delivery. Its own delivery
            // has never been offered an event, so nothing reached this buyer
            // and re-sending the same id is safe — it attaches or replays.
            guard pending.waiters.count < configuration.duplicateWaiterLimit else {
                record(.backpressureRejected)
                delivery.finish()
                scheduleDiscardUnacceptedRetainedCache(for: request)
                continuation.resume(throwing: ContinuousBatchSchedulerError.backpressure)
                return
            }
            scheduleDiscardUnacceptedRetainedCache(for: request)
            let waiter = Waiter(
                id: waiterID,
                continuation: continuation,
                delivery: delivery
            )
            if let token = pending.result.outputTokens.last,
               let snapshot = pending.result.snapshot {
                let replay = ContinuousBatchSchedulerTokenEvent(
                    requestID: request.id,
                    tokenIndex: pending.result.outputTokens.count - 1,
                    token: token,
                    replayTokens: pending.result.outputTokens,
                    snapshot: snapshot
                )
                // Still pre-admission for this caller: `delivery` is the
                // new waiter's, freshly built in `submit()`, and this replay
                // is the first event ever offered to it. A refusal here means
                // the caller has seen nothing.
                guard delivery.offer(replay) else {
                    record(.backpressureRejected)
                    delivery.finish()
                    continuation.resume(throwing: ContinuousBatchSchedulerError.backpressure)
                    return
                }
            }
            pending.waiters.append(waiter)
            pending.remainingWaiterIDs.insert(waiterID)
            pendingTerminalDeliveries[request.id] = pending
            delivery.finish(afterDraining: { delivered in
                Task {
                    await self.finishTerminalDelivery(
                        requestID: request.id,
                        waiterID: waiterID,
                        delivered: delivered
                    )
                }
            })
            return
        }
        if dedupeTombstones.contains(request.id) {
            delivery.finish()
            scheduleDiscardUnacceptedRetainedCache(for: request)
            continuation.resume(throwing: ContinuousBatchSchedulerError.idempotencyWindowExpired)
            return
        }
        if draining {
            delivery.finish()
            scheduleDiscardUnacceptedRetainedCache(for: request)
            continuation.resume(throwing: ContinuousBatchSchedulerError.drained)
            return
        }
        if knownRequests[request.id] != nil {
            // Same shape as the `pendingTerminalDeliveries` guard above:
            // the duplicate never attached and never received an event.
            let deferredWaiterCount = deferredTerminalCompletions[request.id]?.waiters.count ?? 0
            guard requestWaiters[request.id, default: []].count + deferredWaiterCount
                    < configuration.duplicateWaiterLimit else {
                record(.backpressureRejected)
                delivery.finish()
                scheduleDiscardUnacceptedRetainedCache(for: request)
                continuation.resume(throwing: ContinuousBatchSchedulerError.backpressure)
                return
            }
            scheduleDiscardUnacceptedRetainedCache(for: request)
            requestWaiters[request.id, default: []].append(Waiter(
                id: waiterID,
                continuation: continuation,
                delivery: delivery
            ))
            if let row = activeDecode[request.id]
                ?? activePrompt[request.id]
                ?? preemptedRows.first(where: { $0.request.id == request.id }),
               let token = row.outputTokens.last {
                let replay = ContinuousBatchSchedulerTokenEvent(
                    requestID: row.request.id,
                    tokenIndex: row.outputTokens.count - 1,
                    token: token,
                    replayTokens: row.outputTokens,
                    snapshot: row.snapshot
                )
                // First offer to this waiter's own fresh delivery, as
                // above: the attach is rolled back and the caller has seen
                // no output, so this stays the pre-admission classification
                // even though the request it tried to join is decoding.
                if !delivery.offer(replay) {
                    var retained = requestWaiters[request.id] ?? []
                    retained.removeAll { $0.id == waiterID }
                    if retained.isEmpty {
                        requestWaiters.removeValue(forKey: request.id)
                        cancel(requestID: request.id)
                    } else {
                        requestWaiters[request.id] = retained
                    }
                    delivery.finish()
                    continuation.resume(throwing: ContinuousBatchSchedulerError.backpressure)
                }
            }
            return
        }
        guard let retainedTokenCost = validatedRetainedTokenCost(for: request),
              queueHasCapacity(addingTokenCost: retainedTokenCost) else {
            record(.backpressureRejected)
            delivery.finish()
            scheduleDiscardUnacceptedRetainedCache(for: request)
            continuation.resume(throwing: ContinuousBatchSchedulerError.backpressure)
            return
        }
        // A native-MTP integrity probe is local: it never settles and never
        // reaches a buyer, and its ID is deterministic per challenge. Claiming
        // it in the durable replay window would make the next process's
        // self-test a replay and keep the tuple unadmitted after a restart.
        if !request.nativeMTPIntegrityProbe {
        do {
            switch try replayAuthority.claim(ContinuousBatchSchedulerReplayKey(
                requestID: request.id,
                fingerprintSHA256: requestFingerprint.sha256,
                ingestProvenance: request.ingestProvenance
            )) {
            case .claimed:
                break
            case .duplicateSameRequest:
                delivery.finish()
                scheduleDiscardUnacceptedRetainedCache(for: request)
                continuation.resume(throwing: ContinuousBatchSchedulerError.idempotencyWindowExpired)
                return
            case .duplicateMismatchedRequest:
                delivery.finish()
                scheduleDiscardUnacceptedRetainedCache(for: request)
                continuation.resume(throwing: ContinuousBatchSchedulerError.duplicateRequestMismatch)
                return
            }
        } catch {
            delivery.finish()
            scheduleDiscardUnacceptedRetainedCache(for: request)
            continuation.resume(throwing: ContinuousBatchSchedulerError.idempotencyAuthorityUnavailable)
            return
        }
        }
        beginRequestRetirement(request.id)
        knownRequests[request.id] = requestFingerprint
        requestAdmissionSequences[request.id] = admissionSequence
        requestWaiters[request.id, default: []].append(Waiter(
            id: waiterID,
            continuation: continuation,
            delivery: delivery
        ))
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        installLabRequestFenceIfNamed(request.id)
        #endif
        waiting.append(request)
        if case .configuredTimeout = admissionWaitPolicy {
            beginQueueWait(requestID: request.id)
        }
        if request.localLease == nil, request.decodePath == .nativeMTP { yieldLocalRowsToNativeMTPBuyer() }
        ensurePump()
    }

    /// Starts the bounded admission clock for a request that just entered the
    /// waiting queue.
    private func beginQueueWait(requestID: String) {
        let timeout = configuration.queueWaitTimeoutNanoseconds
        guard timeout > 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let (candidate, overflow) = now.addingReportingOverflow(timeout)
        queueWaitDeadlines[requestID] = overflow ? UInt64.max : candidate
        armQueueWaitTimeout(requestID: requestID)
    }

    private func armQueueWaitTimeout(requestID: String) {
        guard let deadline = queueWaitDeadlines[requestID] else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let remaining = deadline > now ? deadline - now : 0
        queueWaitTimeoutTasks.removeValue(forKey: requestID)?.cancel()
        queueWaitTimeoutTasks[requestID] = Task { [weak self] in
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: remaining)
            }
            guard !Task.isCancelled else { return }
            await self?.expireQueueWait(requestID: requestID)
        }
    }

    /// Stops the timer while the request is out of `waiting` for an admission
    /// attempt. The deadline is retained so a re-queue resumes the same clock.
    private func suspendQueueWaitTimeout(requestID: String) {
        queueWaitTimeoutTasks.removeValue(forKey: requestID)?.cancel()
    }

    /// Test hook: cancels a queued request's timeout task but keeps its
    /// absolute deadline, reproducing "deadline passed, timer not yet run"
    /// deterministically. Production code never calls it.
    func cancelQueueWaitTimerForTest(requestID: String) {
        suspendQueueWaitTimeout(requestID: requestID)
    }

    private func endQueueWait(requestID: String) {
        queueWaitTimeoutTasks.removeValue(forKey: requestID)?.cancel()
        queueWaitDeadlines.removeValue(forKey: requestID)
        resourceDeferredRequests.remove(requestID)
    }

    /// A queued request with a free slot of its own waits only for earlier
    /// rows' prefill to finish, which is progress rather than a saturated
    /// batch: a long prompt ahead of it must not turn its wait into a
    /// `.queueWaitTimedOut`. That holds after the prefill too: a long prefill
    /// keeps the actor busy, so the expiry often runs only once the row ahead
    /// has moved on to decode, on the pass that admits this request. Rows
    /// deferred on pool or memory capacity, self-check cohorts and rows over
    /// the served limit keep the bound, as does a request queued on an idle
    /// scheduler.
    private func queuedOnlyBehindPrefill(_ requestID: String) -> Bool {
        guard !resourceDeferredRequests.contains(requestID),
              !activePrompt.isEmpty || !admittingRequests.isEmpty || !activeDecode.isEmpty,
              selfCheckRowsOccupied == 0,
              let index = waiting.firstIndex(where: { $0.id == requestID }),
              !waiting[index].selfCheckProbe else { return false }
        let limit = min(configuration.maxActiveRows, buyerRowLimit ?? configuration.maxActiveRows)
        let buyersAhead = waiting[..<index].filter { $0.localLease == nil }.count
        return occupiedSlots + buyersAhead < limit
    }

    /// Bounded admission wait expiry. The request never reached a slot, so it
    /// owns no row, no block-table handle and no terminal result: the only
    /// state it leaves behind is the non-receipt diagnostic. It can never be
    /// settlement-eligible because no result is produced for it at all.
    ///
    /// Internal rather than private so a `@testable` test can drive the stale
    /// wake directly: it happens only when the timeout task reaches the actor
    /// in the same turn the pump pulls the request into admission, which
    /// cannot be forced from outside the actor.
    func expireQueueWait(requestID: String, atUptimeNanoseconds: UInt64? = nil) async {
        // A timeout task can reach here after `suspendQueueWaitTimeout`
        // cancelled it: cancellation does not unschedule a task that already
        // woke. Do not touch `queueWaitDeadlines` until the request is
        // confirmed still queued and actually past its deadline. Clearing it
        // for a request that is mid-admission would strip the absolute
        // deadline, and a `capacityExceeded` bounce would then re-arm with no
        // deadline at all — the unbounded wait this bound exists to remove.
        guard let deadline = queueWaitDeadlines[requestID],
              (atUptimeNanoseconds ?? DispatchTime.now().uptimeNanoseconds) >= deadline,
              let index = waiting.firstIndex(where: { $0.id == requestID }) else { return }
        if queuedOnlyBehindPrefill(requestID) {
            beginQueueWait(requestID: requestID)
            return
        }
        let request = waiting.remove(at: index)
        endQueueWait(requestID: requestID)
        record(.queueWaitTimedOut)
        // SPEC-038 AC-25: the durable replay claim was taken at submit, before
        // this request ever reached a slot. Nothing ran, nothing was cached,
        // nothing can settle, so the claim guards no execution — holding it
        // would answer a same-ID retry of a 503 this provider itself marked
        // `retryable: true` with a 409 instead, and churn a claim file for
        // work that never happened. Released before the waiters are resumed
        // so a retry cannot race ahead of the release.
        if let fingerprint = knownRequests[requestID], !request.nativeMTPIntegrityProbe {
            replayAuthority.release(ContinuousBatchSchedulerReplayKey(
                requestID: requestID,
                fingerprintSHA256: fingerprint.sha256,
                ingestProvenance: request.ingestProvenance
            ))
        }
        knownRequests.removeValue(forKey: requestID)
        requestAdmissionSequences.removeValue(forKey: requestID)
        cancelledIDs.remove(requestID)
        let waiters = requestWaiters.removeValue(forKey: requestID) ?? []
        await discardUnacceptedRetainedCache(for: request)
        endRequestRetirement(requestID)
        for waiter in waiters {
            waiter.delivery.finish()
            waiter.continuation.resume(throwing: ContinuousBatchSchedulerError.queueWaitTimedOut)
        }
        // The expired request may have held up admissible rows behind it, or
        // parked local rows.
        if !waiting.isEmpty || !preemptedRows.isEmpty { ensurePump() }
    }

    private func cancelWaiter(requestID: String, waiterID: UUID) async {
        CBTrace.log(requestID, "sch_cancel_waiter")
        RowLifecycleTrace.note(requestID, "cancel_waiter")
        guard stoppingWaiterIDs.insert(waiterID).inserted else { return }
        if let delivered = deliveredRetainedOwners.removeValue(forKey: waiterID) {
            beginRequestRetirement(requestID)
            defer { endRequestRetirement(requestID) }
            stoppingWaiterIDs.remove(waiterID)
            await discardRetainedCache(delivered.retained, conversationKey: delivered.conversationKey)
            return
        }
        if let waiter = pendingTerminalDeliveries[requestID]?.waiters.first(where: { $0.id == waiterID }) {
            waiter.delivery.stop(afterStopping: {
                Task { await self.finishStoppedWaiter(requestID: requestID, waiterID: waiterID) }
            })
            return
        }
        guard var waiters = requestWaiters[requestID],
              let index = waiters.firstIndex(where: { $0.id == waiterID }) else {
            stoppingWaiterIDs.remove(waiterID)
            return
        }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            requestWaiters.removeValue(forKey: requestID)
        } else {
            requestWaiters[requestID] = waiters
        }
        stoppingActiveWaiters[waiterID] = StoppingActiveWaiter(
            requestID: requestID,
            waiter: waiter,
            error: CancellationError()
        )
        waiter.delivery.stop(afterStopping: {
            Task { await self.finishStoppedWaiter(requestID: requestID, waiterID: waiterID) }
        })
    }

    private func finishStoppedWaiter(requestID: String, waiterID: UUID) async {
        guard stoppingWaiterIDs.remove(waiterID) != nil else { return }
        beginRequestRetirement(requestID)
        defer { endRequestRetirement(requestID) }
        if var pending = pendingTerminalDeliveries[requestID],
           pending.remainingWaiterIDs.contains(waiterID),
           let index = pending.waiters.firstIndex(where: { $0.id == waiterID }) {
            let waiter = pending.waiters.remove(at: index)
            pending.remainingWaiterIDs.remove(waiterID)
            pending.deliveryOutcomes.removeValue(forKey: waiterID)
            waiter.continuation.resume(throwing: CancellationError())
            if pending.waiters.isEmpty {
                pendingTerminalDeliveries.removeValue(forKey: requestID)
                let failedResult = ContinuousBatchSchedulerResult(
                    requestID: pending.result.requestID,
                    conversationKey: pending.result.conversationKey,
                    generatedTokens: [],
                    outputTokens: [],
                    promptTokens: pending.result.promptTokens,
                    completionTokens: 0,
                    emittedTokens: pending.result.emittedTokens,
                    cachedPromptTokens: pending.result.cachedPromptTokens,
                    terminalStatus: .requestFailed,
                    errorCode: "continuous_batching_stream_delivery_cancelled",
                    snapshot: pending.result.snapshot,
                    settlementDisposition: .notEligible,
                    retainedCache: nil
                )
                finalizeTerminalResult(requestID: requestID, result: failedResult, waiters: pending.waiters)
                if let retainedCache = pending.result.retainedCache {
                    await discardRetainedCache(
                        retainedCache.retainedSequence,
                        conversationKey: pending.result.conversationKey
                    )
                }
            } else if pending.remainingWaiterIDs.isEmpty {
                pendingTerminalDeliveries.removeValue(forKey: requestID)
                await finalizePendingTerminal(requestID: requestID, pending: pending)
            } else {
                pendingTerminalDeliveries[requestID] = pending
            }
            return
        }
        guard let stopping = stoppingActiveWaiters.removeValue(forKey: waiterID) else { return }
        stopping.waiter.continuation.resume(throwing: stopping.error)
        if !stoppingActiveWaiters.values.contains(where: { $0.requestID == requestID }),
           let deferred = deferredTerminalCompletions.removeValue(forKey: requestID) {
            let newlyAttachedWaiters = requestWaiters.removeValue(forKey: requestID) ?? []
            beginTerminalDelivery(
                requestID: requestID,
                result: deferred.result,
                waiters: deferred.waiters + newlyAttachedWaiters
            )
            return
        }
        if requestWaiters[requestID]?.isEmpty ?? true {
            cancel(requestID: requestID)
        }
    }

    private func ensurePump() {
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        if let requestIDs = labBatchComposition {
            let positions = Dictionary(uniqueKeysWithValues: requestIDs.enumerated().map {
                ($0.element, $0.offset)
            })
            guard requestIDs.allSatisfy({ id in waiting.contains(where: { $0.id == id }) }) else {
                return
            }
            if labBatchCompositionOrdersAdmission {
                let sequences = requestIDs.compactMap { requestAdmissionSequences[$0] }.sorted()
                if sequences.count == requestIDs.count {
                    for (id, sequence) in zip(requestIDs, sequences) { requestAdmissionSequences[id] = sequence }
                }
                labBatchCompositionOrdersAdmission = false
            }
            waiting.sort { lhs, rhs in
                let left = positions[lhs.id] ?? Int.max
                let right = positions[rhs.id] ?? Int.max
                if left != right { return left < right }
                return admissionPrecedes(lhs.id, rhs.id)
            }
            labBatchComposition = nil
        }
        #endif
        guard !pumpRunning else { return }
        pumpRunning = true
        Task { await self.pumpUntilIdle() }
    }

    private func pumpUntilIdle() async {
        // SPEC-001-R018: while the pump runs, this model has GPU work pending.
        let gpuTurnParticipant = backend.gpuTurnParticipant
        gpuTurnParticipant?.beginWork()
        defer { gpuTurnParticipant?.endWork() }
        defer {
            reportSharedMemoryCommitment()
            pumpRunning = false
            scheduleLocalWakeIfNeeded()
            if pumpRestartRequested {
                pumpRestartRequested = false
                ensurePump()
            } else if !activePrompt.isEmpty || !activeDecode.isEmpty || !preemptedBuyerRows.isEmpty {
                // Nothing restarts the pump until another request or event
                // arrives, so rows left here wait. Say so loudly.
                let nativeRows = activeDecode.values.filter(\.usesNativeMTP).count
                    + activePrompt.values.filter(\.usesNativeMTP).count
                try? FileHandle.standardError.write(contentsOf: Data(
                    "event=continuous_batch_pump_idle_with_rows active_prompt=\(activePrompt.count) active_decode=\(activeDecode.count) preempted=\(preemptedRows.count) waiting=\(waiting.count) native_rows=\(nativeRows) backend_cancellation_pending=\(backendCancellationPending)\n".utf8
                ))
            } else if nativeMTPReservedRoundBytes > 0 || !nativeMTPRoundByteReservations.isEmpty {
                // No row is active, so no native round can hold bytes: a
                // reservation leaked and would refuse later rounds.
                try? FileHandle.standardError.write(contentsOf: Data(
                    "event=native_mtp_round_bytes_outstanding_when_idle reserved_bytes=\(nativeMTPReservedRoundBytes) reservations=\(nativeMTPRoundByteReservations.count)\n".utf8
                ))
            }
        }
        // An exactness-probe cohort decodes only once every row of it is in
        // decode. The hold lasts only while admission or prefill progresses,
        // so a row that cannot be admitted never stalls the others.
        var admissionOrPrefillProgressed = true
        while true {
            if backendCancellationPending { break }
            if cleanupFailedClosed {
                await processCancellations()
                await failRemainingAfterCleanupFailure()
                break
            }
            await processCancellations()
            if await failClosedIfNeeded() { break }
            var madeProgress = await parkLocalRowsForBuyer()
            if await failClosedIfNeeded() { break }
            // SPEC-001-R017: finished rows release their shared-budget charge.
            reportSharedMemoryCommitment()
            let holdCohortDecode = admissionOrPrefillProgressed && selfCheckCohortDecodeHeld
            admissionOrPrefillProgressed = false
            var decodeProgressed = false
            if !activeDecode.isEmpty && !holdCohortDecode {
                let progressBefore = rowProgressEvents
                let decodeStartedNs = clock.now()
                await runDecodeStep()
                let decodeNs = clock.now() &- decodeStartedNs
                decodeShareOwedNanoseconds -= min(decodeShareOwedNanoseconds, decodeNs)
                decodeProgressed = rowProgressEvents != progressBefore
                madeProgress = true
                if rowProgressEvents == progressBefore, !activeDecode.isEmpty {
                    decodePassesWithoutProgress += 1
                    if decodePassesWithoutProgress >= Self.decodePassesWithoutProgressLimit {
                        decodePassesWithoutProgress = 0
                        await failRowsWithoutDecodeProgress()
                    }
                } else {
                    decodePassesWithoutProgress = 0
                }
                if backendCancellationPending { break }
                if await failClosedIfNeeded() { break }
                await processCancellations()
                if await failClosedIfNeeded() { break }
            }
            // Progress for the hold: a row reached prefill or decode, or a
            // prefill chunk ran. A pool-capacity bounce back to the queue is
            // not progress, so held decode then runs and frees blocks.
            await waitForPreparingArrivals()
            let rowsBeforeAdmission = activePrompt.count + activeDecode.count
            if await admitWaitingRows() {
                madeProgress = true
            }
            if activePrompt.count + activeDecode.count > rowsBeforeAdmission {
                admissionOrPrefillProgressed = true
            }
            if await failClosedIfNeeded() { break }
            // A buyer admitted just now does not share its first prefill turn.
            if await parkLocalRowsForBuyer() { madeProgress = true }
            if await failClosedIfNeeded() { break }
            // A decode pass that moved no row, or no row left decoding, ends
            // the share: prefill never waits on decode that cannot run.
            // Owed time stays zero unless `prefillTimeShare` is on.
            if !decodeProgressed || activeDecode.isEmpty { decodeShareOwedNanoseconds = 0 }
            let prefillYields = decodeShareOwedNanoseconds > 0 && Self.prefillYieldsToDecode(
                owedNanoseconds: decodeShareOwedNanoseconds,
                shortPromptLeads: shortPromptLeadsPrefill()
            )
            if !prefillYields {
                let rowsDecoding = !activeDecode.isEmpty
                let prefillStartedNs = clock.now()
                if await runPrefillStep() {
                    madeProgress = true
                    admissionOrPrefillProgressed = true
                    if configuration.prefillTimeShare, rowsDecoding, !activeDecode.isEmpty {
                        decodeShareOwedNanoseconds = Self.decodeShareNanoseconds(
                            owed: decodeShareOwedNanoseconds,
                            prefillNanoseconds: clock.now() &- prefillStartedNs)
                    }
                }
            }
            if await failClosedIfNeeded() { break }
            // Local rows give up their blocks before any buyer row does.
            if await parkLocalRowsForBuyer() { madeProgress = true }
            if await failClosedIfNeeded() { break }
            if await resolveCapacityDeadlockIfNeeded() {
                madeProgress = true
                decodePassesWithoutProgress = 0
            }
            // Admission or prefill can unblock a decode row; only passes
            // that move nothing count toward the no-progress guard.
            if admissionOrPrefillProgressed { decodePassesWithoutProgress = 0 }
            if await failClosedIfNeeded() { break }
            // A held decode with no other progress runs on the next pass.
            guard madeProgress || holdCohortDecode else { break }
        }
    }

    /// The no-progress guard: decode steps keep running for these rows but
    /// none applies a token or ends, so each fails loudly instead of the pump
    /// spinning forever.
    private func failRowsWithoutDecodeProgress() async {
        let ids = activeDecode.keys.sorted()
        try? FileHandle.standardError.write(contentsOf: Data(
            "event=continuous_batch_no_progress action=fail_rows passes=\(Self.decodePassesWithoutProgressLimit) rows=\(ids.joined(separator: ","))\n".utf8
        ))
        for id in ids {
            guard let removed = activeDecode.removeValue(forKey: id) else { continue }
            record(.localPreparationFailed)
            let released = await release(removed.handle)
            finish(
                removed,
                status: .requestFailed,
                errorCode: released ? "continuous_batching_scheduler_no_progress" : "continuous_batching_cleanup_failed"
            )
            if !released { return }
        }
    }

    /// Every decoding row belongs to an exactness-probe cohort and another
    /// row of one of those cohorts is still waiting, being admitted or
    /// prefilling.
    private var selfCheckCohortDecodeHeld: Bool {
        guard !activeDecode.isEmpty else { return false }
        var decoding: Set<String> = []
        for row in activeDecode.values {
            guard let cohort = row.request.selfCheckCohort else { return false }
            decoding.insert(cohort.id)
        }
        func pending(_ request: ContinuousBatchSchedulerRequest) -> Bool {
            request.selfCheckCohort.map { decoding.contains($0.id) } ?? false
        }
        return waiting.contains(where: pending)
            || admittingRequests.values.contains(where: pending)
            || activePrompt.values.contains { pending($0.request) }
            || preemptedRows.contains { pending($0.request) }
    }

    /// Rows of cohort `id` queued, being admitted, prefilling or decoding.
    private func selfCheckCohortRowsPresent(_ id: String) -> Int {
        waiting.filter { $0.selfCheckCohort?.id == id }.count
            + admittingRequests.values.filter { $0.selfCheckCohort?.id == id }.count
            + activePrompt.values.filter { $0.request.selfCheckCohort?.id == id }.count
            + activeDecode.values.filter { $0.request.selfCheckCohort?.id == id }.count
            + preemptedRows.filter { $0.request.selfCheckCohort?.id == id }.count
    }

    private func selfCheckCohortComplete(_ request: ContinuousBatchSchedulerRequest) -> Bool {
        guard let cohort = request.selfCheckCohort else { return true }
        return selfCheckCohortRowsPresent(cohort.id) >= cohort.size
    }

    /// Opens or closes each cohort row's full-width run before a decode
    /// step: a run is open while the step decodes every row of its cohort
    /// and no other row. Counted per scheduler step, i.e. over the forwards
    /// the FR-CB2 split makes of the cohort: that split is how a grant of k
    /// rows decodes when it serves (a backend that serializes rows serves
    /// them serially too).
    private func noteSelfCheckCohortDecodeStep(rows: [Row]) {
        guard rows.contains(where: { $0.request.selfCheckCohort != nil }) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        for row in rows {
            guard let cohort = row.request.selfCheckCohort, var active = activeDecode[row.request.id] else { continue }
            let fullWidth = rows.count >= cohort.size
                && rows.allSatisfy { $0.request.selfCheckProbe && $0.request.selfCheckCohort?.id == cohort.id }
            if fullWidth {
                if active.selfCheckCohortRunStart == nil {
                    active.selfCheckCohortRunStart = active.generatedTokens.count
                    active.selfCheckCohortRunStartedAt = now
                }
            } else if let start = active.selfCheckCohortRunStart {
                active.selfCheckCohortDecodeTokens += max(0, active.generatedTokens.count - start)
                active.selfCheckCohortRunStart = nil
                if let startedAt = active.selfCheckCohortRunStartedAt, now > startedAt {
                    active.selfCheckCohortDecodeNanoseconds += now - startedAt
                }
                active.selfCheckCohortRunStartedAt = nil
            }
            activeDecode[row.request.id] = active
        }
    }

    private static func selfCheckCohortDecodeTokens(of row: Row) -> Int? {
        guard row.request.selfCheckCohort != nil else { return nil }
        let open = row.selfCheckCohortRunStart.map { max(0, row.generatedTokens.count - $0) } ?? 0
        return row.selfCheckCohortDecodeTokens + open
    }

    /// Wall seconds of the steps `selfCheckCohortDecodeTokens(of:)` counts:
    /// closed runs plus an open run up to now (the row's finish).
    private static func selfCheckCohortDecodeSeconds(of row: Row) -> Double? {
        guard row.request.selfCheckCohort != nil else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        let open = row.selfCheckCohortRunStartedAt.map { now > $0 ? now - $0 : 0 } ?? 0
        return Double(row.selfCheckCohortDecodeNanoseconds + open) / 1_000_000_000
    }

    private func startBackendCancellation() {
        guard !backendCancellationPending else { return }
        backendCancellationPending = true
        Task {
            await backend.cancelInFlight()
            self.backendCancellationFinished()
        }
    }

    private func backendCancellationFinished() {
        backendCancellationPending = false
        if pumpRunning {
            pumpRestartRequested = true
        } else {
            ensurePump()
        }
    }

    private func processCancellations() async {
        guard !cancelledIDs.isEmpty else { return }
        let active = activeDecode.keys
            .filter { cancelledIDs.contains($0) }
            .sorted { admissionPrecedes($0, $1) }
        for id in active {
            if let row = activeDecode.removeValue(forKey: id) {
                capacitySuspendedIDs.remove(id)
                let released = await release(row.handle)
                finish(row, status: released ? .cancelled : .requestFailed, errorCode: released
                    ? "request_cancelled"
                    : "continuous_batching_cleanup_failed")
                if !released { return }
            }
            cancelledIDs.remove(id)
        }
        let prompt = promptOrder.filter { cancelledIDs.contains($0) }
        for id in prompt {
            guard let row = removePromptRow(id) else { continue }
            capacitySuspendedIDs.remove(id)
            let released = await release(row.handle)
            finish(row, status: released ? .cancelled : .requestFailed, errorCode: released
                ? "request_cancelled"
                : "continuous_batching_cleanup_failed")
            if !released { return }
            cancelledIDs.remove(id)
        }
        var remainingPreempted: [Row] = []
        for row in preemptedRows {
            if cancelledIDs.contains(row.request.id) {
                finish(row, status: .cancelled, errorCode: "request_cancelled")
                cancelledIDs.remove(row.request.id)
            } else {
                remainingPreempted.append(row)
            }
        }
        preemptedRows = remainingPreempted
        var remaining: [ContinuousBatchSchedulerRequest] = []
        for request in waiting {
            if cancelledIDs.contains(request.id) {
                await finishQueued(request, status: .cancelled, errorCode: "request_cancelled")
                cancelledIDs.remove(request.id)
            } else {
                remaining.append(request)
            }
        }
        waiting = remaining
        cancelledIDs.subtract(terminalResults.keys)
    }

    /// One-token decode when a row is queued or still prefilling (FR-CB5 join
    /// at the next hop). Otherwise the compiled lockstep window, capped by the
    /// shortest remaining `maxOutputTokens` in the batch.
    private func lockstepDecodeWindowSteps(for rows: [Row]) -> Int {
        // Grammar state advances per committed token, never beyond a stop boundary.
        guard !rows.contains(where: { $0.request.grammarConstraint != nil }) else { return 1 }
        // A queued or parked local row never shortens the buyers' window.
        let joinPending = waiting.contains { $0.localLease == nil }
            || pendingBindingChecks > pendingLocalBindingChecks
            || !admittingRequests.isEmpty
            || !capacitySuspendedIDs.isEmpty
            || !preemptedBuyerRows.isEmpty
        guard !joinPending else { return 1 }
        // A prompt mid-prefill joins only after its last chunk, so decode may
        // take a bounded window between chunks (FR-CB2) instead of one token.
        let configured = activePrompt.isEmpty
            ? configuration.maxDecodeLockstepWindow
            : min(configuration.maxDecodeLockstepWindow, configuration.maxDecodeStepsWhilePrefilling)
        guard configured > 1 else { return 1 }
        var window = configured
        var bounded = false
        for row in rows {
            let remaining = remainingDecodeOutputTokens(for: row)
            guard remaining > 0 else { continue }
            window = min(window, remaining)
            // SPEC-018 §3.12 (v0.3.30): a forced `</think>` lands on the
            // window's last step, which no later step reads.
            if let run = row.reasoningLoopGuard?.maximumSampledRun {
                window = min(window, run)
            }
            if row.nativeMTPFusedOrdinaryDecode, let adaptation = row.nativeMTPAdaptation,
               adaptation.currentDepth == 0 {
                window = min(window, Int(NativeMTPAdaptationConfig.epochCommittedTokens - adaptation.committedTokens))
            }
            bounded = true
        }
        return bounded ? max(1, window) : 1
    }

    private func remainingDecodeOutputTokens(for row: Row) -> Int {
        var remaining = row.request.maxOutputTokens - row.generatedTokens.count
        if let cap = labNativeMTPDecodeOutputCap?.cap(requestID: row.request.id) {
            remaining = min(remaining, cap - row.generatedTokens.count)
        }
        return max(0, remaining)
    }

    private struct PreparedNativeMTPRow {
        let row: Row
        let input: ContinuousBatchNativeMTPVerifyInput
        let rowMap: NativeMTPPackedRowMap
        let transaction: PagedKVNativeMTPTransaction
        let scratchReservation: PagedKVNativeMTPScratchReservation
        let byteReservation: NativeMTPRoundByteReservation
    }

    private struct NativeMTPRoundByteReservation {
        let id: UUID
        let bytes: Int
    }

    private struct PreReservedNativeMTPRow {
        let row: Row
        let maximumDepth: Int
        let committedKVTokenCount: Int
        let transaction: PagedKVNativeMTPTransaction
        let stagedMapping: PagedKVNativeMTPStagedMapping
        let scratchReservation: PagedKVNativeMTPScratchReservation
        let byteReservation: NativeMTPRoundByteReservation
    }

    private struct ReservedNativeMTPRow {
        let row: Row
        let proposalTokens: [Int]
        let consumedFixtureProposals: Bool
        let inputTokenCount: Int
        let committedKVTokenCount: Int
        let targetKVTokenCount: Int
        let transaction: PagedKVNativeMTPTransaction
        let stagedMapping: PagedKVNativeMTPStagedMapping
        let scratchReservation: PagedKVNativeMTPScratchReservation
        let byteReservation: NativeMTPRoundByteReservation
    }

    private func nativeMTPMaximumProposalDepth(for row: Row) -> Int {
        let remainingOutputTokens = remainingDecodeOutputTokens(for: row)
        let remainingProposalCapacity = max(0, remainingOutputTokens - 1)
        if nativeMTPLoadGateEngaged, !row.request.nativeMTPIntegrityProbe {
            return 0
        }
        let requestedDepth = row.nativeMTPDirective?.forcedDepth
            ?? row.nativeMTPAdaptation?.currentDepth
            ?? row.request.nativeMTPMaximumProposalDepth
        let tupleDepth = row.request.nativeMTPIntegrityProbe
            ? row.request.nativeMTPMaximumProposalDepth
            : (row.nativeMTPTupleFence.flatMap { nativeMTPTupleBreakers[$0]?.directive.forcedDepth }
                ?? row.request.nativeMTPMaximumProposalDepth)
        let exactVerifyCapacity: Int
        if let limit = backend.nativeMTPExactVerifyPositionLimit {
            let committedKVTokenCount = row.request.promptTokens.count - 1 + row.generatedTokens.count
            exactVerifyCapacity = max(0, limit - committedKVTokenCount - 1)
        } else {
            exactVerifyCapacity = Int.max
        }
        return min(
            max(0, requestedDepth),
            max(0, tupleDepth),
            row.request.nativeMTPMaximumProposalDepth,
            remainingProposalCapacity,
            exactVerifyCapacity
        )
    }

    private func initialNativeMTPAdaptation(for request: ContinuousBatchSchedulerRequest) -> NativeMTPDepthAdaptationState? {
        // Integrity probes exercise every signed proposal position and must
        // not train buyer acceptance policy from deliberate rejection fixtures.
        guard request.decodePath == .nativeMTP, !request.nativeMTPIntegrityProbe,
              let config = request.nativeMTPAdaptationConfig else { return nil }
        var initialDepth = min(2, request.nativeMTPMaximumProposalDepth)
        if let fence = request.nativeMTPTupleFence {
            if nativeMTPTupleBreakers[fence] == nil {
                nativeMTPTupleBreakers[fence] = NativeMTPTupleCircuitBreakerState(config: config, initialDepth: initialDepth)
            }
            initialDepth = min(initialDepth, nativeMTPTupleBreakers[fence]?.requestInitialDepth ?? initialDepth)
        }
        var adaptation = NativeMTPDepthAdaptationState(config: config, initialDepth: initialDepth)
        if let directive = request.nativeMTPAdaptationDirective {
            adaptation.applyTupleDirective(directive)
        }
        return adaptation
    }

    private func recordNativeMTPCompletedRequest(_ row: Row) {
        guard row.usesNativeMTP, !row.request.nativeMTPIntegrityProbe,
              terminalResults[row.request.id] == nil,
              pendingTerminalDeliveries[row.request.id] == nil,
              let fence = row.nativeMTPTupleFence,
              var breaker = nativeMTPTupleBreakers[fence] else { return }
        breaker.recordEligibleRequest(
            committedTokens: row.nativeMTPCounters?.committedTokens ?? 0,
            accepted: row.nativeMTPCounters?.acceptedTokens ?? 0,
            proposed: NativeMTPDepthAdaptationState.saturatingAdd(
                row.nativeMTPCounters?.acceptedTokens ?? 0,
                row.nativeMTPCounters?.rejectedTokens ?? 0),
            packedTargetVerificationPositions: row.nativeMTPVerificationPositions
        )
        nativeMTPTupleBreakers[fence] = breaker
    }

    private func nativeMTPFixtureProposalTokens(for row: Row, maximumDepth: Int) -> [Int] {
        guard !row.nativeMTPFixtureProposalsConsumed else { return [] }
        let boundedDepth = min(maximumDepth, row.request.nativeMTPProposalTokens.count)
        guard row.usesNativeMTP, boundedDepth > 0 else { return [] }
        return Array(row.request.nativeMTPProposalTokens.prefix(boundedDepth))
    }

    private func nativeMTPScratchReservationTokens() -> Int {
        // Target KV columns are reserved by the staged native-MTP transaction.
        // Non-target drafter/cache/hidden/workspace/checkpoint bytes are
        // bounded by the signed per-depth byte ledger below; reserving the same
        // bytes again from the KV block pool would double-count and reject
        // otherwise admissible rows without proving a stronger memory bound.
        0
    }

    /// The round's complete-window reservation at `maximumDepth` for a verify
    /// that ends at `contextTokens` (committed KV plus the verify width).
    private func nativeMTPCompleteWindowBytes(for row: Row, maximumDepth: Int, contextTokens: Int) throws -> Int {
        guard maximumDepth >= 0 else {
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_round_memory_exhausted")
        }
        guard row.request.nativeMTPCompleteWindowBytesByDepth.indices.contains(maximumDepth) else {
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_window_bytes_unavailable")
        }
        let bytes = row.request.nativeMTPCompleteWindowBytesByDepth[maximumDepth]
        guard bytes > 0 else {
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_window_bytes_unavailable")
        }
        guard let family = row.request.nativeMTPFamilyAdapter else { return bytes }
        guard let staged = NativeMTPStagedRoundBytes.bytes(
            familyAdapter: family, contextTokens: contextTokens, depth: maximumDepth
        ) else {
            if family == NativeMTPStagedRoundBytes.glm5NextFamilyAdapter {
                throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_round_memory_exhausted")
            }
            return bytes
        }
        return max(bytes, staged)
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    private func reserveNativeMTPRoundBytes(_ bytes: Int) throws -> NativeMTPRoundByteReservation {
        guard bytes > 0 else {
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_window_bytes_unavailable")
        }
        let (nextReserved, overflow) = nativeMTPReservedRoundBytes.addingReportingOverflow(bytes)
        let sample = configuration.nativeMTPRoundSystemMemoryProbe.sample()
        let mlxSample = configuration.mlxMemoryAdmissionProbe.sample()
        let effectiveCapacity: Int
        if let context = labJourneyReservationContext, let observer = labJourneyResourceObserver {
            effectiveCapacity = observer.capacity(requestID: context.requestID,
                generatedTokens: context.generatedTokens, realCapacity: configuration.nativeMTPRoundByteCapacity)
            observer.record(.init(requestID: context.requestID, generatedTokens: context.generatedTokens,
                depth: context.depth, bytes: bytes, reservedBefore: nativeMTPReservedRoundBytes,
                capacity: effectiveCapacity, admitted: !overflow && nextReserved <= effectiveCapacity
                    && Self.nativeMTPSystemMemoryHeadroomAdmits(reservedAfter: nextReserved, sample: sample)
                    && Self.nativeMTPMLXMemoryLimitAdmits(reservedAfter: nextReserved, sample: mlxSample)))
        } else { effectiveCapacity = configuration.nativeMTPRoundByteCapacity }
        guard !overflow,
              nextReserved <= effectiveCapacity,
              Self.nativeMTPSystemMemoryHeadroomAdmits(reservedAfter: nextReserved, sample: sample),
              Self.nativeMTPMLXMemoryLimitAdmits(reservedAfter: nextReserved, sample: mlxSample) else {
            // SPEC-048 R012: say which bound refused, with every number.
            let floor = sample.map { max(1, $0.physicalBytes / 10) }
            let availableText: String = sample.map { String($0.availableBytes) } ?? "unavailable"
            let physicalText: String = sample.map { String($0.physicalBytes) } ?? "unavailable"
            let floorText: String = floor.map { String($0) } ?? "unavailable"
            let reason: String = overflow ? "overflow" : nextReserved > effectiveCapacity ? "capacity"
                : Self.nativeMTPSystemMemoryHeadroomAdmits(reservedAfter: nextReserved, sample: sample)
                    ? "mlx_memory_limit" : "system_headroom"
            let message: String = [
                "event=native_mtp_round_reservation_refused requested_bytes=\(bytes) reserved_before_bytes=\(nativeMTPReservedRoundBytes) ",
                "outstanding_reservations=\(nativeMTPRoundByteReservations.count) capacity_bytes=\(effectiveCapacity) ",
                "available_bytes=\(availableText) physical_bytes=\(physicalText) floor_bytes=\(floorText) ",
                "mlx_active_bytes=\(mlxSample.map { String($0.activeBytes) } ?? "unavailable") ",
                "mlx_limit_bytes=\(mlxSample.map { String($0.limitBytes) } ?? "unavailable") reason=\(reason)\n",
            ].joined()
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_round_memory_exhausted")
        }
        let id = UUID()
        nativeMTPReservedRoundBytes = nextReserved
        nativeMTPRoundByteReservations[id] = bytes
        return NativeMTPRoundByteReservation(id: id, bytes: bytes)
    }

    #else
    private func reserveNativeMTPRoundBytes(_ bytes: Int) throws -> NativeMTPRoundByteReservation {
        guard bytes > 0 else {
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_window_bytes_unavailable")
        }
        let (nextReserved, overflow) = nativeMTPReservedRoundBytes.addingReportingOverflow(bytes)
        let sample = configuration.nativeMTPRoundSystemMemoryProbe.sample()
        let mlxSample = configuration.mlxMemoryAdmissionProbe.sample()
        guard !overflow,
              nextReserved <= configuration.nativeMTPRoundByteCapacity,
              Self.nativeMTPSystemMemoryHeadroomAdmits(reservedAfter: nextReserved, sample: sample),
              Self.nativeMTPMLXMemoryLimitAdmits(reservedAfter: nextReserved, sample: mlxSample) else {
            // SPEC-048 R012: say which bound refused, with every number.
            let floor = sample.map { max(1, $0.physicalBytes / 10) }
            let availableBytes: String = sample.map { String($0.availableBytes) } ?? "unavailable"
            let physicalBytes: String = sample.map { String($0.physicalBytes) } ?? "unavailable"
            let floorBytes: String = floor.map { String($0) } ?? "unavailable"
            let reason: String = overflow ? "overflow"
                : nextReserved > configuration.nativeMTPRoundByteCapacity ? "capacity"
                : Self.nativeMTPSystemMemoryHeadroomAdmits(reservedAfter: nextReserved, sample: sample)
                    ? "mlx_memory_limit" : "system_headroom"
            let message: String = [
                "event=native_mtp_round_reservation_refused requested_bytes=\(bytes) reserved_before_bytes=\(nativeMTPReservedRoundBytes) ",
                "outstanding_reservations=\(nativeMTPRoundByteReservations.count) capacity_bytes=\(configuration.nativeMTPRoundByteCapacity) ",
                "available_bytes=\(availableBytes) ",
                "physical_bytes=\(physicalBytes) ",
                "floor_bytes=\(floorBytes) ",
                "mlx_active_bytes=\(mlxSample.map { String($0.activeBytes) } ?? "unavailable") ",
                "mlx_limit_bytes=\(mlxSample.map { String($0.limitBytes) } ?? "unavailable") ",
                "reason=\(reason)\n",
            ].joined()
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_round_memory_exhausted")
        }
        let id = UUID()
        nativeMTPReservedRoundBytes = nextReserved
        nativeMTPRoundByteReservations[id] = bytes
        return NativeMTPRoundByteReservation(id: id, bytes: bytes)
    }

    #endif
    /// SPEC-048 R012: the round's reservation fits above the 10% physical
    /// free-memory floor.
    static func nativeMTPSystemMemoryHeadroomAdmits(
        reservedAfter: Int,
        sample: NativeMTPRoundSystemMemorySample?
    ) -> Bool {
        guard reservedAfter > 0,
              let sample,
              sample.availableBytes > 0,
              sample.physicalBytes > 0 else {
            return false
        }
        let minimumHeadroom = max(1, sample.physicalBytes / 10)
        let (requiredAvailable, overflow) = reservedAfter.addingReportingOverflow(minimumHeadroom)
        guard !overflow else {
            return false
        }
        return sample.availableBytes >= requiredAvailable
    }

    private func releaseNativeMTPRoundBytes(_ reservation: NativeMTPRoundByteReservation) {
        guard let bytes = nativeMTPRoundByteReservations.removeValue(forKey: reservation.id) else {
            cleanupFailedClosed = true
            record(.cleanupFailed)
            ContinuousBatchingPolicy.logForwardFailed(
                ContinuousBatchSchedulerError.requestFailed("continuous_batching_native_mtp_round_memory_exhausted")
            )
            return
        }
        nativeMTPReservedRoundBytes = max(0, nativeMTPReservedRoundBytes - bytes)
    }

    func nativeMTPReservedRoundBytesSnapshot() -> Int {
        nativeMTPReservedRoundBytes
    }

    /// The candidates the row commits from this round, and the output
    /// position where the loop guard replaced one, if it did.
    private func nativeMTPCandidatesToApply(
        acceptedRow: NativeMTPAcceptedRow,
        row: Row
    ) -> (candidates: [NativeMTPTokenCandidate], loopCut: Int?) {
        var generated = row.generatedTokens
        var selected: [NativeMTPTokenCandidate] = []
        var loopCut: Int?
        // SPEC-018 §3.12 (v0.3.30): the row's loop guard, advanced over this
        // round as `advanceDecodeRow` will advance it. A forced `</think>`
        // replaces its candidate and ends the round.
        var loopGuard = row.reasoningLoopGuard
        for candidate in acceptedRow.tokenCandidates {
            let generatedLimit = row.generatedTokens.count + remainingDecodeOutputTokens(for: row)
            guard generated.count < generatedLimit else { break }
            var applied = candidate
            var forcedEnd = false
            if var current = loopGuard {
                let step = current.committing(candidate, roundIndex: selected.count)
                applied = step.candidate
                forcedEnd = step.endsRound
                loopGuard = current
            }
            if forcedEnd { loopCut = generated.count }
            generated.append(applied.tokenID)
            selected.append(applied)
            if forcedEnd { break }
            if matchingStopLength(
                generated,
                stopSequences: row.request.stopTokenSequences
            ) != nil || earlyStopIDs.contains(row.request.id) {
                break
            }
        }
        return (selected, loopCut)
    }

    private func abortNativeMTPRound(_ prepared: [PreparedNativeMTPRow]) async throws {
        guard !prepared.isEmpty else { return }
        var failure: (any Error)?
        do {
            try await backend.finalizeNativeMTPPackedRound(rows: prepared.map {
                ContinuousBatchNativeMTPFinalizeInput(
                    requestID: $0.row.request.id,
                    proposalTokenCount: $0.input.proposalTokens.count,
                    committedProposalTokenCount: 0,
                    acceptedTokenIDs: [],
                    committedInputTokenCount: 0,
                    shouldCommit: false
                )
            })
        } catch {
            failure = error
        }
        for item in prepared {
            do {
                _ = try await allocator.abortNativeMTPTransaction(item.transaction)
                capacitySuspendedIDs.removeAll()
            } catch {
                failure = failure ?? error
            }
            do {
                try await allocator.releaseNativeMTPScratchReservation(item.scratchReservation)
                capacitySuspendedIDs.removeAll()
            } catch {
                failure = failure ?? error
            }
            releaseNativeMTPRoundBytes(item.byteReservation)
            nativeMTPRowsWithStagedMutation.remove(item.row.request.id)
        }
        if let failure {
            throw failure
        }
    }

    private func releaseNativeMTPScratch(_ reservation: PagedKVNativeMTPScratchReservation) async {
        do {
            try await allocator.releaseNativeMTPScratchReservation(reservation)
            capacitySuspendedIDs.removeAll()
        } catch {
            cleanupFailedClosed = true
            record(.cleanupFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
        }
    }

    private func abortPreReservedNativeMTPRows(_ reserved: [PreReservedNativeMTPRow]) async {
        for item in reserved {
            do {
                _ = try await allocator.abortNativeMTPTransaction(item.transaction)
                capacitySuspendedIDs.removeAll()
                RowLifecycleTrace.note(item.row.request.id, "mtp_rewind")
            } catch {
                cleanupFailedClosed = true
                record(.cleanupFailed)
                ContinuousBatchingPolicy.logForwardFailed(error)
                RowLifecycleTrace.note(item.row.request.id, "mtp_rewind_failed")
            }
            await releaseNativeMTPScratch(item.scratchReservation)
            releaseNativeMTPRoundBytes(item.byteReservation)
            nativeMTPRowsWithStagedMutation.remove(item.row.request.id)
        }
    }

    private func abortReservedNativeMTPRows(_ reserved: [ReservedNativeMTPRow]) async {
        for item in reserved {
            do {
                _ = try await allocator.abortNativeMTPTransaction(item.transaction)
                capacitySuspendedIDs.removeAll()
                RowLifecycleTrace.note(item.row.request.id, "mtp_rewind")
            } catch {
                cleanupFailedClosed = true
                record(.cleanupFailed)
                ContinuousBatchingPolicy.logForwardFailed(error)
                RowLifecycleTrace.note(item.row.request.id, "mtp_rewind_failed")
            }
            await releaseNativeMTPScratch(item.scratchReservation)
            releaseNativeMTPRoundBytes(item.byteReservation)
            nativeMTPRowsWithStagedMutation.remove(item.row.request.id)
        }
    }

    private func nativeMTPLocalTopology() throws -> PagedKVStateTopology {
        try PagedKVStateTopology(components: [
            try PagedKVStateTopologyComponent(
                name: "scheduler_paged_kv",
                kind: "attention",
                dtype: configuration.descriptor.kvDType,
                shape: [
                    1,
                    1,
                    configuration.descriptor.blockSizeTokens,
                    1,
                ],
                logicalExtent: configuration.descriptor.blockSizeTokens
            ),
        ])
    }

    private func nativeMTPServedSnapshotID(for row: Row) -> String {
        [
            row.snapshot.modelID,
            row.snapshot.modelSHA256,
            String(row.snapshot.weightsGeneration),
        ].joined(separator: ":")
    }

    private func nativeMTPStagedRowIsCurrent(_ row: Row) -> Bool {
        guard let active = activeDecode[row.request.id] else { return false }
        if let fence = active.nativeMTPTupleFence,
           disabledNativeMTPTupleFences.contains(fence) {
            return false
        }
        return active.usesNativeMTP
            && active.nativeMTPTupleFence == row.nativeMTPTupleFence
            && active.handle == row.handle
            && active.currentToken == row.currentToken
            && active.generatedTokens == row.generatedTokens
            && active.outputTokens == row.outputTokens
    }

    private func staleNativeMTPRows(_ rows: [Row]) -> [Row] {
        rows.filter { !nativeMTPStagedRowIsCurrent($0) }
    }

    private func failStaleNativeMTPRows(
        _ rows: [Row],
        cleanupError: (any Error)?,
        fallbackErrorCode: String
    ) async {
        if let cleanupError {
            record(.cleanupFailed)
            ContinuousBatchingPolicy.logForwardFailed(cleanupError)
        } else {
            record(.localPreparationFailed)
        }
        for row in rows {
            nativeMTPRowsWithStagedMutation.remove(row.request.id)
            guard let removed = activeDecode.removeValue(forKey: row.request.id) else { continue }
            let released = await release(removed.handle)
            let disabled = removed.nativeMTPTupleFence.map {
                disabledNativeMTPTupleFences.contains($0)
            } ?? false
            if disabled && nativeMTPRowHasBuyerVisibleOutput(removed) {
                configuration.nativeMTPStatusSink?.recordPostoutputFailure()
            }
            finish(
                removed,
                status: .requestFailed,
                errorCode: released
                    ? (disabled
                        ? (nativeMTPRowHasBuyerVisibleOutput(removed)
                            ? "continuous_batching_native_mtp_tuple_disabled_postoutput"
                            : "continuous_batching_native_mtp_tuple_disabled")
                        : fallbackErrorCode)
                    : "continuous_batching_cleanup_failed"
            )
            if !released { return }
        }
    }

    private func checkpointAndStageNativeMTP(
        row: Row,
        inputTokenCount: Int,
        topology: PagedKVStateTopology
    ) async throws -> (PagedKVNativeMTPTransaction, PagedKVNativeMTPStagedMapping) {
        let transaction = try await allocator.checkpointNativeMTPTransaction(
            handle: row.handle,
            servedSnapshotID: nativeMTPServedSnapshotID(for: row),
            topology: topology
        )
        do {
            let staged = try await allocator.stageNativeMTPTransaction(
                transaction,
                proposalTokenCount: inputTokenCount
            )
            return (transaction, staged)
        } catch {
            do {
                _ = try await allocator.abortNativeMTPTransaction(transaction)
                capacitySuspendedIDs.removeAll()
            } catch {
                throw error
            }
            throw error
        }
    }

    /// SPEC-038 FR-CB9 (v0.3.61): one native round per small-row route, each
    /// with every backend call on that route. In a `mixed` process native
    /// rows are all row-invariant; any other process has one route.
    private func runNativeMTPRoundsPerRoute(rows: [Row]) async {
        for group in SmallMRouteScope.groups(rows, route: \.request.smallMRoute) {
            let current = group.compactMap { activeDecode[$0.request.id] }
            guard let route = current.first?.request.smallMRoute else { continue }
            await onRoute(route) { await runNativeMTPDecodeStep(rows: current) }
            guard !cleanupFailedClosed else { return }
        }
    }

    private func runNativeMTPDecodeStep(rows: [Row]) async {
        let nativeMTPStatusSink = configuration.nativeMTPStatusSink
        var nativeMTPStatusRoundStarted = false
        let nativeMTPStatusStartedAt = Date()
        defer {
            if nativeMTPStatusRoundStarted {
                nativeMTPStatusSink?.endRound()
            }
        }
        let topology: PagedKVStateTopology
        do {
            topology = try nativeMTPLocalTopology()
        } catch {
            record(.localPreparationFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
            for row in rows {
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_native_mtp_topology_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
            }
            return
        }
        var preReserved: [PreReservedNativeMTPRow] = []
        preReserved.reserveCapacity(rows.count)
        for row in rows {
            let committedKVTokenCount = row.request.promptTokens.count - 1 + row.generatedTokens.count
            var selectedReservation: PreReservedNativeMTPRow?
            var reservationFailure: (any Error)?
            var depth = nativeMTPMaximumProposalDepth(for: row)
            while depth >= 0 {
                let inputTokenCount = depth + 1
                let target = committedKVTokenCount.addingReportingOverflow(inputTokenCount)
                guard !target.overflow else {
                    reservationFailure = ContinuousBatchSchedulerError.requestFailed(
                        "continuous_batching_decode_cursor_overflow"
                    )
                    break
                }
                let completeWindowBytes: Int
                do {
                    completeWindowBytes = try nativeMTPCompleteWindowBytes(
                        for: row, maximumDepth: depth, contextTokens: target.partialValue
                    )
                } catch {
                    reservationFailure = error
                    break
                }
                let byteReservation: NativeMTPRoundByteReservation
                do {
                    #if DEBUG || MACPROVIDER_LAB_HARNESS
                    labJourneyReservationContext = (row.request.id, row.generatedTokens.count, depth)
                    defer { labJourneyReservationContext = nil }
                    #endif
                    byteReservation = try reserveNativeMTPRoundBytes(completeWindowBytes)
                } catch {
                    reservationFailure = error
                    if depth == 0 { break }
                    depth -= 1
                    continue
                }
                let scratchTokens = nativeMTPScratchReservationTokens()
                let scratchReservation: PagedKVNativeMTPScratchReservation
                nativeMTPRowsWithStagedMutation.insert(row.request.id)
                do {
                    scratchReservation = try await allocator.reserveNativeMTPScratchTokens(scratchTokens)
                } catch {
                    releaseNativeMTPRoundBytes(byteReservation)
                    nativeMTPRowsWithStagedMutation.remove(row.request.id)
                    reservationFailure = error
                    if depth == 0 { break }
                    depth -= 1
                    continue
                }
                do {
                    let (transaction, staged) = try await checkpointAndStageNativeMTP(
                        row: row,
                        inputTokenCount: inputTokenCount,
                        topology: topology
                    )
                    selectedReservation = PreReservedNativeMTPRow(
                        row: row,
                        maximumDepth: depth,
                        committedKVTokenCount: committedKVTokenCount,
                        transaction: transaction,
                        stagedMapping: staged,
                        scratchReservation: scratchReservation,
                        byteReservation: byteReservation
                    )
                    break
                } catch {
                    await releaseNativeMTPScratch(scratchReservation)
                    releaseNativeMTPRoundBytes(byteReservation)
                    nativeMTPRowsWithStagedMutation.remove(row.request.id)
                    reservationFailure = error
                    if depth == 0 { break }
                    depth -= 1
                }
            }
            guard let selectedReservation else {
                await abortPreReservedNativeMTPRows(preReserved)
                if let allocatorError = reservationFailure as? PagedKVAllocatorError,
                   case .capacityExceeded = allocatorError {
                    if await reclaimIdleRetainedPagedKVForPressure(), !cleanupFailedClosed {
                        return
                    }
                    if activeDecode.count + activePrompt.count > 1 {
                        capacitySuspendedIDs.insert(row.request.id)
                        record(.extensionSuspended)
                        return
                    }
                }
                if let reservationFailure {
                    ContinuousBatchingPolicy.logForwardFailed(reservationFailure)
                }
                let carriedCode: String
                if let schedulerError = reservationFailure as? ContinuousBatchSchedulerError,
                   case .requestFailed(let code) = schedulerError {
                    carriedCode = code
                } else {
                    carriedCode = "continuous_batching_block_extension_failed"
                }
                if carriedCode == "continuous_batching_native_mtp_round_memory_exhausted" {
                    nativeMTPStatusSink?.recordCapacityRejection()
                }
                record(.localExtensionFailed)
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? carriedCode
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
                return
            }
            preReserved.append(selectedReservation)
        }
        let proposalInputs = preReserved.map { reservation -> ContinuousBatchNativeMTPProposalInput in
            let row = reservation.row
            return ContinuousBatchNativeMTPProposalInput(
                requestID: row.request.id,
                currentToken: row.currentToken,
                generatedTokens: row.generatedTokens,
                samplerSeed: row.request.samplerSeed,
                maximumProposalDepth: reservation.maximumDepth,
                samplerStep: row.generatedTokens.count
            )
        }
        nativeMTPStatusSink?.beginRound(requestedDepths: proposalInputs.map(\.maximumProposalDepth))
        nativeMTPStatusRoundStarted = true
        let backendProposals: [String: [Int]]?
        do {
            CBTrace.log(nil, "native_round phase=propose rows=\(proposalInputs.map(\.requestID).joined(separator: ","))")
            for input in proposalInputs {
                RowLifecycleTrace.note(input.requestID, "mtp_propose")
            }
            backendProposals = try await backend.proposeNativeMTPPackedRound(rows: proposalInputs)
        } catch {
            await abortPreReservedNativeMTPRows(preReserved)
            // SPEC-048 (0.1.134): a serial native family has no packed drafter.
            // Abort restores the committed prefix, then the row continues on
            // ordinary decode. A round that contains any other family still
            // fails, and a failed abort still fails closed.
            if downgradeSerialNativeMTPProposalFailure(preReserved) {
                ContinuousBatchingPolicy.logForwardFailed(error)
                return
            }
            recordNativeMTPPostoutputFailureIfVisible(
                sink: nativeMTPStatusSink,
                rows: preReserved.map(\.row)
            )
            record(.batchForwardFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
            for item in preReserved {
                let row = item.row
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_native_mtp_proposal_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
            }
            return
        }
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        do {
            try await backend.recordLabNativeMTPStateDigest(
                phase: .afterProposal,
                requestIDs: preReserved.map { $0.row.request.id }
            )
        } catch {
            record(.batchForwardFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
            await abortPreReservedNativeMTPRows(preReserved)
            for item in preReserved {
                let row = item.row
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: released ? .batchFailed : .requestFailed,
                        errorCode: released
                            ? "continuous_batching_native_mtp_observer_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
            }
            return
        }
        let afterProposalCancelled = labNativeMTPPhaseTrap?.trigger(
            phase: .afterProposal,
            requestIDs: preReserved.map { $0.row.request.id }
        ) ?? []
        if !afterProposalCancelled.isEmpty {
            let cancelledReservations = preReserved.filter { afterProposalCancelled.contains($0.row.request.id) }
            cancelledIDs.formUnion(afterProposalCancelled)
            await abortPreReservedNativeMTPRows(cancelledReservations)
            do {
                try await backend.recordLabNativeMTPStateDigest(
                    phase: .afterAbort,
                    requestIDs: cancelledReservations.map { $0.row.request.id }
                )
            } catch {
                record(.batchForwardFailed)
                ContinuousBatchingPolicy.logForwardFailed(error)
            }
            await processCancellations()
            preReserved.removeAll { afterProposalCancelled.contains($0.row.request.id) }
            if preReserved.isEmpty { return }
        }
        #endif
        let stalePreReservedRows = staleNativeMTPRows(preReserved.map(\.row))
        guard stalePreReservedRows.isEmpty else {
            await abortPreReservedNativeMTPRows(preReserved)
            await failStaleNativeMTPRows(
                stalePreReservedRows,
                cleanupError: nil,
                fallbackErrorCode: "continuous_batching_native_mtp_stale_row"
            )
            return
        }

        var reserved: [ReservedNativeMTPRow] = []
        reserved.reserveCapacity(preReserved.count)
        for preReservation in preReserved {
            let row = preReservation.row
            let maximumDepth = preReservation.maximumDepth
            let initialProposals = backendProposals?[row.request.id]
                ?? nativeMTPFixtureProposalTokens(for: row, maximumDepth: maximumDepth)
            var consumedFixtureProposals = backendProposals == nil && !initialProposals.isEmpty
            let committedKVTokenCount = preReservation.committedKVTokenCount
            var proposals = Array(initialProposals.prefix(maximumDepth))
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            if let labNativeMTPProposalOverride, !proposals.isEmpty {
                proposals = labNativeMTPProposalOverride.apply(
                    requestID: row.request.id,
                    committedKVTokenCount: committedKVTokenCount,
                    proposals: proposals
                )
            }
            #endif
            var inputTokenCount = proposals.count + 1
            var target = committedKVTokenCount.addingReportingOverflow(inputTokenCount)
            if target.overflow, !proposals.isEmpty {
                proposals = []
                consumedFixtureProposals = false
                inputTokenCount = 1
                target = committedKVTokenCount.addingReportingOverflow(inputTokenCount)
            }
            guard !target.overflow else {
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_decode_cursor_overflow"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
                await abortReservedNativeMTPRows(reserved)
                return
            }
            reserved.append(ReservedNativeMTPRow(
                row: row,
                proposalTokens: proposals,
                consumedFixtureProposals: consumedFixtureProposals,
                inputTokenCount: inputTokenCount,
                committedKVTokenCount: committedKVTokenCount,
                targetKVTokenCount: target.partialValue,
                transaction: preReservation.transaction,
                stagedMapping: preReservation.stagedMapping,
                scratchReservation: preReservation.scratchReservation,
                byteReservation: preReservation.byteReservation
            ))
        }

        var prepared: [PreparedNativeMTPRow] = []
        prepared.reserveCapacity(reserved.count)
        for (packedRowIndex, reservation) in reserved.enumerated() {
            let row = reservation.row
            do {
                let binding = try await allocator.binding(for: row.handle)
                let stagedBinding = PagedKVStorageBinding(
                    handle: binding.handle,
                    blockSizeTokens: binding.blockSizeTokens,
                    maxLogicalTokens: binding.maxLogicalTokens,
                    rowGeneration: binding.rowGeneration,
                    currentTable: reservation.stagedMapping.privateStagedTable,
                    poolEpoch: binding.poolEpoch
                )
                let input = ContinuousBatchNativeMTPVerifyInput(
                    requestID: row.request.id,
                    currentToken: row.currentToken,
                    proposalTokens: reservation.proposalTokens,
                    generatedTokens: row.generatedTokens,
                    samplerSeed: row.request.samplerSeed,
                    binding: stagedBinding,
                    blockTable: stagedBinding.currentTable,
                    committedKVTokenCount: reservation.committedKVTokenCount,
                    verifiedInputTokenCount: reservation.inputTokenCount,
                    targetKVTokenCount: reservation.targetKVTokenCount,
                    packedRowIndex: packedRowIndex,
                    samplerStep: row.generatedTokens.count,
                    temperature: row.request.temperature,
                    topP: row.request.topP
                )
                let rowMap = NativeMTPPackedRowMap(
                    schedulerRowID: row.request.id,
                    packedRowIndex: packedRowIndex,
                    inputTokenCount: reservation.inputTokenCount,
                    proposalTokenCount: reservation.proposalTokens.count
                )
                prepared.append(PreparedNativeMTPRow(
                    row: row,
                    input: input,
                    rowMap: rowMap,
                    transaction: reservation.transaction,
                    scratchReservation: reservation.scratchReservation,
                    byteReservation: reservation.byteReservation
                ))
            } catch {
                record(.localPreparationFailed)
                ContinuousBatchingPolicy.logForwardFailed(error)
                await abortReservedNativeMTPRows(reserved)
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_decode_prepare_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
                return
            }
        }
        guard !prepared.isEmpty else { return }

        record(.decodeFirstStep)
        sharedForwardCalls += 1
        maxObservedBatchDepth = max(maxObservedBatchDepth, prepared.count)

        let verifiedRows: [NativeMTPVerifiedRow]
        do {
            CBTrace.log(nil, "native_round phase=verify rows=\(prepared.count)")
            for item in prepared {
                RowLifecycleTrace.note(item.input.requestID, "mtp_verify")
            }
            verifiedRows = try await backend.verifyNativeMTPPackedRound(rows: prepared.map(\.input))
        } catch {
            recordNativeMTPPostoutputFailureIfVisible(
                sink: nativeMTPStatusSink,
                rows: prepared.map(\.row)
            )
            let abortError: (any Error)?
            do {
                try await abortNativeMTPRound(prepared)
                abortError = nil
            } catch {
                abortError = error
            }
            if backendCancellationPending { return }
            record(.batchForwardFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
            if let abortError {
                ContinuousBatchingPolicy.logForwardFailed(abortError)
            }
            for item in prepared {
                if let removed = activeDecode.removeValue(forKey: item.row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: released ? .batchFailed : .requestFailed,
                        errorCode: released
                            ? (abortError == nil
                                ? "continuous_batching_native_mtp_verify_failed"
                                : "continuous_batching_native_mtp_abort_failed")
                            : "continuous_batching_cleanup_failed"
                    )
                }
            }
            return
        }
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        let afterVerifyCancelled = labNativeMTPPhaseTrap?.trigger(
            phase: .afterVerify,
            requestIDs: prepared.map { $0.row.request.id }
        ) ?? []
        if !afterVerifyCancelled.isEmpty {
            cancelledIDs.formUnion(afterVerifyCancelled)
        }
        #endif
        let stalePreparedRows = staleNativeMTPRows(prepared.map(\.row))
        guard stalePreparedRows.isEmpty else {
            let abortError: (any Error)?
            do {
                try await abortNativeMTPRound(prepared)
                abortError = nil
            } catch {
                abortError = error
            }
            await failStaleNativeMTPRows(
                abortError == nil ? stalePreparedRows : prepared.map(\.row),
                cleanupError: abortError,
                fallbackErrorCode: abortError == nil
                    ? "continuous_batching_native_mtp_stale_row"
                    : "continuous_batching_native_mtp_abort_failed"
            )
            return
        }

        let acceptedRows: [NativeMTPAcceptedRow]
        do {
            acceptedRows = try NativeMTPAcceptance.acceptGreedy(
                rowMaps: prepared.map(\.rowMap),
                verifiedRows: verifiedRows,
                packedRowCount: prepared.count
            )
        } catch {
            recordNativeMTPPostoutputFailureIfVisible(
                sink: nativeMTPStatusSink,
                rows: prepared.map(\.row)
            )
            let abortError: (any Error)?
            do {
                try await abortNativeMTPRound(prepared)
                abortError = nil
            } catch {
                abortError = error
            }
            record(.localPreparationFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
            if let abortError {
                ContinuousBatchingPolicy.logForwardFailed(abortError)
            }
            for item in prepared {
                if let removed = activeDecode.removeValue(forKey: item.row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? (abortError == nil
                                ? "continuous_batching_native_mtp_acceptance_failed"
                                : "continuous_batching_native_mtp_abort_failed")
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
            }
            return
        }

        #if DEBUG || MACPROVIDER_LAB_HARNESS
        let postoutputFaulted = labNativeMTPPostoutputFault?.shouldFault(
            requestIDs: prepared.filter { nativeMTPRowHasBuyerVisibleOutput($0.row) }.map { $0.row.request.id }
        ) ?? []
        if !postoutputFaulted.isEmpty {
            recordNativeMTPPostoutputFailureIfVisible(
                sink: nativeMTPStatusSink,
                rows: prepared.filter { postoutputFaulted.contains($0.row.request.id) }.map(\.row)
            )
            let abortError: (any Error)?
            do {
                try await abortNativeMTPRound(prepared)
                abortError = nil
            } catch {
                abortError = error
            }
            record(.batchForwardFailed)
            if let abortError {
                ContinuousBatchingPolicy.logForwardFailed(abortError)
            }
            for item in prepared {
                if let removed = activeDecode.removeValue(forKey: item.row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: released ? .batchFailed : .requestFailed,
                        errorCode: released
                            ? (abortError == nil
                                ? "continuous_batching_native_mtp_lab_postoutput_fault"
                                : "continuous_batching_native_mtp_abort_failed")
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
            }
            return
        }

        let beforeFinalizeRequestIDs = prepared.map { $0.row.request.id }
            .filter { !cancelledIDs.contains($0) }
        let beforeFinalizeCancelled = labNativeMTPPhaseTrap?.trigger(
            phase: .beforeFinalize,
            requestIDs: beforeFinalizeRequestIDs
        ) ?? []
        if !beforeFinalizeCancelled.isEmpty {
            cancelledIDs.formUnion(beforeFinalizeCancelled)
        }
        #endif

        var acceptedByID: [String: NativeMTPAcceptedRow] = [:]
        for accepted in acceptedRows {
            acceptedByID[accepted.schedulerRowID] = accepted
        }
        var candidatesByID: [String: [NativeMTPTokenCandidate]] = [:]
        var loopCutByID: [String: Int] = [:]
        var proposalCountByID: [String: Int] = [:]
        var committedProposalCountByID: [String: Int] = [:]
        var invalidCandidateIDs: Set<String> = []
        var finalizeRows: [ContinuousBatchNativeMTPFinalizeInput] = []
        finalizeRows.reserveCapacity(prepared.count)
        for item in prepared {
            guard let accepted = acceptedByID[item.row.request.id] else { continue }
            let (selected, loopCut) = nativeMTPCandidatesToApply(acceptedRow: accepted, row: item.row)
            candidatesByID[item.row.request.id] = selected
            loopCutByID[item.row.request.id] = loopCut
            if selected.contains(where: { !(0..<configuration.vocabularySize).contains($0.tokenID) }) {
                invalidCandidateIDs.insert(item.row.request.id)
            }
            let shouldCommit = !cancelledIDs.contains(item.row.request.id)
                && !invalidCandidateIDs.contains(item.row.request.id)
            let committedProposalCount = selected.last?.cumulativeProposalCommitCount ?? 0
            proposalCountByID[item.row.request.id] = item.input.proposalTokens.count
            committedProposalCountByID[item.row.request.id] = shouldCommit ? committedProposalCount : 0
            finalizeRows.append(ContinuousBatchNativeMTPFinalizeInput(
                requestID: item.row.request.id,
                proposalTokenCount: item.input.proposalTokens.count,
                committedProposalTokenCount: shouldCommit ? committedProposalCount : 0,
                acceptedTokenIDs: shouldCommit ? selected.map(\.tokenID) : [],
                committedInputTokenCount: shouldCommit ? committedProposalCount + 1 : 0,
                shouldCommit: shouldCommit
            ))
        }

        do {
            CBTrace.log(nil, "native_round phase=finalize rows=\(finalizeRows.map { "\($0.requestID):\($0.shouldCommit)" }.joined(separator: ","))")
            for item in finalizeRows {
                RowLifecycleTrace.note(item.requestID, item.shouldCommit ? "mtp_accept" : "mtp_rewind")
            }
            try await backend.finalizeNativeMTPPackedRound(rows: finalizeRows)
            CBTrace.log(nil, "native_round phase=finalized")
        } catch {
            recordNativeMTPPostoutputFailureIfVisible(
                sink: nativeMTPStatusSink,
                rows: prepared.map(\.row)
            )
            var localAbortError: (any Error)?
            for item in prepared {
                do {
                    _ = try await allocator.abortNativeMTPTransaction(item.transaction)
                    capacitySuspendedIDs.removeAll()
                } catch {
                    localAbortError = localAbortError ?? error
                }
                do {
                    try await allocator.releaseNativeMTPScratchReservation(item.scratchReservation)
                    capacitySuspendedIDs.removeAll()
                } catch {
                    localAbortError = localAbortError ?? error
                }
                releaseNativeMTPRoundBytes(item.byteReservation)
                nativeMTPRowsWithStagedMutation.remove(item.row.request.id)
            }
            record(.batchForwardFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
            if let localAbortError {
                ContinuousBatchingPolicy.logForwardFailed(localAbortError)
            }
            for item in prepared {
                if let removed = activeDecode.removeValue(forKey: item.row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? (localAbortError == nil
                                ? "continuous_batching_native_mtp_finalize_failed"
                                : "continuous_batching_native_mtp_abort_failed")
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
            }
            return
        }
        // The backend finalize above is the commit point: it has already
        // published target KV and drafter state for every committing row. A
        // row that went stale (tuple disabled) during that await is handled
        // per row below: its allocator transaction aborts and the row fails,
        // which drops its backend state through `finish`. Aborting the whole
        // round here would roll back healthy peers' scheduler and allocator
        // state while their backend state stays advanced.
        let finalizedByID = Dictionary(uniqueKeysWithValues: finalizeRows.map { ($0.requestID, $0) })
        var healthyOutputIDs: Set<String> = []
        for item in prepared {
            guard let finalized = finalizedByID[item.row.request.id] else {
                var cleanupError: (any Error)?
                do {
                    _ = try await allocator.abortNativeMTPTransaction(item.transaction)
                    capacitySuspendedIDs.removeAll()
                } catch {
                    cleanupError = cleanupError ?? error
                }
                do {
                    try await allocator.releaseNativeMTPScratchReservation(item.scratchReservation)
                    capacitySuspendedIDs.removeAll()
                } catch {
                    cleanupError = cleanupError ?? error
                }
                releaseNativeMTPRoundBytes(item.byteReservation)
                nativeMTPRowsWithStagedMutation.remove(item.row.request.id)
                if let cleanupError {
                    record(.cleanupFailed)
                    ContinuousBatchingPolicy.logForwardFailed(cleanupError)
                }
                if let removed = activeDecode.removeValue(forKey: item.row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? (cleanupError == nil
                                ? "continuous_batching_native_mtp_finalize_missing"
                                : "continuous_batching_native_mtp_abort_failed")
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
                continue
            }
            guard nativeMTPStagedRowIsCurrent(item.row) else {
                var cleanupError: (any Error)?
                do {
                    _ = try await allocator.abortNativeMTPTransaction(item.transaction)
                    capacitySuspendedIDs.removeAll()
                } catch {
                    cleanupError = cleanupError ?? error
                }
                do {
                    try await allocator.releaseNativeMTPScratchReservation(item.scratchReservation)
                    capacitySuspendedIDs.removeAll()
                } catch {
                    cleanupError = cleanupError ?? error
                }
                releaseNativeMTPRoundBytes(item.byteReservation)
                await failStaleNativeMTPRows(
                    [item.row],
                    cleanupError: cleanupError,
                    fallbackErrorCode: cleanupError == nil
                        ? "continuous_batching_native_mtp_stale_row"
                        : "continuous_batching_native_mtp_abort_failed"
                )
                continue
            }
            var localFinalizeError: (any Error)?
            do {
                if finalized.shouldCommit {
                    _ = try await allocator.commitNativeMTPTransaction(
                        item.transaction,
                        acceptedPrefixTokenCount: finalized.committedInputTokenCount
                    )
                } else {
                    _ = try await allocator.abortNativeMTPTransaction(item.transaction)
                    capacitySuspendedIDs.removeAll()
                }
            } catch {
                localFinalizeError = localFinalizeError ?? error
            }
            do {
                try await allocator.releaseNativeMTPScratchReservation(item.scratchReservation)
                capacitySuspendedIDs.removeAll()
            } catch {
                localFinalizeError = localFinalizeError ?? error
            }
            releaseNativeMTPRoundBytes(item.byteReservation)
            nativeMTPRowsWithStagedMutation.remove(item.row.request.id)
            if localFinalizeError == nil {
                if nativeMTPStagedRowIsCurrent(item.row) {
                    healthyOutputIDs.insert(item.row.request.id)
                } else {
                    await failStaleNativeMTPRows(
                        [item.row],
                        cleanupError: nil,
                        fallbackErrorCode: "continuous_batching_native_mtp_stale_row"
                    )
                }
            } else if let error = localFinalizeError {
                recordNativeMTPPostoutputFailureIfVisible(
                    sink: nativeMTPStatusSink,
                    rows: [item.row]
                )
                record(.cleanupFailed)
                ContinuousBatchingPolicy.logForwardFailed(error)
                if let removed = activeDecode.removeValue(forKey: item.row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_native_mtp_finalize_local_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
            }
        }
        if backendCancellationPending { return }
        await processCancellations()
        guard !cleanupFailedClosed else { return }

        let acceptedProposalTokens = finalizeRows.reduce(0) { $0 + $1.committedProposalTokenCount }
        let proposedTokens = prepared.reduce(0) { $0 + $1.input.proposalTokens.count }
        let committedTokens = candidatesByID.values.reduce(0) { $0 + $1.count }
        let bonusTokens = candidatesByID.values.reduce(0) { partial, candidates in
            partial + candidates.filter { $0.source == .bonus }.count
        }
        let overheadMS = UInt64(max(0, Date().timeIntervalSince(nativeMTPStatusStartedAt) * 1000.0))
        nativeMTPStatusSink?.recordRound(NativeMTPStatusSink.Round(
            requestedDepths: proposalInputs.map(\.maximumProposalDepth),
            proposedTokens: proposedTokens,
            acceptedTokens: acceptedProposalTokens,
            bonusTokens: bonusTokens,
            committedTokens: committedTokens,
            acceptedProposalTokensByRow: finalizeRows.map(\.committedProposalTokenCount),
            verificationOverheadMS: overheadMS
        ))

        for requestID in invalidCandidateIDs {
            guard let removed = activeDecode.removeValue(forKey: requestID) else { continue }
            let released = await release(removed.handle)
            finish(
                removed,
                status: .requestFailed,
                errorCode: released
                    ? "continuous_batching_invalid_decode_token"
                    : "continuous_batching_cleanup_failed"
            )
            if !released { return }
        }

        let stillActive = Set(activeDecode.keys)
        for item in prepared where healthyOutputIDs.contains(item.row.request.id)
            && stillActive.contains(item.row.request.id) {
            if var active = activeDecode[item.row.request.id] {
                let requestID = item.row.request.id
                let candidates = candidatesByID[requestID] ?? []
                let committedProposalCount = committedProposalCountByID[requestID] ?? 0
                let proposalCount = proposalCountByID[requestID] ?? item.input.proposalTokens.count
                let roundCounters = NativeMTPSelfTestCounters(
                    acceptedTokens: UInt64(clamping: max(0, committedProposalCount)),
                    rejectedTokens: UInt64(clamping: max(0, proposalCount - committedProposalCount)),
                    bonusTokens: UInt64(clamping: candidates.filter { $0.source == .bonus }.count),
                    committedTokens: UInt64(clamping: candidates.count)
                )
                active.nativeMTPCounters = Self.addNativeMTPCounters(
                    active.nativeMTPCounters,
                    roundCounters
                )
                if proposalCount > 0 { active.servedPathNativeMTPSteps &+= 1 }
                active.nativeMTPAdaptation?.recordRound(NativeMTPRoundWork(
                    acceptedProposalPrefixCount: roundCounters.acceptedTokens,
                    proposalCount: UInt64(clamping: proposalCount),
                    committedTokenCount: roundCounters.committedTokens
                ))
                active.nativeMTPVerificationPositions = NativeMTPDepthAdaptationState.saturatingAdd(
                    active.nativeMTPVerificationPositions, UInt64(clamping: item.input.verifiedInputTokenCount))
                activeDecode[requestID] = active
            }
            if let consumed = reserved.first(where: { $0.row.request.id == item.row.request.id })?.consumedFixtureProposals,
               consumed,
               var active = activeDecode[item.row.request.id] {
                active.nativeMTPFixtureProposalsConsumed = true
                activeDecode[item.row.request.id] = active
            }
            labNativeMTPLoadGateRecorder?.recordNativeRound(requestID: item.row.request.id)
            // SPEC-018 §3.12: the forced `</think>` arrives here already in
            // place of its candidate, so `advanceDecodeRow` cannot see the cut.
            if let loopCut = loopCutByID[item.row.request.id] {
                activeDecode[item.row.request.id]?.reasoningLoopCut = loopCut
            }
            for candidate in candidatesByID[item.row.request.id] ?? [] {
                guard activeDecode[item.row.request.id] != nil else { break }
                await applyToken(candidate.tokenID, to: item.row)
                if cleanupFailedClosed { return }
            }
        }
    }

    /// After a native proposal throws and its staged round has been aborted,
    /// keep a serial-native row on ordinary decode. Returns false when the
    /// round is not entirely a serial native family, or the abort failed closed.
    private func downgradeSerialNativeMTPProposalFailure(
        _ reserved: [PreReservedNativeMTPRow]
    ) -> Bool {
        guard !cleanupFailedClosed, !reserved.isEmpty,
              reserved.allSatisfy({
                  ModelRuntime.nativeMTPSerialAdmitted(
                      familyAdapter: $0.row.request.nativeMTPFamilyAdapter
                  )
              })
        else { return false }
        for item in reserved {
            guard var row = activeDecode[item.row.request.id] else { continue }
            row.decodePath = .ordinary
            row.nativeMTPAdaptation = nil
            row.nativeMTPDirective = nil
            activeDecode[item.row.request.id] = row
        }
        let ids = reserved.map { $0.row.request.id }.joined(separator: ",")
        try? FileHandle.standardError.write(contentsOf: Data(
            "event=native_mtp_serial_proposal_fallback rows=\(ids)\n".utf8
        ))
        return true
    }

    private func recordNativeMTPPostoutputFailureIfVisible(
        sink: NativeMTPStatusSink?,
        rows: [Row]
    ) {
        guard let sink else { return }
        if rows.contains(where: nativeMTPRowHasBuyerVisibleOutput) {
            sink.recordPostoutputFailure()
        }
    }

    private func nativeMTPRowHasBuyerVisibleOutput(_ row: Row) -> Bool {
        !row.outputTokens.isEmpty
    }

    private static func addNativeMTPCounters(
        _ lhs: NativeMTPSelfTestCounters?,
        _ rhs: NativeMTPSelfTestCounters
    ) -> NativeMTPSelfTestCounters {
        let base = lhs ?? NativeMTPSelfTestCounters(
            acceptedTokens: 0,
            rejectedTokens: 0,
            bonusTokens: 0,
            committedTokens: 0
        )
        let accepted = base.acceptedTokens.addingReportingOverflow(rhs.acceptedTokens)
        let rejected = base.rejectedTokens.addingReportingOverflow(rhs.rejectedTokens)
        let bonus = base.bonusTokens.addingReportingOverflow(rhs.bonusTokens)
        let committed = base.committedTokens.addingReportingOverflow(rhs.committedTokens)
        return NativeMTPSelfTestCounters(
            acceptedTokens: accepted.overflow ? UInt64.max : accepted.partialValue,
            rejectedTokens: rejected.overflow ? UInt64.max : rejected.partialValue,
            bonusTokens: bonus.overflow ? UInt64.max : bonus.partialValue,
            committedTokens: committed.overflow ? UInt64.max : committed.partialValue
        )
    }

    private func fenceDisabledActiveNativeMTPRows() async {
        var nativeIDs: [String] = []
        nativeIDs.reserveCapacity(activeDecode.count)
        for (requestID, row) in activeDecode {
            if row.usesNativeMTP,
               let fence = row.nativeMTPTupleFence,
               disabledNativeMTPTupleFences.contains(fence) {
                nativeIDs.append(requestID)
            }
        }
        for requestID in nativeIDs {
            guard var row = activeDecode[requestID] else { continue }
            if nativeMTPRowsWithStagedMutation.contains(requestID) {
                continue
            }
            activeDecode.removeValue(forKey: requestID)
            if nativeMTPRowHasBuyerVisibleOutput(row) {
                let released = await release(row.handle)
                configuration.nativeMTPStatusSink?.recordPostoutputFailure()
                finish(
                    row,
                    status: .requestFailed,
                    errorCode: released
                        ? "continuous_batching_native_mtp_tuple_disabled_postoutput"
                        : "continuous_batching_cleanup_failed"
                )
                if !released { return }
            } else {
                row.decodePath = DecodePath.ordinary
                row.nativeMTPAdaptation = nil
                row.nativeMTPDirective = nil
                activeDecode[requestID] = row
            }
        }
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    /// Lab-only: record the in-flight load gate's real decisions for R015
    /// gated-cell evidence. Never installed outside lab builds.
    func installLabJourneyResourceObserver(_ observer: NativeMTPJourneyResourceObserver?) {
        labJourneyResourceObserver = observer
    }

    func installLabNativeMTPLoadGateRecorder(_ recorder: NativeMTPLoadGateRecorder?) {
        labNativeMTPLoadGateRecorder = recorder
    }

    /// Lab-only: force verification rejections for the journey's cache/state
    /// boundary step. Never installed outside lab builds.
    func installLabNativeMTPProposalOverride(_ override: NativeMTPLabProposalOverride?) {
        labNativeMTPProposalOverride = override
    }


    /// Lab-only numeric comparison of one ordinary/native request pair.
    func installLabNativeMTPNumericalOracle(_ binding: NativeMTPLabNumericalOracle.Binding?) -> Bool {
        guard let pagedBackend = backend as? PagedKVSharedForwardBackend else { return false }
        pagedBackend.installLabNativeMTPNumericalOracle(binding)
        labNativeMTPNumericalOracle = binding
        return true
    }

    /// Lab-only journey hook: attach the backend state digest observer that
    /// proves hidden KV/recurrent state across verification and finalize.
    /// Returns false when this scheduler is not backed by the native paged-KV
    /// shared-forward backend.
    func installLabNativeMTPStateDigestObserver(_ observer: NativeMTPStateDigestObserver?) -> Bool {
        guard let pagedBackend = backend as? PagedKVSharedForwardBackend else { return false }
        pagedBackend.installLabNativeMTPStateDigestObserver(observer)
        return true
    }

    /// Lab-only: inject cancellation at precise native-MTP round boundaries
    /// before the backend finalize commit point.
    func installLabNativeMTPPhaseTrap(_ trap: NativeMTPLabPhaseTrap?) {
        labNativeMTPPhaseTrap = trap
    }

    /// Lab-only: fail a native row after it already has buyer-visible output,
    /// proving the run records post-output failures without retry stitching.
    func installLabNativeMTPPostoutputFault(_ fault: NativeMTPLabPostoutputFault?) {
        labNativeMTPPostoutputFault = fault
    }

    /// Lab-only: record scheduler commit-time timestamps for buyer-visible
    /// output tokens without recording token values.
    func installLabNativeMTPCommitTimingObserver(_ observer: NativeMTPLabCommittedTokenTimingObserver?) {
        labNativeMTPCommitTimingObserver = observer
    }

    /// Lab-only: cap committed decode outputs per request without changing
    /// admission, context, or effective max-token validation.
    func installLabNativeMTPDecodeOutputCap(_ cap: NativeMTPLabDecodeOutputCap?) {
        labNativeMTPDecodeOutputCap = cap
    }

    /// Lab-only: hold the pump until every named request is queued, then order
    /// those rows exactly as supplied. Only an idle scheduler may install it.
    func installLabBatchComposition(
        _ requestIDs: [String]?, nativeIntegrityProbes: Bool = false
    ) -> Bool {
        guard waiting.isEmpty, activePrompt.isEmpty, activeDecode.isEmpty,
              preemptedRows.isEmpty, admittingRequests.isEmpty, !pumpRunning,
              pendingBindingChecks == 0,
              labNativeMTPProbeGroup?.running.isEmpty ?? true else { return false }
        labBatchCompositionOrdersAdmission = false
        guard let requestIDs else {
            labBatchComposition = nil
            if labNativeMTPProbeGroup != nil {
                guard nativeMTPProbeWorkIsQuiescent() else { return false }
                labNativeMTPProbeGroup = nil
                nativeMTPIntegrityProbeInFlight = false
            }
            return true
        }
        guard !requestIDs.isEmpty, Set(requestIDs).count == requestIDs.count,
              labNativeMTPProbeGroup == nil else { return false }
        if nativeIntegrityProbes {
            guard requestIDs.count > 1,
                  requestIDs.count <= configuration.maxActiveRows,
                  requestIDs.count <= configuration.queueLimit,
                  isQuiescentForNativeMTPProbe() else { return false }
            labNativeMTPProbeGroup = .init(pending: Set(requestIDs))
            nativeMTPIntegrityProbeInFlight = true
        }
        labBatchComposition = requestIDs
        return true
    }

    /// Lab-only (#2448): the first row of a request-named fence
    /// (`LabRequestFence`) to arrive installs it, before it is queued. One
    /// stderr line per install attempt; `installed=false` means the scheduler
    /// was not idle or another fence was held, so that cell is not fenced.
    private func installLabRequestFenceIfNamed(_ requestID: String) {
        guard let requestIDs = LabRequestFence.composition(forRequestID: requestID),
              labBatchComposition.map({ $0 != requestIDs }) ?? true else { return }
        let installed = installLabBatchComposition(requestIDs)
        if installed { labBatchCompositionOrdersAdmission = true }
        try? FileHandle.standardError.write(contentsOf: Data(
            "event=lab_request_fence installed=\(installed) rows=\(requestIDs.count) fence=\(requestIDs[0])\n".utf8
        ))
    }

    private func finishLabNativeMTPProbe(requestID: String) async {
        labNativeMTPProbeGroup?.running.remove(requestID)
        if let group = labNativeMTPProbeGroup, group.pending.isEmpty, group.running.isEmpty {
            // Cancellation can return before its row/cache retirement finishes.
            // Keep buyers excluded until those scheduler-owned resources retire.
            while !cleanupFailedClosed && !nativeMTPProbeWorkIsQuiescent() {
                await Task.yield()
                guard labNativeMTPProbeGroup?.id == group.id else { return }
            }
            guard labNativeMTPProbeGroup?.id == group.id else { return }
            labNativeMTPProbeGroup = nil
            nativeMTPIntegrityProbeInFlight = false
        }
    }
    #endif

    private func updateNativeMTPLoadGate(nativeRows: [Row]) {
        let bound = nativeRows.map(\.request.nativeMTPMaximumActiveRows).min() ?? Int.max
        let activeRows = activeDecode.count + activePrompt.count
        if activeRows > bound {
            if !nativeMTPLoadGateEngaged {
                configuration.nativeMTPStatusSink?.recordReason(.capacityAboveNativeBound)
                try? FileHandle.standardError.write(contentsOf: Data(
                    "event=native_mtp_load_gate action=depth_zero active_rows=\(activeRows) bound=\(bound)\n".utf8
                ))
            }
            nativeMTPLoadGateEngaged = true
            nativeMTPLoadGateCalmRounds = 0
        } else if nativeMTPLoadGateEngaged {
            nativeMTPLoadGateCalmRounds += 1
            if nativeMTPLoadGateCalmRounds >= Self.nativeMTPLoadGateReleaseRounds || nativeRows.isEmpty {
                nativeMTPLoadGateEngaged = false
                nativeMTPLoadGateCalmRounds = 0
                try? FileHandle.standardError.write(contentsOf: Data(
                    "event=native_mtp_load_gate action=restore active_rows=\(activeRows) bound=\(bound)\n".utf8
                ))
            }
        }
    }

    private func runDecodeStep() async {
        #if DEBUG
        // Test hook: a decode step that moves no row (the no-progress guard).
        if testDecodeStepsAreNoOps { return }
        #endif
        await fenceDisabledActiveNativeMTPRows()
        guard !cleanupFailedClosed else { return }
        let rows = activeDecode.values
            .filter { !capacitySuspendedIDs.contains($0.request.id) }
            .sorted {
                admissionPrecedes($0.request.id, $1.request.id)
            }
        guard !rows.isEmpty else { return }
        servedPathDecodeSteps &+= 1
        servedPathActiveRowSum &+= UInt64(activeDecode.count + activePrompt.count)
        noteSelfCheckCohortDecodeStep(rows: Array(activeDecode.values))
        // SPEC-048 (0.1.140) / MTPExactVerifyLimitModel: once a native row
        // reaches the sliding-window exact-verify limit (`offset >= limit - 1`),
        // downgrade it to ordinary CB decode so it uses the ring-rotated
        // attention path for the remainder of the request.
        if let exactLimit = backend.nativeMTPExactVerifyPositionLimit {
            for row in rows where row.usesNativeMTP && !row.request.nativeMTPIntegrityProbe {
                let committedKVTokenCount = row.request.promptTokens.count - 1 + row.generatedTokens.count
                if committedKVTokenCount >= exactLimit - 1,
                   var active = activeDecode[row.request.id] {
                    active.decodePath = .ordinary
                    active.nativeMTPAdaptation = nil
                    active.nativeMTPDirective = nil
                    active.nativeMTPFusedOrdinaryDecode = false
                    activeDecode[row.request.id] = active
                }
            }
        }
        let refreshedRows = rows.compactMap { activeDecode[$0.request.id] }
        let allNativeRows = refreshedRows.filter(\.usesNativeMTP)
        updateNativeMTPLoadGate(nativeRows: allNativeRows)
        // At load-gate or confidence depth zero, a native verify of one
        // column is the ordinary decode step with extra transaction
        // cost, so those rows ride the ordinary lockstep forward instead and
        // the backend keeps their drafter columns for when depth returns.
        // Integrity probes are exempt from the gate and keep verifying.
        let fusedIDs = Set(allNativeRows.filter { row in
            guard !row.request.nativeMTPIntegrityProbe else { return false }
            // DeepInfer confidence scheduling: only this row parks drafting;
            // the row retains native identity and its committed drafter columns.
            return nativeMTPLoadGateEngaged
                || (row.nativeMTPAdaptation != nil && nativeMTPMaximumProposalDepth(for: row) == 0)
        }.map(\.request.id))
        for row in rows {
            activeDecode[row.request.id]?.nativeMTPFusedOrdinaryDecode = fusedIDs.contains(row.request.id)
        }
        let nativeRows = allNativeRows.filter { !fusedIDs.contains($0.request.id) }.compactMap { activeDecode[$0.request.id] }
        if !fusedIDs.isEmpty {
            labNativeMTPLoadGateRecorder?.recordHeldRound(requestIDs: fusedIDs)
        }
        guard !nativeRows.isEmpty else {
            await runOrdinaryForwardsPerRoute(rows: refreshedRows.compactMap { activeDecode[$0.request.id] })
            return
        }
        let ordinaryRows = refreshedRows.filter { !$0.usesNativeMTP || fusedIDs.contains($0.request.id) }.compactMap { activeDecode[$0.request.id] }
        if refreshedRows.first.map({ $0.usesNativeMTP && !fusedIDs.contains($0.request.id) }) == true {
            await runNativeMTPRoundsPerRoute(rows: nativeRows)
            guard !cleanupFailedClosed else { return }
            let remainingOrdinary = ordinaryRows.compactMap { activeDecode[$0.request.id] }
            await runOrdinaryForwardsPerRoute(rows: remainingOrdinary)
        } else {
            await runOrdinaryForwardsPerRoute(rows: ordinaryRows)
            guard !cleanupFailedClosed else { return }
            let remainingNative = nativeRows.compactMap { activeDecode[$0.request.id] }
            await runNativeMTPRoundsPerRoute(rows: remainingNative)
        }
    }

    /// SPEC-038 FR-CB9 (v0.3.61): no forward holds rows of two small-row
    /// routes. With both active (a `mixed` process: native rows riding the
    /// ordinary forward, or a native request's ordinary fallback, beside
    /// ordinary requests) each route decodes in its own forwards this step,
    /// and each forward's row count counts only its own route's rows.
    private func runOrdinaryForwardsPerRoute(rows: [Row]) async {
        for group in SmallMRouteScope.groups(rows, route: \.request.smallMRoute) {
            let current = group.compactMap { activeDecode[$0.request.id] }
            guard let route = current.first?.request.smallMRoute else { continue }
            await onRoute(route) { await runOrdinaryDecodeStep(rows: current) }
            guard !cleanupFailedClosed else { return }
        }
    }

    /// SPEC-038 FR-CB9 (v0.3.61): runs a backend call whose forwards hold
    /// rows of `route` only; each graph build reads it (`SmallMRouteScope.build`).
    private func onRoute<R>(_ route: SmallMRoute, _ operation: () async throws -> R) async rethrows -> R {
        try await SmallMRouteScope.run(route, operation)
    }

    private func runOrdinaryDecodeStep(rows: [Row], forcedWindowSteps: Int? = nil) async {
        guard !rows.isEmpty else { return }
        // Each forward stays below the device's quantized-matmul vector limit
        // (`ContinuousBatchDecodeRouteBound`); a backend whose model attended
        // outside its per-row attention path decodes one row per forward.
        let pagedBackend = backend as? PagedKVSharedForwardBackend
        let rowBound = pagedBackend?.serializesPaddedRows == true
            ? 1
            : min(configuration.maxDecodeRowsPerForward, pagedBackend?.maxDecodeRowsPerForward ?? Int.max)
        if rows.count > rowBound {
            for start in stride(from: 0, to: rows.count, by: rowBound) {
                let part = rows[start ..< min(start + rowBound, rows.count)]
                    .compactMap { activeDecode[$0.request.id] }
                await runOrdinaryDecodeStep(rows: part, forcedWindowSteps: forcedWindowSteps)
                guard !cleanupFailedClosed else { return }
            }
            return
        }
        let windowSteps = forcedWindowSteps ?? lockstepDecodeWindowSteps(for: rows)
        var prepared: [(row: Row, input: ContinuousBatchDecodeInput)] = []
        prepared.reserveCapacity(rows.count)
        var sawMultiStepCapacityMiss = false
        for row in rows {
            let committedKVTokenCount = row.request.promptTokens.count - 1 + row.generatedTokens.count
            let (targetKVTokenCount, targetOverflow) = committedKVTokenCount.addingReportingOverflow(windowSteps)
            guard !targetOverflow else {
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_decode_cursor_overflow"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
                continue
            }
            do {
                _ = try await extendWithIdleReclaim(row.handle, by: windowSteps)
            } catch PagedKVAllocatorError.capacityExceeded {
                if windowSteps > 1 {
                    sawMultiStepCapacityMiss = true
                    continue
                }
                if activeDecode.count + activePrompt.count > 1 {
                    capacitySuspendedIDs.insert(row.request.id)
                    record(.extensionSuspended)
                    continue
                }
                record(.localExtensionFailed)
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_block_extension_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
                continue
            } catch {
                record(.localExtensionFailed)
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_block_extension_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
                continue
            }
            var beganDecode = false
            do {
                try await allocator.beginDecodeStep(row.handle)
                beganDecode = true
                let binding = try await allocator.binding(for: row.handle)
                prepared.append((row, ContinuousBatchDecodeInput(
                    requestID: row.request.id,
                    currentToken: row.currentToken,
                    generatedTokens: row.generatedTokens,
                    promptTokens: row.request.promptTokens,
                    samplerSeed: row.request.samplerSeed,
                    temperature: row.request.temperature,
                    topP: row.request.topP,
                    presencePenalty: row.request.presencePenalty,
                    frequencyPenalty: row.request.frequencyPenalty,
                    binding: binding,
                    blockTable: binding.currentTable,
                    committedKVTokenCount: committedKVTokenCount,
                    targetKVTokenCount: targetKVTokenCount,
                    samplerStep: row.generatedTokens.count,
                    grammarConstraint: row.request.grammarConstraint,
                    captureNativeMTPDrafterColumns: row.usesNativeMTP,
                    stopTokenSequences: row.request.stopTokenSequences
                )))
            } catch {
                if beganDecode {
                    let ended = await endDecodeStep(row.handle)
                    if !ended {
                        if let removed = activeDecode.removeValue(forKey: row.request.id) {
                            _ = await release(removed.handle)
                            finish(
                                removed,
                                status: .requestFailed,
                                errorCode: "continuous_batching_decode_cleanup_failed"
                            )
                        }
                        for prior in prepared {
                            _ = await endDecodeStep(prior.row.handle)
                        }
                        return
                    }
                }
                record(.localPreparationFailed)
                ContinuousBatchingPolicy.logForwardFailed(error)
                if let removed = activeDecode.removeValue(forKey: row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: .requestFailed,
                        errorCode: released
                            ? "continuous_batching_decode_prepare_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                    if !released { return }
                }
            }
        }
        if prepared.isEmpty {
            if sawMultiStepCapacityMiss && windowSteps > 1 {
                await runOrdinaryDecodeStep(
                    rows: rows.compactMap { activeDecode[$0.request.id] },
                    forcedWindowSteps: 1
                )
            }
            return
        }

        record(.decodeFirstStep)
        sharedForwardCalls += 1
        maxObservedBatchDepth = max(maxObservedBatchDepth, prepared.count)
        // Multi-step windows stream each step's tokens to buyers as they are
        // sampled; the window still runs inside one backend hop.
        let windowIDs = prepared.map { $0.row.request.id }
        defer {
            streamedWindowRows = [:]
            streamedWindowIDs = []
        }
        var stepObserver: ContinuousBatchDecodeWindowStepObserver?
        var stepContinuation: AsyncStream<ContinuousBatchDecodeWindowStep>.Continuation?
        var stepConsumer: Task<Void, Never>?
        if windowSteps > 1 {
            let control = ContinuousBatchDecodeWindowControl(requestIDs: windowIDs)
            for id in windowIDs where cancelledIDs.contains(id) {
                control.markCancelled(id)
            }
            decodeWindowControl = control
            streamedWindowIDs = windowIDs
            nextStreamedWindowStep = 0
            streamedWindowRows = Dictionary(uniqueKeysWithValues: windowIDs.map { ($0, StreamedWindowRow()) })
            // At most one element per step; anything beyond is a backend
            // shape error and is dropped, which halts streaming for the hop.
            let (stream, continuation) = AsyncStream<ContinuousBatchDecodeWindowStep>.makeStream(
                bufferingPolicy: .bufferingOldest(windowSteps)
            )
            stepContinuation = continuation
            stepConsumer = Task {
                for await step in stream {
                    self.applyStreamedDecodeStep(step)
                }
            }
            stepObserver = { step in
                continuation.yield(step)
                return control.shouldContinue
            }
        }
        let outcomes: [ContinuousBatchDecodeOutcome]
        let windowResult: Result<[ContinuousBatchDecodeOutcome], any Error>
        let windowStartedNs = DispatchTime.now().uptimeNanoseconds
        do {
            windowResult = .success(try await backend.decodeLockstepWindow(
                rows: prepared.map(\.input),
                steps: windowSteps,
                onStep: stepObserver
            ))
        } catch {
            windowResult = .failure(error)
        }
        CBTrace.log(nil, "hop_decode rows=\(prepared.count) steps=\(windowSteps) ms=\((DispatchTime.now().uptimeNanoseconds - windowStartedNs) / 1_000_000) prompts=\(activePrompt.count) waiting=\(waiting.count)")
        stepContinuation?.finish()
        await stepConsumer?.value
        decodeWindowControl = nil
        let streamed = streamedWindowRows
        do {
            outcomes = try windowResult.get()
            try validateDecodeOutputStructure(outcomes, expectedRequestIDs: windowIDs)
        } catch {
            for item in prepared {
                _ = await endDecodeStep(item.row.handle)
            }
            if backendCancellationPending { return }
            record(.batchForwardFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
            for item in prepared {
                if let removed = activeDecode.removeValue(forKey: item.row.request.id) {
                    let released = await release(removed.handle)
                    finish(
                        removed,
                        status: released ? .batchFailed : .requestFailed,
                        errorCode: released
                            ? "continuous_batching_forward_failed"
                            : "continuous_batching_cleanup_failed"
                    )
                }
            }
            return
        }

        var healthyOutputIDs: Set<String> = []
        for item in prepared {
            if await endDecodeStep(item.row.handle) {
                healthyOutputIDs.insert(item.row.request.id)
            } else if let removed = activeDecode.removeValue(forKey: item.row.request.id) {
                _ = await release(removed.handle)
                finish(
                    removed,
                    status: .requestFailed,
                    errorCode: "continuous_batching_decode_cleanup_failed"
                )
            }
        }
        if backendCancellationPending { return }
        // Malformed window results are decided before cancellation so a late
        // cancel cannot mask them. Streamed tokens are already visible to
        // buyers, so the result must extend them exactly or the row's history
        // is unknowable; more tokens than the window extended blocks for would
        // advance the row past its prepared KV capacity.
        var invalidOutputIDs: Set<String> = []
        for outcome in outcomes {
            guard case .output(let output) = outcome else { continue }
            let sampled = output.tokens
            let errorCode: String
            if sampled.isEmpty
                || sampled.count > windowSteps
                || sampled.contains(where: { !(0..<configuration.vocabularySize).contains($0) }) {
                errorCode = "continuous_batching_invalid_decode_token"
            } else if let streamedTokens = streamed[output.requestID]?.tokens,
                      !sampled.starts(with: streamedTokens) {
                errorCode = "continuous_batching_decode_stream_mismatch"
            } else {
                continue
            }
            invalidOutputIDs.insert(output.requestID)
            record(.localPreparationFailed)
            guard let removed = activeDecode.removeValue(forKey: output.requestID) else { continue }
            let released = await release(removed.handle)
            finish(
                removed,
                status: .requestFailed,
                errorCode: released ? errorCode : "continuous_batching_cleanup_failed"
            )
            if !released { return }
        }
        await processCancellations()
        guard !cleanupFailedClosed else { return }
        for outcome in outcomes {
            guard case .rowFailure(let requestID) = outcome,
                  let removed = activeDecode.removeValue(forKey: requestID) else { continue }
            record(.localPreparationFailed)
            let released = await release(removed.handle)
            finish(
                removed,
                status: .requestFailed,
                errorCode: released
                    ? "continuous_batching_row_sampling_failed"
                    : "continuous_batching_cleanup_failed"
            )
        }
        guard !cleanupFailedClosed else { return }
        let outputs = outcomes.compactMap { outcome -> ContinuousBatchDecodeOutput? in
            guard case .output(let output) = outcome else { return nil }
            return output
        }
        let stillActive = Set(activeDecode.keys)
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        do {
            try await backend.recordLabNativeMTPOrdinaryStateDigest(requestIDs: outputs.compactMap { output in
                guard healthyOutputIDs.contains(output.requestID),
                      stillActive.contains(output.requestID),
                      !invalidOutputIDs.contains(output.requestID)
                else { return nil }
                return output.requestID
            })
        } catch {
            record(.batchForwardFailed)
            ContinuousBatchingPolicy.logForwardFailed(error)
            for output in outputs where healthyOutputIDs.contains(output.requestID) {
                guard let removed = activeDecode.removeValue(forKey: output.requestID) else { continue }
                let released = await release(removed.handle)
                finish(
                    removed,
                    status: released ? .batchFailed : .requestFailed,
                    errorCode: released
                        ? "continuous_batching_native_mtp_observer_failed"
                        : "continuous_batching_cleanup_failed"
                )
                if !released { return }
            }
            return
        }
        #endif
        await applyDecodeOutputs(outputs.filter {
            healthyOutputIDs.contains($0.requestID)
                && stillActive.contains($0.requestID)
                && !invalidOutputIDs.contains($0.requestID)
        }, streamed: streamed)
    }

    /// Applies one streamed window step: stop filtering, visibility, and
    /// delivery run now; release and terminal finish wait for the window. A
    /// step out of order or of the wrong shape halts streaming for the whole
    /// hop before any of it is delivered; the window result then decides.
    private func applyStreamedDecodeStep(_ step: ContinuousBatchDecodeWindowStep) {
        guard decodeWindowControl != nil, !cleanupFailedClosed, !streamedWindowIDs.isEmpty else { return }
        guard step.stepIndex == nextStreamedWindowStep,
              step.tokens.count == streamedWindowIDs.count else {
            streamedWindowIDs = []
            return
        }
        nextStreamedWindowStep += 1
        for (id, token) in zip(streamedWindowIDs, step.tokens) {
            guard var streamed = streamedWindowRows[id],
                  !streamed.halted,
                  streamed.completion == nil else { continue }
            guard streamed.tokens.count == step.stepIndex,
                  activeDecode[id] != nil,
                  !cancelledIDs.contains(id),
                  (0..<configuration.vocabularySize).contains(token) else {
                // The window result decides this row once the hop returns.
                streamed.halted = true
                streamedWindowRows[id] = streamed
                continue
            }
            streamed.tokens.append(token)
            // A streamed token is row progress: windows past the guard's
            // pass limit deliver every token here, never via applyToken.
            rowProgressEvents &+= 1
            streamed.completion = advanceDecodeRow(token, requestID: id)
            streamedWindowRows[id] = streamed
        }
    }

    private func applyDecodeOutputs(
        _ outputs: [ContinuousBatchDecodeOutput],
        streamed: [String: StreamedWindowRow] = [:]
    ) async {
        var byID: [String: ContinuousBatchDecodeOutput] = [:]
        for output in outputs {
            byID[output.requestID] = output
        }
        for id in activeDecode.keys.sorted(by: admissionPrecedes) {
            guard byID[id] != nil, let completion = streamed[id]?.completion else { continue }
            byID.removeValue(forKey: id)
            await completeDecodeRow(id, completion)
            if cleanupFailedClosed { return }
        }
        var maxSteps = 1
        for output in byID.values {
            let count = output.tokens.isEmpty ? 1 : output.tokens.count
            maxSteps = max(maxSteps, count)
        }
        for step in 0..<maxSteps {
            for id in activeDecode.keys.sorted(by: admissionPrecedes) {
                guard let row = activeDecode[id], let output = byID[id] else { continue }
                let index = (streamed[id]?.tokens.count ?? 0) + step
                guard index < output.tokens.count else { continue }
                await applyToken(output.tokens[index], to: row)
                if cleanupFailedClosed { return }
            }
        }
    }

    private func applyToken(_ token: Int, to initialRow: Row) async {
        rowProgressEvents &+= 1
        guard let completion = advanceDecodeRow(token, requestID: initialRow.request.id) else { return }
        await completeDecodeRow(initialRow.request.id, completion)
    }

    private func completeDecodeRow(_ requestID: String, _ completion: DecodeRowCompletion) async {
        guard let row = activeDecode.removeValue(forKey: requestID) else { return }
        switch completion {
        case .terminal(let status):
            await finishTerminal(row, status: status)
        case .failed(let errorCode):
            let released = await release(row.handle)
            finish(
                row,
                status: .requestFailed,
                errorCode: released ? errorCode : "continuous_batching_cleanup_failed"
            )
        }
    }

    /// Ordinary rows already decoding, in admission order, capped at the V4
    /// decode width. Native MTP, grammar, and penalty rows stay on the
    /// official decode step: a pause samples one ordinary forward only.
    /// SPEC-038 FR-CB9 (v0.3.62): the pause forward runs inside the prefill's
    /// route scope, so only rows on the prefill's small-M route take it; a
    /// row on the other route waits for its own decode step after the
    /// prefill, as a native row does.
    private func prefillPauseDecodeInputs(route: SmallMRoute) async -> [ContinuousBatchPrefillPauseRow] {
        guard configuration.referencePrefillStepSize != nil else { return [] }
        let rows = activeDecode.values.filter { row in
            !row.usesNativeMTP
                && !capacitySuspendedIDs.contains(row.request.id)
                && row.request.smallMRoute == route
                && row.request.grammarConstraint == nil
                && row.request.presencePenalty == 0
                && row.request.frequencyPenalty == 0
                && remainingDecodeOutputTokens(for: row) > 0
        }.sorted { admissionPrecedes($0.request.id, $1.request.id) }
        var armed: [ContinuousBatchPrefillPauseRow] = []
        for row in rows.prefix(DeepseekV4ContinuousBatchBackend.maxDecodeRows) {
            let committed = row.request.promptTokens.count - 1 + row.generatedTokens.count
            let (target, overflow) = committed.addingReportingOverflow(1)
            guard !overflow else { continue }
            do {
                let binding = try await allocator.binding(for: row.handle)
                // Only pause-decode into blocks already reserved for this row:
                // pause-time `extend` runs after the GPU step, so it must never
                // need a fresh block from a full pool.
                let reservedTokens = binding.currentTable.physicalBlocks.count * binding.currentTable.blockSizeTokens
                // The backend feeds each pause token to the next pause itself, so
                // a forced `</think>` may only fall on the last (SPEC-018 §3.12).
                let pauseSteps = min(
                    remainingDecodeOutputTokens(for: row),
                    max(0, reservedTokens - committed),
                    row.reasoningLoopGuard?.maximumSampledRun ?? Int.max
                )
                guard pauseSteps > 0 else { continue }
                armed.append(ContinuousBatchPrefillPauseRow(
                    input: ContinuousBatchDecodeInput(
                        requestID: row.request.id,
                        currentToken: row.currentToken,
                        generatedTokens: row.generatedTokens,
                        promptTokens: row.request.promptTokens,
                        samplerSeed: row.request.samplerSeed,
                        temperature: row.request.temperature,
                        topP: row.request.topP,
                        presencePenalty: row.request.presencePenalty,
                        frequencyPenalty: row.request.frequencyPenalty,
                        binding: binding,
                        blockTable: binding.currentTable,
                        committedKVTokenCount: committed,
                        targetKVTokenCount: target,
                        samplerStep: row.generatedTokens.count,
                        grammarConstraint: nil,
                        captureNativeMTPDrafterColumns: false,
                        stopTokenSequences: row.request.stopTokenSequences
                    ),
                    stepsLeft: pauseSteps
                ))
            } catch {
                continue
            }
        }
        return armed
    }

    private func endPrefillDecodePause(
        _ continuation: AsyncStream<[ContinuousBatchPrefillPauseStep]>.Continuation,
        consumer: Task<Void, Never>,
        armed: Bool
    ) async {
        continuation.finish()
        await consumer.value
        await finishPrefillPauseCompletions()
        if armed {
            await backend.armPrefillDecodePause([]) { _ in }
        }
    }

    /// Applies tokens the backend sampled between prefill tiles. The block
    /// extension happens here, after the GPU step, because the pause runs
    /// inside the model container. A failed extension drops the row: the
    /// backend cache is already one token ahead and must not be decoded again.
    /// `extend` and `beginDecodeStep` suspend this actor, so a cancel that
    /// lands there is read again before the token is delivered. A begun step
    /// is ended before the row is released.
    private func applyPrefillPauseSteps(_ steps: [ContinuousBatchPrefillPauseStep]) async {
        if cleanupFailedClosed || backendCancellationPending { return }
        var occurrences: [String: Int] = [:]
        for step in steps {
            occurrences[step.requestID, default: 0] += 1
        }
        let duplicated = Set(occurrences.filter { $0.value > 1 }.map(\.key))
        for requestID in duplicated.sorted() {
            await failPrefillPauseRow(requestID, code: "continuous_batching_invalid_decode_token")
            if cleanupFailedClosed { return }
        }
        // One pause yield is one decode hop. Count it the way runDecodeStep
        // does, and close an open full-width cohort run when this hop is not
        // the whole cohort, before the new tokens land.
        let participants = steps.compactMap { step -> Row? in
            if duplicated.contains(step.requestID) || step.failureCode != nil { return nil }
            if prefillPauseCompletions.contains(where: { $0.requestID == step.requestID }) { return nil }
            if cancelledIDs.contains(step.requestID) { return nil }
            return activeDecode[step.requestID]
        }
        if !participants.isEmpty {
            noteSelfCheckCohortDecodeStep(rows: participants)
            servedPathDecodeSteps &+= 1
            servedPathActiveRowSum &+= UInt64(activeDecode.count + activePrompt.count)
        }
        for step in steps {
            if duplicated.contains(step.requestID) { continue }
            if prefillPauseCompletions.contains(where: { $0.requestID == step.requestID }) { continue }
            if let code = step.failureCode {
                await failPrefillPauseRow(step.requestID, code: code)
                if cleanupFailedClosed { return }
                continue
            }
            switch await prefillPauseInterrupt(step.requestID, stepBegun: false) {
            case .stop: return
            case .row: continue
            case .none: break
            }
            guard let row = activeDecode[step.requestID] else { continue }
            guard (0..<configuration.vocabularySize).contains(step.token) else {
                await failPrefillPauseRow(step.requestID, code: "continuous_batching_invalid_decode_token")
                if cleanupFailedClosed { return }
                continue
            }
            do {
                _ = try await allocator.extend(row.handle, by: 1)
            } catch {
                record(.localExtensionFailed)
                await failPrefillPauseRow(step.requestID, code: "continuous_batching_block_extension_failed")
                if cleanupFailedClosed { return }
                continue
            }
            switch await prefillPauseInterrupt(step.requestID, stepBegun: false) {
            case .stop: return
            case .row: continue
            case .none: break
            }
            guard let begun = activeDecode[step.requestID] else { continue }
            do {
                try await allocator.beginDecodeStep(begun.handle)
            } catch {
                record(.localPreparationFailed)
                await failPrefillPauseRow(step.requestID, code: "continuous_batching_decode_prepare_failed")
                if cleanupFailedClosed { return }
                continue
            }
            #if DEBUG
            if testCancelDuringPauseExtendRequestID == step.requestID {
                testCancelDuringPauseExtendRequestID = nil
                cancel(requestID: step.requestID)
            }
            #endif
            switch await prefillPauseInterrupt(step.requestID, stepBegun: true) {
            case .stop: return
            case .row: continue
            case .none: break
            }
            guard let live = activeDecode[step.requestID] else { continue }
            rowProgressEvents &+= 1
            let completion = advanceDecodeRow(step.token, requestID: step.requestID)
            if let completion {
                prefillPauseCompletions.append((requestID: step.requestID, completion: completion))
            }
            guard await endDecodeStep(live.handle) else {
                prefillPauseCompletions.removeAll { $0.requestID == step.requestID }
                return
            }
            if completion == nil {
                switch await prefillPauseInterrupt(step.requestID, stepBegun: false) {
                case .stop: return
                case .row, .none: break
                }
            }
        }
    }

    /// A cancel or fail-closed that landed during an allocator await. The
    /// token is not delivered. `stepBegun` means `beginDecodeStep` succeeded,
    /// so the in-flight count has to drop before `release`.
    private func prefillPauseInterrupt(_ requestID: String, stepBegun: Bool) async -> PrefillPauseInterrupt {
        let closed = cleanupFailedClosed || backendCancellationPending
        let cancelled = cancelledIDs.contains(requestID)
        guard let row = activeDecode[requestID] else {
            if stepBegun {
                cleanupFailedClosed = true
                record(.cleanupFailed)
                return .stop
            }
            return closed ? .stop : .row
        }
        if !closed && !cancelled { return .none }
        if stepBegun {
            guard await endDecodeStep(row.handle) else { return .stop }
        }
        if closed { return .stop }
        await failPrefillPauseRow(requestID, code: "request_cancelled", status: .cancelled)
        return cleanupFailedClosed ? .stop : .row
    }

    private enum PrefillPauseInterrupt {
        case none
        case row
        case stop
    }

    private func finishPrefillPauseCompletions() async {
        // The id stays in this list until `completeDecodeRow` returns.
        // `finishTerminal` awaits release; `cancel()` must still see the
        // fence during that hop, or it rewrites a decided length or stop.
        while let item = prefillPauseCompletions.first {
            await completeDecodeRow(item.requestID, item.completion)
            prefillPauseCompletions.removeAll { $0.requestID == item.requestID }
            if cleanupFailedClosed { return }
        }
    }

    private func failPrefillPauseRow(
        _ requestID: String,
        code: String,
        status: ContinuousBatchSchedulerTerminalStatus = .requestFailed
    ) async {
        guard let removed = activeDecode.removeValue(forKey: requestID) else { return }
        // Drop the backend row before token delivery drains. Otherwise later
        // prefill tiles keep decoding it. `finish` is lock-only and idempotent
        // with the terminal delivery's later call.
        backend.finish(requestID: requestID)
        let released = await release(removed.handle)
        if released && status == .cancelled {
            cancelledIDs.remove(requestID)
        }
        finish(
            removed,
            status: released ? status : .requestFailed,
            errorCode: released ? code : "continuous_batching_cleanup_failed"
        )
    }

    /// Appends one sampled token, applies stop filtering, and delivers the
    /// tokens that became visible. Returns how the row must leave decode, if
    /// it must; the caller performs that release/finish.
    private func advanceDecodeRow(_ token: Int, requestID: String) -> DecodeRowCompletion? {
        guard var row = activeDecode[requestID] else { return nil }
        if let binding = labNativeMTPNumericalOracle,
           row.request.serialToolStopObserver?.stopTokenCount == nil {
            guard binding.oracle.select(
                role: binding.role, requestID: row.request.id,
                position: row.generatedTokens.count, tokenID: token)
            else { return .failed(errorCode: "native_mtp_lab_numerical_oracle_failed") }
        }
        if row.nativeMTPFusedOrdinaryDecode, row.nativeMTPAdaptation != nil {
            row.nativeMTPAdaptation?.recordRound(NativeMTPRoundWork(
                acceptedProposalPrefixCount: 0, proposalCount: 0, committedTokenCount: 1))
            row.nativeMTPVerificationPositions = NativeMTPDepthAdaptationState.saturatingAdd(
                row.nativeMTPVerificationPositions, 1)
            row.nativeMTPCounters = Self.addNativeMTPCounters(row.nativeMTPCounters,
                NativeMTPSelfTestCounters(acceptedTokens: 0, rejectedTokens: 0, bonusTokens: 1, committedTokens: 1))
        }
        // SPEC-018 §3.12 (v0.3.30): at its forced position the loop guard
        // replaces the sampled token with `</think>`. Windows and pauses stop
        // at `maximumSampledRun`, so no later step has read the sampled one.
        var committed = token
        if var loopGuard = row.reasoningLoopGuard {
            committed = loopGuard.commit(token)
            row.reasoningLoopGuardState = loopGuard
            if committed != token {
                // The backend advanced the row's grammar on the sampled token,
                // which inside reasoning only waits for `</think>`; the forced
                // close ends its reasoning as the serial processor chain does.
                row.request.grammarConstraint?.didSample(token: committed)
                row.reasoningLoopCut = row.generatedTokens.count
                // A native row on an ordinary step buffered a drafter column
                // with the sampled token; the drafter must see `</think>`.
                if row.usesNativeMTP {
                    backend.replaceNativeMTPDrafterColumnToken(
                        requestID: row.request.id,
                        position: row.generatedTokens.count,
                        token: committed
                    )
                }
            }
        }
        row.generatedTokens.append(committed)
        row.currentToken = committed
        row.pendingOutputTokens.append(committed)

        let terminalStatus: ContinuousBatchSchedulerTerminalStatus?
        if let stopLength = matchingStopLength(
            row.generatedTokens,
            stopSequences: row.request.stopTokenSequences
        ) {
            guard stopLength <= row.pendingOutputTokens.count else {
                activeDecode[row.request.id] = row
                return .failed(errorCode: "continuous_batching_stop_filter_state_invalid")
            }
            row.pendingOutputTokens.removeLast(stopLength)
            row.stopCause = stopLength == 1 && row.request.modelStopTokenIDs.contains(committed)
                ? .modelStop
                : .requestStop
            terminalStatus = .stop
        } else if earlyStopIDs.contains(row.request.id) {
            terminalStatus = .stop
        } else if remainingDecodeOutputTokens(for: row) == 0 {
            terminalStatus = .length
        } else {
            terminalStatus = nil
        }

        let visibleTokens: [Int]
        if terminalStatus != nil {
            visibleTokens = row.pendingOutputTokens
            row.pendingOutputTokens.removeAll(keepingCapacity: true)
        } else {
            var ready: [Int] = []
            while let first = row.pendingOutputTokens.first,
                  !isPotentialStopPrefix(
                      row.pendingOutputTokens,
                      stopSequences: row.request.stopTokenSequences
                  ) {
                ready.append(first)
                row.pendingOutputTokens.removeFirst()
            }
            visibleTokens = ready
        }

        let firstVisibleIndex = row.outputTokens.count
        row.outputTokens.append(contentsOf: visibleTokens)
        if !visibleTokens.isEmpty {
            for offset in visibleTokens.indices {
                labNativeMTPCommitTimingObserver?.record(
                    requestID: row.request.id,
                    ordinal: firstVisibleIndex + offset,
                    outputCount: firstVisibleIndex + offset + 1,
                    tokenID: visibleTokens[offset]
                )
            }
        }
        if row.request.serialToolStopObserver?.observe(visibleTokens) == true {
            // Match the existing asynchronous stopEarly boundary: the token
            // that completed the call is visible, and the next applied token
            // closes the row. Finalization truncates to the recorded boundary.
            earlyStopIDs.insert(row.request.id)
        }
        if let binding = labNativeMTPNumericalOracle {
            for (offset, token) in visibleTokens.enumerated() {
                if let stop = row.request.serialToolStopObserver?.stopTokenCount,
                   firstVisibleIndex + offset >= stop { break }
                guard binding.oracle.emit(
                    role: binding.role, requestID: row.request.id,
                    ordinal: firstVisibleIndex + offset, tokenID: token)
                else { return .failed(errorCode: "native_mtp_lab_numerical_oracle_failed") }
            }
        }
        activeDecode[row.request.id] = row
        CBTrace.log(row.request.id, "sch_active")
        if !deliverVisibleTokens(
            visibleTokens,
            firstIndex: firstVisibleIndex,
            row: row
        ) {
            // Post-token, like the `.deliveryBackpressure` thrown at the
            // waiter above: this row was decoding when its last consumer
            // refused an event. The terminal result is replayable to a later
            // duplicate of the same request id, so it must not carry the
            // pre-admission code — that one is retryable and this is not.
            return .failed(errorCode: ContinuousBatchSchedulerError.deliveryBackpressureCode)
        }

        return terminalStatus.map { .terminal($0) }
    }

    /// Normal terminal for a row already removed from active tracking. The
    /// retain / materialize awaits can interleave with `cancel(requestID:)`,
    /// which only records the ID and no longer finds the row; a cancel recorded
    /// meanwhile wins, and no conversation cache is published for it.
    private func finishTerminal(_ row: Row, status: ContinuousBatchSchedulerTerminalStatus) async {
        if row.request.promptSnapshotTokenCount != nil || row.request.publishesPromptSnapshotOnly {
            // SPEC-024 FR-CI2a: a keyed snapshot-family row publishes only its
            // prompt snapshot, never a retained or decoded cache (its window and
            // pool layers cannot be rewound). No snapshot captured: publish none.
            let released = await release(row.handle)
            if cancelledIDs.remove(row.request.id) != nil {
                finish(row, status: released ? .cancelled : .requestFailed, errorCode: released
                    ? "request_cancelled"
                    : "continuous_batching_cleanup_failed")
                return
            }
            finish(row, status: released ? status : .requestFailed, errorCode: released
                ? nil
                : "continuous_batching_cleanup_failed", serialConversationCache: row.promptSnapshot)
            return
        }
        let windowEndedEarly = localWindowEndedEarly && row.request.localLease != nil
        if !windowEndedEarly, let retainedCache = await retainTerminalCache(
            for: row,
            targetLogicalTokens: row.canonicalRetainedLogicalTokenCount
        ) {
            if cancelledIDs.remove(row.request.id) != nil {
                await discardRetainedCache(
                    retainedCache.retainedSequence,
                    conversationKey: schedulerConversationKey(for: row.request)
                )
                finish(row, status: .cancelled, errorCode: "request_cancelled")
                return
            }
            finish(row, status: status, errorCode: nil, retainedCache: retainedCache)
            return
        }
        if windowEndedEarly || (contiguousCacheBridge != nil && row.request.modelHasRecurrentLayers) {
            let released = await release(row.handle)
            if cancelledIDs.remove(row.request.id) != nil {
                finish(row, status: released ? .cancelled : .requestFailed, errorCode: released
                    ? "request_cancelled"
                    : "continuous_batching_cleanup_failed")
                return
            }
            finish(row, status: released ? status : .requestFailed, errorCode: released
                ? nil
                : "continuous_batching_cleanup_failed")
            return
        }
        let serialCache = await materializeSerialConversationCache(for: row)
        #if DEBUG
        if testCancelAtTerminalReleaseRequestID == row.request.id {
            testCancelAtTerminalReleaseRequestID = nil
            cancel(requestID: row.request.id)
        }
        #endif
        let released = await release(row.handle)
        if cancelledIDs.remove(row.request.id) != nil {
            finish(row, status: released ? .cancelled : .requestFailed, errorCode: released
                ? "request_cancelled"
                : "continuous_batching_cleanup_failed")
            return
        }
        finish(row, status: released ? status : .requestFailed, errorCode: released
            ? nil
            : "continuous_batching_cleanup_failed", serialConversationCache: serialCache)
    }

    private func deliverVisibleTokens(_ tokens: [Int], firstIndex: Int, row: Row) -> Bool {
        guard !tokens.isEmpty else { return !(requestWaiters[row.request.id]?.isEmpty ?? true) }
        for (offset, token) in tokens.enumerated() {
            let event = ContinuousBatchSchedulerTokenEvent(
                requestID: row.request.id,
                tokenIndex: firstIndex + offset,
                token: token,
                replayTokens: nil,
                snapshot: row.snapshot
            )
            var retained: [Waiter] = []
            for waiter in requestWaiters[row.request.id] ?? [] {
                if waiter.delivery.offer(event) {
                    retained.append(waiter)
                } else {
                    beginStoppingActiveWaiter(
                        requestID: row.request.id,
                        waiter: waiter,
                        error: ContinuousBatchSchedulerError.deliveryBackpressure
                    )
                }
            }
            if retained.isEmpty {
                requestWaiters.removeValue(forKey: row.request.id)
                return false
            }
            requestWaiters[row.request.id] = retained
        }
        return true
    }

    private func beginStoppingActiveWaiter(
        requestID: String,
        waiter: Waiter,
        error: any Error
    ) {
        guard stoppingWaiterIDs.insert(waiter.id).inserted else { return }
        stoppingActiveWaiters[waiter.id] = StoppingActiveWaiter(
            requestID: requestID,
            waiter: waiter,
            error: error
        )
        waiter.delivery.stop(afterStopping: {
            Task { await self.finishStoppedWaiter(requestID: requestID, waiterID: waiter.id) }
        })
    }

    /// Resumes preempted rows (oldest admitted first) once blocks are free,
    /// Evicts one idle retained paged-KV cache entry via `ConversationCache`
    /// under pool pressure, excluding any conversation key currently queued,
    /// admitting, active, or parked so no in-flight reattach is disturbed.
    private func reclaimIdleRetainedPagedKVForPressure() async -> Bool {
        if await releaseWaitingLocalPagedKV() { return true }
        guard let reclaimer = reclaimIdleRetainedPagedKV else { return false }
        var protectedKeys: Set<String> = []
        for req in waiting where !req.conversationKey.isEmpty { protectedKeys.insert(req.conversationKey) }
        for req in admittingRequests.values where !req.conversationKey.isEmpty { protectedKeys.insert(req.conversationKey) }
        for row in activePrompt.values where !row.request.conversationKey.isEmpty { protectedKeys.insert(row.request.conversationKey) }
        for row in activeDecode.values where !row.request.conversationKey.isEmpty { protectedKeys.insert(row.request.conversationKey) }
        for row in preemptedRows where !row.request.conversationKey.isEmpty { protectedKeys.insert(row.request.conversationKey) }
        let reclaimed = await reclaimer(protectedKeys)
        if reclaimed {
            capacitySuspendedIDs.removeAll()
            rowProgressEvents &+= 1
        }
        return reclaimed
    }

    private func extendWithIdleReclaim(
        _ handle: PagedKVBlockTableHandle,
        by tokens: Int
    ) async throws -> PagedKVBlockTable {
        while true {
            do {
                return try await allocator.extend(handle, by: tokens)
            } catch let error as PagedKVAllocatorError {
                guard case .capacityExceeded = error else { throw error }
                guard await reclaimIdleRetainedPagedKVForPressure(), !cleanupFailedClosed else {
                    throw error
                }
            }
        }
    }

    private func allocateWithIdleReclaim(
        conversationKey: String,
        initialCapacityTokens: Int,
        maxLogicalTokens: Int,
        initialTokens: Int
    ) async throws -> PagedKVBlockTableHandle {
        while true {
            do {
                return try await allocator.allocate(
                    conversationKey: conversationKey,
                    initialCapacityTokens: initialCapacityTokens,
                    maxLogicalTokens: maxLogicalTokens,
                    initialTokens: initialTokens
                )
            } catch let error as PagedKVAllocatorError {
                guard case .capacityExceeded = error else { throw error }
                guard await reclaimIdleRetainedPagedKVForPressure(), !cleanupFailedClosed else {
                    throw error
                }
            }
        }
    }

    /// Resumes parked no-output preempted rows in admission order whenever
    /// blocks fit (trying `desiredCapacity`, then `minCapacity` immediately
    /// without waiting for scheduler idle). A parked row that cannot fit yet
    /// is skipped rather than blocking smaller parked or waiting requests.
    private func admitPreemptedRows() async -> Bool {
        guard !preemptedRows.isEmpty, capacitySuspendedIDs.isEmpty else { return false }
        var madeProgress = false
        var index = 0
        while index < preemptedRows.count, capacitySuspendedIDs.isEmpty {
            let candidate = preemptedRows[index]
            let candidateID = candidate.request.id
            if cancelledIDs.remove(candidateID) != nil {
                preemptedRows.remove(at: index)
                finish(candidate, status: .cancelled, errorCode: "request_cancelled")
                madeProgress = true
                continue
            }
            if candidate.request.localLease != nil {
                guard localRowMayResume(candidate) else {
                    index += 1
                    continue
                }
                // A drain waits for this row, so it resumes as queued rows do then.
                if !draining, let refusal = mlxMemoryAdmissionRefusal(
                    for: candidate.request, recomputeTokens: candidate.prefillTokens.count
                ) {
                    if refusal.shared?.neverFits == true {
                        preemptedRows.remove(at: index)
                        finish(
                            candidate,
                            status: .requestFailed,
                            errorCode: "continuous_batching_pool_capacity_preempted"
                        )
                        madeProgress = true
                        continue
                    }
                    // As for a queued row: an idle scheduler still runs it,
                    // unless a sibling runtime's rows hold the memory.
                    guard activeDecode.isEmpty, activePrompt.isEmpty, refusal.shared?.holdWhenIdle != true else {
                        index += 1
                        continue
                    }
                }
            }
            let recomputeTokens = candidate.prefillTokens
            let maxLogical = candidate.request.promptTokens.count + candidate.request.maxOutputTokens
            let desiredCapacity = min(
                recomputeTokens.count + max(1, configuration.decodeHeadroomTokens),
                maxLogical
            )
            let minCapacity = min(recomputeTokens.count + 1, maxLogical)
            let handle: PagedKVBlockTableHandle
            do {
                handle = try await allocateWithIdleReclaim(
                    conversationKey: schedulerConversationKey(for: candidate.request),
                    initialCapacityTokens: desiredCapacity,
                    maxLogicalTokens: maxLogical,
                    initialTokens: 0
                )
            } catch PagedKVAllocatorError.capacityExceeded {
                if minCapacity < desiredCapacity {
                    do {
                        handle = try await allocateWithIdleReclaim(
                            conversationKey: schedulerConversationKey(for: candidate.request),
                            initialCapacityTokens: minCapacity,
                            maxLogicalTokens: maxLogical,
                            initialTokens: 0
                        )
                    } catch PagedKVAllocatorError.capacityExceeded {
                        let schedulerIdle = activeDecode.isEmpty && activePrompt.isEmpty && admittingRequests.isEmpty
                        if schedulerIdle,
                           let currentIndex = preemptedRows.firstIndex(where: { $0.request.id == candidateID }) {
                            let failed = preemptedRows.remove(at: currentIndex)
                            record(.localExtensionFailed)
                            finish(
                                failed,
                                status: .requestFailed,
                                errorCode: "continuous_batching_block_extension_failed"
                            )
                            madeProgress = true
                            index = min(index, preemptedRows.count)
                        } else {
                            index += 1
                        }
                        continue
                    } catch {
                        if let currentIndex = preemptedRows.firstIndex(where: { $0.request.id == candidateID }) {
                            let failed = preemptedRows.remove(at: currentIndex)
                            record(.localExtensionFailed)
                            finish(
                                failed,
                                status: .requestFailed,
                                errorCode: "continuous_batching_block_extension_failed"
                            )
                            madeProgress = true
                            index = min(index, preemptedRows.count)
                        }
                        continue
                    }
                } else {
                    let schedulerIdle = activeDecode.isEmpty && activePrompt.isEmpty && admittingRequests.isEmpty
                    if schedulerIdle,
                       let currentIndex = preemptedRows.firstIndex(where: { $0.request.id == candidateID }) {
                        let failed = preemptedRows.remove(at: currentIndex)
                        record(.localExtensionFailed)
                        finish(
                            failed,
                            status: .requestFailed,
                            errorCode: "continuous_batching_block_extension_failed"
                        )
                        madeProgress = true
                        index = min(index, preemptedRows.count)
                    } else {
                        index += 1
                    }
                    continue
                }
            } catch {
                if let currentIndex = preemptedRows.firstIndex(where: { $0.request.id == candidateID }) {
                    let failed = preemptedRows.remove(at: currentIndex)
                    record(.localExtensionFailed)
                    finish(
                        failed,
                        status: .requestFailed,
                        errorCode: "continuous_batching_block_extension_failed"
                    )
                    madeProgress = true
                    index = min(index, preemptedRows.count)
                }
                continue
            }
            guard let currentIndex = preemptedRows.firstIndex(where: { $0.request.id == candidateID }) else {
                _ = await release(handle)
                continue
            }
            if cancelledIDs.remove(candidateID) != nil {
                let cancelled = preemptedRows.remove(at: currentIndex)
                let released = await release(handle)
                finish(
                    cancelled,
                    status: released ? .cancelled : .requestFailed,
                    errorCode: released ? "request_cancelled" : "continuous_batching_cleanup_failed"
                )
                if !released { return true }
                madeProgress = true
                index = min(index, preemptedRows.count)
                continue
            }
            var resumed = preemptedRows.remove(at: currentIndex)
            resumed.handle = handle
            resumed.prefillCursor = 0
            resumed.lastPrefillChunkNanoseconds = nil
            activePrompt[resumed.request.id] = resumed
            promptOrder.append(resumed.request.id)
            madeProgress = true
            index = min(index, preemptedRows.count)
        }
        return madeProgress
    }

    /// Resolves a paged-pool deadlock when every active row is suspended on
    /// `capacityExceeded`:
    /// 1. Reclaim any idle retained paged-KV entries first.
    /// 2. Pick a victim with no buyer-visible output (`outputTokens.isEmpty`,
    ///    preferring prefill rows newest-first, below `maxPreemptionsPerRow`)
    ///    and park it in `preemptedRows`.
    /// 3. If every active row already has buyer-visible output (or every
    ///    no-output candidate exhausted `maxPreemptionsPerRow`), fail the newest
    ///    row at once with `continuous_batching_pool_capacity_preempted` rather
    ///    than parking it past the gateway's content-idle timeout.
    private func resolveCapacityDeadlockIfNeeded() async -> Bool {
        let totalActive = activeDecode.count + activePrompt.count
        guard totalActive > 0, !capacitySuspendedIDs.isEmpty else { return false }
        let allDecodeSuspended = activeDecode.keys.allSatisfy { capacitySuspendedIDs.contains($0) }
        let allPromptSuspended = activePrompt.keys.allSatisfy { capacitySuspendedIDs.contains($0) }
        guard allDecodeSuspended && allPromptSuspended else { return false }

        if await reclaimIdleRetainedPagedKVForPressure() {
            return true
        }

        if totalActive == 1 {
            if let id = activeDecode.keys.first, let removed = activeDecode.removeValue(forKey: id) {
                capacitySuspendedIDs.remove(id)
                record(.localExtensionFailed)
                let released = await release(removed.handle)
                finish(
                    removed,
                    status: .requestFailed,
                    errorCode: released
                        ? "continuous_batching_block_extension_failed"
                        : "continuous_batching_cleanup_failed"
                )
                return true
            }
            if let id = activePrompt.keys.first, let removed = removePromptRow(id) {
                capacitySuspendedIDs.remove(id)
                record(.localExtensionFailed)
                let released = await release(removed.handle)
                finish(
                    removed,
                    status: .requestFailed,
                    errorCode: released
                        ? "continuous_batching_prefill_extend_failed"
                        : "continuous_batching_cleanup_failed"
                )
                return true
            }
            capacitySuspendedIDs.removeAll()
            return false
        }

        let promptVictims = activePrompt.keys.sorted { !admissionPrecedes($0, $1) }
        let decodeVictims = activeDecode.keys.sorted { !admissionPrecedes($0, $1) }
        let orderedVictims: [(id: String, isPrompt: Bool)] = promptVictims.map { ($0, true) }
            + decodeVictims.map { ($0, false) }

        if let chosen = orderedVictims.first(where: { item in
            guard let row = item.isPrompt ? activePrompt[item.id] : activeDecode[item.id] else { return false }
            return row.outputTokens.isEmpty && row.preemptionCount < configuration.maxPreemptionsPerRow
        }) {
            var victim: Row
            if chosen.isPrompt {
                guard let removed = removePromptRow(chosen.id) else { return false }
                victim = removed
            } else {
                guard let removed = activeDecode.removeValue(forKey: chosen.id) else { return false }
                victim = removed
            }
            victim.preemptionCount += 1
            await park(victim)
            return true
        }

        // Every active row already streamed buyer-visible output, or every
        // no-output candidate hit `maxPreemptionsPerRow`: fail the newest row
        // at once with an explicit code so the remaining rows progress.
        guard let fallback = orderedVictims.first else { return false }
        capacitySuspendedIDs.remove(fallback.id)
        record(.localExtensionFailed)
        if fallback.isPrompt, let removed = removePromptRow(fallback.id) {
            let released = await release(removed.handle)
            finish(
                removed,
                status: .requestFailed,
                errorCode: released
                    ? "continuous_batching_pool_capacity_preempted"
                    : "continuous_batching_cleanup_failed"
            )
        } else if let removed = activeDecode.removeValue(forKey: fallback.id) {
            let released = await release(removed.handle)
            finish(
                removed,
                status: .requestFailed,
                errorCode: released
                    ? "continuous_batching_pool_capacity_preempted"
                    : "continuous_batching_cleanup_failed"
            )
        }
        return true
    }

    /// Parks a row just removed from prefill or decode: frees its KV and
    /// queues it in `preemptedRows` to recompute its prefix and continue.
    private func park(_ row: Row) async {
        var parked = row
        capacitySuspendedIDs.remove(parked.request.id)
        guard await release(parked.handle) else {
            finish(parked, status: .requestFailed, errorCode: "continuous_batching_cleanup_failed")
            return
        }
        backend.finish(requestID: parked.request.id)
        parked.prefillCursor = 0
        parked.lastPrefillChunkNanoseconds = nil
        parked.recurrentCheckpoints = []
        if parked.generatedTokens.isEmpty {
            parked.promptSnapshot = nil
            parked.recomputePrefixTokens = nil
        } else {
            parked.recomputePrefixTokens = parked.request.promptTokens + parked.generatedTokens.dropLast()
            parked.decodePath = .ordinary
            parked.nativeMTPAdaptation = nil
            parked.nativeMTPFusedOrdinaryDecode = false
        }
        preemptedRows.append(parked)
        preemptedRows.sort { admissionPrecedes($0.request.id, $1.request.id) }
        record(.rowPreempted)
        rowProgressEvents &+= 1
    }

    /// SPEC-001-R011: local rows wait while a buyer runs or is queued for
    /// native MTP, or while a buyer row is short of memory or KV blocks.
    private var buyerNeedsLocalRowsToWait: Bool {
        func native(_ row: Row) -> Bool { row.request.localLease == nil && row.usesNativeMTP }
        func queuedNative(_ request: ContinuousBatchSchedulerRequest) -> Bool {
            request.localLease == nil && request.decodePath == .nativeMTP
        }
        return activePrompt.values.contains(where: native)
            || activeDecode.values.contains(where: native)
            || waiting.contains(where: queuedNative)
            || admittingRequests.values.contains(where: queuedNative)
            || buyerIsShortOfMemory
    }

    private var buyerIsShortOfMemory: Bool {
        waiting.contains { $0.localLease == nil && resourceDeferredRequests.contains($0.id) }
            || !preemptedBuyerRows.isEmpty
            || (!capacitySuspendedIDs.isEmpty && hasActiveBuyerRow)
    }

    private var hasActiveBuyerRow: Bool {
        activePrompt.values.contains { $0.request.localLease == nil }
            || activeDecode.values.contains { $0.request.localLease == nil }
    }

    /// The hold ends `localResumeCalmNanoseconds` after the last buyer need.
    private func refreshLocalHold() {
        let now = DispatchTime.now().uptimeNanoseconds
        if buyerNeedsLocalRowsToWait {
            localHoldUntilNanoseconds = now + Self.localResumeCalmNanoseconds
        }
        // A drain waits for the local rows, so it skips the calm period.
        localRowsHeld = draining ? buyerNeedsLocalRowsToWait : now < localHoldUntilNanoseconds
    }

    /// A parked local row resumes only when no buyer is queued. One that was
    /// parked for memory also waits for the running buyers.
    private func localRowMayResume(_ row: Row) -> Bool {
        refreshLocalHold()
        return !localRowsHeld
            && !waiting.contains { $0.localLease == nil }
            && !admittingRequests.values.contains { $0.localLease == nil }
            && (row.preemptionCount == 0 || !hasActiveBuyerRow)
            && headMayTakeRow(row.request)
    }

    /// A native-MTP buyer was admitted: local rows wait from now on, and a
    /// running decode window that holds only local rows ends at its next step.
    func yieldLocalRowsToNativeMTPBuyer() {
        localHoldUntilNanoseconds = DispatchTime.now().uptimeNanoseconds + Self.localResumeCalmNanoseconds
        guard let decodeWindowControl,
              streamedWindowRows.keys.allSatisfy({ activeDecode[$0]?.request.localLease != nil }) else { return }
        localWindowEndedEarly = true
        decodeWindowControl.end()
    }

    /// Parks every running local row while a buyer needs it to wait, and tells
    /// each local request whether it is waiting. True when a row was parked.
    private func parkLocalRowsForBuyer() async -> Bool {
        refreshLocalHold()
        let localActive = (Array(activePrompt.values) + Array(activeDecode.values))
            .filter { $0.request.localLease != nil }
        // The wait signal expires unless the scheduler keeps making progress.
        let progress = rowProgressEvents &+ prefillCalls
        for row in localActive {
            row.request.localLease?.setWaitingForBuyer(localRowsHeld, progress: progress)
        }
        for row in preemptedRows {
            row.request.localLease?.setWaitingForBuyer(true, progress: progress)
        }
        for request in waiting {
            request.localLease?.setWaitingForBuyer(localRowsHeld, progress: progress)
        }
        let mustPark = localRowsHeld || localWindowEndedEarly
        localWindowEndedEarly = false
        guard mustPark else { return false }
        _ = await releaseWaitingLocalPagedKV()
        let shortOfMemory = buyerIsShortOfMemory
        var parkedAny = false
        for id in localActive.map(\.request.id) {
            guard !cleanupFailedClosed,
                  var row = removePromptRow(id) ?? activeDecode.removeValue(forKey: id) else { continue }
            if shortOfMemory { row.preemptionCount += 1 }
            await park(row)
            parkedAny = true
        }
        return parkedAny
    }

    /// A queued local request gives its retained prefix back to the pool and
    /// runs cold later, so it never costs a buyer a block.
    private func releaseWaitingLocalPagedKV() async -> Bool {
        var released = false
        while let index = waiting.firstIndex(where: { $0.localLease != nil && $0.retainedPagedKVSequence != nil }),
              let retained = waiting[index].takeRetainedPagedKV() {
            await discardRetainedCache(retained)
            released = true
        }
        if released { rowProgressEvents &+= 1 }
        return released
    }

    /// Frees the prompt snapshots parked local rows keep for their next turn.
    private func dropParkedLocalSnapshots() -> Bool {
        var dropped = false
        for index in preemptedRows.indices
        where preemptedRows[index].request.localLease != nil && preemptedRows[index].promptSnapshot != nil {
            preemptedRows[index].promptSnapshot = nil
            _ = preemptedRows[index].request.promptSnapshotHandoff?.take()
            dropped = true
        }
        return dropped
    }

    /// Nothing else restarts an idle pump for a local row that is still held.
    private func scheduleLocalWakeIfNeeded() {
        guard localWakeTask == nil, !cleanupFailedClosed, hasHeldLocalRow else { return }
        localWakeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.localResumeCalmNanoseconds)
            await self?.wakeForLocalRows()
        }
    }

    private func wakeForLocalRows() {
        localWakeTask = nil
        // The row may have ended meanwhile; a pump with no work looks busy to a probe.
        if hasHeldLocalRow { ensurePump() }
    }

    private var hasHeldLocalRow: Bool {
        preemptedRows.contains(where: { $0.request.localLease != nil })
            || waiting.contains(where: { $0.localLease != nil })
    }

    private func admitWaitingRows() async -> Bool {
        var madeProgress = await admitPreemptedRows()
        guard !draining,
              capacitySuspendedIDs.isEmpty,
              occupiedSlots < configuration.maxActiveRows,
              !waiting.isEmpty
        else { return madeProgress }
        var attempts = 0
        while attempts < configuration.maxPrefillRowsPerIteration,
              occupiedSlots < configuration.maxActiveRows,
              !waiting.isEmpty {
            // An exactness-probe cohort still being submitted never holds up
            // the rows queued behind it.
            if !selfCheckCohortComplete(waiting[0]),
               let ready = waiting.firstIndex(where: { selfCheckCohortComplete($0) }) {
                waiting.insert(waiting.remove(at: ready), at: 0)
            }
            // Buyers are admitted before any local request.
            if waiting[0].localLease != nil {
                if let buyer = waiting.firstIndex(where: { $0.localLease == nil && selfCheckCohortComplete($0) }) {
                    waiting.insert(waiting.remove(at: buyer), at: 0)
                } else {
                    refreshLocalHold()
                    if localRowsHeld { break }
                }
            }
            // A buyer head waits (in the bounded queue, with its own timeout)
            // while the served limit is full or self-check rows are active.
            if !headMayTakeRow(waiting[0]),
               !(queueWaitDeadlines[waiting[0].id].map { DispatchTime.now().uptimeNanoseconds >= $0 } ?? false) {
                break
            }
            attempts += 1
            // SPEC-038 AC-25: a request already past its absolute admission
            // deadline (for example re-queued by a `capacityExceeded` bounce
            // after the deadline passed) expires here, synchronously. Its
            // zero-delay timeout task would otherwise race this pump, and the
            // pump could admit it after the bound it was promised.
            if let deadline = queueWaitDeadlines[waiting[0].id],
               DispatchTime.now().uptimeNanoseconds >= deadline {
                await expireQueueWait(requestID: waiting[0].id)
                madeProgress = true
                continue
            }
            let request = waiting.removeFirst()
            suspendQueueWaitTimeout(requestID: request.id)
            madeProgress = true
            if let fence = request.nativeMTPTupleFence,
               disabledNativeMTPTupleFences.contains(fence) {
                await finishQueued(
                    request,
                    status: .requestFailed,
                    errorCode: "continuous_batching_native_mtp_tuple_disabled"
                )
                continue
            }
            if cancelledIDs.remove(request.id) != nil {
                await finishQueued(request, status: .cancelled, errorCode: "request_cancelled")
                continue
            }
            // SPEC-038 FR-CB2 (v0.3.36): a row whose initial KV would take
            // MLX past its memory limit waits for running rows to free memory.
            // An idle scheduler still admits it: MLX's limit then paces its
            // evaluation, as before, and continuous batching stays on.
            if !draining, let refusal = mlxMemoryAdmissionRefusal(for: request) {
                if request.localLease == nil, dropParkedLocalSnapshots() {
                    waiting.insert(request, at: 0)
                    armQueueWaitTimeout(requestID: request.id)
                    continue
                }
                // SPEC-001-R017: a row over the shared budget even with every
                // runtime's rows finished can never be admitted; it is refused
                // now, as a row the pool can never hold is, instead of waiting
                // out its queue timeout.
                if let shared = refusal.shared, shared.neverFits {
                    let line = request.ingestProvenance.mayPersistRequestDerivedState
                        ? "event=shared_memory_row_refused reason=insufficient_memory request_id=\(request.id) required_bytes=\(shared.requiredBytes) limit_bytes=\(refusal.sample.limitBytes)\n"
                        : "event=shared_memory_row_refused reason=insufficient_memory limit_bytes=\(refusal.sample.limitBytes)\n"
                    try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
                    await finishQueued(
                        request,
                        status: .rejected,
                        errorCode: "continuous_batching_pool_capacity_exhausted"
                    )
                    continue
                }
                // SPEC-001-R017: an idle scheduler still waits while a sibling
                // runtime's rows hold the shared budget.
                let idle = activeDecode.isEmpty && activePrompt.isEmpty && preemptedBuyerRows.isEmpty && admittingRequests.isEmpty
                    && refusal.shared?.holdWhenIdle != true
                if idle, refusal.shared?.overSharedBudget == true, let memberID = sharedMemoryMemberID {
                    SharedModelMemoryBudget.shared.recordAdmittedPastBudget(memberID: memberID)
                }
                // A deferred head logs once, not once per pump pass.
                if idle || lastMemoryDeferredRequestID != request.id {
                    lastMemoryDeferredRequestID = idle ? nil : request.id
                    record(idle ? .memoryLimitIdleAdmitted : .memoryLimitDeferred)
                    let line = Self.memoryLimitTelemetryLine(
                        idle: idle,
                        requestID: request.id,
                        requestedBytes: refusal.requestedBytes,
                        activeBytes: refusal.sample.activeBytes,
                        pendingPrefillBytes: refusal.pendingIncludesPrivacyRow ? nil : refusal.pendingBytes,
                        limitBytes: refusal.sample.limitBytes,
                        provenance: request.ingestProvenance
                    )
                    try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
                }
                if !idle {
                    waiting.insert(request, at: 0)
                    resourceDeferredRequests.insert(request.id)
                    armQueueWaitTimeout(requestID: request.id)
                    return madeProgress
                }
            }

            admittingRequests[request.id] = request
            for waiter in requestWaiters[request.id] ?? [] {
                waiter.delivery.markStarted()
            }
            var admissionHandle: PagedKVBlockTableHandle?
            var admittedOrdinaryAfterFoldFailure = false
            do {
                let reservation = try initialReservation(for: request)
                let handle: PagedKVBlockTableHandle
                let prefillCursor: Int
                if let retained = request.retainedPagedKVSequence {
                    guard let contiguousCacheBridge else {
                        throw ContinuousBatchSchedulerError.unsupported(
                            "continuous_batching_paged_kv_handoff_unavailable"
                        )
                    }
                    // A hybrid handoff resumes only from a checkpoint at exactly
                    // the cached length; the reattach below trims to it.
                    let recurrentCheckpoint = request.retainedRecurrentCheckpoints.first {
                        $0.tokenCount == request.cachedPromptTokens
                    }
                    if !request.retainedRecurrentCheckpoints.isEmpty && recurrentCheckpoint == nil {
                        throw ContinuousBatchSchedulerError.unsupported(
                            "continuous_batching_retained_hybrid_cache_unavailable"
                        )
                    }
                    handle = try await allocator.reattach(
                        retained,
                        conversationKey: request.conversationKey,
                        trimToLogicalTokens: request.cachedPromptTokens,
                        maxLogicalTokens: reservation.maxLogicalTokens
                    )
                    admissionHandle = handle
                    let binding = try await allocator.binding(for: handle)
                    let reattachedHandle = handle
                    try await onRoute(request.smallMRoute) {
                        let handoff = try contiguousCacheBridge.reattachPagedKVCache(
                            handle: reattachedHandle,
                            table: binding.currentTable
                        )
                        try await backend.installRetainedPagedKVCache(
                            requestID: request.id,
                            handoff: handoff,
                            binding: binding,
                            recurrentCheckpoint: recurrentCheckpoint
                        )
                    }
                    // SPEC-048-R009 (0.1.118): a native row resumes its MTP
                    // head at exactly the cached length, or fails admission.
                    if request.decodePath == .nativeMTP {
                        guard let drafter = request.retainedNativeMTPDrafter,
                              drafter.nextPosition == request.cachedPromptTokens
                        else {
                            throw ContinuousBatchSchedulerError.unsupported(
                                "continuous_batching_retained_native_mtp_drafter_unavailable"
                            )
                        }
                        if drafter.boundaryHidden == nil {
                            try await onRoute(request.smallMRoute) {
                                try await backend.installNativeMTPDrafter(requestID: request.id, snapshot: drafter)
                            }
                        } else {
                            // SPEC-048-R009 (0.1.119): a failed boundary fold
                            // leaves the installed target state, which ordinary
                            // decode serves; the row runs ordinary, before output.
                            do {
                                try await onRoute(request.smallMRoute) {
                                    try await backend.installNativeMTPDrafter(requestID: request.id, snapshot: drafter)
                                }
                            } catch {
                                ContinuousBatchingPolicy.logForwardFailed(error)
                                admittedOrdinaryAfterFoldFailure = true
                            }
                        }
                    }
                    prefillCursor = request.cachedPromptTokens
                } else if let snapshot = request.promptSnapshotCache, request.cachedPromptTokens > 0 {
                    // SPEC-024-R005: a fresh table already counting the snapshot
                    // tokens; the row's caches take the snapshot's arrays and
                    // prefill resumes on the snapshot boundary.
                    handle = try await allocateWithIdleReclaim(
                        conversationKey: schedulerConversationKey(for: request),
                        initialCapacityTokens: reservation.initialCapacityTokens,
                        maxLogicalTokens: reservation.maxLogicalTokens,
                        initialTokens: request.cachedPromptTokens
                    )
                    admissionHandle = handle
                    let binding = try await allocator.binding(for: handle)
                    try await onRoute(request.smallMRoute) {
                        try await backend.installPromptSnapshotCache(
                            requestID: request.id,
                            snapshot: snapshot,
                            binding: binding,
                            restoreNativeMTPDrafter: request.decodePath == .nativeMTP
                        )
                    }
                    prefillCursor = request.cachedPromptTokens
                } else {
                    handle = try await allocateWithIdleReclaim(
                        conversationKey: schedulerConversationKey(for: request),
                        initialCapacityTokens: reservation.initialCapacityTokens,
                        maxLogicalTokens: reservation.maxLogicalTokens,
                        initialTokens: 0
                    )
                    admissionHandle = handle
                    prefillCursor = 0
                }
                admittingRequests.removeValue(forKey: request.id)
                if draining {
                    let released = await release(handle)
                    await finishQueued(
                        request,
                        status: released ? .rejected : .requestFailed,
                        errorCode: released ? "continuous_batching_draining" : "continuous_batching_cleanup_failed"
                    )
                    if !released { return madeProgress }
                    continue
                } else if cancelledIDs.remove(request.id) != nil {
                    let released = await release(handle)
                    await finishQueued(
                        request,
                        status: released ? .cancelled : .requestFailed,
                        errorCode: released ? "request_cancelled" : "continuous_batching_cleanup_failed"
                    )
                    if !released { return madeProgress }
                    continue
                }
                record(.promptHeadroomReserved)
                record(.accepted)
                try? FileHandle.standardError.write(contentsOf: Data("event=batching_admitted action=scheduler_admitted\n".utf8))
                let admittedNative = request.decodePath == .nativeMTP && !admittedOrdinaryAfterFoldFailure
                if admittedNative {
                    configuration.nativeMTPStatusSink?.recordNativeMTPAdmission()
                }
                activePrompt[request.id] = Row(
                    request: request,
                    handle: handle,
                    currentToken: request.promptTokens.last ?? 0,
                    generatedTokens: [],
                    outputTokens: [],
                    pendingOutputTokens: [],
                    prefillCursor: prefillCursor,
                    snapshot: configuration.snapshot,
                    // Stored checkpoints on this prompt's own positions are a
                    // prefix of it, so they carry forward (as on the serial path).
                    recurrentCheckpoints: request.retainedRecurrentCheckpoints.filter {
                        request.recurrentCheckpointPositions.contains($0.tokenCount)
                    },
                    decodePath: admittedNative || request.decodePath != .nativeMTP ? request.decodePath : .ordinary,
                    nativeMTPAdaptation: admittedNative ? initialNativeMTPAdaptation(for: request) : nil,
                    nativeMTPDirective: admittedNative ? request.nativeMTPAdaptationDirective : nil,
                    nativeMTPTupleFence: request.nativeMTPTupleFence,
                    nativeMTPFixtureProposalsConsumed: false
                )
                promptOrder.append(request.id)
                endQueueWait(requestID: request.id)
            } catch PagedKVAllocatorError.capacityExceeded {
                admittingRequests.removeValue(forKey: request.id)
                if draining {
                    await finishQueued(request, status: .rejected, errorCode: "continuous_batching_draining")
                } else if request.localLease == nil, await releaseWaitingLocalPagedKV() {
                    if draining {
                        // A drain that began during the release has emptied the queue.
                        await finishQueued(request, status: .rejected, errorCode: "continuous_batching_draining")
                    } else {
                        waiting.insert(request, at: 0)
                        armQueueWaitTimeout(requestID: request.id)
                    }
                } else if activeDecode.isEmpty && activePrompt.isEmpty && preemptedBuyerRows.isEmpty && admittingRequests.isEmpty {
                    record(.poolCapacityRejected)
                    let poolTokens = configuration.descriptor.blockSizeTokens * configuration.descriptor.maxPhysicalBlocks
                    // SPEC-049-R010: no request ID or token counts for a
                    // privacy-class request in the on-disk provider log.
                    let line = request.ingestProvenance.mayPersistRequestDerivedState
                        ? "event=batching_pool_capacity_rejected request_id=\(request.id) prompt_tokens=\(request.promptTokens.count) max_output_tokens=\(request.maxOutputTokens) pool_tokens=\(poolTokens)\n"
                        : "event=batching_pool_capacity_rejected pool_tokens=\(poolTokens)\n"
                    try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
                    await finishQueued(
                        request,
                        status: .rejected,
                        errorCode: "continuous_batching_pool_capacity_exhausted"
                    )
                } else {
                    waiting.insert(request, at: 0)
                    resourceDeferredRequests.insert(request.id)
                    armQueueWaitTimeout(requestID: request.id)
                    return madeProgress
                }
            } catch PagedKVAllocatorError.conversationMismatch {
                admittingRequests.removeValue(forKey: request.id)
                if let admissionHandle {
                    let released = await release(admissionHandle)
                    if !released { return madeProgress }
                } else if let retained = request.retainedPagedKVSequence {
                    await discardRetainedCache(retained)
                }
                await finishQueued(request, status: .requestFailed, errorCode: "continuous_batching_admission_failed")
            } catch {
                admittingRequests.removeValue(forKey: request.id)
                if let admissionHandle {
                    let released = await release(admissionHandle)
                    if !released { return madeProgress }
                } else {
                    await discardUnacceptedRetainedCache(for: request)
                }
                await finishQueued(request, status: .requestFailed, errorCode: "continuous_batching_admission_failed")
            }
        }
        return madeProgress
    }

    private func runPrefillStep() async -> Bool {
        var madeProgress = false
        // Completed prompt rows can be left behind by a zero-length retained
        // suffix. Transition them before selecting a compatible prefill group.
        for id in Array(promptOrder) {
            guard let row = activePrompt[id], !capacitySuspendedIDs.contains(id) else { continue }
            let promptTokenCount = row.prefillTokens.count
            if row.prefillCursor >= promptTokenCount {
                if row.isRecomputingDecodePrefix {
                    var resumed = row
                    resumed.recomputePrefixTokens = nil
                    _ = removePromptRow(id)
                    activeDecode[id] = resumed
                    rowProgressEvents &+= 1
                } else {
                    await transitionPrefilledRow(row)
                }
                madeProgress = true
                if cleanupFailedClosed { return true }
            }
        }

        let turnBudget = prefillTurnTokenBudget()
        let candidateOrder = prefillCandidateOrder()
        let selected = Self.sameRouteAsHead(configuration.allowsRaggedPrefillOffsets
            ? selectRaggedPrefillGroup(order: candidateOrder, tokenBudget: turnBudget)
            : selectEqualOffsetPrefillGroup(order: candidateOrder, tokenBudget: turnBudget))
        guard let head = selected.first else { return madeProgress }
        for id in ContinuousBatchPrefillOrder.bypassed(
            roundRobinOrder: promptOrder.filter { activePrompt[$0] != nil },
            head: head.row.request.id,
            selected: Set(selected.map { $0.row.request.id }),
            arrival: requestAdmissionSequences
        ) {
            activePrompt[id]?.prefillBypassTurns += 1
        }
        // The head is served this turn: it counts bypass turns from zero
        // again (v0.3.55), so an aged row does not lead until its prompt ends.
        activePrompt[head.row.request.id]?.prefillBypassTurns = 0

        // The turn budget goes to the head's prompt first (v0.3.46): with no
        // row decoding, after each forward the head's next original chunk
        // leads a new group while the per-iteration budget has room (v0.3.47:
        // one chunk per turn while rows decode), and peers get only what
        // the head's prompt leaves (`ContinuousBatchPrefillGrouping.select`).
        // Separate forwards keep
        // every row's chunk partition. A resume boundary is a numerical
        // partition, not another scheduling turn: a boundary may extend the
        // turn by one original group (at most one extra iteration budget);
        // then yield. Never shrink a chunk to fit: that would change the GLM
        // cold/warm kernel route (SPEC-024-R005).
        var remainingTokens = turnBudget
        // Continuation off a boundary spends only the per-iteration budget,
        // never the idle cohort allowance, so an idle turn still yields to a
        // new short prompt after one budget's worth of work.
        var continuationTokens = min(turnBudget, configuration.maxPrefillTokensPerIteration)
        var turnRows = selected.map { $0.row.request.id }
        // On a serial-cohort backend the head's forward comes first (#2345):
        // peers that cannot finish with the head run after it, in this turn,
        // with their tokens held back from the head's continuation.
        var (group, deferredPeers) = splitSerialCohort(selected)
        continuationTokens -= Self.prefillTokens(deferredPeers)
        var groupWasDeferred = false
        while !group.isEmpty {
            let consumed = Self.prefillTokens(group)
            let progressed = await runPrefillGroup(group)
            madeProgress = madeProgress || progressed
            remainingTokens -= consumed
            if !groupWasDeferred { continuationTokens -= consumed }
            guard progressed, remainingTokens >= 0, !draining,
                  configuration.referencePrefillStepSize == nil,
                  !backendCancellationPending, !cleanupFailedClosed else { break }
            await processCancellations()
            if await failClosedIfNeeded() { break }

            var continuation: [(row: Row, end: Int)] = []
            // Build an original-shaped group under the unchanged forward
            // budget. If it crosses the turn budget, it is the sole bounded
            // extension: remainingTokens becomes negative and the turn ends.
            var availableTokens = turnBudget
            let chunkLimit = min(configuration.maxPromptChunkTokens, configuration.maxPrefillTokensPerIteration)
            for item in group {
                guard let row = activePrompt[item.row.request.id],
                      row.prefillCursor == item.end,
                      (row.request.promptResumeBoundaries.contains(item.end)
                        || row.request.promptSnapshotTokenCount == item.end) else { continue }
                let end = prefillEnd(for: row, maxChunkTokens: chunkLimit)
                let tokens = end - row.prefillCursor
                guard tokens > 0, tokens <= availableTokens else { continue }
                if let first = continuation.first {
                    guard tokens == first.end - first.row.prefillCursor,
                          row.prefillCursor == first.row.prefillCursor,
                          configuration.prefillGrouping.allowsGrouping(chunkTokens: tokens) else { continue }
                }
                continuation.append((row, end))
                availableTokens -= tokens
            }
            // Off a boundary, the head's next chunk leads a fresh group under
            // the unspent per-iteration budget, with what the head's prompt
            // leaves going to its peers. A request that arrived during the
            // turn and has a free slot ends the turn instead: it is admitted
            // and ordered (a short prompt leads) at the next turn, not after
            // the head's whole budget.
            // While rows decode, the head gets one chunk per turn (v0.3.47):
            // a decode window follows every chunk, so a running row waits one
            // chunk, not the whole budget, per decode window.
            let headID = head.row.request.id
            let arrivalAwaitsAdmission = waiting.contains { $0.localLease == nil } && occupiedSlots < configuration.maxActiveRows
            if continuation.isEmpty, continuationTokens > 0, !arrivalAwaitsAdmission, activeDecode.isEmpty,
               group.contains(where: { $0.row.request.id == headID }),
               activePrompt[headID] != nil {
                let order = [headID] + prefillCandidateOrder().filter { $0 != headID }
                let next = Self.sameRouteAsHead(configuration.allowsRaggedPrefillOffsets
                    ? selectRaggedPrefillGroup(order: order, tokenBudget: continuationTokens)
                    : selectEqualOffsetPrefillGroup(order: order, tokenBudget: continuationTokens))
                if next.first?.row.request.id == headID,
                   Self.prefillTokens(next) <= continuationTokens {
                    let (lead, peers) = splitSerialCohort(next)
                    continuation = lead
                    deferredPeers += peers
                    continuationTokens -= Self.prefillTokens(peers)
                    turnRows += next.map { $0.row.request.id }.filter { !turnRows.contains($0) }
                }
            }
            groupWasDeferred = false
            if continuation.isEmpty, !deferredPeers.isEmpty {
                // The head's prompt has had its share of the turn: the peers
                // held back from its forwards prefill now, unchanged chunks.
                continuation = deferredPeers.compactMap { item in
                    guard let row = activePrompt[item.row.request.id],
                          row.prefillCursor == item.row.prefillCursor else { return nil }
                    return (row, item.end)
                }
                deferredPeers = []
                groupWasDeferred = true
            }
            group = continuation
        }
        // Rotate each row once for the whole bounded turn, including its
        // boundary continuation. Other prompt rows retain their FCFS order.
        for id in turnRows where activePrompt[id] != nil {
            promptOrder.removeAll { $0 == id }
            promptOrder.append(id)
        }
        return madeProgress
    }

    /// SPEC-038 FR-CB9 (v0.3.61): a prefill forward holds rows of one
    /// small-row route. Peers on another route than the group's head wait
    /// for a later turn, counted as bypassed like any row left out.
    private static func sameRouteAsHead(_ group: [(row: Row, end: Int)]) -> [(row: Row, end: Int)] {
        guard let route = group.first?.row.request.smallMRoute else { return group }
        return group.filter { $0.row.request.smallMRoute == route }
    }

    private static func prefillTokens(_ group: [(row: Row, end: Int)]) -> Int {
        group.reduce(0) { $0 + $1.end - $1.row.prefillCursor }
    }

    /// SPEC-038 FR-CB2 (v0.3.49, #2345): on a backend whose prefill group
    /// runs each row in its own forward and returns after the last
    /// (`prefillForwardTokenCap`), a shared group gains no speed, and a peer
    /// in the head's group only delays the head's first token. Split such a
    /// group into the head with the rows that finish with it (the cohort),
    /// and the other peers, which run after the head's forwards in the same
    /// turn. Every row keeps its chunk, so tokens are unchanged; a backend
    /// that shares the forward keeps the group whole.
    private func splitSerialCohort(
        _ group: [(row: Row, end: Int)]
    ) -> (lead: [(row: Row, end: Int)], peers: [(row: Row, end: Int)]) {
        guard group.count > 1, let head = group.first?.row,
              let cap = backend.prefillForwardTokenCap, Self.prefillTokens(group) > cap
        else { return (group, []) }
        let headLeft = head.prefillTokens.count - head.prefillCursor
        let finishesWithHead = { (row: Row) in row.prefillTokens.count - row.prefillCursor == headLeft }
        return (group.filter { finishesWithHead($0.row) }, group.filter { !finishesWithHead($0.row) })
    }

    private func runPrefillGroup(_ selected: [(row: Row, end: Int)]) async -> Bool {
        var prepared: [(row: Row, input: ContinuousBatchPrefillInput, chunkCount: Int)] = []
        for item in selected {
            let row = item.row
            let id = row.request.id
            let end = item.end
            let prefillTokens = row.prefillTokens
            let promptTokenCount = prefillTokens.count
            let chunk = Array(prefillTokens[row.prefillCursor..<end])
            let isRecompute = row.isRecomputingDecodePrefix
            let nativeWindowStart = !isRecompute && row.usesNativeMTP
                ? Self.nativeMTPPromptWindowStart(
                    promptTokenCount: promptTokenCount,
                    window: configuration.nativeMTPDrafterPromptWindow,
                    keepsWholePrompt: row.request.promptSnapshotTokenCount != nil
                        || row.request.cachedPromptTokens > 0)
                : 0
            let nativePromptPrefill = !isRecompute && row.usesNativeMTP && end > nativeWindowStart
            do {
                _ = try await extendWithIdleReclaim(row.handle, by: chunk.count)
            } catch PagedKVAllocatorError.capacityExceeded {
                if activeDecode.count + activePrompt.count > 1 {
                    capacitySuspendedIDs.insert(id)
                    record(.extensionSuspended)
                    continue
                }
                record(.localExtensionFailed)
                if await finishPrefillFailure(
                    row,
                    failureCode: "continuous_batching_prefill_extend_failed"
                ) == false { return true }
                continue
            } catch {
                record(.localExtensionFailed)
                ContinuousBatchingPolicy.logPrefillFailed(error)
                if await finishPrefillFailure(
                    row,
                    failureCode: "continuous_batching_prefill_extend_failed"
                ) == false { return true }
                continue
            }
            do {
                prepared.append((
                    row,
                    ContinuousBatchPrefillInput(
                        requestID: id,
                        promptTokens: chunk,
                        binding: try await allocator.binding(for: row.handle),
                        promptTokenOffset: row.prefillCursor,
                        committedKVTokenCount: row.prefillCursor,
                        targetKVTokenCount: end,
                        isFinalChunk: end == promptTokenCount,
                        sampleFirstToken: !isRecompute && end == promptTokenCount && row.request.maxOutputTokens > 0,
                        samplerSeed: row.request.samplerSeed,
                        temperature: row.request.temperature,
                        topP: row.request.topP,
                        samplerStep: row.generatedTokens.count,
                        grammarConstraint: row.request.grammarConstraint,
                        nativeMTPPromptPrefill: nativePromptPrefill,
                        nativeMTPNextPromptToken: nativePromptPrefill && end < promptTokenCount
                            ? prefillTokens[end]
                            : nil,
                        nativeMTPPromptWindowStart: nativeWindowStart,
                        prefillSliceTokens: configuration.widePrefillChunkTokens == nil ? nil
                            : Self.prefillSliceTokens(
                                cursor: row.prefillCursor, end: end, spanEnd: prefillSpanEnd(for: row),
                                maxChunkTokens: min(
                                    configuration.maxPromptChunkTokens, configuration.maxPrefillTokensPerIteration))
                    ),
                    chunk.count
                ))
            } catch {
                record(.localPreparationFailed)
                ContinuousBatchingPolicy.logPrefillFailed(error)
                if await finishPrefillFailure(
                    row,
                    failureCode: "continuous_batching_prefill_prepare_failed"
                ) == false { return true }
            }
        }
        guard !prepared.isEmpty else { return false }

        prefillCalls += 1
        // SPEC-038 FR-CB9 (v0.3.61): the group holds rows of one route
        // (`sameRouteAsHead`), and so do the decode rows paused into it.
        let prefillRoute = prepared[0].row.request.smallMRoute
        let pauseInputs = await prefillPauseDecodeInputs(route: prefillRoute)
        let (pauseStream, pauseContinuation) = AsyncStream<[ContinuousBatchPrefillPauseStep]>.makeStream(
            bufferingPolicy: .unbounded
        )
        if !pauseInputs.isEmpty {
            await backend.armPrefillDecodePause(pauseInputs) { pauseContinuation.yield($0) }
        }
        let pauseConsumer = Task {
            for await steps in pauseStream {
                await self.applyPrefillPauseSteps(steps)
            }
        }
        let outputs: [ContinuousBatchPrefillOutput]
        let forwardStartedNs = clock.now()
        var forwardNanoseconds: UInt64 = 0
        do {
            let prefillStartedNs = DispatchTime.now().uptimeNanoseconds
            outputs = try await onRoute(prefillRoute) { try await backend.prefill(rows: prepared.map(\.input)) }
            forwardNanoseconds = clock.now() &- forwardStartedNs
            CBTrace.log(nil, "hop_prefill rows=\(prepared.count) tokens=\(prepared.reduce(0) { $0 + $1.chunkCount }) ms=\((DispatchTime.now().uptimeNanoseconds - prefillStartedNs) / 1_000_000) decode_rows=\(activeDecode.count)")
            try validatePrefillOutputStructure(outputs, expectedRequestIDs: prepared.map { $0.row.request.id })
        } catch {
            await endPrefillDecodePause(pauseContinuation, consumer: pauseConsumer, armed: !pauseInputs.isEmpty)
            if cleanupFailedClosed { return true }
            record(.prefillFailed)
            ContinuousBatchingPolicy.logPrefillFailed(error)
            for item in prepared {
                guard activePrompt[item.row.request.id] != nil else { continue }
                if await finishPrefillFailure(
                    item.row,
                    failureCode: "continuous_batching_prefill_failed"
                ) == false { return true }
            }
            return true
        }
        await endPrefillDecodePause(pauseContinuation, consumer: pauseConsumer, armed: !pauseInputs.isEmpty)
        if cleanupFailedClosed { return true }

        // Per balanced chunk across the whole call (a group's rows may run in
        // back-to-back forwards that return together), measured when the
        // backend returns, before the host-side decode-pause completions.
        let forwardChunks = prepared.reduce(0) { $0 + max(1, $1.input.prefillSliceTokens?.count ?? 1) }
        let chunkNanoseconds = forwardNanoseconds / UInt64(max(1, forwardChunks))
        let byID = Dictionary(uniqueKeysWithValues: outputs.map { ($0.requestID, $0) })
        for item in prepared {
            let id = item.row.request.id
            guard var row = activePrompt[id], let output = byID[id] else { continue }
            if cancelledIDs.remove(id) != nil {
                _ = removePromptRow(id)
                let released = await release(row.handle)
                finish(row, status: released ? .cancelled : .requestFailed, errorCode: released
                    ? "request_cancelled"
                    : "continuous_batching_cleanup_failed")
                if !released { return true }
                continue
            }
            if let failureCode = output.failureCode {
                if await finishPrefillFailure(row, failureCode: failureCode) == false { return true }
                continue
            }
            row.prefillCursor += item.chunkCount
            row.lastPrefillChunkNanoseconds = chunkNanoseconds
            let checkpointDue = !row.isRecomputingDecodePrefix
                && pendingRecurrentCheckpointPositions(for: row).contains(row.prefillCursor)
            let promptSnapshotDue = !row.isRecomputingDecodePrefix
                && promptSnapshotIsPending(for: row)
                && row.request.promptSnapshotTokenCount == row.prefillCursor
            if checkpointDue || promptSnapshotDue {
                if checkpointDue,
                   let checkpoint = await backend.snapshotRecurrentState(requestID: id, tokenCount: row.prefillCursor) {
                    row.recurrentCheckpoints.append(checkpoint)
                }
                let snapshotTokenCount = row.prefillCursor
                if promptSnapshotDue,
                   let snapshot = await onRoute(row.request.smallMRoute, {
                       await backend.snapshotPromptCacheAndHead(
                           requestID: id,
                           tokenCount: snapshotTokenCount,
                           nextPromptToken: row.request.promptTokens[snapshotTokenCount]
                       )
                   }),
                   snapshot.promptSnapshot, snapshot.tokenCount == row.prefillCursor {
                    row.promptSnapshot = snapshot
                }
                guard activePrompt[id] != nil else { continue }
                // A cancel that arrived while the snapshot was suspended only
                // recorded the ID; honour it here, before the row can
                // materialize a cache or move on to decode.
                if cancelledIDs.remove(id) != nil {
                    _ = removePromptRow(id)
                    let released = await release(row.handle)
                    finish(row, status: released ? .cancelled : .requestFailed, errorCode: released
                        ? "request_cancelled"
                        : "continuous_batching_cleanup_failed")
                    if !released { return true }
                    continue
                }
            }
            if row.prefillCursor == row.prefillTokens.count {
                if row.isRecomputingDecodePrefix {
                    row.recomputePrefixTokens = nil
                    _ = removePromptRow(id)
                    activeDecode[id] = row
                    rowProgressEvents &+= 1
                    continue
                }
                activePrompt[id] = row
                guard row.request.maxOutputTokens > 0 else {
                    await transitionPrefilledRow(row)
                    if cleanupFailedClosed { return true }
                    continue
                }
                guard let sampledToken = output.sampledToken,
                      (0..<configuration.vocabularySize).contains(sampledToken) else {
                    record(.localPreparationFailed)
                    if await finishPrefillFailure(
                        row,
                        failureCode: "continuous_batching_invalid_prefill_token"
                    ) == false { return true }
                    continue
                }
                await transitionPrefilledRow(row, sampledToken: sampledToken)
                if cleanupFailedClosed { return true }
            } else {
                activePrompt[id] = row
            }
        }
        return true
    }

    /// A cancellation observed while a fallible prefill operation was
    /// suspended wins over that operation's failure. Cleanup failure still
    /// fails closed because allocator ownership could not be proven released.
    private func finishPrefillFailure(_ row: Row, failureCode: String) async -> Bool {
        let id = row.request.id
        _ = removePromptRow(id)
        let wasCancelled = cancelledIDs.remove(id) != nil
        let released = await release(row.handle)
        finish(
            row,
            status: released && wasCancelled ? .cancelled : .requestFailed,
            errorCode: released
                ? (wasCancelled ? "request_cancelled" : failureCode)
                : "continuous_batching_cleanup_failed"
        )
        return released
    }

    /// Prefill tokens one turn may take. While rows decode, the configured
    /// budget bounds how long a turn stalls them. With no row decoding, a
    /// turn stalls nobody, so rows that arrived together prefill in one
    /// shared forward of up to `maxPrefillRowsPerIteration` chunks: their
    /// first tokens and decode windows line up instead of each later row's
    /// prefill splitting the earlier rows' windows. Only rows with as many
    /// prompt tokens left as the head use the tokens past the configured
    /// budget: a row that cannot finish with the head would only delay the
    /// head's first token (FR-CB2 v0.3.36, #2253 msb03). A configured
    /// `idlePrefillCohortChunkTokens` sizes the cohort by that smaller chunk
    /// (hybrid Qwen MoE, v0.3.59).
    private func prefillTurnTokenBudget() -> Int {
        let budget = configuration.maxPrefillTokensPerIteration
        guard activeDecode.isEmpty, configuration.referencePrefillStepSize == nil else { return budget }
        let chunk = min(configuration.maxPromptChunkTokens, configuration.idlePrefillCohortChunkTokens ?? Int.max, budget)
        let (cohort, overflow) = chunk.multipliedReportingOverflow(by: configuration.maxPrefillRowsPerIteration)
        guard !overflow else { return budget }
        return max(budget, min(cohort, ContinuousBatchSchedulerConfiguration.maximumPrefillTokensPerIteration))
    }

    /// The decode time owed after a prefill turn of `prefillNanoseconds` ran
    /// while rows decoded, added to what is still owed, bounded.
    nonisolated static func decodeShareNanoseconds(owed: UInt64, prefillNanoseconds: UInt64) -> UInt64 {
        typealias C = ContinuousBatchSchedulerConfiguration
        let cap = C.maxDecodeShareNanoseconds
        let (scaled, overflow) = prefillNanoseconds.multipliedReportingOverflow(by: C.decodeSharePerPrefillTimeNumerator)
        guard !overflow else { return cap }
        let (total, sumOverflow) = owed.addingReportingOverflow(scaled / C.decodeSharePerPrefillTimeDenominator)
        return sumOverflow ? cap : min(total, cap)
    }

    /// The pump skips this pass's prefill turn while the decoding rows are
    /// still owed decode time, unless the row leading prefill is a prompt of
    /// one chunk: a short arrival prefills before the long prompt's next
    /// chunk and adds its own time to the share.
    nonisolated static func prefillYieldsToDecode(owedNanoseconds: UInt64, shortPromptLeads: Bool) -> Bool {
        owedNanoseconds > 0 && !shortPromptLeads
    }

    /// Before a long prompt's next prefill turn, with no row decoding (the
    /// hold never stalls decode), while requests are still in runtime
    /// preparation and none waits here yet, sleep in short steps (bounded) so
    /// their container work runs first and they are admitted and ordered
    /// ahead of the long prompt's next chunk. `prefillTimeShare` only.
    private func waitForPreparingArrivals() async {
        guard configuration.prefillTimeShare, activeDecode.isEmpty, !activePrompt.isEmpty, waiting.isEmpty,
              occupiedSlots < configuration.maxActiveRows,
              holdMayContinue(until: .max), arrivalGauge.pending, !shortPromptLeadsPrefill() else { return }
        let deadline = clock.now() &+ ContinuousBatchSchedulerConfiguration.arrivalPreparationWaitNanoseconds
        while holdMayContinue(until: deadline), arrivalGauge.pending, waiting.isEmpty, pendingBindingChecks == 0 {
            await clock.sleep(2_000_000)
        }
        while holdMayContinue(until: deadline), pendingBindingChecks > 0 {
            await clock.sleep(1_000_000)
        }
    }

    private func holdMayContinue(until deadline: UInt64) -> Bool {
        Self.preparationHoldMayContinue(
            draining: draining, backendCancellationPending: backendCancellationPending,
            cleanupFailedClosed: cleanupFailedClosed, now: clock.now(), deadline: deadline)
    }

    /// The preparation hold ends on drain, backend cancellation, fail-closed
    /// cleanup or its deadline.
    nonisolated static func preparationHoldMayContinue(
        draining: Bool, backendCancellationPending: Bool, cleanupFailedClosed: Bool, now: UInt64, deadline: UInt64
    ) -> Bool {
        !draining && !backendCancellationPending && !cleanupFailedClosed && now < deadline
    }

    /// The row that would lead the next prefill turn is a short arrival: it
    /// has run no prefill forward since admission (or since its resume after
    /// preemption), starts below `shortArrivalPrefillOffsetLimit`, and has at
    /// most one chunk of its prompt left, counting what remains, so a shallow
    /// cached turn counts its uncached part. A long prompt's own last chunk
    /// and a deep cached follow-up are not.
    private func shortPromptLeadsPrefill() -> Bool {
        guard let head = prefillCandidateOrder().first, let row = activePrompt[head],
              row.lastPrefillChunkNanoseconds == nil,
              row.prefillCursor < ContinuousBatchSchedulerConfiguration.shortArrivalPrefillOffsetLimit
        else { return false }
        return row.prefillTokens.count - row.prefillCursor
            <= min(configuration.maxPromptChunkTokens, configuration.maxPrefillTokensPerIteration)
    }

    /// Prompt rows in the order this turn offers them to a group
    /// (`ContinuousBatchPrefillOrder`).
    private func prefillCandidateOrder() -> [String] {
        ContinuousBatchPrefillOrder.order(promptOrder.compactMap { id in
            guard !capacitySuspendedIDs.contains(id) else { return nil }
            return activePrompt[id].map {
                ContinuousBatchPrefillOrder.Candidate(
                    requestID: id,
                    remainingPromptTokens: $0.prefillTokens.count - $0.prefillCursor,
                    bypassTurns: $0.prefillBypassTurns
                )
            }
        })
    }

    /// Rows at one prompt offset whose own balanced chunks have the head's
    /// length. Every row keeps the chunk it prefills alone, so grouping never
    /// changes a row's chunk partition.
    private func selectEqualOffsetPrefillGroup(order: [String], tokenBudget: Int) -> [(row: Row, end: Int)] {
        let chunkLimit = min(configuration.maxPromptChunkTokens, configuration.maxPrefillTokensPerIteration)
        var selected: [(row: Row, end: Int)] = []
        var selectedOffset: Int?
        var selectedChunkCount: Int?
        var selectedTokenCount = 0
        var leftoverTokens = 0
        for id in order {
            guard selected.count < configuration.maxPrefillRowsPerIteration,
                  let row = activePrompt[id]
            else { continue }
            guard tokenBudget - selectedTokenCount > 0 else { break }
            let end = prefillEnd(for: row, maxChunkTokens: chunkLimit)
            let chunkCount = end - row.prefillCursor
            guard chunkCount > 0 else { continue }
            if let selectedOffset, let selectedChunkCount, let head = selected.first?.row {
                guard row.prefillCursor == selectedOffset,
                      chunkCount == selectedChunkCount,
                      selectedTokenCount + chunkCount <= tokenBudget
                else { continue }
                // A row that finishes its prompt with the head joins up to
                // the turn budget (the idle cohort turn). Any other row joins
                // only within the per-iteration budget the head's own prompt
                // leaves this turn (v0.3.46).
                let finishesWithHead = row.prefillTokens.count - row.prefillCursor
                    == head.prefillTokens.count - head.prefillCursor
                if !finishesWithHead {
                    guard selectedTokenCount + chunkCount <= configuration.maxPrefillTokensPerIteration,
                          chunkCount <= leftoverTokens else { continue }
                    leftoverTokens -= chunkCount
                }
            } else {
                selectedOffset = row.prefillCursor
                selectedChunkCount = chunkCount
                let perIteration = min(tokenBudget, configuration.maxPrefillTokensPerIteration)
                leftoverTokens = perIteration
                    - min(max(row.prefillTokens.count - row.prefillCursor, chunkCount), perIteration)
            }
            selected.append((row, end))
            selectedTokenCount += chunkCount
            // Every grouped row has this chunk length; below the rule's bound
            // the group's kernel route could differ from each row's own.
            if !configuration.prefillGrouping.allowsGrouping(chunkTokens: chunkCount) { break }
        }
        return selected
    }

    /// Rows at any prompt offsets that all prefill the same chunk length in
    /// one shared forward (SPEC-038 FR-CB2 ragged shared prefill).
    private func selectRaggedPrefillGroup(order: [String], tokenBudget: Int) -> [(row: Row, end: Int)] {
        let chunkLimit = min(configuration.maxPromptChunkTokens, configuration.maxPrefillTokensPerIteration)
        var candidates: [ContinuousBatchPrefillCandidate] = []
        var rowsByID: [String: Row] = [:]
        for id in order {
            guard rowsByID[id] == nil, let row = activePrompt[id] else { continue }
            let naturalChunk = prefillEnd(for: row, maxChunkTokens: chunkLimit) - row.prefillCursor
            guard naturalChunk > 0 else { continue }
            // Kept out of ragged groups, a native row prefills alone and
            // ahead of the rows arriving with it, whose prefill then stalls
            // its decode (SPEC-048 R015 gated cells, GLM-5.3-Flash on CLI
            // 1.8.256). With backend support it takes its FCFS turn in the
            // group, either alone or in a proven shared target forward.
            candidates.append(ContinuousBatchPrefillCandidate(
                requestID: id,
                promptOffset: row.prefillCursor,
                naturalChunkTokens: naturalChunk,
                sharesRaggedOffsets: !row.usesNativeMTP || configuration.nativeMTPPromptRowsJoinRaggedPrefill,
                remainingPromptTokens: row.prefillTokens.count - row.prefillCursor
            ))
            rowsByID[id] = row
        }
        // #2478 (v0.3.66): with no row decoding, a row that arrived after the
        // head began its prompt and cannot finish with it waits for the head's
        // first token. In a shared forward its chunk only delays that token
        // (no decode is stalled to save), and it would leave the head's turn
        // at an offset the rows arriving after it never reach, so they could
        // not coalesce. Rows arriving during one prompt then prefill
        // together, at one offset, after it. A serial-cohort backend
        // (`prefillForwardTokenCap`) already runs such peers after the head
        // (`splitSerialCohort`) and keeps its rule.
        guard let group = ContinuousBatchPrefillGrouping.select(
            candidates,
            maxRows: configuration.maxPrefillRowsPerIteration,
            tokenBudget: min(tokenBudget, configuration.maxPrefillTokensPerIteration),
            cohortTokenBudget: tokenBudget,
            minimumGroupedChunkTokens: configuration.prefillGrouping.minimumGroupedChunkTokens,
            otherOffsetPeersFinishWithHead: activeDecode.isEmpty && backend.prefillForwardTokenCap == nil
        ) else {
            return []
        }
        return group.requestIDs.compactMap { id in
            rowsByID[id].map { ($0, $0.prefillCursor + group.chunkTokens) }
        }
    }

    /// End of the span a prefill chunk may cover: the prompt end, the next
    /// declared recurrent checkpoint, the pending prompt snapshot, or the next
    /// resume boundary (SPEC-024-R005). Hybrid recurrent state may only be
    /// snapshotted on its declared boundary, so compatible groups split
    /// before crossing one.
    private func prefillSpanEnd(for row: Row) -> Int {
        if row.isRecomputingDecodePrefix {
            return row.prefillTokens.count
        }
        var boundaries = pendingRecurrentCheckpointPositions(for: row) + row.request.promptResumeBoundaries
        if configuration.serialPrefillReservesLastToken, row.request.promptTokens.count > 1 {
            boundaries.append(row.request.promptTokens.count - 1)
        }
        if promptSnapshotIsPending(for: row), let snapshot = row.request.promptSnapshotTokenCount {
            boundaries.append(snapshot)
        }
        return Self.nextPrefillBound(
            cursor: row.prefillCursor, promptTokenCount: row.request.promptTokens.count, boundaries: boundaries)
    }

    /// SPEC-048: the first prompt column a native row's drafter prefills.
    /// A drafter with a prompt window prefills only the last `window`
    /// columns, so chunks ending at or before this column skip drafter work.
    /// A row that resumes from or captures a prompt snapshot keeps the whole
    /// prompt: that snapshot's head state sits at absolute prompt positions
    /// (SPEC-048-R009).
    nonisolated static func nativeMTPPromptWindowStart(
        promptTokenCount: Int,
        window: Int?,
        keepsWholePrompt: Bool
    ) -> Int {
        guard let window, !keepsWholePrompt else { return 0 }
        return max(0, promptTokenCount - window)
    }

    nonisolated static func nextPrefillBound(cursor: Int, promptTokenCount: Int, boundaries: [Int]) -> Int {
        if let checkpoint = boundaries.filter({ $0 > cursor }).min() {
            return min(promptTokenCount, checkpoint)
        }
        return promptTokenCount
    }

    /// SPEC-024 FR-CI2a: a keyed row of a snapshot family still owes its
    /// prompt snapshot. A reference-plan row (DeepSeek V4) needs no split: the
    /// runtime places its snapshot on a reference-plan boundary.
    private func promptSnapshotIsPending(for row: Row) -> Bool {
        row.promptSnapshot == nil
            && (row.request.promptSnapshotTokenCount ?? 0) > row.request.cachedPromptTokens
            && (row.request.cachedPromptTokens == 0 || row.request.promptSnapshotCache != nil)
            && !row.request.conversationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func prefillEnd(for row: Row, maxChunkTokens: Int) -> Int {
        if configuration.referencePrefillStepSize != nil {
            return DeepseekV4ContinuousBatchBackend.prefillEnd(offset: row.prefillCursor, promptCount: row.prefillTokens.count)
        }
        if configuration.serialPrefillStride {
            return min(prefillSpanEnd(for: row), row.prefillCursor + max(1, maxChunkTokens))
        }
        if let wideTokens = widePrefillTokens(for: row) {
            let slices = Self.widePrefillSlices(
                cursor: row.prefillCursor, spanEnd: prefillSpanEnd(for: row),
                maxChunkTokens: maxChunkTokens, wideTokens: wideTokens)
            return row.prefillCursor + slices.reduce(0, +)
        }
        return Self.balancedPrefillChunkEnd(
            cursor: row.prefillCursor, spanEnd: prefillSpanEnd(for: row), maxChunkTokens: maxChunkTokens)
    }

    /// The wide forward bound for `row` (#2451), or nil for one balanced
    /// chunk: only while no row decodes, so a decoding row never waits more
    /// than one chunk per decode window, and never for a native-MTP row, whose
    /// drafter is seeded from each forward's hidden states.
    /// It is also nil while a buyer request waits to be admitted, and when the
    /// row's last forward predicts a wide one would run past
    /// `widePrefillForwardBoundNanoseconds`: a request arriving mid-forward
    /// then waits at most one chunk (`widePrefillFitsBound`).
    private func widePrefillTokens(for row: Row) -> Int? {
        guard let wide = configuration.widePrefillChunkTokens, activeDecode.isEmpty, !row.usesNativeMTP
        else { return nil }
        guard configuration.prefillTimeShare else { return wide }
        let arrivalWaiting = pendingBindingChecks > pendingLocalBindingChecks
            || !admittingRequests.isEmpty
            || (waiting.contains { $0.localLease == nil } && occupiedSlots < configuration.maxActiveRows)
        let chunk = min(configuration.maxPromptChunkTokens, configuration.maxPrefillTokensPerIteration)
        guard Self.widePrefillFitsBound(
            lastChunkNanoseconds: row.lastPrefillChunkNanoseconds,
            chunksPerForward: (wide + chunk - 1) / max(1, chunk),
            arrivalWaiting: arrivalWaiting,
            prefillCursor: row.prefillCursor
        ) else { return nil }
        return wide
    }

    /// A wide forward of `chunksPerForward` chunks is taken only with no
    /// request waiting for admission and, once the row has a measured chunk
    /// time, only when that many chunks fit `widePrefillForwardBoundNanoseconds`.
    /// With no measurement yet it may be wide only below
    /// `widePrefillUnmeasuredCursorLimit`.
    nonisolated static func widePrefillFitsBound(
        lastChunkNanoseconds: UInt64?,
        chunksPerForward: Int,
        arrivalWaiting: Bool,
        prefillCursor: Int
    ) -> Bool {
        guard !arrivalWaiting else { return false }
        guard let lastChunkNanoseconds else {
            return prefillCursor < ContinuousBatchSchedulerConfiguration.widePrefillUnmeasuredCursorLimit
        }
        let (predicted, overflow) = lastChunkNanoseconds.multipliedReportingOverflow(
            by: UInt64(max(1, chunksPerForward)))
        return !overflow && predicted <= ContinuousBatchSchedulerConfiguration.widePrefillForwardBoundNanoseconds
    }

    /// The row's next balanced chunks (`balancedPrefillChunkEnd`, one after
    /// another from `cursor`, exactly the chunks it prefills one forward at a
    /// time), as many as fit in `wideTokens`, at least one.
    nonisolated static func widePrefillSlices(cursor: Int, spanEnd: Int, maxChunkTokens: Int, wideTokens: Int)
        -> [Int]
    {
        var slices: [Int] = []
        var position = cursor
        var total = 0
        while position < spanEnd {
            let end = balancedPrefillChunkEnd(cursor: position, spanEnd: spanEnd, maxChunkTokens: maxChunkTokens)
            let tokens = end - position
            guard tokens > 0, slices.isEmpty || total + tokens <= wideTokens else { break }
            slices.append(tokens)
            total += tokens
            position = end
        }
        return slices
    }

    /// The balanced chunks `[cursor, end)` covers when it spans more than one
    /// of them and ends on a chunk boundary, else nil (one ordinary forward).
    nonisolated static func prefillSliceTokens(cursor: Int, end: Int, spanEnd: Int, maxChunkTokens: Int) -> [Int]? {
        var slices: [Int] = []
        var position = cursor
        while position < end {
            let next = balancedPrefillChunkEnd(cursor: position, spanEnd: spanEnd, maxChunkTokens: maxChunkTokens)
            guard next > position else { return nil }
            slices.append(next - position)
            position = next
        }
        return position == end && slices.count > 1 ? slices : nil
    }

    /// The end of the next chunk: `[cursor, spanEnd)` split into the fewest
    /// chunks of at most `maxChunkTokens`, balanced.
    nonisolated static func balancedPrefillChunkEnd(cursor: Int, spanEnd: Int, maxChunkTokens: Int) -> Int {
        let remaining = spanEnd - cursor
        guard remaining > 0 else { return cursor }
        let chunkLimit = max(1, maxChunkTokens)
        let chunksRemaining = (remaining + chunkLimit - 1) / chunkLimit
        let balancedChunkSize = (remaining + chunksRemaining - 1) / chunksRemaining
        return min(spanEnd, cursor + balancedChunkSize)
    }

    private func transitionPrefilledRow(_ row: Row, sampledToken: Int? = nil) async {
        _ = removePromptRow(row.request.id)
        if remainingDecodeOutputTokens(for: row) == 0 {
            await finishTerminal(row, status: .length)
        } else if let sampledToken {
            if let snapshot = row.promptSnapshot {
                row.request.promptSnapshotHandoff?.publish(snapshot)
            }
            var row = row
            row.servedPathDecodeStepsAtJoin = servedPathDecodeSteps
            row.servedPathActiveRowSumAtJoin = servedPathActiveRowSum
            activeDecode[row.request.id] = row
            CBTrace.log(row.request.id, "sch_active")
            record(.joinedDecode)
            await applyToken(sampledToken, to: row)
        } else {
            // A fully retained prompt has no final-position logits to sample.
            // Fail closed instead of silently reverting to the old P-1 + 1
            // partition that diverges on recurrent hybrid decoders.
            let released = await release(row.handle)
            finish(
                row,
                status: .requestFailed,
                errorCode: released
                    ? "continuous_batching_final_prefill_token_missing"
                    : "continuous_batching_cleanup_failed"
            )
        }
    }

    private func failRemainingAfterCleanupFailure() async {
        while !waiting.isEmpty {
            await finishQueued(
                waiting.removeFirst(),
                status: .requestFailed,
                errorCode: "continuous_batching_scheduler_failed_closed"
            )
        }
        for id in promptOrder {
            guard let row = activePrompt.removeValue(forKey: id) else { continue }
            _ = await release(row.handle)
            finish(row, status: .requestFailed, errorCode: "continuous_batching_scheduler_failed_closed")
        }
        promptOrder.removeAll()
        for id in activeDecode.keys.sorted() {
            guard let row = activeDecode.removeValue(forKey: id) else { continue }
            _ = await release(row.handle)
            finish(row, status: .requestFailed, errorCode: "continuous_batching_scheduler_failed_closed")
        }
        for row in preemptedRows {
            finish(row, status: .requestFailed, errorCode: "continuous_batching_scheduler_failed_closed")
        }
        preemptedRows.removeAll()
        capacitySuspendedIDs.removeAll()
        cancelledIDs.removeAll()
    }

    private func failClosedIfNeeded() async -> Bool {
        guard cleanupFailedClosed else { return false }
        await processCancellations()
        await failRemainingAfterCleanupFailure()
        return true
    }

    private func finishQueued(
        _ request: ContinuousBatchSchedulerRequest,
        status: ContinuousBatchSchedulerTerminalStatus,
        errorCode: String?
    ) async {
        // Every pre-admission completion funnels through here. A cancel recorded
        // while the request was out of `waiting` (mid-admission, e.g. during a
        // retained install) wins over the admission outcome: nothing ran for
        // it, and `requestFailed`/`rejected` would contradict the caller's
        // cancel. A cleanup failure stays visible as such.
        await discardUnacceptedRetainedCache(for: request)
        // Checked after the last await and with none before the result is
        // built, so a cancel recorded during the discard above wins too.
        var status = status
        var errorCode = errorCode
        if status != .cancelled,
           errorCode != "continuous_batching_cleanup_failed",
           cancelledIDs.remove(request.id) != nil {
            status = .cancelled
            errorCode = "request_cancelled"
        }
        let result = ContinuousBatchSchedulerResult(
            requestID: request.id,
            conversationKey: request.conversationKey,
            generatedTokens: [],
            outputTokens: [],
            promptTokens: 0,
            completionTokens: 0,
            emittedTokens: 0,
            cachedPromptTokens: 0,
            terminalStatus: status,
            errorCode: errorCode,
            snapshot: nil,
            settlementDisposition: .notEligible,
            retainedCache: nil
        )
        complete(requestID: request.id, result: result)
    }

    private func discardUnacceptedRetainedCache(for request: ContinuousBatchSchedulerRequest) async {
        guard let retained = request.retainedPagedKVSequence else { return }
        await discardRetainedCache(retained)
    }

    private func scheduleDiscardUnacceptedRetainedCache(for request: ContinuousBatchSchedulerRequest) {
        guard let retained = request.retainedPagedKVSequence else { return }
        beginRequestRetirement(request.id)
        Task {
            await self.discardRetainedCache(retained)
            self.endRequestRetirement(request.id)
        }
    }

    /// Issue #2341: read once when the row finishes, from the counters it
    /// snapshotted at join. A row that never joined decode ran no decode step.
    private func servedPath(of row: Row) -> ServedPath {
        let joinSteps = row.servedPathDecodeStepsAtJoin ?? servedPathDecodeSteps
        let joinSum = row.servedPathDecodeStepsAtJoin == nil ? servedPathActiveRowSum : row.servedPathActiveRowSumAtJoin
        return ServedPath.continuousBatching(
            decodeSteps: servedPathDecodeSteps &- joinSteps,
            nativeMTPSteps: row.servedPathNativeMTPSteps,
            activeRowSum: servedPathActiveRowSum &- joinSum
        )
    }

    private func finish(
        _ row: Row,
        status: ContinuousBatchSchedulerTerminalStatus,
        errorCode: String?,
        serialConversationCache: ContinuousBatchSerialConversationCache? = nil
    ) {
        recordNativeMTPCompletedRequest(row)
        earlyStopIDs.remove(row.request.id)
        record(status == .cancelled ? .cancelled : .stopped)
        let isSuccessful = status == .stop || status == .length
        let outputTokens = isSuccessful ? row.outputTokens : []
        let result = ContinuousBatchSchedulerResult(
            requestID: row.request.id,
            conversationKey: row.request.conversationKey,
            generatedTokens: isSuccessful ? row.generatedTokens : [],
            outputTokens: outputTokens,
            promptTokens: row.request.promptTokens.count,
            completionTokens: isSuccessful ? row.generatedTokens.count : 0,
            emittedTokens: row.outputTokens.count,
            cachedPromptTokens: row.request.cachedPromptTokens,
            terminalStatus: status,
            errorCode: errorCode,
            snapshot: row.snapshot,
            settlementDisposition: isSuccessful ? .eligibleOwner : .notEligible,
            retainedCache: nil,
            stopCause: isSuccessful ? row.stopCause : nil,
            serialToolStopTokenCount: isSuccessful
                ? row.request.serialToolStopObserver?.stopTokenCount
                : nil,
            serialConversationCache: isSuccessful ? serialConversationCache : nil,
            nativeMTPCounters: row.nativeMTPCounters,
            selfCheckCohortDecodeTokens: Self.selfCheckCohortDecodeTokens(of: row),
            selfCheckCohortDecodeSeconds: Self.selfCheckCohortDecodeSeconds(of: row),
            servedPath: servedPath(of: row),
            finalDecodePath: row.decodePath,
            reasoningLoopCutPosition: isSuccessful ? row.reasoningLoopCut : nil
        )
        complete(requestID: row.request.id, result: result)
    }

    private func finish(
        _ row: Row,
        status: ContinuousBatchSchedulerTerminalStatus,
        errorCode: String?,
        retainedCache: ContinuousBatchRetainedCache?
    ) {
        recordNativeMTPCompletedRequest(row)
        earlyStopIDs.remove(row.request.id)
        record(status == .cancelled ? .cancelled : .stopped)
        let isSuccessful = status == .stop || status == .length
        let outputTokens = isSuccessful ? row.outputTokens : []
        let result = ContinuousBatchSchedulerResult(
            requestID: row.request.id,
            conversationKey: row.request.conversationKey,
            generatedTokens: isSuccessful ? row.generatedTokens : [],
            outputTokens: outputTokens,
            promptTokens: row.request.promptTokens.count,
            completionTokens: isSuccessful ? row.generatedTokens.count : 0,
            emittedTokens: row.outputTokens.count,
            cachedPromptTokens: row.request.cachedPromptTokens,
            terminalStatus: status,
            errorCode: errorCode,
            snapshot: row.snapshot,
            settlementDisposition: isSuccessful ? .eligibleOwner : .notEligible,
            retainedCache: isSuccessful ? retainedCache : nil,
            stopCause: isSuccessful ? row.stopCause : nil,
            serialToolStopTokenCount: isSuccessful
                ? row.request.serialToolStopObserver?.stopTokenCount
                : nil,
            nativeMTPCounters: row.nativeMTPCounters,
            selfCheckCohortDecodeTokens: Self.selfCheckCohortDecodeTokens(of: row),
            selfCheckCohortDecodeSeconds: Self.selfCheckCohortDecodeSeconds(of: row),
            servedPath: servedPath(of: row),
            finalDecodePath: row.decodePath,
            reasoningLoopCutPosition: isSuccessful ? row.reasoningLoopCut : nil
        )
        complete(requestID: row.request.id, result: result)
    }

    private func complete(requestID: String, result: ContinuousBatchSchedulerResult) {
        rowProgressEvents &+= 1
        labNativeMTPLoadGateRecorder?.recordTerminal(requestID: requestID, status: result.terminalStatus)
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        labJourneyResourceObserver?.record(.init(requestID: requestID, status: result.terminalStatus.rawValue,
            errorCode: result.errorCode, emittedTokens: result.emittedTokens,
            hasRetainedCache: result.retainedCache != nil, hasSerialCache: result.serialConversationCache != nil))
        #endif
        CBTrace.log(requestID, "sch_complete status=\(result.terminalStatus) waiters=\(requestWaiters[requestID]?.count ?? 0) stopping=\(stoppingActiveWaiters.values.contains(where: { $0.requestID == requestID }))")
        endQueueWait(requestID: requestID)
        guard terminalResults[requestID] == nil, pendingTerminalDeliveries[requestID] == nil else { return }
        if let binding = labNativeMTPNumericalOracle {
            binding.oracle.finishRequest(
                role: binding.role, requestID: requestID,
                emittedCount: min(result.outputTokens.count, result.serialToolStopTokenCount ?? result.outputTokens.count),
                completed: result.terminalStatus == .stop || result.terminalStatus == .length,
                terminal: NativeMTPLabNumericalOracle.Terminal.classify(
                    status: result.terminalStatus, stopCause: result.stopCause,
                    toolBoundaryTokenCount: result.serialToolStopTokenCount),
                selectedTokenIDs: Array(result.generatedTokens.prefix(
                    result.serialToolStopTokenCount ?? result.generatedTokens.count)))
        }
        requestAdmissionSequences.removeValue(forKey: requestID)
        let waiters = requestWaiters.removeValue(forKey: requestID) ?? []
        if stoppingActiveWaiters.values.contains(where: { $0.requestID == requestID }) {
            deferredTerminalCompletions[requestID] = DeferredTerminalCompletion(
                result: result,
                waiters: waiters
            )
            return
        }
        beginTerminalDelivery(requestID: requestID, result: result, waiters: waiters)
    }

    private func beginTerminalDelivery(
        requestID: String,
        result: ContinuousBatchSchedulerResult,
        waiters: [Waiter]
    ) {
        guard !waiters.isEmpty else {
            if result.retainedCache != nil { beginRequestRetirement(requestID) }
            finalizeTerminalResult(requestID: requestID, result: result, waiters: [])
            if let retainedCache = result.retainedCache {
                Task {
                    await self.discardRetainedCache(
                        retainedCache.retainedSequence,
                        conversationKey: result.conversationKey
                    )
                    self.endRequestRetirement(requestID)
                }
            }
            return
        }
        pendingTerminalDeliveries[requestID] = PendingTerminalDelivery(
            result: result,
            waiters: waiters,
            remainingWaiterIDs: Set(waiters.map(\.id))
        )
        for waiter in waiters {
            waiter.delivery.finish(afterDraining: { delivered in
                Task {
                    await self.finishTerminalDelivery(
                        requestID: requestID,
                        waiterID: waiter.id,
                        delivered: delivered
                    )
                }
            })
        }
    }

    private func finishTerminalDelivery(requestID: String, waiterID: UUID, delivered: Bool) async {
        guard !stoppingWaiterIDs.contains(waiterID) else {
            CBTrace.log(requestID, "sch_ftd_skip_stopping")
            return
        }
        guard var pending = pendingTerminalDeliveries[requestID],
              pending.remainingWaiterIDs.remove(waiterID) != nil else {
            CBTrace.log(requestID, "sch_ftd_skip_no_pending")
            return
        }
        CBTrace.log(requestID, "sch_ftd delivered=\(delivered) remaining=\(pending.remainingWaiterIDs.count)")
        pending.deliveryOutcomes[waiterID] = delivered
        guard pending.remainingWaiterIDs.isEmpty else {
            pendingTerminalDeliveries[requestID] = pending
            return
        }
        pendingTerminalDeliveries.removeValue(forKey: requestID)
        await finalizePendingTerminal(requestID: requestID, pending: pending)
    }

    private func finalizePendingTerminal(requestID: String, pending: PendingTerminalDelivery) async {
        beginRequestRetirement(requestID)
        defer { endRequestRetirement(requestID) }
        let result: ContinuousBatchSchedulerResult
        if pending.deliveryOutcomes.values.contains(true) {
            result = pending.result
        } else {
            result = ContinuousBatchSchedulerResult(
                requestID: pending.result.requestID,
                conversationKey: pending.result.conversationKey,
                generatedTokens: [],
                outputTokens: [],
                promptTokens: pending.result.promptTokens,
                completionTokens: 0,
                emittedTokens: pending.result.emittedTokens,
                cachedPromptTokens: pending.result.cachedPromptTokens,
                terminalStatus: .requestFailed,
                errorCode: "continuous_batching_stream_delivery_timed_out",
                snapshot: pending.result.snapshot,
                settlementDisposition: .notEligible,
                retainedCache: nil
            )
        }
        finalizeTerminalResult(
            requestID: requestID,
            result: result,
            waiters: pending.waiters,
            deliveryOutcomes: pending.deliveryOutcomes
        )
        if !pending.deliveryOutcomes.values.contains(true),
           let retainedCache = pending.result.retainedCache {
            await discardRetainedCache(
                retainedCache.retainedSequence,
                conversationKey: pending.result.conversationKey
            )
        }
    }

    private func finalizeTerminalResult(
        requestID: String,
        result: ContinuousBatchSchedulerResult,
        waiters: [Waiter],
        deliveryOutcomes: [UUID: Bool]? = nil
    ) {
        backend.finish(requestID: requestID)
        endRequestRetirement(requestID)
        terminalResultOrder.append(requestID)
        var storedTerminal = result.withSettlementDisposition(
            result.settlementDisposition == .eligibleOwner ? .nonSettlingReplay : .notEligible
        )
        // Issue #2341: a replay reports no served path; only the row's own
        // (first) waiter does.
        storedTerminal.servedPath = nil
        terminalResults[requestID] = storedTerminal
        let settlementOwnerID = result.settlementDisposition == .eligibleOwner
            ? waiters.first(where: { deliveryOutcomes?[$0.id] != false })?.id
            : nil
        for waiter in waiters {
            if deliveryOutcomes?[waiter.id] == false {
                waiter.continuation.resume(returning: ContinuousBatchSchedulerResult(
                    requestID: result.requestID,
                    conversationKey: result.conversationKey,
                    generatedTokens: [],
                    outputTokens: [],
                    promptTokens: result.promptTokens,
                    completionTokens: 0,
                    emittedTokens: result.emittedTokens,
                    cachedPromptTokens: result.cachedPromptTokens,
                    terminalStatus: .requestFailed,
                    errorCode: "continuous_batching_stream_delivery_timed_out",
                    snapshot: result.snapshot,
                    settlementDisposition: .notEligible,
                    retainedCache: nil
                ))
            } else {
                let disposition: ContinuousBatchSettlementDisposition = waiter.id == settlementOwnerID
                    ? .eligibleOwner
                    : (result.settlementDisposition == .eligibleOwner ? .nonSettlingReplay : .notEligible)
                var waiterResult = result.withSettlementDisposition(disposition)
                if waiter.id != waiters.first?.id { waiterResult.servedPath = nil }
                if disposition == .eligibleOwner, let retainedCache = waiterResult.retainedCache {
                    deliveredRetainedOwners[waiter.id] = DeliveredRetainedOwner(
                        retained: retainedCache.retainedSequence,
                        conversationKey: result.conversationKey
                    )
                    waiterResult = waiterResult.withRetainedCache(retainedCache.withDeliveryID(waiter.id))
                }
                waiter.continuation.resume(returning: waiterResult)
            }
            CBTrace.log(requestID, "sch_resumed")
        }
        while terminalResultOrder.count > configuration.terminalResultLimit {
            let evictedID = terminalResultOrder.removeFirst()
            terminalResults.removeValue(forKey: evictedID)
            knownRequests.removeValue(forKey: evictedID)
            cancelledIDs.remove(evictedID)
            if dedupeTombstones.insert(evictedID).inserted {
                dedupeTombstoneOrder.append(evictedID)
            }
        }
        while dedupeTombstoneOrder.count > configuration.dedupeTombstoneLimit {
            dedupeTombstones.remove(dedupeTombstoneOrder.removeFirst())
        }
    }

    private func record(_ diagnostic: ContinuousBatchSchedulerDiagnostic) {
        diagnostics.append(diagnostic)
        if diagnostics.count > configuration.diagnosticLimit {
            diagnostics.removeFirst(diagnostics.count - configuration.diagnosticLimit)
        }
    }

    @discardableResult
    private func release(_ handle: PagedKVBlockTableHandle) async -> Bool {
        do {
            try await allocator.release(handle)
            capacitySuspendedIDs.removeAll()
            RowLifecycleTrace.note(nil, "kv_release")
            return true
        } catch {
            cleanupFailedClosed = true
            record(.cleanupFailed)
            RowLifecycleTrace.note(nil, "kv_release_failed")
            return false
        }
    }

    @discardableResult
    private func endDecodeStep(_ handle: PagedKVBlockTableHandle) async -> Bool {
        do {
            try await allocator.endDecodeStep(handle)
            return true
        } catch {
            cleanupFailedClosed = true
            record(.cleanupFailed)
            return false
        }
    }

    /// A parked local row holds no slot and no memory charge, so it never
    /// delays a buyer (SPEC-001-R011).
    private var preemptedBuyerRows: [Row] {
        preemptedRows.filter { $0.request.localLease == nil }
    }

    private var occupiedSlots: Int {
        admittingRequests.count + activePrompt.count + activeDecode.count + preemptedBuyerRows.count
    }

    /// SPEC-038-R011: buyer rows never exceed the served slot count (the
    /// self-check's verified grant), even though the scheduler has more rows.
    private var buyerRowLimit: Int?

    private var selfCheckRowsOccupied: Int {
        admittingRequests.values.filter(\.selfCheckProbe).count
            + activePrompt.values.filter(\.request.selfCheckProbe).count
            + activeDecode.values.filter(\.request.selfCheckProbe).count
            + preemptedRows.filter(\.request.selfCheckProbe).count
    }

    func setBuyerRowLimit(_ limit: Int) {
        buyerRowLimit = min(max(1, limit), configuration.maxActiveRows)
        if !waiting.isEmpty { ensurePump() }
    }

    func buyerRowLimitForTest() -> Int {
        buyerRowLimit ?? configuration.maxActiveRows
    }

    /// Requests submitted and not yet prefilling: queued, admitting, or in
    /// their binding check.
    func arrivingCountForTest() -> Int {
        waiting.count + admittingRequests.count + pendingBindingChecks
    }

    /// Whether the FCFS head may take a row now.
    private func headMayTakeRow(_ request: ContinuousBatchSchedulerRequest) -> Bool {
        guard occupiedSlots < configuration.maxActiveRows else { return false }
        if request.selfCheckProbe {
            // An exactness-probe cohort is admitted only once every row of it
            // has been submitted, and never beside a buyer row, so none starts
            // decoding ahead of the rest. A row that never arrives leaves the
            // others to the queue wait timeout.
            guard request.selfCheckCohort != nil else { return true }
            return selfCheckCohortComplete(request) && occupiedSlots == selfCheckRowsOccupied
        }
        let probeRows = selfCheckRowsOccupied
        guard probeRows == 0 else { return false }
        return occupiedSlots < (buyerRowLimit ?? configuration.maxActiveRows)
    }

    private func schedulerConversationKey(for request: ContinuousBatchSchedulerRequest) -> String {
        let trimmed = request.conversationKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "continuous-batching:\(request.id)" : trimmed
    }

    private func retainTerminalCache(for row: Row, targetLogicalTokens: Int) async -> ContinuousBatchRetainedCache? {
        let trimmedKey = row.request.conversationKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, let contiguousCacheBridge else { return nil }
        var retainedSequence: PagedKVRetainedSequence?
        do {
            let binding = try await allocator.binding(for: row.handle)
            if targetLogicalTokens > binding.currentTable.logicalTokenCount {
                _ = try await allocator.extend(
                    row.handle,
                    by: targetLogicalTokens - binding.currentTable.logicalTokenCount
                )
                let targetBinding = try await allocator.binding(for: row.handle)
                guard let terminalToken = row.generatedTokens.last else {
                    throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_terminal_kv_commit_missing_token")
                }
                // The terminal token's forward runs on the row's own route.
                let committedKVTokenCount = binding.currentTable.logicalTokenCount
                try await onRoute(row.request.smallMRoute) {
                    try await backend.commitTerminalKV(ContinuousBatchTerminalKVCommitInput(
                        requestID: row.request.id,
                        currentToken: terminalToken,
                        binding: targetBinding,
                        blockTable: targetBinding.currentTable,
                        committedKVTokenCount: committedKVTokenCount,
                        targetKVTokenCount: targetLogicalTokens
                    ))
                }
            } else if targetLogicalTokens < binding.currentTable.logicalTokenCount {
                _ = try await allocator.trim(row.handle, toLogicalTokens: targetLogicalTokens)
                capacitySuspendedIDs.removeAll()
            }
            guard let recurrentCheckpoints = await terminalRecurrentCheckpoints(
                for: row,
                tokenCount: targetLogicalTokens
            ) else {
                return nil
            }
            // SPEC-048-R009 (0.1.118): a native row also hands back its
            // committed head state, bounded by the retained length. Best
            // effort: without it the next turn's hit is served ordinary. A
            // row whose drafter prefilled only a prompt window holds head
            // positions relative to that window, so it hands back none.
            let headAtAbsolutePositions = Self.nativeMTPPromptWindowStart(
                promptTokenCount: row.request.promptTokens.count,
                window: configuration.nativeMTPDrafterPromptWindow,
                keepsWholePrompt: row.request.promptSnapshotTokenCount != nil
                    || row.request.cachedPromptTokens > 0
            ) == 0
            let nativeMTPDrafter: NativeMTPRetainedDrafter? = row.usesNativeMTP && headAtAbsolutePositions
                ? await onRoute(row.request.smallMRoute, {
                    await backend.snapshotNativeMTPDrafter(
                        requestID: row.request.id,
                        committedTokens: Array((row.request.promptTokens + row.generatedTokens).prefix(targetLogicalTokens + 1)),
                        checkpointPositions: recurrentCheckpoints.map(\.tokenCount).filter { $0 <= targetLogicalTokens }
                    )
                }).flatMap { $0.head.nextPosition <= targetLogicalTokens ? $0 : nil }
                : nil
            let retained = try await allocator.retain(row.handle)
            retainedSequence = retained
            let retainedBinding = try await allocator.binding(for: retained.handle)
            let handoff = try contiguousCacheBridge.reattachPagedKVCache(
                handle: retained.handle,
                table: retainedBinding.currentTable
            )
            return ContinuousBatchRetainedCache(
                retainedSequence: retained,
                layers: handoff.caches,
                recurrentCheckpoints: recurrentCheckpoints,
                nativeMTPDrafter: nativeMTPDrafter
            )
        } catch {
            if let retainedSequence {
                do {
                    _ = try await allocator.reattach(retainedSequence, conversationKey: trimmedKey)
                } catch {
                    cleanupFailedClosed = true
                    record(.cleanupFailed)
                }
            }
            return nil
        }
    }

    /// Checkpoint positions this row still captures: keyed rows only, inside the
    /// prefilled prompt, at most two. The reply-end checkpoint is captured at
    /// terminal separately.
    private func pendingRecurrentCheckpointPositions(for row: Row) -> [Int] {
        // A row on the serial partition (Inkling 2, #2505) takes no prompt
        // checkpoints, as its serial route takes none: a checkpoint ends a
        // chunk, and a moved chunk boundary changes the row's tokens.
        guard !configuration.serialPrefillReservesLastToken,
              row.recurrentCheckpoints.count < 2,
              !row.request.conversationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return [] }
        let prefixTokenCount = row.request.promptTokens.count
        return row.request.recurrentCheckpointPositions.filter { position in
            position > 0 && position <= prefixTokenCount
                && !row.recurrentCheckpoints.contains { $0.tokenCount == position }
        }.sorted()
    }

    /// SPEC-038 FR-CB4 hybrid first turn: at a normal terminal, before the row's
    /// blocks are released, hand back its cache in the serial conversation-cache
    /// format. The row's KV covers the prompt and every sampled token except the
    /// last (never fed back), which is a prefix of the canonical token list the
    /// runtime commits. Best effort: any failure commits nothing.
    private func materializeSerialConversationCache(for row: Row) async -> ContinuousBatchSerialConversationCache? {
        guard row.request.modelHasRecurrentLayers,
              !row.request.conversationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        // A zero-output request commits the whole prompt during prefill. Once
        // generation starts, the final sampled token has not been fed back yet,
        // so the materializable prefix remains prompt + generated - 1.
        let tokenCount = row.generatedTokens.isEmpty
            ? row.request.promptTokens.count
            : row.request.promptTokens.count - 1 + row.generatedTokens.count
        do {
            let binding = try await allocator.binding(for: row.handle)
            guard tokenCount <= binding.currentTable.logicalTokenCount else { return nil }
            guard let recurrentCheckpoints = await terminalRecurrentCheckpoints(for: row, tokenCount: tokenCount) else {
                return nil
            }
            guard !recurrentCheckpoints.isEmpty else { return nil }
            return try await onRoute(row.request.smallMRoute) {
                try await backend.materializeSerialConversationCache(
                    requestID: row.request.id,
                    binding: binding,
                    tokenCount: tokenCount,
                    recurrentCheckpoints: recurrentCheckpoints
                )
            }
        } catch {
            return nil
        }
    }

    private func terminalRecurrentCheckpoints(
        for row: Row,
        tokenCount: Int
    ) async -> [RecurrentStateCheckpoint]? {
        var checkpoints = row.recurrentCheckpoints
        guard row.request.modelHasRecurrentLayers,
              (!checkpoints.isEmpty || tokenCount >= ConversationCache.lcpThreshold)
        else {
            return checkpoints
        }
        if checkpoints.contains(where: { $0.tokenCount == tokenCount }) {
            return checkpoints
        }
        guard let checkpoint = await backend.snapshotRecurrentState(
            requestID: row.request.id,
            tokenCount: tokenCount
        ) else {
            return nil
        }
        checkpoints.append(checkpoint)
        return checkpoints.sorted { $0.tokenCount < $1.tokenCount }
    }

    func discardRetainedCache(_ retained: PagedKVRetainedSequence, conversationKey: String) async {
        do {
            try await allocator.discardRetained(retained, conversationKey: conversationKey)
            capacitySuspendedIDs.removeAll()
        } catch PagedKVAllocatorError.unknownHandle {
            return
        } catch {
            cleanupFailedClosed = true
            record(.cleanupFailed)
        }
    }

    func discardRetainedCache(_ retained: PagedKVRetainedSequence) async {
        do {
            try await allocator.discardRetained(retained)
            capacitySuspendedIDs.removeAll()
        } catch PagedKVAllocatorError.unknownHandle {
            return
        } catch {
            cleanupFailedClosed = true
            record(.cleanupFailed)
        }
    }

    func acknowledgeRetainedCacheDelivery(_ retainedCache: ContinuousBatchRetainedCache) {
        guard let deliveryID = retainedCache.deliveryID else { return }
        deliveredRetainedOwners.removeValue(forKey: deliveryID)
    }

    func cancelRetainedCacheDelivery(
        _ retainedCache: ContinuousBatchRetainedCache,
        conversationKey: String
    ) async {
        guard let deliveryID = retainedCache.deliveryID else {
            await discardRetainedCache(retainedCache.retainedSequence, conversationKey: conversationKey)
            return
        }
        guard let delivered = deliveredRetainedOwners.removeValue(forKey: deliveryID) else { return }
        await discardRetainedCache(delivered.retained, conversationKey: delivered.conversationKey)
    }

    private func admissionPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        let lhsSequence = requestAdmissionSequences[lhs] ?? UInt64.max
        let rhsSequence = requestAdmissionSequences[rhs] ?? UInt64.max
        return lhsSequence == rhsSequence ? lhs < rhs : lhsSequence < rhsSequence
    }

    @discardableResult
    private func removePromptRow(_ requestID: String) -> Row? {
        promptOrder.removeAll { $0 == requestID }
        return activePrompt.removeValue(forKey: requestID)
    }

    /// SPEC-038 FR-CB2 (v0.3.36): the reason `request` may not join now, or
    /// nil when it fits under MLX's memory limit (or no limit is applied).
    /// Rows still prefilling have not allocated their KV yet, so their
    /// remaining initial footprint counts on top of MLX's active memory.
    private func mlxMemoryAdmissionRefusal(
        for request: ContinuousBatchSchedulerRequest,
        recomputeTokens: Int? = nil
    ) -> (sample: MLXMemoryAdmissionSample, requestedBytes: Int, pendingBytes: Int, pendingIncludesPrivacyRow: Bool,
          shared: SharedModelMemoryRules.RowDecision?)? {
        guard let sample = configuration.mlxMemoryAdmissionProbe.sample() else { return nil }
        // SPEC-001-R017: with several runtimes loaded, this model's own KV
        // bytes per token (the process sample holds the last-loaded model's).
        let memberID = sharedMemoryMemberID
        let perToken = memberID.flatMap { SharedModelMemoryBudget.shared.kvBytesPerTokenOverride(memberID: $0) }
            ?? sample.kvBytesPerToken
        // A parked row prefills its whole prefix again, cached tokens included.
        let requestedTokens = recomputeTokens.map { $0 + configuration.decodeHeadroomTokens }
            ?? ((try? initialReservation(for: request))?.initialCapacityTokens ?? 0) - request.cachedPromptTokens
        let requested = MLXMemoryBudget.kvBytes(tokens: requestedTokens, bytesPerToken: perToken)
        var pending = 0
        var pendingIncludesPrivacyRow = false
        for row in activePrompt.values {
            if !row.request.ingestProvenance.mayPersistRequestDerivedState { pendingIncludesPrivacyRow = true }
            let remaining = row.prefillTokens.count + configuration.decodeHeadroomTokens - row.prefillCursor
            let (sum, overflow) = pending.addingReportingOverflow(
                MLXMemoryBudget.kvBytes(tokens: remaining, bytesPerToken: perToken))
            pending = overflow ? Int.max : sum
        }
        let (total, overflow) = requested.addingReportingOverflow(pending)
        let legacyAdmits = MLXMemoryBudget.admits(
            activeBytes: sample.activeBytes, requestedBytes: overflow ? Int.max : total, limitBytes: sample.limitBytes)
        // SPEC-001-R017: the shared budget decides; with one runtime loaded
        // its decision is `legacyAdmits`.
        guard let memberID else {
            return legacyAdmits ? nil : (sample, requested, pending, pendingIncludesPrivacyRow, nil)
        }
        let shared = SharedModelMemoryBudget.shared.admitRow(
            memberID: memberID, legacyAdmits: legacyAdmits, limitBytes: sample.limitBytes,
            committedTokens: sharedMemoryCommittedTokens(), rowTokens: sharedMemoryRowTokens(request))
        return shared.admitted ? nil : (sample, requested, pending, pendingIncludesPrivacyRow, shared)
    }

    /// SPEC-001-R017: this scheduler's key in `SharedModelMemoryBudget`, the
    /// runtime's GPU turn participant. Nil for an injected memory probe
    /// (tests) and for backends without a participant.
    private var sharedMemoryMemberID: Int? {
        guard configuration.mlxMemoryAdmissionProbe == .system else { return nil }
        return backend.gpuTurnParticipant?.id
    }

    /// A row's KV growth bound: prompt plus output-token bound, at most the
    /// served context.
    private func sharedMemoryRowTokens(_ request: ContinuousBatchSchedulerRequest) -> Int {
        let (bound, overflow) = request.promptTokens.count.addingReportingOverflow(max(0, request.maxOutputTokens))
        return min(overflow ? Int.max : bound, configuration.maxRequestTokens)
    }

    /// The KV growth bound of every admitted row (prefilling or decoding).
    private func sharedMemoryCommittedTokens() -> Int {
        var total = 0
        for row in activePrompt.values { total = SharedModelMemoryRules.saturatingAdd(total, sharedMemoryRowTokens(row.request)) }
        for row in activeDecode.values { total = SharedModelMemoryRules.saturatingAdd(total, sharedMemoryRowTokens(row.request)) }
        for row in preemptedBuyerRows { total = SharedModelMemoryRules.saturatingAdd(total, sharedMemoryRowTokens(row.request)) }
        return total
    }

    private func reportSharedMemoryCommitment() {
        guard let memberID = sharedMemoryMemberID else { return }
        SharedModelMemoryBudget.shared.reportCommitted(memberID: memberID, tokens: sharedMemoryCommittedTokens())
    }

    /// SPEC-038 FR-CB2 (v0.3.36): every outstanding native-MTP round
    /// reservation, this one included, fits under MLX's memory limit on top
    /// of its active memory (true when no limit is applied). Rows reserving
    /// in one round have not allocated yet, so the sum counts, not one window.
    static func nativeMTPMLXMemoryLimitAdmits(reservedAfter: Int, sample: MLXMemoryAdmissionSample?) -> Bool {
        guard let sample else { return true }
        return MLXMemoryBudget.admits(
            activeBytes: sample.activeBytes, requestedBytes: reservedAfter, limitBytes: sample.limitBytes)
    }

    private func initialReservation(for request: ContinuousBatchSchedulerRequest) throws -> (
        initialCapacityTokens: Int,
        maxLogicalTokens: Int
    ) {
        let prompt = request.promptTokens.count
        let (promptPlusHeadroom, headroomOverflow) = prompt.addingReportingOverflow(configuration.decodeHeadroomTokens)
        let (promptPlusOutput, outputOverflow) = prompt.addingReportingOverflow(request.maxOutputTokens)
        guard !headroomOverflow, !outputOverflow else {
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_reservation_overflow")
        }
        // Admit at prompt + headroom so omitted max_tokens never serializes CB;
        // mid-decode or reattached-row extension pressure suspends and, on
        // deadlock, preempts deterministically instead of failing after output.
        let initialCapacity = configuration.maxActiveRows == 1
            ? promptPlusOutput
            : min(promptPlusHeadroom, promptPlusOutput)
        return (initialCapacity, promptPlusOutput)
    }

    private func validateDecodeOutputStructure(
        _ outcomes: [ContinuousBatchDecodeOutcome],
        expectedRequestIDs: [String]
    ) throws {
        var seen: Set<String> = []
        for outcome in outcomes {
            guard seen.insert(outcome.requestID).inserted else {
                throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_duplicate_decode_row")
            }
        }
        guard seen == Set(expectedRequestIDs) else {
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_decode_row_mismatch")
        }
    }

    private func validatePrefillOutputStructure(
        _ outputs: [ContinuousBatchPrefillOutput],
        expectedRequestIDs: [String]
    ) throws {
        var seen: Set<String> = []
        for output in outputs {
            guard seen.insert(output.requestID).inserted else {
                throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_duplicate_prefill_row")
            }
        }
        guard seen == Set(expectedRequestIDs) else {
            throw ContinuousBatchSchedulerError.requestFailed("continuous_batching_prefill_row_mismatch")
        }
    }

    private func matchingStopLength(_ tokens: [Int], stopSequences: [[Int]]) -> Int? {
        stopSequences
            .filter { !$0.isEmpty && $0.count <= tokens.count && Array(tokens.suffix($0.count)) == $0 }
            .map(\.count)
            .max()
    }

    private func validatedRetainedTokenCost(
        for request: ContinuousBatchSchedulerRequest
    ) -> Int? {
        guard request.maxOutputTokens <= configuration.maxRequestTokens else { return nil }
        let (contextTokens, contextOverflow) = request.promptTokens.count.addingReportingOverflow(
            request.maxOutputTokens
        )
        guard !contextOverflow, contextTokens <= configuration.maxRequestTokens else { return nil }
        var stopTokens = 0
        for sequence in request.stopTokenSequences {
            let (next, overflow) = stopTokens.addingReportingOverflow(sequence.count)
            guard !overflow, next <= configuration.maxTotalStopTokens else { return nil }
            stopTokens = next
        }
        let (retained, retainedOverflow) = request.promptTokens.count.addingReportingOverflow(stopTokens)
        guard !retainedOverflow else { return nil }
        return retained
    }

    private func queueHasCapacity(addingTokenCost tokenCost: Int) -> Bool {
        let queuedBuyers = waiting.filter { $0.localLease == nil }
        let (queuedCount, countOverflow) = queuedBuyers.count.addingReportingOverflow(
            pendingBindingChecks - pendingLocalBindingChecks
        )
        guard !countOverflow, queuedCount < configuration.queueLimit else { return false }
        var waitingTokens = 0
        for request in queuedBuyers {
            guard let cost = validatedRetainedTokenCost(for: request) else { return false }
            let (next, overflow) = waitingTokens.addingReportingOverflow(cost)
            guard !overflow else { return false }
            waitingTokens = next
        }
        let (withPending, pendingOverflow) = waitingTokens.addingReportingOverflow(
            pendingBindingTokenCount
        )
        guard !pendingOverflow else { return false }
        let (total, totalOverflow) = withPending.addingReportingOverflow(tokenCost)
        return !totalOverflow && total <= configuration.maxQueuedTokens
    }

    private func isPotentialStopPrefix(_ pending: [Int], stopSequences: [[Int]]) -> Bool {
        stopSequences.contains { sequence in
            pending.count <= sequence.count && Array(sequence.prefix(pending.count)) == pending
        }
    }

    private func localBindingsAreValid() async -> Bool {
        let allocatorBlockSize = await allocator.blockSizeTokens
        let allocatorMaxBlocks = await allocator.maxPhysicalBlocks
        let allocatorPoolEpoch = await allocator.poolEpoch
        return allocatorBlockSize == configuration.descriptor.blockSizeTokens
            && allocatorMaxBlocks == configuration.descriptor.maxPhysicalBlocks
            && allocatorPoolEpoch == configuration.descriptor.poolEpoch
            && configuration.snapshot.modelID == configuration.descriptor.modelID
            && configuration.snapshot.modelSHA256 == configuration.descriptor.modelSHA256
    }

    private func waitForAdmissionTurn(_ sequence: UInt64) async {
        precondition(sequence >= currentAdmissionSequence, "admission sequence cannot move backward")
        guard sequence != currentAdmissionSequence else { return }
        await withCheckedContinuation { continuation in
            precondition(admissionTurnWaiters[sequence] == nil, "admission sequence waiter must be unique")
            admissionTurnWaiters[sequence] = continuation
        }
    }

    private func finishAdmissionTurn(_ sequence: UInt64) {
        precondition(sequence == currentAdmissionSequence, "admission must advance in FCFS order")
        currentAdmissionSequence += 1
        admissionTurnWaiters.removeValue(forKey: currentAdmissionSequence)?.resume()
    }
}

/// Lab-only SPEC-048-R015 gated-cell evidence, taken from the scheduler's own
/// R007 in-flight gate decisions: rounds in which an admitted native row was
/// held at depth zero (riding the ordinary forward), and how each hold ended —
/// a later committed native round (depth restored, drafter caught up) or a
/// clean terminal while still held.
#if DEBUG || MACPROVIDER_LAB_HARNESS
/// Lab-only JOURNEY-NATIVE-MTP-SERVING step-05 fault injection. For rows whose
/// request ID starts with a configured prefix it replaces each drafter
/// proposal with a different token id (`id ^ 1`, in range for an even
/// vocabulary) so the target rejects it: on every round, or only on rounds
/// whose staged positions cross a paged-KV block boundary. The target stays
/// authoritative, so output must still match ordinary decode exactly.
final class NativeMTPLabProposalOverride: @unchecked Sendable {
    enum Mode: Sendable, Equatable {
        case everyRound
        /// Rounds whose staged positions cross a block boundary; with
        /// `includeBlockStart`, also rounds that start exactly on one, so a
        /// boundary an accepted round stepped over still gets a forced
        /// rejection (large blocks have few boundaries to hit).
        case blockBoundary(blockTokens: Int, includeBlockStart: Bool = false)
    }

    private let lock = NSLock()
    private let rules: [(prefix: String, mode: Mode)]
    private var overriddenRounds: [String: Int] = [:]

    init(rules: [(prefix: String, mode: Mode)]) {
        self.rules = rules
    }

    func apply(requestID: String, committedKVTokenCount: Int, proposals: [Int]) -> [Int] {
        guard let mode = rules.first(where: { requestID.hasPrefix($0.prefix) })?.mode else {
            return proposals
        }
        switch mode {
        case .everyRound:
            break
        case .blockBoundary(let blockTokens, let includeBlockStart):
            let first = committedKVTokenCount
            let last = committedKVTokenCount + proposals.count
            guard blockTokens > 0 else { return proposals }
            let crosses = first / blockTokens != last / blockTokens
            let startsOnBoundary = includeBlockStart && first > 0 && first % blockTokens == 0
            guard crosses || startsOnBoundary else { return proposals }
        }
        lock.lock()
        overriddenRounds[requestID, default: 0] += 1
        lock.unlock()
        return proposals.map { $0 ^ 1 }
    }

    func overriddenRounds(requestID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return overriddenRounds[requestID] ?? 0
    }
}
#endif

final class NativeMTPLoadGateRecorder: @unchecked Sendable {
    struct Summary: Sendable, Equatable {
        /// (round, row) pairs held at depth zero.
        var depthZeroRounds = 0
        /// Transitions of a row from native to held.
        var holdEpisodes = 0
        /// Holds ended by a committed native round.
        var depthRestorations = 0
        /// Holds ended by a stop/length terminal while still held.
        var heldFinishesClean = 0
        /// Holds that ended any other way, or have not ended.
        var heldUnresolved = 0
    }

    private struct RowState {
        var depthZeroRounds = 0
        var holdEpisodes = 0
        var depthRestorations = 0
        var held = false
        var terminal: ContinuousBatchSchedulerTerminalStatus?
        var heldAtTerminal = false
    }

    private let lock = NSLock()
    private var rows: [String: RowState] = [:]

    func recordHeldRound(requestIDs: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        for requestID in requestIDs {
            var row = rows[requestID] ?? RowState()
            if !row.held {
                row.held = true
                row.holdEpisodes += 1
            }
            row.depthZeroRounds += 1
            rows[requestID] = row
        }
    }

    func recordNativeRound(requestID: String) {
        lock.lock()
        defer { lock.unlock() }
        var row = rows[requestID] ?? RowState()
        if row.held {
            row.held = false
            row.depthRestorations += 1
        }
        rows[requestID] = row
    }

    func recordTerminal(requestID: String, status: ContinuousBatchSchedulerTerminalStatus) {
        lock.lock()
        defer { lock.unlock() }
        guard var row = rows[requestID], row.terminal == nil else { return }
        row.terminal = status
        row.heldAtTerminal = row.held
        rows[requestID] = row
    }

    func summary(requestIDs: Set<String>) -> Summary {
        lock.lock()
        defer { lock.unlock() }
        var summary = Summary()
        for requestID in requestIDs {
            guard let row = rows[requestID] else { continue }
            summary.depthZeroRounds += row.depthZeroRounds
            summary.holdEpisodes += row.holdEpisodes
            summary.depthRestorations += row.depthRestorations
            guard row.held else { continue }
            if row.heldAtTerminal, row.terminal == .stop || row.terminal == .length {
                summary.heldFinishesClean += 1
            } else {
                summary.heldUnresolved += 1
            }
        }
        return summary
    }
}

#if !DEBUG && !MACPROVIDER_LAB_HARNESS
extension ContinuousBatchScheduler {
    func installLabNativeMTPLoadGateRecorder(_ recorder: NativeMTPLoadGateRecorder?) {
        guard NativeMTPQualificationScope.permitsFixtureHooks else { return }
        labNativeMTPLoadGateRecorder = recorder
    }

    func installLabNativeMTPNumericalOracle(_ binding: NativeMTPLabNumericalOracle.Binding?) -> Bool {
        guard NativeMTPQualificationScope.permitsFixtureHooks else { return false }
        guard let pagedBackend = backend as? PagedKVSharedForwardBackend else { return false }
        pagedBackend.installLabNativeMTPNumericalOracle(binding)
        labNativeMTPNumericalOracle = binding
        return true
    }

    func installLabNativeMTPCommitTimingObserver(_ observer: NativeMTPLabCommittedTokenTimingObserver?) {
        guard NativeMTPQualificationScope.permitsFixtureHooks else { return }
        labNativeMTPCommitTimingObserver = observer
    }

    func installLabNativeMTPDecodeOutputCap(_ cap: NativeMTPLabDecodeOutputCap?) {
        guard NativeMTPQualificationScope.permitsFixtureHooks else { return }
        labNativeMTPDecodeOutputCap = cap
    }
}
#endif

#if !DEBUG && !MACPROVIDER_LAB_HARNESS
final class NativeMTPLabCommittedTokenTimingObserver: @unchecked Sendable {
    struct Event: Equatable, Sendable {
        let requestID: String
        let monotonicNanoseconds: UInt64
        /// Zero-based ordinal in the buyer-visible output token stream.
        let ordinal: Int
        /// Buyer-visible output token count after this commit is applied.
        let outputCount: Int
        var tokenID: Int? = nil
    }

    private let lock = NSLock()
    private var events: [Event] = []
    private let captureTokenIDs: Bool

    init(captureTokenIDs: Bool = false) {
        self.captureTokenIDs = captureTokenIDs
    }

    func record(requestID: String, ordinal: Int, outputCount: Int, tokenID: Int? = nil) {
        lock.lock()
        events.append(Event(
            requestID: requestID,
            monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
            ordinal: ordinal,
            outputCount: outputCount,
            tokenID: captureTokenIDs ? tokenID : nil
        ))
        lock.unlock()
    }

    func snapshot() -> [Event] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

final class NativeMTPLabDecodeOutputCap: @unchecked Sendable {
    private let lock = NSLock()
    private var capsByRequestID: [String: Int]

    init(capsByRequestID: [String: Int]) {
        self.capsByRequestID = capsByRequestID.mapValues { max(0, $0) }
    }

    func cap(requestID: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return capsByRequestID[requestID]
    }

    func setCap(_ cap: Int?, requestID: String) {
        lock.lock()
        if let cap {
            capsByRequestID[requestID] = max(0, cap)
        } else {
            capsByRequestID.removeValue(forKey: requestID)
        }
        lock.unlock()
    }
}

#endif
