import Foundation
import MacProviderCore
import MLX
import MLXLMCommon
import MLXVLM

// SPEC-048-R013 (0.1.51): the production continuous-batching decode path
// configuration — backend construction, compiled-decode mode, cache bridge,
// prefill grouping, decode row and lockstep bounds and text preparation —
// and the request-to-row mapping (sampler seed, temperature, top-p,
// penalties, native-MTP depth) with the model stop-token sets live in this
// file so `decode-path-manifest.json` covers them. Moved unchanged from
// ModelRuntime.swift.
extension ModelRuntime {
    /// The serve path's scheduler configuration, shared by initial load and
    /// every rebuild (warm swap, adoption), so the row cap always tracks the
    /// served context.
    nonisolated static func productionContinuousBatchSchedulerConfiguration(
        descriptor: PagedKVDescriptor,
        tuple: ContinuousBatchingRequestedTuple,
        maxBatch: Int,
        queueLimit: Int?,
        queueWaitTimeoutMS: Int?,
        prefillTokensPerIteration: Int?,
        maxContextTokens: Int,
        modelID: String,
        modelSHA256: String,
        weightsGeneration: Int,
        prefillStepSize: Int?,
        maxDecodeLockstepWindow: Int,
        nativeMTPRoundByteCapacity: Int?,
        nativeMTPStatusSink: NativeMTPStatusSink?,
        prefillGrouping: ContinuousBatchPrefillGroupingRule,
        promptChunkCeiling: Int = ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens,
        idlePrefillCohortChunkTokens: Int? = nil,
        allowsRaggedPrefillOffsets: Bool = false,
        nativeMTPPromptRowsJoinRaggedPrefill: Bool = false,
        nativeMTPDrafterPromptWindow: Int? = nil,
        maxDecodeRowsPerForward: Int = Int.max,
        referencePrefillStepSize: Int? = nil,
        serialPrefillStride: Bool = false,
        serialPrefillReservesLastToken: Bool = false,
        widePrefillChunkTokens: Int? = nil,
        prefillTimeShare: Bool = false,
        tokenDeliveryTaskLimit: Int = ContinuousBatchSchedulerConfiguration.productionTokenDeliveryTaskLimit,
        tokenDeliveryTimeoutNanoseconds: UInt64 = ContinuousBatchSchedulerConfiguration.productionTokenDeliveryTimeoutNanoseconds
    ) -> ContinuousBatchSchedulerConfiguration {
        // The family ceiling is the chunk unless the operator set
        // `prefill_step_size`, which may only lower it (SPEC-038 FR-CB2).
        // A row that reserves its last token follows the serial route's
        // step exactly (#2505), so an operator step is its chunk either way.
        let promptChunkTokens = serialPrefillReservesLastToken
            ? max(1, prefillStepSize ?? promptChunkCeiling)
            : min(max(1, prefillStepSize ?? promptChunkCeiling), promptChunkCeiling)
        return ContinuousBatchSchedulerConfiguration(
            descriptor: descriptor,
            tuple: tuple,
            moePromotionEvidenceAvailable: ContinuousBatchingPolicy.productionMoEPromotionEvidenceAvailable,
            maxActiveRows: maxBatch,
            queueLimit: queueLimit,
            decodeHeadroomTokens: ContinuousBatchSchedulerConfiguration.defaultDecodeHeadroomTokens,
            maxPrefillRowsPerIteration: min(
                maxBatch,
                ContinuousBatchSchedulerConfiguration.defaultPrefillRowsPerIteration
            ),
            prefillGrouping: prefillGrouping,
            maxPrefillTokensPerIteration: prefillTokensPerIteration
                ?? ContinuousBatchSchedulerConfiguration.defaultPrefillTokensPerIteration,
            maxPromptChunkTokens: promptChunkTokens,
            idlePrefillCohortChunkTokens: idlePrefillCohortChunkTokens,
            referencePrefillStepSize: referencePrefillStepSize,
            serialPrefillStride: serialPrefillStride,
            serialPrefillReservesLastToken: serialPrefillReservesLastToken,
            // At most two chunks per forward, so a lowered `prefill_step_size` also
            // lowers the wide forward's activation peak instead of packing more slices.
            widePrefillChunkTokens: widePrefillChunkTokens.map { min($0, 2 * promptChunkTokens) },
            prefillTimeShare: prefillTimeShare,
            allowsRaggedPrefillOffsets: allowsRaggedPrefillOffsets,
            nativeMTPPromptRowsJoinRaggedPrefill: nativeMTPPromptRowsJoinRaggedPrefill,
            nativeMTPDrafterPromptWindow: nativeMTPDrafterPromptWindow,
            tokenDeliveryBufferLimit: ContinuousBatchSchedulerConfiguration.productionTokenDeliveryBufferLimit,
            tokenDeliveryTaskLimit: tokenDeliveryTaskLimit,
            tokenDeliveryTimeoutNanoseconds: tokenDeliveryTimeoutNanoseconds,
            queueWaitTimeoutNanoseconds: Self.queueWaitTimeoutNanoseconds(queueWaitTimeoutMS),
            // The row cap is the served context, not the scheduler's
            // 131,072 test default: a 200k-context provider must batch
            // what its serial path accepts. `maxQueuedTokens` is lifted
            // to at least this by the configuration.
            maxRequestTokens: maxContextTokens,
            snapshot: ContinuousBatchSchedulerSnapshot(
                modelID: modelID,
                modelSHA256: modelSHA256,
                weightsGeneration: weightsGeneration
            ),
            maxDecodeLockstepWindow: maxDecodeLockstepWindow,
            maxDecodeStepsWhilePrefilling: decodeStepsWhilePrefilling(promptChunkTokens: promptChunkTokens),
            maxDecodeRowsPerForward: maxDecodeRowsPerForward,
            nativeMTPRoundByteCapacity: nativeMTPRoundByteCapacity,
            nativeMTPStatusSink: nativeMTPStatusSink
        )
    }

    /// CB prompt chunk ceiling of a `glm5_next` (pagedMLA) backend. Its rows
    /// prefill alone (8-token shared-forward cap), and a 512-token chunk
    /// starves the MoE matmuls: Studio M3 Ultra, GLM-5.3-Flash, 8k prompt,
    /// 224.0 prefill tok/s at 512 vs 308.7 at 2048 with 16/16 top-1 parity
    /// and 189 GB peak (#2100).
    static let pagedMLAPromptChunkTokens = 2_048

    /// Wide prefill bound of a `glm5_next` (pagedMLA) backend (#2451): with
    /// no row decoding, one forward covers up to this many tokens of a row's
    /// consecutive 2048-token balanced chunks, each an exact slice (the
    /// fork's `glm5NextPrefillSlicesKey`). The routed and shared experts and
    /// the dense MLPs (55-57% of GLM-5.3-Flash prefill on the M3 Ultra) then
    /// see twice the rows per expert; attention, KDA, the mHC and router
    /// fp32 GEMMs and the logits stay per chunk, so tokens are unchanged.
    static let pagedMLAWidePrefillTokens = 4_096

    /// The wide prefill bound for this backend's family, nil for every
    /// family whose model does not run prefill slices.
    nonisolated static func schedulerWidePrefillChunkTokens(
        backend: (any ContinuousBatchSchedulerBackend)?
    ) -> Int? {
        guard let backend = backend as? PagedKVSharedForwardBackend,
              backend.cacheKinds.contains(where: \.isPagedMLA)
        else { return nil }
        return pagedMLAWidePrefillTokens
    }

    /// SPEC-038 FR-CB2 decode time-share, wide-forward time bound and
    /// preparation hold (`ContinuousBatchSchedulerConfiguration.prefillTimeShare`):
    /// GLM pagedMLA only, the family they were measured on (2026-12-05 lab).
    nonisolated static func schedulerPrefillTimeShare(
        backend: (any ContinuousBatchSchedulerBackend)?
    ) -> Bool {
        guard let backend = backend as? PagedKVSharedForwardBackend else { return false }
        return backend.cacheKinds.contains(where: \.isPagedMLA)
    }

    /// CB prompt chunk ceiling of a hybrid Qwen MoE backend. M3 Ultra,
    /// Qwen3.6-35B-A3B, one request: TTFT 1.47 s at 512 vs 1.36 s at 2048
    /// with ~3k prompt tokens, 6.39 vs 5.67 s with ~12k; same text alone and
    /// under load. A decoding row waits about 0.8-1.2 s per chunk at prompts
    /// up to ~12k on that Mac (#2402).
    static let hybridQwenMoEPromptChunkTokens = 2_048

    /// The prompt chunk ceiling for this backend's family; every other
    /// family keeps `defaultPromptChunkTokens`.
    nonisolated static func schedulerPromptChunkCeiling(
        backend: (any ContinuousBatchSchedulerBackend)?
    ) -> Int {
        if backend is DeepseekV4ContinuousBatchBackend { return DeepseekV4ContinuousBatchBackend.prefillChunkTokens }
        if (backend as? PagedKVSharedForwardBackend)?.isHybridQwenMoE == true { return hybridQwenMoEPromptChunkTokens }
        guard let backend = backend as? PagedKVSharedForwardBackend,
              backend.cacheKinds.contains(where: \.isPagedMLA)
        else {
            return ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens
        }
        return pagedMLAPromptChunkTokens
    }

    /// The chunk the idle prefill cohort is sized by, or nil for the prompt
    /// chunk. A hybrid Qwen MoE backend sizes it by the 512-token default, so
    /// rows arriving together share at most the per-iteration budget (2048
    /// tokens by default) in one forward, the shape measured before its chunk
    /// rose (SPEC-038 FR-CB2, #2402); each row keeps its own chunks.
    nonisolated static func schedulerIdlePrefillCohortChunkTokens(
        backend: (any ContinuousBatchSchedulerBackend)?
    ) -> Int? {
        (backend as? PagedKVSharedForwardBackend)?.isHybridQwenMoE == true
            ? ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens : nil
    }

    /// The model is a hybrid Qwen mixture-of-experts model (Qwen3.5/3.6
    /// A3B): paged-KV family `qwen`, MoE dispatch and recurrent (gated-delta)
    /// layers. Non-hybrid Qwen MoE and dense Qwen are not measured at the
    /// 2048-token chunk and keep 512 (SPEC-038 FR-CB2, #2402).
    nonisolated static func promptChunkFamilyIsHybridQwenMoE(
        modelCapabilities: PagedKVRuntimeModelCapabilities,
        cacheKinds: [PagedKVSharedForwardBackend.CacheKind]
    ) -> Bool {
        modelCapabilities.modelFamily == "qwen" && modelCapabilities.requiresMoEDispatch
            && cacheKinds.contains(.recurrentMamba)
    }

    /// MiniMax M3 (`pagedIndexedKV`) and Qwen4-Exp (`pagedQwen4ExpKV`) rows,
    /// whose indexer selection depends on where a chunk starts, prefill in
    /// the serial path's stride
    /// so a continuous batch matches a serial run of each row token for token.
    nonisolated static func schedulerFollowsSerialPrefillStride(
        backend: (any ContinuousBatchSchedulerBackend)?
    ) -> Bool {
        guard let backend = backend as? PagedKVSharedForwardBackend else { return false }
        return backend.cacheKinds.contains(where: \.isPagedIndexedKV)
            || schedulerSerialPrefillReservesLastToken(backend: backend)
    }

    /// Inkling 2 (#2505): its serial `prepare` strides `prompt[..<n-1]` at
    /// the serve step and runs the last token as the first decode step, and
    /// its greedy tokens depend on that partition, so CB rows prefill on it.
    nonisolated static func schedulerSerialPrefillReservesLastToken(
        backend: (any ContinuousBatchSchedulerBackend)?
    ) -> Bool {
        (backend as? PagedKVSharedForwardBackend)?.recurrentStateLayout == .inkling2ConvTailFourSlot
    }

    /// Decode steps per hop while a prompt prefills, scaled with the chunk so
    /// active rows keep their decode steps per prefilled token: 8 at the
    /// 512-token chunk, 32 at 2048, which the scheduler caps at the lockstep
    /// window (16). Never below the default for a smaller chunk.
    nonisolated static func decodeStepsWhilePrefilling(promptChunkTokens: Int) -> Int {
        let steps = ContinuousBatchSchedulerConfiguration.defaultDecodeStepsWhilePrefilling
        return max(steps, steps * promptChunkTokens / ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens)
    }

    /// The decode row bound every scheduler is built with: the configured
    /// (device) bound capped by the backend's flattened-token bound
    /// (`glm5_next` pagedMLA: 8, SPEC-039 v0.1.19). Applied here, where every
    /// serve, lab and harness scheduler is built, so no construction path can
    /// configure a wider decode forward than its backend runs.
    nonisolated static func schedulerDecodeRowBound(
        configured: Int,
        backend: (any ContinuousBatchSchedulerBackend)?
    ) -> Int {
        let bound = backend is DeepseekV4ContinuousBatchBackend ? DeepseekV4ContinuousBatchBackend.maxDecodeRows : (backend as? PagedKVSharedForwardBackend)?.maxDecodeRowsPerForward
        guard let cap = bound, cap < configured else {
            return configured
        }
        FileHandle.standardError.write(Data(
            "event=continuous_batch_decode_row_bound max_decode_rows_per_forward=\(cap) device_bound=\(configured) reason=flattened_token_cap\n".utf8
        ))
        return cap
    }

    /// The scheduler may group a native prompt at a different offset only
    /// when the backend carries a family-specific shared-forward capability,
    /// or when its flattened-token bound already serializes grouped rows.
    nonisolated static func schedulerNativeMTPPromptRowsJoinRaggedPrefill(
        backend: (any ContinuousBatchSchedulerBackend)?,
        prefillGrouping: ContinuousBatchPrefillGroupingRule
    ) -> Bool {
        guard let backend = backend as? PagedKVSharedForwardBackend else { return false }
        return backend.nativeMTPPromptRowsJoinRaggedPrefill
            || PagedKVSharedForwardBackend.prefillsGroupedRowsAlone(
                cacheKinds: backend.cacheKinds,
                minimumGroupedChunkTokens: prefillGrouping.minimumGroupedChunkTokens
            )
    }

    static func makeContinuousBatchTextPreparationLane(
        container: ModelContainer?,
        admissionCapability: NativeMTPAdmissionCapability?,
        nativeVisionProfile: NativeVisionProfile?,
        cacheKinds: [PagedKVSharedForwardBackend.CacheKind]? = nil
    ) async -> ContinuousBatchTextPreparationLane? {
        guard continuousBatchTextPreparationEligible(
                familyAdapter: admissionCapability?.familyAdapter,
                nativeVisionProfile: nativeVisionProfile
              ),
              let container else {
            return nil
        }
        let resolvedCacheKinds: [PagedKVSharedForwardBackend.CacheKind]?
        if let cacheKinds {
            resolvedCacheKinds = cacheKinds
        } else {
            resolvedCacheKinds = await pagedKVCacheKinds(container: container)
        }
        guard let resolvedCacheKinds else { return nil }
        let processor = await container.processor
        let tokenizer = await container.tokenizer
        let configuration = await container.configuration
        let isPrismBonsai = await container.perform { context in
            ModelRuntime.isPrismBonsai(context.model)
        }
        return ContinuousBatchTextPreparationLane(
            processor: processor,
            tokenizer: tokenizer,
            configuration: configuration,
            hasRecurrentLayers: resolvedCacheKinds.contains(.recurrentMamba),
            isPrismBonsai: isPrismBonsai
        )
    }

    static func continuousBatchTextPreparationEligible(
        familyAdapter: String?,
        nativeVisionProfile: NativeVisionProfile?
    ) -> Bool {
        familyAdapter == "qwen3_5_mtp_v1" && nativeVisionProfile == nil
    }

    nonisolated static func pagedKVAttachDecisionLabel(_ decision: PagedKVAttachDecision) -> String {
        switch decision {
        case .disabled:
            return "disabled"
        case .attached:
            return "attached"
        case .fallback(let reason):
            return "fallback_\(reason.rawValue)"
        case .rejected(let reason):
            return "rejected_\(reason.rawValue)"
        }
    }

    nonisolated static func tupleDescriptorMismatchDetail(
        tuple: ContinuousBatchingRequestedTuple,
        descriptor: PagedKVDescriptor
    ) -> String {
        var diffs: [String] = []
        if descriptor.modelID != tuple.modelID {
            diffs.append("model_id(\(tuple.modelID)!=\(descriptor.modelID))")
        }
        if descriptor.modelSHA256 != tuple.modelSHA256 {
            diffs.append("model_sha256")
        }
        if descriptor.tokenizerSHA256 != tuple.tokenizerSHA256 {
            diffs.append("tokenizer_sha256")
        }
        if descriptor.chatTemplateSHA256 != tuple.chatTemplateSHA256 {
            diffs.append("chat_template_sha256")
        }
        if !descriptor.allowedCacheClasses.contains(tuple.cacheClass) {
            diffs.append("cache_class(\(tuple.cacheClass) not_in \(descriptor.allowedCacheClasses.joined(separator: ",")))")
        }
        if descriptor.kvDType != tuple.kvDType {
            diffs.append("kv_dtype(\(tuple.kvDType.rawValue)!=\(descriptor.kvDType.rawValue))")
        }
        if tuple.requiresMoE && !descriptor.supportsMoEDispatch {
            diffs.append("moe_dispatch_unsupported")
        }
        if descriptor.hardwareClass != tuple.hardwareClass {
            diffs.append("hardware_class")
        }
        if descriptor.metallibSHA256 != tuple.metallibSHA256 {
            diffs.append("metallib_sha256")
        }
        if descriptor.kernelIdentifier != tuple.kernelIdentifier {
            diffs.append("kernel_identifier")
        }
        if descriptor.parityLabel != tuple.parityLabel {
            diffs.append("parity_label")
        }
        if descriptor.poolEpoch != tuple.poolEpoch || descriptor.poolEpoch <= 0 || tuple.poolEpoch <= 0 {
            diffs.append("pool_epoch(\(tuple.poolEpoch)!=\(descriptor.poolEpoch))")
        }
        return diffs.isEmpty ? "invalid_empty_field" : diffs.joined(separator: ",")
    }

    nonisolated static func logContinuousBatchSchedulerUnavailable(
        reason: String,
        modelID: String?,
        detail: String? = nil
    ) {
        var line = "event=continuous_batch_scheduler action=unavailable reason=\(reason) model=\(modelID ?? "nil")"
        if let detail, !detail.isEmpty {
            line += " \(detail)"
        }
        line += "\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }

    nonisolated static func makeContinuousBatchScheduler(
        decision: PagedKVAttachDecision,
        tuple: ContinuousBatchingRequestedTuple?,
        backend: (any ContinuousBatchSchedulerBackend)?,
        maxBatch: Int,
        queueLimit: Int?,
        queueWaitTimeoutMS: Int?,
        prefillTokensPerIteration: Int?,
        maxContextTokens: Int,
        modelID: String?,
        modelSHA256: String?,
        weightsGeneration: Int,
        prefillStepSize: Int?,
        maxDecodeLockstepWindow: Int = ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
        nativeMTPRoundByteCapacity: Int? = nil,
        nativeMTPStatusSink: NativeMTPStatusSink? = nil,
        prefillGrouping: ContinuousBatchPrefillGroupingRule,
        maxDecodeRowsPerForward: Int = Int.max,
        replayAuthority: any ContinuousBatchSchedulerReplayAuthority,
        contiguousCacheBridge: PagedKVRuntimeContiguousCacheBridge? = nil,
        reclaimIdleRetainedPagedKV: ContinuousBatchScheduler.IdleRetainedPagedKVReclaimer? = nil
    ) -> ContinuousBatchScheduler? {
        // SPEC-038 FR-CB9: a serial-only process runs no scheduler, so no
        // batched row, CB self-check or native-MTP round can start in it.
        if let refusal = SmallMRoute.batchingRefusal(route: SmallMRoute.processRoute, entry: "continuous_batch_scheduler") {
            FileHandle.standardError.write(Data("event=small_m_route action=scheduler_refused detail=\"\(refusal)\"\n".utf8))
            return nil
        }
        guard case .attached(let descriptor) = decision else {
            Self.logContinuousBatchSchedulerUnavailable(
                reason: "paged_kv_not_attached",
                modelID: modelID,
                detail: "decision=\(Self.pagedKVAttachDecisionLabel(decision))"
            )
            return nil
        }
        guard let tuple else {
            Self.logContinuousBatchSchedulerUnavailable(reason: "requested_tuple_nil", modelID: modelID)
            return nil
        }
        guard let backend else {
            Self.logContinuousBatchSchedulerUnavailable(reason: "backend_nil", modelID: modelID)
            return nil
        }
        guard let modelID else {
            Self.logContinuousBatchSchedulerUnavailable(reason: "model_id_nil", modelID: nil)
            return nil
        }
        guard let modelSHA256 else {
            Self.logContinuousBatchSchedulerUnavailable(reason: "model_sha256_nil", modelID: modelID)
            return nil
        }
        guard tuple.isAdmitted(by: descriptor) else {
            Self.logContinuousBatchSchedulerUnavailable(
                reason: "tuple_not_admitted_by_descriptor",
                modelID: modelID,
                detail: "mismatch=\(Self.tupleDescriptorMismatchDetail(tuple: tuple, descriptor: descriptor))"
            )
            return nil
        }
        let allocator: PagedKVBlockAllocator
        do {
            allocator = try PagedKVBlockAllocator(
                blockSizeTokens: descriptor.blockSizeTokens,
                maxPhysicalBlocks: descriptor.maxPhysicalBlocks,
                contiguousCacheBridge: contiguousCacheBridge
            )
        } catch {
            Self.logContinuousBatchSchedulerUnavailable(
                reason: "block_allocator_init_failed",
                modelID: modelID,
                detail: "block_size=\(descriptor.blockSizeTokens) max_blocks=\(descriptor.maxPhysicalBlocks) error=\(String(describing: error))"
            )
            return nil
        }
        if let event = ContinuousBatchingPolicy.queueLimitClampEvent(configured: queueLimit, maxActiveRows: maxBatch) {
            FileHandle.standardError.write(Data("\(event) stage=scheduler\n".utf8))
        }
        return ContinuousBatchScheduler(
            configuration: productionContinuousBatchSchedulerConfiguration(
                descriptor: descriptor,
                tuple: tuple,
                maxBatch: maxBatch,
                queueLimit: queueLimit,
                queueWaitTimeoutMS: queueWaitTimeoutMS,
                prefillTokensPerIteration: prefillTokensPerIteration,
                maxContextTokens: maxContextTokens,
                modelID: modelID,
                modelSHA256: modelSHA256,
                weightsGeneration: weightsGeneration,
                prefillStepSize: prefillStepSize,
                maxDecodeLockstepWindow: maxDecodeLockstepWindow,
                nativeMTPRoundByteCapacity: nativeMTPRoundByteCapacity,
                nativeMTPStatusSink: nativeMTPStatusSink,
                prefillGrouping: prefillGrouping,
                promptChunkCeiling: schedulerPromptChunkCeiling(backend: backend),
                idlePrefillCohortChunkTokens: schedulerIdlePrefillCohortChunkTokens(backend: backend),
                allowsRaggedPrefillOffsets: (backend as? PagedKVSharedForwardBackend)?
                    .supportsRaggedPrefillOffsets ?? false,
                nativeMTPPromptRowsJoinRaggedPrefill: schedulerNativeMTPPromptRowsJoinRaggedPrefill(
                    backend: backend,
                    prefillGrouping: prefillGrouping
                ),
                nativeMTPDrafterPromptWindow: (backend as? PagedKVSharedForwardBackend)?
                    .nativeMTPDrafterPromptWindow,
                maxDecodeRowsPerForward: schedulerDecodeRowBound(configured: maxDecodeRowsPerForward, backend: backend),
                referencePrefillStepSize: backend is DeepseekV4ContinuousBatchBackend ? DeepseekV4ContinuousBatchBackend.prefillChunkTokens : nil,
                serialPrefillStride: schedulerFollowsSerialPrefillStride(backend: backend),
                serialPrefillReservesLastToken: schedulerSerialPrefillReservesLastToken(backend: backend),
                widePrefillChunkTokens: schedulerWidePrefillChunkTokens(backend: backend),
                prefillTimeShare: schedulerPrefillTimeShare(backend: backend)
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: replayAuthority,
            contiguousCacheBridge: contiguousCacheBridge,
            reclaimIdleRetainedPagedKV: reclaimIdleRetainedPagedKV
        )
    }

    static func makeContinuousBatchScheduler(
        decision: PagedKVAttachDecision,
        tuple: ContinuousBatchingRequestedTuple?,
        container: ModelContainer?,
        nativeMTPDrafterContainer: MTPDrafterContainer? = nil,
        nativeMTPAdmissionCapability: NativeMTPAdmissionCapability? = nil,
        backendOverride: (any ContinuousBatchSchedulerBackend)?,
        maxBatch: Int,
        queueLimit: Int?,
        queueWaitTimeoutMS: Int?,
        prefillTokensPerIteration: Int?,
        maxContextTokens: Int,
        modelID: String?,
        modelSHA256: String?,
        modelCapabilities: PagedKVRuntimeModelCapabilities = .init(
            modelFamily: "unknown", requiresMoEDispatch: false
        ),
        weightsGeneration: Int,
        kvBitsOverride: Int?,
        prefillStepSize: Int?,
        nativeMTPStatusSink: NativeMTPStatusSink? = nil,
        replayAuthority: any ContinuousBatchSchedulerReplayAuthority,
        cachedTurns: Bool,
        gpuTurnParticipant: GPUTurnParticipant? = nil,
        reclaimIdleRetainedPagedKV: ContinuousBatchScheduler.IdleRetainedPagedKVReclaimer? = nil
    ) async -> ContinuousBatchScheduler? {
        // SPEC-048 (0.1.140): `inkling2_dspark_v1` serves native MTP both on
        // the serial iterator (when CB is off) and on continuous-batch rows
        // (when CB is on). Attach its drafter to the shared-forward backend
        // and enforce signed round-byte capacity for every adapter.
        let schedulerNativeMTPDrafterContainer = nativeMTPDrafterContainer
        let schedulerNativeMTPFamilyAdapter = nativeMTPAdmissionCapability?.familyAdapter
        let nativeMTPRoundByteCapacity: Int?
        if schedulerNativeMTPDrafterContainer != nil {
            guard let capacity = Self.nativeMTPRoundByteCapacity(from: nativeMTPAdmissionCapability) else {
                Self.logContinuousBatchSchedulerUnavailable(
                    reason: "native_mtp_round_byte_capacity_unavailable",
                    modelID: modelID,
                    detail: "family_adapter=\(nativeMTPAdmissionCapability?.familyAdapter ?? "nil") qualified_slots=\(nativeMTPAdmissionCapability?.qualifiedSlots ?? 0) max_depth=\(nativeMTPAdmissionCapability?.maxProposalDepth ?? 0)"
                )
                return nil
            }
            nativeMTPRoundByteCapacity = capacity
        } else {
            nativeMTPRoundByteCapacity = nil
        }
        if let backendOverride {
            return makeContinuousBatchScheduler(
                decision: decision,
                tuple: tuple,
                backend: backendOverride,
                maxBatch: maxBatch,
                queueLimit: queueLimit,
                queueWaitTimeoutMS: queueWaitTimeoutMS,
                prefillTokensPerIteration: prefillTokensPerIteration,
                maxContextTokens: maxContextTokens,
                modelID: modelID,
                modelSHA256: modelSHA256,
                weightsGeneration: weightsGeneration,
                prefillStepSize: prefillStepSize,
                maxDecodeLockstepWindow: decodeLockstepWindow(backendOverride: backendOverride),
                nativeMTPRoundByteCapacity: nativeMTPRoundByteCapacity,
                nativeMTPStatusSink: nativeMTPStatusSink,
                // Test backends run no MLX kernels.
                prefillGrouping: .unconstrained,
                replayAuthority: replayAuthority,
                reclaimIdleRetainedPagedKV: reclaimIdleRetainedPagedKV
            )
        }
        guard case .attached(let descriptor) = decision else {
            Self.logContinuousBatchSchedulerUnavailable(
                reason: "paged_kv_not_attached",
                modelID: modelID,
                detail: "decision=\(Self.pagedKVAttachDecisionLabel(decision))"
            )
            return nil
        }
        guard let container else {
            Self.logContinuousBatchSchedulerUnavailable(reason: "container_nil", modelID: modelID)
            return nil
        }
        guard let cacheKinds = await pagedKVCacheKinds(container: container) else {
            Self.logContinuousBatchSchedulerUnavailable(reason: "paged_kv_cache_kinds_unavailable", modelID: modelID)
            return nil
        }
        if cacheKinds.contains(where: \.isDeepseekV4Pool) {
            return makeContinuousBatchScheduler(
                decision: decision, tuple: tuple,
                backend: DeepseekV4ContinuousBatchBackend(
                    container: container, nativeMTPDrafterContainer: schedulerNativeMTPDrafterContainer,
                    gpuTurnParticipant: gpuTurnParticipant
                ),
                maxBatch: maxBatch, queueLimit: queueLimit, queueWaitTimeoutMS: queueWaitTimeoutMS,
                prefillTokensPerIteration: prefillTokensPerIteration, maxContextTokens: maxContextTokens,
                modelID: modelID, modelSHA256: modelSHA256, weightsGeneration: weightsGeneration,
                prefillStepSize: 2048, maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
                nativeMTPRoundByteCapacity: nativeMTPRoundByteCapacity, nativeMTPStatusSink: nativeMTPStatusSink,
                prefillGrouping: .unconstrained, maxDecodeRowsPerForward: min(8, continuousBatchDecodeRowBound(cacheKinds: cacheKinds)),
                replayAuthority: replayAuthority,
                reclaimIdleRetainedPagedKV: reclaimIdleRetainedPagedKV
            )
        }
        // A hybrid (Qwen3.6) row retains its paged KV only when cached-turn
        // batching is on (SPEC-038 AC-26): the next turn then restores the
        // recurrent layers from a checkpoint. Off, a keyed hybrid row keeps the
        // serial-format materialize at terminal instead.
        let isHybrid = cacheKinds.contains(.recurrentMamba)
        let contiguousCacheBridge = !modelCapabilities.supportsContiguousCacheMaterialization || (isHybrid && !cachedTurns)
            ? nil : PagedKVRuntimeContiguousCacheBridge()
        let maxDecodeLockstepWindow = servePathDecodeLockstepWindow(cacheKinds: cacheKinds)
        let prefillGrouping = await continuousBatchPrefillGrouping(container: container, modelID: modelID)
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        PagedKVLabTrace.emit("config_backend", [
            "model_id": modelID ?? "", "model_family": modelCapabilities.modelFamily,
            "cache_kinds": cacheKinds.map { String(describing: $0) }, "hybrid": isHybrid,
            "contiguous_bridge": contiguousCacheBridge != nil, "cached_turns": cachedTurns,
            "lockstep_window": maxDecodeLockstepWindow, "max_batch": maxBatch,
            "decode_row_bound": continuousBatchDecodeRowBound(cacheKinds: cacheKinds),
        ])
        #endif
        return makeContinuousBatchScheduler(
            decision: decision,
            tuple: tuple,
            backend: PagedKVSharedForwardBackend(
                container: container,
                descriptor: descriptor,
                layerCount: cacheKinds.count,
                cacheKinds: cacheKinds,
                recurrentStateLayout: modelCapabilities.recurrentStateLayout,
                contiguousCacheBridge: contiguousCacheBridge,
                // Off on the serve path. A replayed `MLX.compile` step never
                // re-runs `KVCacheSimple.update`'s Swift offset/grow logic, so
                // every step after the trace writes the same KV slot at the
                // same RoPE position: greedy rows loop on the prompt within a
                // few tokens and fail `continuous_batching_invalid_cache_layout`
                // once the traced buffer (seed + 256) is full. Measured on
                // Studio 2026-09-24: signed 176, 181 and main all degenerate
                // with this on and are coherent with it off. Applies to
                // hybrid (Qwen3.6) and KV-only layouts alike.
                compiledDecode: false,
                drafterContainer: schedulerNativeMTPDrafterContainer,
                nativeMTPFamilyAdapter: schedulerNativeMTPFamilyAdapter,
                gpuTurnParticipant: gpuTurnParticipant,
                isHybridQwenMoE: promptChunkFamilyIsHybridQwenMoE(
                    modelCapabilities: modelCapabilities, cacheKinds: cacheKinds
                )
            ),
            maxBatch: maxBatch,
            queueLimit: queueLimit,
            queueWaitTimeoutMS: queueWaitTimeoutMS,
            prefillTokensPerIteration: prefillTokensPerIteration,
            maxContextTokens: maxContextTokens,
            modelID: modelID,
            modelSHA256: modelSHA256,
            weightsGeneration: weightsGeneration,
            prefillStepSize: prefillStepSize,
            maxDecodeLockstepWindow: maxDecodeLockstepWindow,
            nativeMTPRoundByteCapacity: nativeMTPRoundByteCapacity,
            nativeMTPStatusSink: nativeMTPStatusSink,
            prefillGrouping: prefillGrouping,
            maxDecodeRowsPerForward: continuousBatchDecodeRowBound(cacheKinds: cacheKinds),
            replayAuthority: replayAuthority,
            contiguousCacheBridge: contiguousCacheBridge,
            reclaimIdleRetainedPagedKV: reclaimIdleRetainedPagedKV
        )
    }

    /// The runtime identity the FR-CB10 self-check result is stored under:
    /// the MLX pin plus this build's row-isolation policy (SPEC-038 FR-CB2
    /// v0.3.17: per-row attention routes and the decode and verify forward
    /// bounds of this device) and the FR-CB10 probe version and route
    /// boundary (v0.3.19; with the decode window they fix the probe prompts
    /// and completion length, so stored lone outputs always match them). A
    /// result measured before the policy, at other bounds or by an older
    /// probe matches no live key, so the check re-runs; an earlier grant
    /// carries the Mac through the re-run as for an MLX pin change.
    static var continuousBatchingSelfCheckRuntimeBuild: String {
        continuousBatchingSelfCheckRuntimeBuild(forwardBound: PagedKVSharedForwardBackend.deviceVerifyTokenBound)
    }

    /// A backend with a flattened-token cap (`glm5_next`) keys on the bound
    /// it actually serves under plus the cap itself, so a grant measured
    /// under one bound never survives a change to it.
    /// SPEC-038 FR-CB9/FR-CB10: a stock order process measures other
    /// kernels and compares 3+-row widths with another reference, so its key
    /// carries the route; every row-invariant key is unchanged.
    /// A hybrid Qwen MoE backend prefilling above 512-token chunks keys on
    /// its chunk (`promptChunkTokens`, v0.3.59), so a grant measured at 512
    /// re-runs the probes; every other key is unchanged.
    static func continuousBatchingSelfCheckRuntimeBuild(
        forwardBound deviceBound: Int,
        routeKeyBoundary: Int = ContinuousBatchingSelfCheck.deviceRouteKeyBoundary,
        forwardTokenCap: Int? = nil,
        smallMRoute: SmallMRoute = .rowInvariant,
        promptChunkTokens: Int? = nil
    ) -> String {
        let bound = min(deviceBound, forwardTokenCap ?? Int.max)
        let cap = forwardTokenCap.map { "+flat\($0)" } ?? ""
        let chunk = promptChunkTokens.map { "+chunk\($0)" } ?? ""
        // Every family measures the same decode-only gain (#2548 item 1), so
        // one probe version serves every key.
        return "\(ContinuousBatchingSelfCheckKey.currentRuntimeBuild)+cb-isolation-v1/decode\(bound)/verify\(bound)"
            + "+\(ContinuousBatchingSelfCheck.probeVersion)/route\(routeKeyBoundary)" + cap
            + (smallMRoute == .stockOrder ? "+small_m_stock_order" : "") + chunk
    }

    /// Metal architecture name as MLX core reads it (`MLX_METAL_GPU_ARCH`
    /// overrides the device's own).
    static func metalArchitectureForQuantizedRoutes() -> String {
        if let override = ProcessInfo.processInfo.environment["MLX_METAL_GPU_ARCH"], !override.isEmpty {
            return override
        }
        return GPU.deviceInfo().architecture
    }

    /// The decode row bound for this device (`ContinuousBatchDecodeRouteBound`).
    /// The decode row bound for this device, further capped by the backend's
    /// flattened-token bound for `cacheKinds` (`glm5_next`: 8, SPEC-039
    /// v0.1.19), so the logged bound is the one the scheduler splits by.
    static func continuousBatchDecodeRowBound(cacheKinds: [PagedKVSharedForwardBackend.CacheKind]?) -> Int {
        let deviceBound = continuousBatchDecodeRowBound()
        let bound = effectiveDecodeRowBound(deviceBound: deviceBound, cacheKinds: cacheKinds)
        if bound != deviceBound {
            FileHandle.standardError.write(Data(
                "event=continuous_batch_decode_row_bound max_decode_rows_per_forward=\(bound) device_bound=\(deviceBound) reason=flattened_token_cap\n".utf8
            ))
        }
        return bound
    }

    static func effectiveDecodeRowBound(deviceBound: Int, cacheKinds: [PagedKVSharedForwardBackend.CacheKind]?) -> Int {
        guard let cacheKinds, let cap = PagedKVSharedForwardBackend.maxFlattenedTokensPerForward(cacheKinds: cacheKinds) else {
            return deviceBound
        }
        return min(deviceBound, cap)
    }

    static func continuousBatchDecodeRowBound() -> Int {
        let architecture = metalArchitectureForQuantizedRoutes()
        let deviceBound = ContinuousBatchDecodeRouteBound.maxDecodeRowsPerForward(architecture: architecture)
        #if MACPROVIDER_LAB_HARNESS
        // Lab measurement only: capped vs uncapped decode forwards.
        let bound = ProcessInfo.processInfo.environment["MACPROVIDER_LAB_DECODE_ROW_BOUND"]
            .flatMap { Int($0) }
            .flatMap { $0 >= 1 ? $0 : nil } ?? deviceBound
        #else
        let bound = deviceBound
        #endif
        FileHandle.standardError.write(Data(
            "event=continuous_batch_decode_row_bound max_decode_rows_per_forward=\(bound)\n".utf8
        ))
        return bound
    }

    /// The loaded model's prefill grouping rule, from its own `config.json`.
    /// A container not loaded from a local directory has no readable
    /// configuration and fails safe to `.ungrouped`.
    static func continuousBatchPrefillGrouping(
        container: ModelContainer,
        modelID: String?
    ) async -> ContinuousBatchPrefillGroupingRule {
        guard case .directory(let directory) = await container.configuration.id else {
            return .ungrouped
        }
        let configData = try? Data(contentsOf: directory.appendingPathComponent("config.json"))
        let rule = ContinuousBatchPrefillGroupingRule.fromModelConfiguration(configData, modelID: modelID)
        let bound = rule.minimumGroupedChunkTokens == Int.max ? "none" : String(rule.minimumGroupedChunkTokens)
        FileHandle.standardError.write(Data(
            "event=continuous_batch_prefill_grouping min_grouped_chunk_tokens=\(bound)\n".utf8
        ))
        return rule
    }

    /// Every cache layout, hybrid (recurrent + attention) included, decodes
    /// in the 16-step window (SPEC-038 FR-CB2). Hybrid recurrent state is
    /// packed once per window, advances one token per step inside it, and is
    /// split back to rows at the window end; a row that stops mid-window keeps
    /// recurrent checkpoints at its stop boundary. Exactness against one-step
    /// windows: `HybridDecodeWindowExactnessTests` (tiny Qwen3.5, prompts past
    /// the 512-token chunk) and `msb-throughput --scenario hybrid-window` on
    /// the served artifact.
    nonisolated static func servePathDecodeLockstepWindow(
        cacheKinds: [PagedKVSharedForwardBackend.CacheKind]
    ) -> Int {
        #if MACPROVIDER_LAB_HARNESS
        // Lab A/B measurement only (#1906): a smaller hybrid window, down to 1.
        if cacheKinds.contains(.recurrentMamba),
           let raw = ProcessInfo.processInfo.environment["MACPROVIDER_LAB_HYBRID_DECODE_WINDOW"],
           let window = Int(raw), window >= 1 {
            return min(window, ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow)
        }
        #endif
        return ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow
    }

    /// An injected real paged-KV backend (native-MTP bench / hardware E2E)
    /// must decode in the serve path's windows, or its stream cadence and
    /// throughput are not production's. Scripted test backends keep the
    /// default window.
    nonisolated static func decodeLockstepWindow(
        backendOverride: any ContinuousBatchSchedulerBackend
    ) -> Int {
        if backendOverride is DeepseekV4ContinuousBatchBackend { return 1 }
        guard let paged = backendOverride as? PagedKVSharedForwardBackend else {
            return ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow
        }
        return servePathDecodeLockstepWindow(cacheKinds: paged.cacheKinds)
    }

    /// The single relay-request to scheduler-row mapping used by both live
    /// inference and the durable-replay fixture. Keeping stable identity,
    /// sampling inputs, and conversation identity here makes the fixture fail
    /// if the production mapping changes.
    static func continuousBatchSubmission(
        for request: ChatCompletionRequest,
        promptTokens: [Int],
        maxOutputTokens: Int,
        stopTokenSequences: [[Int]] = [],
        modelStopTokenIDs: [Int] = [],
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
        serialToolStopObserver: ContinuousBatchCanonicalStopObserver? = nil,
        grammarConstraint: GrammarConstraintState? = nil,
        nativeMTPAdmission: NativeMTPRuntimeAdmission? = nil,
        smallMRoute: SmallMRoute? = nil,
        reasoningLoopGuard: ReasoningLoopGuard? = nil
    ) throws -> ContinuousBatchSubmission {
        guard let requestID = schedulerRequestID(for: request) else {
            throw attachedPagedKVUnavailableError(
                code: ContinuousBatchingUnsupportedReason.stableRequestIDUnavailable.apiCode
            )
        }
        let schedulerAdmission = nativeMTPAdmission
        let schedulerSmallMRoute = smallMRoute
        return ContinuousBatchSubmission(
            requestID: requestID,
            schedulerRequest: ContinuousBatchSchedulerRequest(
                id: requestID,
                conversationKey: request.conversationKey ?? "",
                promptTokens: promptTokens,
                maxOutputTokens: maxOutputTokens,
                stopTokenSequences: stopTokenSequences,
                modelStopTokenIDs: modelStopTokenIDs,
                samplerSeed: ContinuousBatchRowSampler.requestSeed(requestID: requestID),
                temperature: request.temperature,
                topP: request.topP,
                presencePenalty: request.presencePenalty,
                frequencyPenalty: request.frequencyPenalty,
                cachedPromptTokens: cachedPromptTokens,
                retainedPagedKVSequence: retainedPagedKVSequence,
                recurrentCheckpointPositions: recurrentCheckpointPositions,
                modelHasRecurrentLayers: modelHasRecurrentLayers,
                promptSnapshotTokenCount: promptSnapshotTokenCount,
                retainedRecurrentCheckpoints: retainedRecurrentCheckpoints,
                promptSnapshotCache: promptSnapshotCache,
                retainedNativeMTPDrafter: retainedNativeMTPDrafter,
                promptSnapshotHandoff: promptSnapshotHandoff,
                publishesPromptSnapshotOnly: publishesPromptSnapshotOnly,
                promptResumeBoundaries: promptResumeBoundaries,
                grammarConstraint: grammarConstraint,
                serialToolStopObserver: serialToolStopObserver,
                decodePath: schedulerAdmission?.effectivePath ?? .ordinary,
                nativeMTPMaximumProposalDepth: schedulerAdmission?.initialProposalDepth ?? 0,
                nativeMTPCompleteWindowBytesByDepth: schedulerAdmission?.completeWindowBytesByDepth ?? [],
                nativeMTPFamilyAdapter: schedulerAdmission?.familyAdapter,
                nativeMTPMaximumActiveRows: schedulerAdmission?.maximumNativeActiveRows ?? 0,
                nativeMTPTupleFence: schedulerAdmission?.tupleFence,
                nativeMTPAdaptationConfig: schedulerAdmission?.adaptationConfig,
                ingestProvenance: request.ingestProvenance,
                smallMRoute: schedulerSmallMRoute,
                localLease: LocalPreemptionLease.current,
                reasoningLoopGuard: reasoningLoopGuard
            )
        )
    }

    /// Stop sequences for a batched row: the model's end-of-generation
    /// tokens plus the buyer's `stop` strings. The scheduler stops a row only
    /// on these, so omitting the model EOS set made every batched row run to
    /// `max_tokens` and emit text past the end of the answer, where the serial
    /// path stops on `generationStopTokenIDs`.
    static func continuousBatchStopTokenSequences(
        requestStops: [String],
        context: ModelContext
    ) -> [[Int]] {
        continuousBatchStopTokenSequences(
            requestStops: requestStops,
            modelStopTokenIDs: generationStopTokenIDs(for: context),
            tokenizer: context.tokenizer
        )
    }

    static func continuousBatchStopTokenSequences(
        requestStops: [String],
        modelStopTokenIDs: Set<Int>,
        tokenizer: any MLXLMCommon.Tokenizer
    ) -> [[Int]] {
        let modelStops = modelStopTokenIDs.sorted().map { [$0] }
        let buyerStops = requestStops.map {
            tokenizer.encode(text: $0, addSpecialTokens: false)
        }.filter { !$0.isEmpty }
        return modelStops + buyerStops
    }

    static func droppingTrailingModelStop(
        _ generatedTokens: [Int],
        terminalStatus: ContinuousBatchSchedulerTerminalStatus,
        modelStopTokenIDs: Set<Int>
    ) -> [Int] {
        guard terminalStatus == .stop,
              let last = generatedTokens.last,
              modelStopTokenIDs.contains(last) else {
            return generatedTokens
        }
        return Array(generatedTokens.dropLast())
    }

    static func generationStopTokenIDs(for context: ModelContext) -> Set<Int> {
        var stopTokenIDs = context.configuration.eosTokenIds
        let tokenizer = context.tokenizer
        if let eosTokenID = tokenizer.eosTokenId {
            stopTokenIDs.insert(eosTokenID)
        }
        for token in context.configuration.extraEOSTokens {
            if let tokenID = tokenizer.convertTokenToId(token) {
                stopTokenIDs.insert(tokenID)
            }
        }
        return stopTokenIDs
    }

    static func generationStopTokenIDs(
        configuration: ModelConfiguration,
        tokenizer: any MLXLMCommon.Tokenizer
    ) -> Set<Int> {
        var stopTokenIDs = configuration.eosTokenIds
        if let eosTokenID = tokenizer.eosTokenId {
            stopTokenIDs.insert(eosTokenID)
        }
        for token in configuration.extraEOSTokens {
            if let tokenID = tokenizer.convertTokenToId(token) {
                stopTokenIDs.insert(tokenID)
            }
        }
        return stopTokenIDs
    }
}
