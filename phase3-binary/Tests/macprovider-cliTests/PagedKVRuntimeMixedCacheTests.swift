import Foundation
import MLX
import MLXLMCommon
import MLXNN
@testable import MacProviderCore
@testable import MacProviderCLILib
import XCTest

final class PagedKVRuntimeMixedCacheTests: XCTestCase {
    private static var hasMetallib: Bool {
        let bundle = Bundle(for: PagedKVRuntimeMixedCacheTests.self)
        return PagedKVMetallibGate.defaultMetallibExists(
            bundleURL: bundle.resourceURL,
            executableURL: bundle.executableURL
        ) || PagedKVMetallibGate.defaultMetallibExists()
    }

    /// Every MLX evaluation of the native-MTP round runs under the backend's
    /// target container lock, the lock every forward takes. A helper that
    /// evaluates (drafter state, lab digests) fails closed outside it.
    func testNativeMTPHelpersRequireTheTargetLock() async throws {
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "zai-org/glm-5.3-flash"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 256,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedMLA(kpool: 4)]
        )
        XCTAssertThrowsError(try backend.requireTargetLockHeld("test")) { error in
            XCTAssertEqual(error as? ContinuousBatchSchedulerError, .unsupported("native_mtp_target_lock_not_held"))
        }
        let held: Bool = try await backend.withTargetLockForTest {
            (try? backend.requireTargetLockHeld("test")) != nil
        }
        XCTAssertTrue(held)
        XCTAssertThrowsError(try backend.requireTargetLockHeld("test"), "released after the perform")

        // Every MLX-evaluating native-MTP helper checks it, and the lab digest
        // loop runs inside the target perform.
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/macprovider-cli/PagedKVRuntimeBridge.swift"),
            encoding: .utf8
        )
        for site in [
            "seed_drafter_from_prefill", "prepare_drafter_state", "advance_drafter_prompt_chunk",
            "flush_drafter_columns", "advance_drafters", "lab_recompute_drafter_digest",
            "row_target_cache_digest", "drafter_digest", "lab_record_committed_prefix",
        ] {
            XCTAssertTrue(source.contains("try requireTargetLockHeld(\"\(site)\")"), site)
        }
        XCTAssertTrue(source.contains("let digest = try self.nativeMTPStateDigest(requestID: requestID, transaction: nil)"))
        XCTAssertFalse(source.contains("            let digest = try nativeMTPStateDigest(requestID: requestID, transaction: nil)"))
    }

    /// Every scheduler is built with the backend's flattened-token bound:
    /// an injected glm5_next (pagedMLA) backend, as the native-MTP harnesses
    /// build, decodes at most 8 rows per forward whatever the device bound;
    /// a backend without the cap keeps the configured bound.
    func testSchedulerDecodeRowBoundTakesTheBackendFlattenedTokenCap() {
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "zai-org/glm-5.3-flash"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let glm = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 256,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedMLA(kpool: 4)]
        )
        let qwen = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 32,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        XCTAssertEqual(ModelRuntime.schedulerDecodeRowBound(configured: 11, backend: glm), 8)
        XCTAssertEqual(ModelRuntime.schedulerDecodeRowBound(configured: 4, backend: glm), 4)
        XCTAssertEqual(ModelRuntime.schedulerDecodeRowBound(configured: 11, backend: qwen), 11)
        XCTAssertEqual(ModelRuntime.schedulerDecodeRowBound(configured: 11, backend: nil), 11)
    }

    /// Only a MiniMax M3 (pagedIndexedKV) backend prefills in the serial
    /// path's stride; every other backend keeps balanced chunks.
    func testSchedulerFollowsSerialPrefillStrideOnlyForIndexedKVBackends() {
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "minimaxai/minimax-m3.1-flash"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        func backend(_ kinds: [PagedKVSharedForwardBackend.CacheKind]) -> PagedKVSharedForwardBackend {
            PagedKVSharedForwardBackend(
                container: container,
                blockSizeTokens: 256,
                maxPhysicalBlocks: 16,
                poolEpoch: 1,
                layerCount: kinds.count,
                cacheKinds: kinds
            )
        }
        XCTAssertTrue(ModelRuntime.schedulerFollowsSerialPrefillStride(backend: backend([.pagedIndexedKV, .pagedIndexedKV])))
        XCTAssertFalse(ModelRuntime.schedulerFollowsSerialPrefillStride(backend: backend([.pagedAttention, .pagedAttention])))
        XCTAssertFalse(ModelRuntime.schedulerFollowsSerialPrefillStride(backend: backend([.recurrentMamba, .pagedMLA(kpool: 4)])))
        XCTAssertFalse(ModelRuntime.schedulerFollowsSerialPrefillStride(backend: nil))
    }

    /// #2100: a glm5_next (pagedMLA) backend takes the 2048-token CB prompt
    /// chunk ceiling, and so does a hybrid Qwen MoE backend (#2402, SPEC-038
    /// FR-CB2), whose idle prefill cohort keeps the 512-sized shape; every
    /// other backend, dense Qwen included, keeps the 512-token default.
    func testSchedulerPromptChunkCeilingIsPerFamily() {
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "zai-org/glm-5.3-flash"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let glm = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 256,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedMLA(kpool: 4)]
        )
        let qwen = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 32,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let hybridQwenMoE = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 32,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention],
            isHybridQwenMoE: true
        )
        XCTAssertEqual(ModelRuntime.schedulerPromptChunkCeiling(backend: glm), 2_048)
        XCTAssertEqual(ModelRuntime.schedulerPromptChunkCeiling(backend: qwen), 512)
        XCTAssertEqual(ModelRuntime.schedulerPromptChunkCeiling(backend: hybridQwenMoE), 2_048)
        XCTAssertEqual(ModelRuntime.schedulerPromptChunkCeiling(backend: nil), 512)
        XCTAssertNil(ModelRuntime.schedulerIdlePrefillCohortChunkTokens(backend: glm))
        XCTAssertNil(ModelRuntime.schedulerIdlePrefillCohortChunkTokens(backend: qwen))
        XCTAssertEqual(ModelRuntime.schedulerIdlePrefillCohortChunkTokens(backend: hybridQwenMoE), 512)
        XCTAssertNil(ModelRuntime.schedulerIdlePrefillCohortChunkTokens(backend: nil))
        XCTAssertEqual(ModelRuntime.schedulerWidePrefillChunkTokens(backend: glm), 4_096)
        XCTAssertNil(ModelRuntime.schedulerWidePrefillChunkTokens(backend: qwen))
        XCTAssertNil(ModelRuntime.schedulerWidePrefillChunkTokens(backend: hybridQwenMoE))
        XCTAssertNil(ModelRuntime.schedulerWidePrefillChunkTokens(backend: nil))
    }

    /// #2402 serve and native-MTP hardware wiring: only the hybrid Qwen MoE
    /// shape (family qwen, MoE dispatch, recurrent layers) that the lab
    /// measured takes the 2048-token chunk; dense Qwen, non-hybrid Qwen MoE
    /// (Qwen3-30B-A3B) and glm5_next do not set the flag.
    func testPromptChunkFamilyIsHybridQwenMoEOnlyForTheMeasuredShape() {
        let hybrid: [PagedKVSharedForwardBackend.CacheKind] = [.recurrentMamba, .pagedAttention]
        let attentionOnly: [PagedKVSharedForwardBackend.CacheKind] = [.pagedAttention, .pagedAttention]
        XCTAssertTrue(ModelRuntime.promptChunkFamilyIsHybridQwenMoE(
            modelCapabilities: .init(modelFamily: "qwen", requiresMoEDispatch: true), cacheKinds: hybrid
        ))
        XCTAssertFalse(ModelRuntime.promptChunkFamilyIsHybridQwenMoE(
            modelCapabilities: .init(modelFamily: "qwen", requiresMoEDispatch: false), cacheKinds: hybrid
        ))
        XCTAssertFalse(ModelRuntime.promptChunkFamilyIsHybridQwenMoE(
            modelCapabilities: .init(modelFamily: "qwen", requiresMoEDispatch: true), cacheKinds: attentionOnly
        ))
        XCTAssertFalse(ModelRuntime.promptChunkFamilyIsHybridQwenMoE(
            modelCapabilities: .init(modelFamily: "glm5_next", requiresMoEDispatch: true),
            cacheKinds: [.recurrentMamba, .pagedMLA(kpool: 4)]
        ))
    }

    func testSchedulerNativeRaggedPrefillBindingKeepsQwenAndExistingGLMCapabilitiesClosed() {
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "test"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let qwen = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 32,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention],
            nativeMTPFamilyAdapter: "qwen3_5_mtp_v1"
        )
        let defaultQwenLayout = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 32,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let glm = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 256,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedMLA(kpool: 4)]
        )
        let qwenRule = ContinuousBatchPrefillGroupingRule.sortedGatherMoE(numExperts: 256, topK: 8)
        let glmRule = ContinuousBatchPrefillGroupingRule.sortedGatherMoE(numExperts: 288, topK: 8)

        XCTAssertTrue(ModelRuntime.schedulerNativeMTPPromptRowsJoinRaggedPrefill(
            backend: qwen,
            prefillGrouping: qwenRule
        ))
        XCTAssertFalse(ModelRuntime.schedulerNativeMTPPromptRowsJoinRaggedPrefill(
            backend: defaultQwenLayout,
            prefillGrouping: qwenRule
        ))
        XCTAssertTrue(ModelRuntime.schedulerNativeMTPPromptRowsJoinRaggedPrefill(
            backend: glm,
            prefillGrouping: glmRule
        ))
        XCTAssertFalse(ModelRuntime.schedulerNativeMTPPromptRowsJoinRaggedPrefill(
            backend: nil,
            prefillGrouping: qwenRule
        ))
    }

    /// The native-MTP bench and hardware E2E inject a real paged-KV backend.
    /// That path must use the serve path's decode window, which is the same
    /// 16-step window for hybrid (Qwen3.6) and KV-only layouts.
    func testInjectedPagedBackendUsesServePathDecodeWindow() {
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let hybrid = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let pagedOnly = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2
        )
        XCTAssertEqual(
            ModelRuntime.decodeLockstepWindow(backendOverride: hybrid),
            ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow
        )
        XCTAssertEqual(
            ModelRuntime.decodeLockstepWindow(backendOverride: hybrid),
            ModelRuntime.servePathDecodeLockstepWindow(cacheKinds: [.recurrentMamba, .pagedAttention])
        )
        XCTAssertEqual(
            ModelRuntime.decodeLockstepWindow(backendOverride: pagedOnly),
            ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow
        )
    }

    func testMixedCacheIsolationProbeCoversLockstepWindowBeforePeerRejoin() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let recorder = MixedCacheRecorder()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(
                recorder: recorder,
                nextTokenByInput: [
                    1: 4,
                    4: 5,
                    5: 6,
                    12: 7,
                    7: 8,
                ],
                // The probe packs row A after a decode window with row B'
                // after a two-token prefill, which only packs when recurrent
                // state has a fixed shape.
                fixedShapeRecurrentState: true
            ),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))

        let result = await PagedKVRuntimeParityProbe.runMoEInputIsolationProbe(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 32,
            poolEpoch: 1,
            layerCount: 2,
            promptA: [0, 1],
            promptB: [11, 12],
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )

        XCTAssertTrue(result.proven)
        XCTAssertEqual(result.rowsDecodedInSharedForward, 2)
        XCTAssertEqual(result.rowFailures, 0)
        XCTAssertEqual(result.crossRowDivergences, 0)
        XCTAssertTrue(result.challengeDistinguishing)
        XCTAssertGreaterThanOrEqual(recorder.forwardBatchSizes().filter { $0 == 2 }.count, 2)
        // The probe decodes row A through one serve-path window: inputs 4, 5,
        // then 6 for every later step, so A's state records 6. The rejoined
        // row B prefilled [11, 12].
        XCTAssertEqual(
            ModelRuntime.servePathDecodeLockstepWindow(cacheKinds: [.recurrentMamba, .pagedAttention]),
            ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow
        )
        XCTAssertTrue(
            recorder.previousMambaSnapshots().contains([206, 212]),
            "peer-rejoin decode must retain row A's post-window state while admitting the rejoined row B state"
        )
    }

    func testMixedMambaAndPagedAttentionCachesShareForwardAndRetainRowState() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let recorder = MixedCacheRecorder()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(
                recorder: recorder,
                nextTokenByInput: [
                    1: 4,
                    4: 5,
                    5: 6,
                    12: 7,
                    7: 8,
                ]
            ),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention],
            compiledDecode: true
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)

        let aHandle = try await allocator.allocate(conversationKey: "row-a", maxTokens: 8)
        let bHandle = try await allocator.allocate(conversationKey: "row-b", maxTokens: 8)

        let first = try await backend.decode(rows: [
            try await decodeInput(
                requestID: "row-a",
                currentToken: 1,
                handle: aHandle,
                allocator: allocator,
                committedKVTokenCount: 0
            ),
            try await decodeInput(
                requestID: "row-b",
                currentToken: 12,
                handle: bHandle,
                allocator: allocator,
                committedKVTokenCount: 0
            ),
        ])
        try await allocator.endDecodeStep(aHandle)
        try await allocator.endDecodeStep(bHandle)
        XCTAssertEqual(tokens(from: first), ["row-a": 4, "row-b": 7])

        let second = try await backend.decode(rows: [
            try await decodeInput(
                requestID: "row-a",
                currentToken: 4,
                handle: aHandle,
                allocator: allocator,
                committedKVTokenCount: 1
            ),
            try await decodeInput(
                requestID: "row-b",
                currentToken: 7,
                handle: bHandle,
                allocator: allocator,
                committedKVTokenCount: 1
            ),
        ])
        try await allocator.endDecodeStep(aHandle)
        try await allocator.endDecodeStep(bHandle)
        XCTAssertEqual(tokens(from: second), ["row-a": 5, "row-b": 8])
        XCTAssertTrue(recorder.sawMambaBatchSize(2))
        XCTAssertTrue(recorder.sawPagedAttentionBatchSize(2))
        XCTAssertGreaterThanOrEqual(recorder.forwardBatchSizes().filter { $0 == 2 }.count, 2)
        XCTAssertTrue(
            recorder.previousMambaSnapshots().contains([201, 212]),
            "second two-row decode must see the distinct Mamba state split from the first decode"
        )
        XCTAssertFalse(backend.lockstepInnerStateNonEmptyForTest(), "mixed layouts must not enter compiled KV-only decode")

        backend.finish(requestID: "row-b")
        let lone = try await backend.decode(rows: [
            try await decodeInput(
                requestID: "row-a",
                currentToken: 5,
                handle: aHandle,
                allocator: allocator,
                committedKVTokenCount: 2
            ),
        ])
        try await allocator.endDecodeStep(aHandle)
        XCTAssertEqual(tokens(from: lone), ["row-a": 6])
        XCTAssertTrue(
            recorder.previousMambaSnapshots().contains([204]),
            "single surviving row must keep its own recurrent Mamba state after the peer row leaves"
        )

        let cHandle = try await allocator.allocate(conversationKey: "row-c", maxTokens: 8)
        let joined = try await backend.decode(rows: [
            try await decodeInput(
                requestID: "row-a",
                currentToken: 6,
                handle: aHandle,
                allocator: allocator,
                committedKVTokenCount: 3
            ),
            try await decodeInput(
                requestID: "row-c",
                currentToken: 1,
                handle: cHandle,
                allocator: allocator,
                committedKVTokenCount: 0
            ),
        ])
        try await allocator.endDecodeStep(aHandle)
        try await allocator.endDecodeStep(cHandle)
        XCTAssertEqual(tokens(from: joined), ["row-a": 6, "row-c": 4])
        XCTAssertTrue(
            recorder.previousMambaSnapshots().contains([205, 0]),
            "a one-token joining row must start with zero recurrent state without disturbing its peer"
        )
    }

    func testHybridRowSnapshotsRecurrentStateAndMaterializesSerialCache() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let handle = try await allocator.allocate(conversationKey: "row-a", maxTokens: 8)

        func prefill(_ tokens: [Int], from offset: Int) async throws {
            _ = try await allocator.extend(handle, by: tokens.count)
            let binding = try await allocator.binding(for: handle)
            _ = try await backend.prefill(rows: [ContinuousBatchPrefillInput(
                requestID: "row-a",
                promptTokens: tokens,
                binding: binding,
                promptTokenOffset: offset,
                committedKVTokenCount: offset,
                targetKVTokenCount: offset + tokens.count,
                isFinalChunk: false
            )])
        }

        try await prefill([1, 2, 3], from: 0)
        let snapshot = await backend.snapshotRecurrentState(requestID: "row-a", tokenCount: 3)
        let checkpoint = try XCTUnwrap(snapshot)
        try await prefill([4, 5], from: 3)

        XCTAssertEqual(checkpoint.tokenCount, 3)
        XCTAssertEqual(Array(checkpoint.states.keys), [0], "only the recurrent layer is snapshotted")
        XCTAssertEqual(checkpoint.states[0]?.first?.asArray(Float.self), [201, 202, 203], "later prefill must not alias the snapshot")

        let binding = try await allocator.binding(for: handle)
        let materialized = try await backend.materializeSerialConversationCache(
            requestID: "row-a",
            binding: binding,
            tokenCount: 4,
            recurrentCheckpoints: [checkpoint]
        )
        let serial = try XCTUnwrap(materialized)
        XCTAssertEqual(serial.tokenCount, 4)
        XCTAssertEqual(serial.recurrentCheckpoints.map(\.tokenCount), [3])
        XCTAssertTrue(serial.layers[0] is MambaCache)
        XCTAssertTrue(serial.layers[0].state.isEmpty, "reuse always restores a checkpoint")
        let attention = try XCTUnwrap(serial.layers[1] as? KVCacheSimple)
        XCTAssertEqual(attention.offset, 4, "trimmed to the covered token count")
        XCTAssertEqual(attention.state[0].asType(.float32).asArray(Float.self), [1, 2, 3, 4])

        // #2015: with a checkpoint at exactly the covered count, the recurrent layer
        // carries that state, so SPEC-037 codec-v2 capture sees complete state.
        let atCheckpoint = try await backend.materializeSerialConversationCache(
            requestID: "row-a",
            binding: try await allocator.binding(for: handle),
            tokenCount: 3,
            recurrentCheckpoints: [checkpoint]
        )
        let seeded = try XCTUnwrap(atCheckpoint)
        let seededRecurrent = try XCTUnwrap(seeded.layers[0] as? MambaCache)
        let checkpointState = try XCTUnwrap(checkpoint.states[0])
        XCTAssertEqual(seededRecurrent.state.count, checkpointState.count)
        XCTAssertTrue(zip(seededRecurrent.state, checkpointState).allSatisfy { $0 === $1 })
        XCTAssertEqual(seededRecurrent.offset, 0, "the captured offset stays the placeholder's")
        XCTAssertEqual((seeded.layers[1] as? KVCacheSimple)?.offset, 3)

        // The same row under the Inkling 2 layout hands back nothing: its serial
        // cache is a per-visit `CacheList` with ring windows, not this flat history.
        let inklingLayout = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention],
            recurrentStateLayout: .inkling2ConvTailFourSlot
        )
        let rowPaged = backend.rowPagedCachesForTest(requestID: "row-a")
        XCTAssertEqual(rowPaged.count, 1)
        try inklingLayout.installRowStateForTest(
            caches: [MambaCache() as KVCache] + rowPaged.map { $0 as KVCache }, requestID: "row-a", binding: binding)
        let inklingSerial = try await inklingLayout.materializeSerialConversationCache(
            requestID: "row-a", binding: binding, tokenCount: 3, recurrentCheckpoints: [checkpoint])
        XCTAssertNil(inklingSerial)

        let pagedOnly = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2
        )
        let none = await pagedOnly.snapshotRecurrentState(requestID: "row-a", tokenCount: 3)
        XCTAssertNil(none)
        let noneSerial = try await pagedOnly.materializeSerialConversationCache(
            requestID: "row-a", binding: binding, tokenCount: 4, recurrentCheckpoints: [checkpoint])
        XCTAssertNil(noneSerial)
    }

    func testEqualOffsetEqualLengthPrefillUsesSharedForwardForMixedCacheAndIsolatesRows() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let recorder = MixedCacheRecorder()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(recorder: recorder, nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let aHandle = try await allocator.allocate(conversationKey: "row-a", maxTokens: 8)
        let bHandle = try await allocator.allocate(conversationKey: "row-b", maxTokens: 8)

        _ = try await allocator.extend(aHandle, by: 3)
        _ = try await allocator.extend(bHandle, by: 3)
        let aBinding = try await allocator.binding(for: aHandle)
        let bBinding = try await allocator.binding(for: bHandle)
        _ = try await backend.prefill(rows: [
            ContinuousBatchPrefillInput(
                requestID: "row-a",
                promptTokens: [1, 2, 3],
                binding: aBinding,
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 3,
                isFinalChunk: false
            ),
            ContinuousBatchPrefillInput(
                requestID: "row-b",
                promptTokens: [11, 12, 13],
                binding: bBinding,
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 3,
                isFinalChunk: false
            ),
        ])

        XCTAssertTrue(recorder.forwardBatchSizes().contains(2))
        XCTAssertTrue(recorder.sawMambaBatchSize(2))
        XCTAssertTrue(recorder.sawPagedAttentionBatchSize(2))
        let maybeASnapshot = await backend.snapshotRecurrentState(requestID: "row-a", tokenCount: 3)
        let maybeBSnapshot = await backend.snapshotRecurrentState(requestID: "row-b", tokenCount: 3)
        let aSnapshot = try XCTUnwrap(maybeASnapshot)
        let bSnapshot = try XCTUnwrap(maybeBSnapshot)
        XCTAssertEqual(aSnapshot.states[0]?.first?.asArray(Float.self), [201, 202, 203])
        XCTAssertEqual(bSnapshot.states[0]?.first?.asArray(Float.self), [211, 212, 213])

        backend.finish(requestID: "row-a")
        let aSnapshotAfterFinish = await backend.snapshotRecurrentState(requestID: "row-a", tokenCount: 3)
        let bSnapshotAfterFinish = await backend.snapshotRecurrentState(requestID: "row-b", tokenCount: 3)
        XCTAssertNil(aSnapshotAfterFinish)
        XCTAssertNotNil(bSnapshotAfterFinish)
    }

    /// SPEC-038 FR-CB2: rows at different prompt offsets with one chunk
    /// length share one forward, and each row keeps only its own state.
    func testRaggedOffsetEqualLengthPrefillSharesForwardForMixedCacheAndIsolatesRows() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let recorder = MixedCacheRecorder()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(
                recorder: recorder,
                nextTokenByInput: [:],
                attentionDType: .float16,
                attendsThroughCache: true
            ),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        XCTAssertTrue(backend.supportsRaggedPrefillOffsets)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let aHandle = try await allocator.allocate(conversationKey: "row-a", maxTokens: 8)
        let bHandle = try await allocator.allocate(conversationKey: "row-b", maxTokens: 8)

        _ = try await allocator.extend(bHandle, by: 1)
        _ = try await backend.prefill(rows: [
            ContinuousBatchPrefillInput(
                requestID: "row-b",
                promptTokens: [10],
                binding: try await allocator.binding(for: bHandle),
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 1,
                isFinalChunk: false
            ),
        ])
        let beforeRagged = recorder.forwardBatchSizes().count

        _ = try await allocator.extend(aHandle, by: 2)
        _ = try await allocator.extend(bHandle, by: 2)
        let outputs = try await backend.prefill(rows: [
            ContinuousBatchPrefillInput(
                requestID: "row-a",
                promptTokens: [1, 2],
                binding: try await allocator.binding(for: aHandle),
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 2,
                isFinalChunk: false
            ),
            ContinuousBatchPrefillInput(
                requestID: "row-b",
                promptTokens: [11, 12],
                binding: try await allocator.binding(for: bHandle),
                promptTokenOffset: 1,
                committedKVTokenCount: 1,
                targetKVTokenCount: 3,
                isFinalChunk: false
            ),
        ])

        XCTAssertTrue(outputs.allSatisfy { $0.failureCode == nil }, "\(outputs)")
        XCTAssertEqual(Array(recorder.forwardBatchSizes().dropFirst(beforeRagged)), [2])
        XCTAssertTrue(recorder.sawMambaBatchSize(2))
        XCTAssertTrue(recorder.sawPagedAttentionBatchSize(2))
        let maybeASnapshot = await backend.snapshotRecurrentState(requestID: "row-a", tokenCount: 2)
        let maybeBSnapshot = await backend.snapshotRecurrentState(requestID: "row-b", tokenCount: 3)
        let aSnapshot = try XCTUnwrap(maybeASnapshot)
        let bSnapshot = try XCTUnwrap(maybeBSnapshot)
        XCTAssertEqual(aSnapshot.states[0]?.first?.asArray(Float.self), [201, 202])
        XCTAssertEqual(bSnapshot.states[0]?.first?.asArray(Float.self), [211, 212])
    }

    /// A ragged group whose model calls SDPA itself (here: `update` and its
    /// own attention) attended over the padded batch. The backend rejects
    /// that forward before sampling or committing anything: both rows fail
    /// and are released (their paged KV took the chunk in place, so a retry
    /// would append it twice). Later ragged groups prefill serially.
    func testRaggedPrefillThatBypassesPerRowAttentionFailsItsRowsAndLaterGroupsRunSerially() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let recorder = MixedCacheRecorder()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(
                recorder: recorder,
                nextTokenByInput: [:],
                attentionDType: .float16,
                attendsThroughCache: false
            ),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 32,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        XCTAssertTrue(backend.supportsRaggedPrefillOffsets)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)

        func raggedGroup(_ short: String, _ long: String) async throws -> [ContinuousBatchPrefillOutput] {
            let shortHandle = try await allocator.allocate(conversationKey: short, maxTokens: 8)
            let longHandle = try await allocator.allocate(conversationKey: long, maxTokens: 8)
            _ = try await allocator.extend(longHandle, by: 1)
            let first = try await backend.prefill(rows: [
                ContinuousBatchPrefillInput(
                    requestID: long,
                    promptTokens: [10],
                    binding: try await allocator.binding(for: longHandle),
                    promptTokenOffset: 0,
                    committedKVTokenCount: 0,
                    targetKVTokenCount: 1,
                    isFinalChunk: false
                ),
            ])
            XCTAssertNil(first.first?.failureCode)
            _ = try await allocator.extend(shortHandle, by: 2)
            _ = try await allocator.extend(longHandle, by: 2)
            return try await backend.prefill(rows: [
                ContinuousBatchPrefillInput(
                    requestID: short,
                    promptTokens: [1, 2],
                    binding: try await allocator.binding(for: shortHandle),
                    promptTokenOffset: 0,
                    committedKVTokenCount: 0,
                    targetKVTokenCount: 2,
                    isFinalChunk: true
                ),
                ContinuousBatchPrefillInput(
                    requestID: long,
                    promptTokens: [11, 12],
                    binding: try await allocator.binding(for: longHandle),
                    promptTokenOffset: 1,
                    committedKVTokenCount: 1,
                    targetKVTokenCount: 3,
                    isFinalChunk: true
                ),
            ])
        }

        let before = recorder.forwardBatchSizes().count
        let rejected = try await raggedGroup("row-a", "row-b")
        XCTAssertEqual(rejected, [
            ContinuousBatchPrefillOutput(requestID: "row-a", failureCode: "continuous_batching_prefill_failed"),
            ContinuousBatchPrefillOutput(requestID: "row-b", failureCode: "continuous_batching_prefill_failed"),
        ])
        XCTAssertEqual(Array(recorder.forwardBatchSizes().dropFirst(before)), [1, 2])
        XCTAssertEqual(backend.retainedRowCountForTest(), 0, "rejected rows are released")
        XCTAssertFalse(backend.supportsRaggedPrefillOffsets)

        let fallbackStart = recorder.forwardBatchSizes().count
        let fallback = try await raggedGroup("row-c", "row-d")
        XCTAssertTrue(fallback.allSatisfy { $0.failureCode == nil && $0.sampledToken != nil }, "\(fallback)")
        XCTAssertEqual(
            Array(recorder.forwardBatchSizes().dropFirst(fallbackStart)),
            [1, 1, 1],
            "the later ragged group prefills each row alone"
        )
        XCTAssertEqual(backend.retainedRowCountForTest(), 2)
    }

    func testUnequalLengthPrefillUsesSerialForwardsForMixedCache() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let recorder = MixedCacheRecorder()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(recorder: recorder, nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let cHandle = try await allocator.allocate(conversationKey: "row-c", maxTokens: 8)
        let dHandle = try await allocator.allocate(conversationKey: "row-d", maxTokens: 8)
        _ = try await allocator.extend(cHandle, by: 2)
        _ = try await allocator.extend(dHandle, by: 3)
        _ = try await backend.prefill(rows: [
            ContinuousBatchPrefillInput(
                requestID: "row-c",
                promptTokens: [21, 22],
                binding: try await allocator.binding(for: cHandle),
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 2,
                isFinalChunk: false
            ),
            ContinuousBatchPrefillInput(
                requestID: "row-d",
                promptTokens: [31, 32, 33],
                binding: try await allocator.binding(for: dHandle),
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 3,
                isFinalChunk: false
            ),
        ])

        let unequalForwards = recorder.forwardBatchSizes()
        XCTAssertEqual(unequalForwards, [1, 1])
        XCTAssertFalse(unequalForwards.contains(2))
        XCTAssertTrue(recorder.sawMambaBatchSize(1))
        XCTAssertTrue(recorder.sawPagedAttentionBatchSize(1))
    }

    func testCachePackingIncompatibilityFallsBackToIsolatedSerialPrefill() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let descriptor = PagedKVDescriptor(
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            modelID: "mlx-community/Qwen3.6-Test",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            supportedModelFamilies: ["qwen"],
            supportsMoEDispatch: false,
            hardwareClass: "apple-silicon-test",
            metallibSHA256: String(repeating: "b", count: 64),
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            parityLabel: "sdpa-parity-v1"
        )
        let recorder = MixedCacheRecorder()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: descriptor.modelID),
            model: MixedCacheFakeModel(recorder: recorder, nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            descriptor: descriptor,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let aHandle = try await allocator.allocate(conversationKey: "row-a", maxTokens: 8)
        let bHandle = try await allocator.allocate(conversationKey: "row-b", maxTokens: 8)
        _ = try await allocator.extend(aHandle, by: 2)
        _ = try await allocator.extend(bHandle, by: 2)
        let aBinding = try await allocator.binding(for: aHandle)
        let bBinding = try await allocator.binding(for: bHandle)

        let aMamba = MambaCache()
        aMamba[0] = MLXArray([Float(1)], [1, 1, 1])
        aMamba[1] = MLXArray([Float(2)], [1, 1, 1])
        let bMamba = MambaCache()
        bMamba[0] = MLXArray([Float(3), Float(4)], [1, 2, 1])
        bMamba[1] = MLXArray([Float(5), Float(6)], [1, 2, 1])
        let aCaches: [KVCache] = [
            aMamba,
            PagedKVCache(descriptor: descriptor, binding: aBinding),
        ]
        let bCaches: [KVCache] = [
            bMamba,
            PagedKVCache(descriptor: descriptor, binding: bBinding),
        ]
        try backend.installRowStateForTest(
            caches: aCaches,
            requestID: "row-a",
            binding: aBinding
        )
        try backend.installRowStateForTest(
            caches: bCaches,
            requestID: "row-b",
            binding: bBinding
        )

        let outputs = try await backend.prefill(rows: [
            ContinuousBatchPrefillInput(
                requestID: "row-a",
                promptTokens: [1, 2],
                binding: aBinding,
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 2,
                isFinalChunk: false
            ),
            ContinuousBatchPrefillInput(
                requestID: "row-b",
                promptTokens: [11, 12],
                binding: bBinding,
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 2,
                isFinalChunk: false
            ),
        ])

        XCTAssertEqual(outputs, [
            ContinuousBatchPrefillOutput(requestID: "row-a"),
            ContinuousBatchPrefillOutput(requestID: "row-b"),
        ])
        XCTAssertEqual(recorder.forwardBatchSizes(), [1, 1])
    }

    func testBackendLevelStateDiscardsSharedAttemptAndFallsBackPerRow() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let recorder = MixedCacheRecorder()
        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(
                recorder: recorder,
                nextTokenByInput: [:],
                attentionDType: .float16,
                returnsBackendStateForBatches: true
            ),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let aHandle = try await allocator.allocate(conversationKey: "row-a", maxTokens: 8)
        let bHandle = try await allocator.allocate(conversationKey: "row-b", maxTokens: 8)
        _ = try await allocator.extend(aHandle, by: 2)
        _ = try await allocator.extend(bHandle, by: 2)

        let outputs = try await backend.prefill(rows: [
            ContinuousBatchPrefillInput(
                requestID: "row-a",
                promptTokens: [1, 2],
                binding: try await allocator.binding(for: aHandle),
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 2,
                isFinalChunk: false
            ),
            ContinuousBatchPrefillInput(
                requestID: "row-b",
                promptTokens: [11, 12],
                binding: try await allocator.binding(for: bHandle),
                promptTokenOffset: 0,
                committedKVTokenCount: 0,
                targetKVTokenCount: 2,
                isFinalChunk: false
            ),
        ])

        XCTAssertEqual(outputs, [
            ContinuousBatchPrefillOutput(requestID: "row-a"),
            ContinuousBatchPrefillOutput(requestID: "row-b"),
        ])
        XCTAssertEqual(recorder.forwardBatchSizes(), [2, 1, 1])
        let maybeASnapshot = await backend.snapshotRecurrentState(requestID: "row-a", tokenCount: 2)
        let maybeBSnapshot = await backend.snapshotRecurrentState(requestID: "row-b", tokenCount: 2)
        XCTAssertEqual(
            try XCTUnwrap(maybeASnapshot).states[0]?.first?.asArray(Float.self),
            [201, 202]
        )
        XCTAssertEqual(
            try XCTUnwrap(maybeBSnapshot).states[0]?.first?.asArray(Float.self),
            [211, 212]
        )
    }

    /// Pure layout gate for a hybrid checkpoint install; needs no Metal.
    func testRecurrentCheckpointLayoutValidationRejectsMalformedState() {
        typealias Slot = RecurrentStateSlotLayout
        let conv = Slot(shape: [1, 3, 64], dtype: .bfloat16)
        let ssm = Slot(shape: [1, 4, 16, 16], dtype: .float32)
        let recurrent = [0, 2]
        func valid(_ layouts: [Int: [Slot]]) -> Bool {
            PagedKVSharedForwardBackend.recurrentCheckpointLayoutIsValid(layouts, recurrentLayerIndices: recurrent)
        }
        XCTAssertTrue(valid([0: [conv, ssm], 2: [conv, ssm]]))
        XCTAssertFalse(valid([0: [conv], 2: [conv]]), "slot count below MambaCache's")
        XCTAssertFalse(valid([0: [conv, ssm, ssm], 2: [conv, ssm, ssm]]), "slot count above MambaCache's")
        XCTAssertFalse(valid([0: [Slot(shape: [3], dtype: .float32), ssm], 2: [Slot(shape: [3], dtype: .float32), ssm]]), "rank below 2")
        XCTAssertFalse(valid([0: [Slot(shape: [2, 3, 64], dtype: .bfloat16), ssm], 2: [Slot(shape: [2, 3, 64], dtype: .bfloat16), ssm]]), "batch dimension must be 1")
        XCTAssertFalse(valid([0: [Slot(shape: [1, 0, 64], dtype: .bfloat16), ssm], 2: [Slot(shape: [1, 0, 64], dtype: .bfloat16), ssm]]), "empty dimension")
        for dtype in [DType.int32, .uint8, .bool, .complex64] {
            let bad = Slot(shape: [1, 3, 64], dtype: dtype)
            XCTAssertFalse(valid([0: [bad, ssm], 2: [bad, ssm]]), "dtype \(dtype)")
        }
        XCTAssertFalse(valid([0: [conv, ssm], 2: [Slot(shape: [1, 3, 32], dtype: .bfloat16), ssm]]), "shape differs across recurrent layers")
        XCTAssertFalse(valid([0: [conv, ssm], 2: [Slot(shape: [1, 3, 64], dtype: .float16), ssm]]), "dtype differs across recurrent layers")
        XCTAssertFalse(valid([0: [conv, ssm]]), "a recurrent layer is missing")
        XCTAssertFalse(valid([0: [conv, ssm], 1: [conv, ssm], 2: [conv, ssm]]), "state for a non-recurrent layer")
        XCTAssertFalse(PagedKVSharedForwardBackend.recurrentCheckpointLayoutIsValid([:], recurrentLayerIndices: []))
    }

    /// SPEC-038 AC-26 hybrid cached turn: a retained handoff installs its paged
    /// attention layers plus recurrent layers restored from the checkpoint at
    /// exactly the handoff length, and refuses anything else.
    func testHybridRetainedInstallRestoresRecurrentStateFromCheckpoint() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }

        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let bridge = PagedKVRuntimeContiguousCacheBridge()
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention],
            contiguousCacheBridge: bridge
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16, contiguousCacheBridge: bridge)
        let handle = try await allocator.allocate(conversationKey: "conv", maxTokens: 8)

        func prefill(_ tokens: [Int], from offset: Int) async throws {
            _ = try await allocator.extend(handle, by: tokens.count)
            let binding = try await allocator.binding(for: handle)
            _ = try await backend.prefill(rows: [ContinuousBatchPrefillInput(
                requestID: "turn-1",
                promptTokens: tokens,
                binding: binding,
                promptTokenOffset: offset,
                committedKVTokenCount: offset,
                targetKVTokenCount: offset + tokens.count,
                isFinalChunk: false
            )])
        }

        try await prefill([1, 2, 3], from: 0)
        let snapshot = await backend.snapshotRecurrentState(requestID: "turn-1", tokenCount: 3)
        let checkpoint = try XCTUnwrap(snapshot)
        try await prefill([4, 5], from: 3)
        let retained = try await allocator.retain(handle)
        backend.finish(requestID: "turn-1")

        let reattached = try await allocator.reattach(retained, conversationKey: "conv", trimToLogicalTokens: 3)
        let binding = try await allocator.binding(for: reattached)
        let handoff = try bridge.reattachPagedKVCache(handle: reattached, table: binding.currentTable)
        XCTAssertEqual(handoff.logicalTokenCount, 3)

        let slots = try XCTUnwrap(checkpoint.states[0])
        let malformed: [RecurrentStateCheckpoint?] = [
            nil,
            RecurrentStateCheckpoint(tokenCount: 2, states: checkpoint.states),
            RecurrentStateCheckpoint(tokenCount: 3, states: [0: [slots[0]]]),
            RecurrentStateCheckpoint(tokenCount: 3, states: [0: slots.map { MLXArray.zeros([2] + Array($0.shape.dropFirst())) }]),
            RecurrentStateCheckpoint(tokenCount: 3, states: [0: slots.map { $0.asType(.int32) }]),
        ]
        for invalid in malformed {
            do {
                try await backend.installRetainedPagedKVCache(
                    requestID: "turn-2", handoff: handoff, binding: binding, recurrentCheckpoint: invalid)
                XCTFail("a hybrid install needs a checkpoint at exactly the handoff length")
            } catch ContinuousBatchSchedulerError.unsupported(let reason) {
                XCTAssertEqual(reason, "continuous_batching_retained_hybrid_cache_unavailable")
            }
            let installed = await backend.snapshotRecurrentState(requestID: "turn-2", tokenCount: 3)
            XCTAssertNil(installed, "a rejected checkpoint installs no row state")
        }

        try await backend.installRetainedPagedKVCache(
            requestID: "turn-2", handoff: handoff, binding: binding, recurrentCheckpoint: checkpoint)
        let restoredSnapshot = await backend.snapshotRecurrentState(requestID: "turn-2", tokenCount: 3)
        let restored = try XCTUnwrap(restoredSnapshot)
        XCTAssertEqual(restored.states[0]?.first?.asArray(Float.self), [201, 202, 203], "state at the checkpoint, not after it")

        let pagedOnly = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2
        )
        do {
            try await pagedOnly.installRetainedPagedKVCache(
                requestID: "turn-2", handoff: handoff, binding: binding, recurrentCheckpoint: checkpoint)
            XCTFail("a non-hybrid backend must refuse a recurrent checkpoint")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_retained_hybrid_cache_unavailable")
        }
        backend.finish(requestID: "turn-2")
        try await allocator.release(reattached)
    }

    /// SPEC-048-R009 (0.1.118): retained MTP head state resumes only at a
    /// checkpoint it covers whose committed token the incoming prompt carries;
    /// a resume inside the head trims fresh copies and never the stored head.
    /// A backend without a drafter takes and installs no head state.
    func testRetainedNativeMTPDrafterResumesOnlyAtACoveredCheckpointWithItsToken() async throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }
        let layer = KVCacheSimple()
        _ = layer.update(keys: MLXArray.ones([1, 1, 6, 4]), values: MLXArray.ones([1, 1, 6, 4]))
        XCTAssertEqual(layer.offset, 6)
        let retained = NativeMTPRetainedDrafter(
            head: NativeMTPDrafterPrefixSnapshot(cache: [layer], nextPosition: 6, foldedNextToken: 9),
            foldedTokens: [4: 3, 6: 9]
        )
        let incoming: [Int32] = [0, 1, 2, 5, 3, 7, 9, 2]

        let atEnd = try XCTUnwrap(retained.resumed(at: 6, incomingTokens: incoming))
        XCTAssertEqual(atEnd.nextPosition, 6)
        XCTAssertEqual(atEnd.foldedNextToken, 9)
        XCTAssertEqual(atEnd.cache.map(\.offset), [6])
        let inside = try XCTUnwrap(retained.resumed(at: 4, incomingTokens: incoming))
        XCTAssertEqual(inside.nextPosition, 4)
        XCTAssertEqual(inside.foldedNextToken, 3)
        XCTAssertEqual(inside.cache.map(\.offset), [4])
        XCTAssertEqual(layer.offset, 6, "the stored head is never trimmed")
        XCTAssertFalse((inside.cache[0] as AnyObject) === (layer as AnyObject))

        var wrongToken = incoming
        wrongToken[4] = 2
        XCTAssertNil(retained.resumed(at: 4, incomingTokens: wrongToken), "boundary token differs")
        XCTAssertNil(retained.resumed(at: 5, incomingTokens: incoming), "no recorded token at 5")
        XCTAssertNil(retained.resumed(at: 7, incomingTokens: incoming), "past the head")
        XCTAssertNil(retained.resumed(at: 6, incomingTokens: Array(incoming.prefix(6))), "prompt ends at the head")

        let container = ModelContainer(context: ModelContext(
            configuration: ModelConfiguration(id: "mlx-community/Qwen3.6-Test"),
            model: MixedCacheFakeModel(recorder: MixedCacheRecorder(), nextTokenByInput: [:], attentionDType: .float16),
            processor: MixedCacheUserInputProcessor(),
            tokenizer: MixedCacheTokenizer()
        ))
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.recurrentMamba, .pagedAttention]
        )
        let taken = await backend.snapshotNativeMTPDrafter(
            requestID: "row", committedTokens: Array(0 ..< 8), checkpointPositions: [4])
        XCTAssertNil(taken)
        do {
            try await backend.installNativeMTPDrafter(requestID: "row", snapshot: atEnd)
            XCTFail("a backend without a drafter must refuse head state")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_retained_native_mtp_drafter_unavailable")
        }
    }

    /// SPEC-048-R009 (0.1.119): with the terminal-token hidden, a resume one
    /// past the head is an untrimmed copy carrying that hidden and the
    /// incoming token at `r`, gated on the incoming token at `r - 1` being the
    /// head's folded token. Two past the head, no hidden, a different token
    /// at `r - 1`, or a prompt ending at `r` stays ordinary (nil).
    func testRetainedNativeMTPDrafterResumesOnePastTheHeadOnlyWithTheTerminalHidden() throws {
        guard Self.hasMetallib else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }
        let layer = KVCacheSimple()
        _ = layer.update(keys: MLXArray.ones([1, 1, 6, 4]), values: MLXArray.ones([1, 1, 6, 4]))
        let head = NativeMTPDrafterPrefixSnapshot(cache: [layer], nextPosition: 6, foldedNextToken: 9)
        let hidden = MLXArray.ones([1, 1, 4])
        let retained = NativeMTPRetainedDrafter(head: head, foldedTokens: [4: 3, 6: 9], terminalHidden: hidden)
        let incoming: [Int32] = [0, 1, 2, 5, 3, 7, 9, 2, 4]

        let onePast = try XCTUnwrap(retained.resumed(at: 7, incomingTokens: incoming))
        XCTAssertEqual(onePast.nextPosition, 7)
        XCTAssertEqual(onePast.foldedNextToken, 2, "the fold pairs the hidden with the token at r")
        XCTAssertTrue(onePast.boundaryHidden === hidden)
        XCTAssertEqual(onePast.cache.map(\.offset), [6], "the head is copied untrimmed")
        XCTAssertFalse((onePast.cache[0] as AnyObject) === (layer as AnyObject))
        let inside = try XCTUnwrap(retained.resumed(at: 6, incomingTokens: incoming))
        XCTAssertNil(inside.boundaryHidden, "a covered checkpoint folds nothing")

        XCTAssertNil(retained.resumed(at: 8, incomingTokens: incoming), "two past the head")
        XCTAssertNil(
            NativeMTPRetainedDrafter(head: head, foldedTokens: [4: 3, 6: 9]).resumed(at: 7, incomingTokens: incoming),
            "no terminal hidden")
        var wrongPrevious = incoming
        wrongPrevious[6] = 1
        XCTAssertNil(retained.resumed(at: 7, incomingTokens: wrongPrevious), "token at r - 1 differs")
        XCTAssertNil(retained.resumed(at: 7, incomingTokens: Array(incoming.prefix(7))), "prompt ends at r")
    }

    private func decodeInput(
        requestID: String,
        currentToken: Int,
        handle: PagedKVBlockTableHandle,
        allocator: PagedKVBlockAllocator,
        committedKVTokenCount: Int
    ) async throws -> ContinuousBatchDecodeInput {
        _ = try await allocator.extend(handle, by: 1)
        try await allocator.beginDecodeStep(handle)
        let binding = try await allocator.binding(for: handle)
        return ContinuousBatchDecodeInput(
            requestID: requestID,
            currentToken: currentToken,
            generatedTokens: [],
            promptTokens: [currentToken],
            samplerSeed: 0,
            temperature: 0.0,
            topP: 1.0,
            presencePenalty: 0.0,
            frequencyPenalty: 0.0,
            binding: binding,
            blockTable: binding.currentTable,
            committedKVTokenCount: committedKVTokenCount,
            targetKVTokenCount: committedKVTokenCount + 1,
            samplerStep: 0
        )
    }

    private func tokens(from outcomes: [ContinuousBatchDecodeOutcome]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: outcomes.compactMap { outcome in
            guard case .output(let output) = outcome else { return nil }
            return (output.requestID, output.token)
        })
    }
}

private final class MixedCacheFakeModel: Module, LanguageModel, KVCacheDimensionProvider {
    let kvHeads = [1, 1]
    private let recorder: MixedCacheRecorder
    private let nextTokenByInput: [Int: Int]
    private let vocabularySize = 64
    private let attentionDType: DType
    private let returnsBackendStateForBatches: Bool
    /// Off: the recurrent state records every input token, so its shape
    /// follows the forward's length and tests can read a prefill's full
    /// input back from it. On: one value per row, as real recurrent state.
    private let fixedShapeRecurrentState: Bool
    /// Attend through `attentionWithCacheUpdate` like the served models.
    /// Off: call `update` and attend itself (a model that bypasses the
    /// batch cache's per-row attention).
    private let attendsThroughCache: Bool

    init(
        recorder: MixedCacheRecorder,
        nextTokenByInput: [Int: Int],
        attentionDType: DType = .float32,
        returnsBackendStateForBatches: Bool = false,
        fixedShapeRecurrentState: Bool = false,
        attendsThroughCache: Bool = true
    ) {
        self.recorder = recorder
        self.nextTokenByInput = nextTokenByInput
        self.attentionDType = attentionDType
        self.returnsBackendStateForBatches = returnsBackendStateForBatches
        self.fixedShapeRecurrentState = fixedShapeRecurrentState
        self.attendsThroughCache = attendsThroughCache
        super.init()
    }

    func prepare(
        _ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters
    ) throws -> PrepareResult {
        .tokens(input.text)
    }

    func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        callAsFunction(
            LMInput.Text(tokens: inputs),
            cache: cache,
            state: nil
        ).logits
    }

    func callAsFunction(_ input: LMInput.Text, cache: [KVCache]?, state: LMOutput.State?) -> LMOutput {
        let batch = input.tokens.dim(0)
        let sequenceLength = input.tokens.dim(1)
        let flatTokens = input.tokens.asArray(Int32.self).map(Int.init)
        recorder.recordForwardBatch(batch)

        if let cache {
            if let mamba = cache.first as? MambaCache {
                recorder.recordMambaBatch(batch)
                if let previous = mamba[0], previous.ndim >= 1 {
                    eval(previous)
                    recorder.recordPreviousMambaState(previous.asArray(Float.self))
                }
                if fixedShapeRecurrentState {
                    // Real conv/SSM state has one shape whatever the forward's
                    // length, so a row that prefilled packs with a row that
                    // decoded. This records the row's last input token.
                    let stateValues = (0 ..< batch).map { row in
                        Float(flatTokens[row * sequenceLength + sequenceLength - 1] + 200)
                    }
                    mamba[0] = MLXArray(stateValues, [batch, 1, 1])
                    mamba[1] = MLXArray(stateValues.map { $0 + 1 }, [batch, 1, 1])
                } else {
                    let stateValues = flatTokens.map { Float($0 + 200) }
                    mamba[0] = MLXArray(stateValues, [batch, sequenceLength, 1])
                    mamba[1] = MLXArray(stateValues.map { $0 + 1 }, [batch, sequenceLength, 1])
                }
            } else {
                recorder.recordBadLayout()
            }

            if cache.count > 1 {
                let keys = MLXArray(flatTokens.map(Float.init), [batch, 1, sequenceLength, 1]).asType(attentionDType)
                let values = MLXArray(flatTokens.map { Float($0 + 100) }, [batch, 1, sequenceLength, 1]).asType(attentionDType)
                if attendsThroughCache {
                    let attended = attentionWithCacheUpdate(
                        queries: keys,
                        keys: keys,
                        values: values,
                        cache: cache[1],
                        scale: 1,
                        mask: sequenceLength > 1 ? .causal : .none
                    )
                    eval(attended)
                    recorder.recordPagedAttentionBatch(attended.dim(0))
                } else {
                    let updated = cache[1].update(keys: keys, values: values)
                    eval(updated.0, updated.1)
                    recorder.recordPagedAttentionBatch(updated.0.dim(0))
                }
            } else {
                recorder.recordBadLayout()
            }
        }

        var logits = Array(repeating: Float(-1_000), count: batch * sequenceLength * vocabularySize)
        for row in 0 ..< batch {
            for position in 0 ..< sequenceLength {
                let token = flatTokens[row * sequenceLength + position]
                let next = nextTokenByInput[token] ?? token
                logits[(row * sequenceLength + position) * vocabularySize + next] = 1_000
            }
        }
        return LMOutput(
            logits: MLXArray(logits, [batch, sequenceLength, vocabularySize]),
            state: returnsBackendStateForBatches && batch > 1 ? LMOutput.State() : nil
        )
    }
}

private final class MixedCacheRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var forwardBatches: [Int] = []
    private var mambaBatches: [Int] = []
    private var pagedAttentionBatches: [Int] = []
    private var previousStates: [[Float]] = []
    private var badLayoutCount = 0

    func recordForwardBatch(_ value: Int) {
        lock.lock()
        forwardBatches.append(value)
        lock.unlock()
    }

    func recordMambaBatch(_ value: Int) {
        lock.lock()
        mambaBatches.append(value)
        lock.unlock()
    }

    func recordPagedAttentionBatch(_ value: Int) {
        lock.lock()
        pagedAttentionBatches.append(value)
        lock.unlock()
    }

    func recordPreviousMambaState(_ values: [Float]) {
        lock.lock()
        previousStates.append(values)
        lock.unlock()
    }

    func recordBadLayout() {
        lock.lock()
        badLayoutCount += 1
        lock.unlock()
    }

    func forwardBatchSizes() -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return forwardBatches
    }

    func sawMambaBatchSize(_ value: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return badLayoutCount == 0 && mambaBatches.contains(value)
    }

    func sawPagedAttentionBatchSize(_ value: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return badLayoutCount == 0 && pagedAttentionBatches.contains(value)
    }

    func previousMambaSnapshots() -> [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        return previousStates
    }
}

private struct MixedCacheTokenizer: Tokenizer {
    let bosToken: String? = nil
    let eosToken: String? = nil
    let unknownToken: String? = nil

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        text.split(separator: " ").compactMap { Int($0) }
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map(String.init).joined(separator: " ")
    }

    func convertTokenToId(_ token: String) -> Int? {
        Int(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        String(id)
    }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        []
    }
}

private struct MixedCacheUserInputProcessor: UserInputProcessor {
    func prepare(input: UserInput) throws -> LMInput {
        LMInput(text: .init(tokens: MLXArray([Int32]()).reshaped([1, 0])))
    }
}
