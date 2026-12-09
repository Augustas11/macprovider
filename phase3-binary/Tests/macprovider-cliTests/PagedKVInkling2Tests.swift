import Foundation
import MLX
import MLXLMCommon
import MLXNN
@testable import MacProviderCore
@testable import MacProviderCLILib
import XCTest

/// Inkling 2 continuous batching (#2505): the flat visit layout, the
/// four-slot convolution-tail state, the identity gates, and row attention
/// that hands each row exactly what its serial `RotatingKVCache` returns.
final class PagedKVInkling2Tests: XCTestCase {
    /// `mlx-community/Inkling-2-Mini-oQ4e-mtp` `config.json` (snapshot
    /// 3eea0427), the keys the layout reads.
    static let miniConfig = #"""
        {"model_type": "inkling2_loop", "architectures": ["Inkling2LoopForConditionalGeneration"],
         "text_config": {"model_type": "inkling2_loop_text", "num_hidden_layers": 24,
          "sliding_window_size": 1024,
          "local_layer_ids": [0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22],
          "loop_config": {"core_start": 6, "core_end": 18, "num_passes": 3, "gate_rank": 64,
                          "is_varloop": false}}}
        """#

    private func miniObject() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.miniConfig.utf8)) as? [String: Any])
    }

    func testMiniLayoutIsFortyEightVisitsOfAttentionThenTails() throws {
        let layout = try XCTUnwrap(PagedKVInkling2Layout(config: try miniObject()))
        let kinds = layout.expectedCacheKinds
        XCTAssertEqual(kinds.count, 96)
        let attention = stride(from: 0, to: 96, by: 2).map { kinds[$0] }
        XCTAssertTrue(stride(from: 1, to: 96, by: 2).allSatisfy { kinds[$0] == .recurrentMamba })
        XCTAssertEqual(attention.filter { $0 == .slidingWindow(windowTokens: 1024) }.count, 40)
        // Global visits: layer 5, layers 11 and 17 in each of three passes, layer 23.
        let globalVisits = attention.indices.filter { attention[$0] == .pagedAttention }
        XCTAssertEqual(globalVisits, [5, 11, 17, 23, 29, 35, 41, 47])
    }

    func testLayoutRejectsVarloopAndOtherModelTypes() throws {
        var config = try miniObject()
        var text = try XCTUnwrap(config["text_config"] as? [String: Any])
        var loop = try XCTUnwrap(text["loop_config"] as? [String: Any])
        loop["is_varloop"] = true
        text["loop_config"] = loop
        config["text_config"] = text
        XCTAssertNil(PagedKVInkling2Layout(config: config))
        var other = try miniObject()
        var otherText = try XCTUnwrap(other["text_config"] as? [String: Any])
        otherText["model_type"] = "inkling2_text"
        other["text_config"] = otherText
        XCTAssertNil(PagedKVInkling2Layout(config: other))
    }

    func testFlatteningUnwrapsOnlyVisitLists() {
        let simple = KVCacheSimple()
        let ring = RotatingKVCache(maxSize: 8, keep: 0)
        let tails = ArraysCache(size: 4)
        let caches: [KVCache] = [
            CacheList(simple, ArraysCache(size: 4)),
            CacheList(ring, tails),
            CacheList(RotatingKVCache(maxSize: 8, keep: 2), ArraysCache(size: 4)),
            KVCacheSimple(),
        ]
        let flat = PagedKVInkling2Layout.flattened(caches)
        XCTAssertEqual(flat.count, 6)
        XCTAssertTrue((flat[0] as AnyObject) === simple)
        XCTAssertTrue((flat[2] as AnyObject) === ring)
        XCTAssertTrue((flat[3] as AnyObject) === tails)
        XCTAssertTrue(flat[4] is CacheList, "a sink-prefix ring is not a pageable visit")
        XCTAssertEqual(
            PagedKVSharedForwardBackend.CacheKind.kinds(from: Array(flat.prefix(4))),
            [.pagedAttention, .recurrentMamba, .slidingWindow(windowTokens: 8), .recurrentMamba]
        )
    }

    /// The model builds its tails as the fork's `ConvolutionTailCache` (an
    /// `ArraysCache` subclass); a visit holding one flattens and pages like one
    /// holding a plain `ArraysCache`, so CB attaches instead of serving serial.
    func testFlatteningAcceptsTheModelsConvolutionTailCache() {
        let ring = RotatingKVCache(maxSize: 8, keep: 0)
        let tails = ConvolutionTailCache(size: 4)
        let caches: [KVCache] = [
            CacheList(KVCacheSimple(), ConvolutionTailCache(size: 4)),
            CacheList(ring, tails),
            CacheList(KVCacheSimple(), MambaCache()),
        ]
        let flat = PagedKVInkling2Layout.flattened(caches)
        XCTAssertEqual(flat.count, 5)
        XCTAssertTrue((flat[2] as AnyObject) === ring)
        XCTAssertTrue((flat[3] as AnyObject) === tails)
        XCTAssertTrue(flat[4] is CacheList, "a Mamba cache is not a visit's tails")
        XCTAssertEqual(
            PagedKVSharedForwardBackend.CacheKind.kinds(from: Array(flat.prefix(4))),
            [.pagedAttention, .recurrentMamba, .slidingWindow(windowTokens: 8), .recurrentMamba]
        )
    }

    /// SPEC-038 AC-26: a keyed Inkling row is hybrid. Its per-visit
    /// `CacheList` hides the convolution tails from a flat scan, so before the
    /// fix the row took no reply-end checkpoint, committed a checkpoint-less
    /// retained entry, and the next turn failed admission with
    /// `continuous_batching_retained_hybrid_cache_unavailable` (HTTP 503).
    func testInklingVisitCachesAreRecurrentForContinuousBatchingCachedTurns() {
        let visits: [KVCache] = [
            CacheList(RotatingKVCache(maxSize: 1024, keep: 0), ConvolutionTailCache(size: 4)),
            CacheList(KVCacheSimple(), ConvolutionTailCache(size: 4)),
        ]
        // The pre-fix expression misses the tails.
        XCTAssertFalse(ConversationCacheLayers.hasRecurrentLayers(visits))
        let hybrid = ModelRuntime.continuousBatchModelHasRecurrentLayers(visits)
        XCTAssertTrue(hybrid)
        XCTAssertFalse(ModelRuntime.continuousBatchModelHasRecurrentLayers([KVCacheSimple(), KVCacheSimple()]))
        XCTAssertTrue(
            ModelRuntime.continuousBatchModelHasRecurrentLayers([KVCacheSimple(), MambaCache()]),
            "flat hybrids keep their answer")
        // The AC-26 lab hit: a retained sequence at 243 tokens, no checkpoint.
        XCTAssertFalse(ModelRuntime.hasUsableRetainedHandoff(
            retainedPagedKV: true, retainedCheckpointTokens: nil,
            cachedPromptTokens: 243, modelHasRecurrentLayers: hybrid))
        XCTAssertEqual(
            ModelRuntime.cachedHitFenceReason(
                mode: .on, cachedPromptTokens: 243, hasRetainedPagedKVHandoff: false,
                cachedTurnsEnabled: true, cachedTurnsAccepted: true),
            .stickyCacheHandoffUnavailable,
            "a checkpoint-less hybrid hit re-prefills cold instead of entering admission")
        // With the reply-end checkpoint at the cached length the handoff is usable.
        XCTAssertTrue(ModelRuntime.hasUsableRetainedHandoff(
            retainedPagedKV: true, retainedCheckpointTokens: 243,
            cachedPromptTokens: 243, modelHasRecurrentLayers: hybrid))
    }

    func testAllowlistedIdentityIsAVerifiedPagedFamily() throws {
        let data = Data(Self.miniConfig.utf8)
        let capabilities = ModelRuntime.pagedKVModelCapabilities(
            modelID: "thinkingmachines/inkling-2-mini", configJSONData: data
        )
        XCTAssertEqual(capabilities.modelFamily, "inkling2")
        XCTAssertTrue(PagedKVAttachGate.recognizedModelFamilies.contains("inkling2"))
        XCTAssertTrue(capabilities.hybridDecoderArchitectureVerified)
        XCTAssertEqual(capabilities.recurrentStateLayout, .inkling2ConvTailFourSlot)
        let layout = try XCTUnwrap(capabilities.inkling2Layout)
        XCTAssertTrue(ModelRuntime.measuredMixedPagedKVTopology(
            layout.expectedCacheKinds, modelCapabilities: capabilities
        ))
        XCTAssertFalse(ModelRuntime.measuredMixedPagedKVTopology(
            Array(layout.expectedCacheKinds.dropLast(2)), modelCapabilities: capabilities
        ))
        // Another identity with the same config is not admitted.
        let other = ModelRuntime.pagedKVModelCapabilities(modelID: "someone/inkling-copy", configJSONData: data)
        XCTAssertFalse(other.hybridDecoderArchitectureVerified)
        XCTAssertNil(other.inkling2Layout)
        XCTAssertEqual(other.recurrentStateLayout, .mambaTwoSlot)
    }

    /// Regression for Studio e2e r1: Inkling's real 48-visit `[CacheList]`
    /// (8 global `KVCacheSimple` + 40 sliding-window keep-0 `RotatingKVCache`,
    /// each paired with `ConvolutionTailCache`) must classify as `"mixed"`,
    /// attach paged KV (never `fallback_paged_fallback_cache_class`), and be
    /// eligible for continuous batching under both default-on coverage and an
    /// explicit CB policy tuple carrying `cache_class: "mixed"`.
    func testInklingRealCacheListClassifiesAsMixedAttachesPagedKVAndEnablesCB() throws {
        let modelID = "thinkingmachines/inkling-2-mini"
        let modelSHA = "75509c7fcd864d109d542676ed14763a2c5c570c731f3c1d1180d0207b6b9b34"
        let metallibSHA = String(repeating: "a", count: 64)
        let hardwareClass = "apple-silicon:Apple M5:ram-32gb"
        let kernelID = PagedKVGatherKernel.registeredKernelName
        let parityLabel = "sdpa-parity-v1"
        let data = Data(Self.miniConfig.utf8)

        let globalVisits: Set<Int> = [5, 11, 17, 23, 29, 35, 41, 47]
        let realInklingCaches: [KVCache] = (0 ..< 48).map { visit in
            let attention: KVCache = globalVisits.contains(visit)
                ? KVCacheSimple()
                : RotatingKVCache(maxSize: 1024, keep: 0)
            return CacheList(attention, ConvolutionTailCache(size: 4))
        }

        let runtimeCacheClass = ModelRuntime.pagedKVRuntimeCacheClass(caches: realInklingCaches)
        XCTAssertEqual(runtimeCacheClass, "mixed")

        let capabilities = ModelRuntime.pagedKVModelCapabilities(modelID: modelID, configJSONData: data)
        XCTAssertTrue(capabilities.hybridDecoderArchitectureVerified)
        XCTAssertTrue(PagedKVAttachGate.supportsCacheClass(
            runtimeCacheClass,
            hybridDecoderArchitectureVerified: capabilities.hybridDecoderArchitectureVerified
        ))

        let flattenedKinds = try XCTUnwrap(
            PagedKVSharedForwardBackend.CacheKind.kinds(from: PagedKVInkling2Layout.flattened(realInklingCaches))
        )
        XCTAssertTrue(ModelRuntime.measuredMixedPagedKVTopology(flattenedKinds, modelCapabilities: capabilities))

        let config = PagedKVConfig(enabled: true, blockSizeTokens: 32, maxPhysicalBlocks: 64)
        let proof = PagedKVHardwareSizingProof(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: capabilities.modelFamily,
            hardwareClass: hardwareClass,
            metallibSHA256: metallibSHA,
            kernelIdentifier: kernelID,
            blockSizeTokens: config.blockSizeTokens,
            maxPhysicalBlocks: config.maxPhysicalBlocks,
            maxResidentTokens: config.blockSizeTokens * config.maxPhysicalBlocks,
            parityLabel: parityLabel
        )
        let observed = PagedKVObservedRuntimeIdentity(
            hardwareClass: hardwareClass,
            metallibSHA256: metallibSHA,
            kernelIdentifier: kernelID,
            parityLabel: parityLabel,
            moeDispatchProven: true,
            poolEpoch: proof.poolEpoch,
            source: .runtimeMeasurement
        )
        let gates = PagedKVGates(
            identityAvailable: true,
            observedHardwareClass: hardwareClass,
            metallibAvailable: true,
            kernelRegistered: true,
            parityEstablished: true,
            hardwareSizingProof: proof,
            observedMetallibSHA256: metallibSHA,
            observedKernelIdentifier: kernelID,
            observedParityLabel: parityLabel,
            moeDispatchProven: true,
            engineBridgeAvailable: true,
            observedRuntimeIdentity: observed
        )

        let decision = PagedKVAttachGate.decide(
            config: config,
            runtimeCacheClass: runtimeCacheClass,
            kvBits: nil,
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: capabilities.modelFamily,
            requiresMoEDispatch: true,
            hybridDecoderArchitectureVerified: capabilities.hybridDecoderArchitectureVerified,
            gates: gates
        )
        let descriptor = try XCTUnwrap(decision.descriptor, "Inkling real CacheList must attach paged KV, got \(decision)")
        XCTAssertNil(decision.reason)

        let requestedTuple = ContinuousBatchingRequestedTuple(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            cacheClass: runtimeCacheClass,
            kvDType: .fp16,
            requiresMoE: true,
            hardwareClass: hardwareClass,
            metallibSHA256: metallibSHA,
            kernelIdentifier: kernelID,
            parityLabel: parityLabel,
            poolEpoch: descriptor.poolEpoch
        )
        let explicitTuple = ContinuousBatchingAcceptedTuple(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            cacheClass: "mixed",
            kvDType: .fp16,
            requiresMoE: true,
            hardwareClass: hardwareClass,
            metallibSHA256: metallibSHA,
            kernelIdentifier: kernelID
        )
        for coverage in [
            ContinuousBatchingAcceptanceCoverage.defaultOn(revocations: [], acceptedTuples: [explicitTuple]),
            ContinuousBatchingAcceptanceCoverage(acceptedTuples: [explicitTuple]),
        ] {
            let cb = ContinuousBatchingPolicy.capability(
                mode: .canary,
                maxBatch: 2,
                queueLimit: nil,
                kvBits: nil,
                draftConfigured: false,
                schedulerBackendAvailable: true,
                pagedKVDecision: decision,
                requestedTuple: requestedTuple,
                acceptanceCoverage: coverage
            )
            XCTAssertNil(cb.unsupportedReason)
            XCTAssertFalse(cb.shouldUseSerialPath)
            XCTAssertEqual(cb.maxActiveRows, 2)
        }

        // Non-visit CacheLists (e.g. MambaCache children) must remain "CacheList" and fail closed.
        let nonInklingCaches: [KVCache] = [CacheList(KVCacheSimple(), MambaCache())]
        let nonInklingClass = ModelRuntime.pagedKVRuntimeCacheClass(caches: nonInklingCaches)
        XCTAssertEqual(nonInklingClass, "CacheList")
        let rejected = PagedKVAttachGate.decide(
            config: config,
            runtimeCacheClass: nonInklingClass,
            kvBits: nil,
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: capabilities.modelFamily,
            requiresMoEDispatch: true,
            hybridDecoderArchitectureVerified: capabilities.hybridDecoderArchitectureVerified,
            gates: gates
        )
        XCTAssertEqual(rejected, .fallback(.cacheClass))
    }

    /// Regression for Studio e2e r2: exercises the real startup path for an
    /// Inkling 2 `CacheList` model with `continuous_batching: on` and an
    /// `inkling2_dspark_v1` native-MTP drafter configured (`native_mtp: auto`).
    /// Proves:
    /// 1. Pre-model `ServeCommand.runContinuousBatchingPreflight` admits strict
    ///    `on` when the production scheduler bridge is installed;
    /// 2. The async production `makeContinuousBatchScheduler` builds a real
    ///    `PagedKVSharedForwardBackend` scheduler from Inkling's 48-visit
    ///    `[CacheList]` container even with the serial-native drafter present
    ///    (and regardless of packed-round byte capacity);
    /// 3. `ModelRuntime` reports `schedulerBackendAvailable` (active CB,
    ///    `unsupportedReason == nil`), passes `validateStrictStartup`, and
    ///    passes `ServeCommand.validatePostLoadContinuousBatchingPreflight`;
    /// 4. An unattached runtime still fails closed in post-load strict preflight.
    func testInklingStartupPathWithCBOnAndSerialNativeDrafterPassesPreflightAndHasScheduler() async throws {
        // Avoid probing Metal on headless CI runners without a GPU while still
        // exercising `continuousBatchDecodeRowBound` and `PagedKVSharedForwardBackend`.
        let previousGPUArch = getenv("MLX_METAL_GPU_ARCH").map { String(cString: $0) }
        setenv("MLX_METAL_GPU_ARCH", "applegpu_g15d", 1)
        defer {
            if let previousGPUArch {
                setenv("MLX_METAL_GPU_ARCH", previousGPUArch, 1)
            } else {
                unsetenv("MLX_METAL_GPU_ARCH")
            }
        }
        let modelID = "thinkingmachines/inkling-2-mini"
        let modelSHA = "75509c7fcd864d109d542676ed14763a2c5c570c731f3c1d1180d0207b6b9b34"
        let metallibSHA = String(repeating: "a", count: 64)
        let hardwareClass = "apple-silicon:Apple M3 Ultra:ram-256gb"
        let kernelID = PagedKVGatherKernel.registeredKernelName
        let parityLabel = "sdpa-parity-v1"

        var serveConfig = AppConfig.defaults()
        serveConfig.model = modelID
        serveConfig.continuousBatching = .on
        serveConfig.continuousBatchingExplicitlyConfigured = true
        serveConfig.maxConcurrencyOverride = 2
        serveConfig.nativeMTPMode = .auto
        XCTAssertNoThrow(try ServeCommand.runContinuousBatchingPreflight(serveConfig))

        var moeConfigObject = try miniObject()
        var textConfig = try XCTUnwrap(moeConfigObject["text_config"] as? [String: Any])
        textConfig["num_experts"] = 128
        textConfig["num_experts_per_tok"] = 8
        moeConfigObject["text_config"] = textConfig
        let moeConfigData = try JSONSerialization.data(withJSONObject: moeConfigObject)

        let model = InklingStartupFakeCacheListModel()
        let container = ModelContainer(
            context: ModelContext(
                configuration: ModelConfiguration(id: modelID),
                model: model,
                processor: InklingStartupStubProcessor(),
                tokenizer: InklingStartupStubTokenizer()
            )
        )
        let drafter = MTPDrafterContainer(
            context: MTPDrafterContext(
                configuration: ModelConfiguration(id: modelID),
                model: InklingStartupStubSerialDrafter()
            )
        )

        let runtimeCacheClass = try await container.perform { context in
            try ModelRuntime.pagedKVRuntimeCacheClass(
                model: context.model,
                baseParameters: GenerateParameters()
            )
        }
        XCTAssertEqual(runtimeCacheClass, "mixed")

        let capabilities = ModelRuntime.pagedKVModelCapabilities(modelID: modelID, configJSONData: moeConfigData)
        XCTAssertEqual(capabilities.modelFamily, "inkling2")
        XCTAssertTrue(capabilities.requiresMoEDispatch)
        XCTAssertTrue(capabilities.hybridDecoderArchitectureVerified)

        let pagedConfig = PagedKVConfig(enabled: true, blockSizeTokens: 16, maxPhysicalBlocks: 3145)
        let proof = PagedKVHardwareSizingProof(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: capabilities.modelFamily,
            hardwareClass: hardwareClass,
            metallibSHA256: metallibSHA,
            kernelIdentifier: kernelID,
            blockSizeTokens: pagedConfig.blockSizeTokens,
            maxPhysicalBlocks: pagedConfig.maxPhysicalBlocks,
            maxResidentTokens: pagedConfig.blockSizeTokens * pagedConfig.maxPhysicalBlocks,
            parityLabel: parityLabel
        )
        let observed = PagedKVObservedRuntimeIdentity(
            hardwareClass: hardwareClass,
            metallibSHA256: metallibSHA,
            kernelIdentifier: kernelID,
            parityLabel: parityLabel,
            moeDispatchProven: true,
            poolEpoch: proof.poolEpoch,
            source: .runtimeMeasurement
        )
        let gates = PagedKVGates(
            identityAvailable: true,
            observedHardwareClass: hardwareClass,
            metallibAvailable: true,
            kernelRegistered: true,
            parityEstablished: true,
            hardwareSizingProof: proof,
            observedMetallibSHA256: metallibSHA,
            observedKernelIdentifier: kernelID,
            observedParityLabel: parityLabel,
            moeDispatchProven: true,
            engineBridgeAvailable: true,
            observedRuntimeIdentity: observed
        )
        let decision = PagedKVAttachGate.decide(
            config: pagedConfig,
            runtimeCacheClass: runtimeCacheClass,
            kvBits: nil,
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: capabilities.modelFamily,
            requiresMoEDispatch: capabilities.requiresMoEDispatch,
            hybridDecoderArchitectureVerified: capabilities.hybridDecoderArchitectureVerified,
            gates: gates
        )
        let descriptor = try XCTUnwrap(decision.descriptor, "expected Inkling attach decision, got \(decision)")

        let requestedTuple = ContinuousBatchingRequestedTuple(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            cacheClass: runtimeCacheClass,
            kvDType: .fp16,
            requiresMoE: capabilities.requiresMoEDispatch,
            hardwareClass: hardwareClass,
            metallibSHA256: metallibSHA,
            kernelIdentifier: kernelID,
            parityLabel: parityLabel,
            poolEpoch: descriptor.poolEpoch
        )
        let inklingAdmission = Self.makeInklingAdmissionCapability(
            modelID: modelID,
            modelSHA: modelSHA,
            completeWindowBytesByDepth: [1024, 2048, 3072, 4096, 5120, 6144, 7168]
        )
        let inklingAdmissionEmptyWindow = Self.makeInklingAdmissionCapability(
            modelID: modelID,
            modelSHA: modelSHA,
            completeWindowBytesByDepth: []
        )
        let replayAuthority = ContinuousBatchRuntimeReplayAuthority.inMemoryForTests(durableAvailable: true)

        // Production async overload: real CacheList container + Inkling native
        // drafter with valid signed round-byte capacity builds a scheduler.
        let productionScheduler = await ModelRuntime.makeContinuousBatchScheduler(
            decision: decision,
            tuple: requestedTuple,
            container: container,
            nativeMTPDrafterContainer: drafter,
            nativeMTPAdmissionCapability: inklingAdmission,
            backendOverride: nil,
            maxBatch: 2,
            queueLimit: nil,
            queueWaitTimeoutMS: nil,
            prefillTokensPerIteration: nil,
            maxContextTokens: 4096,
            modelID: modelID,
            modelSHA256: modelSHA,
            modelCapabilities: capabilities,
            weightsGeneration: 1,
            kvBitsOverride: nil,
            prefillStepSize: 512,
            replayAuthority: replayAuthority,
            cachedTurns: false
        )
        XCTAssertNotNil(productionScheduler)

        // Missing signed round-byte capacity fails closed for Inkling too.
        let inklingMissingCapacityScheduler = await ModelRuntime.makeContinuousBatchScheduler(
            decision: decision,
            tuple: requestedTuple,
            container: container,
            nativeMTPDrafterContainer: drafter,
            nativeMTPAdmissionCapability: inklingAdmissionEmptyWindow,
            backendOverride: nil,
            maxBatch: 2,
            queueLimit: nil,
            queueWaitTimeoutMS: nil,
            prefillTokensPerIteration: nil,
            maxContextTokens: 4096,
            modelID: modelID,
            modelSHA256: modelSHA,
            modelCapabilities: capabilities,
            weightsGeneration: 1,
            kvBitsOverride: nil,
            prefillStepSize: 512,
            replayAuthority: replayAuthority,
            cachedTurns: false
        )
        XCTAssertNil(inklingMissingCapacityScheduler)

        // Contrast: a packed CB native-MTP adapter missing round byte capacity
        // still fails closed and returns nil.
        let packedMissingCapacity = Self.makeInklingAdmissionCapability(
            modelID: modelID,
            modelSHA: modelSHA,
            familyAdapter: "qwen3_5_mtp_v1",
            sourceLayout: "separate_artifact",
            cacheClass: "paged_kv",
            completeWindowBytesByDepth: []
        )
        let packedRefusedScheduler = await ModelRuntime.makeContinuousBatchScheduler(
            decision: decision,
            tuple: requestedTuple,
            container: container,
            nativeMTPDrafterContainer: drafter,
            nativeMTPAdmissionCapability: packedMissingCapacity,
            backendOverride: nil,
            maxBatch: 2,
            queueLimit: nil,
            queueWaitTimeoutMS: nil,
            prefillTokensPerIteration: nil,
            maxContextTokens: 4096,
            modelID: modelID,
            modelSHA256: modelSHA,
            modelCapabilities: capabilities,
            weightsGeneration: 1,
            kvBitsOverride: nil,
            prefillStepSize: 512,
            replayAuthority: replayAuthority,
            cachedTurns: false
        )
        XCTAssertNil(packedRefusedScheduler)

        let acceptedTuple = ContinuousBatchingAcceptedTuple(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            cacheClass: "mixed",
            kvDType: .fp16,
            requiresMoE: true,
            hardwareClass: hardwareClass,
            metallibSHA256: metallibSHA,
            kernelIdentifier: kernelID
        )
        let runtime = ModelRuntime(
            modelID: modelID,
            modelHash: modelSHA,
            pagedKVConfig: pagedConfig,
            maxBatch: 2,
            continuousBatchingMode: .on,
            continuousBatchingAcceptanceCoverage: ContinuousBatchingAcceptanceCoverage(acceptedTuples: [acceptedTuple]),
            continuousBatchingModeExplicitlyConfigured: true,
            continuousBatchingDurableReplayAuthorityAvailable: true,
            nativeMTPMode: .auto,
            nativeMTPDrafterContainer: drafter,
            labNativeMTPAdmissionCapability: inklingAdmission,
            nativeMTPSerialSelfCheckPassed: true,
            warmSwapEnabled: false,
            pagedKVObservedRuntimeIdentity: observed,
            pagedKVHardwareSizingProof: proof,
            pagedKVRuntimeCacheClass: runtimeCacheClass,
            pagedKVSchedulerBackendInstalled: true,
            pagedKVModelCapabilities: capabilities,
            container: container,
            continuousBatchingBackend: InklingStartupStubSchedulerBackend(),
            loader: { _ in throw InklingStartupTestError.unexpectedLoaderCall }
        )

        let capability = await runtime.continuousBatchingCapabilityForTest()
        XCTAssertEqual(capability.mode, ContinuousBatchingMode.on)
        XCTAssertNil(capability.unsupportedReason)
        XCTAssertFalse(capability.shouldUseSerialPath)
        XCTAssertNoThrow(try ContinuousBatchingPolicy.validateStrictStartup(capability))

        let strictCapability = await runtime.continuousBatchingStrictStartupCapability()
        XCTAssertEqual(strictCapability.mode, ContinuousBatchingMode.on)
        XCTAssertNil(strictCapability.unsupportedReason)

        let snapshot = await runtime.currentSnapshot()
        let cbSnapshot = try XCTUnwrap(snapshot.continuousBatching)
        XCTAssertTrue(cbSnapshot.active)
        XCTAssertEqual(cbSnapshot.pagedKVDecision, "attached")
        XCTAssertEqual(cbSnapshot.cacheClass, "mixed")
        XCTAssertNil(cbSnapshot.unsupportedReason)

        do {
            try await ServeCommand.validatePostLoadContinuousBatchingPreflight(serveConfig, runtime: runtime)
        } catch {
            XCTFail("expected post-load CB strict preflight to pass for attached Inkling runtime, got \(error)")
        }

        // Unattached runtime must still fail closed on post-load strict preflight.
        let unattachedRuntime = ModelRuntime(
            modelID: modelID,
            modelHash: modelSHA,
            pagedKVConfig: pagedConfig,
            maxBatch: 2,
            continuousBatchingMode: .on,
            continuousBatchingAcceptanceCoverage: ContinuousBatchingAcceptanceCoverage(acceptedTuples: [acceptedTuple]),
            continuousBatchingModeExplicitlyConfigured: true,
            continuousBatchingDurableReplayAuthorityAvailable: true,
            nativeMTPMode: .auto,
            warmSwapEnabled: false,
            pagedKVObservedRuntimeIdentity: nil,
            pagedKVHardwareSizingProof: nil,
            pagedKVRuntimeCacheClass: "CacheList",
            pagedKVSchedulerBackendInstalled: false,
            pagedKVModelCapabilities: capabilities,
            container: container,
            continuousBatchingBackend: nil,
            loader: { _ in throw InklingStartupTestError.unexpectedLoaderCall }
        )
        do {
            try await ServeCommand.validatePostLoadContinuousBatchingPreflight(serveConfig, runtime: unattachedRuntime)
            XCTFail("expected post-load CB strict preflight to fail closed for unattached runtime")
        } catch {
            // Expected ExitCode(2) failure.
        }
    }

    func testUncensoredInkling2MiniSharesAllowlistLayoutAndKeyNormalizationWithBase() throws {
        let baseID = "thinkingmachines/inkling-2-mini"
        let uncensoredID = "openuncensored/inkling-2-mini-uncensored"
        let configData = Data(Self.miniConfig.utf8)

        let baseCaps = ModelRuntime.pagedKVModelCapabilities(modelID: baseID, configJSONData: configData)
        let uncensoredCaps = ModelRuntime.pagedKVModelCapabilities(modelID: uncensoredID, configJSONData: configData)
        XCTAssertEqual(uncensoredCaps.modelFamily, "inkling2")
        XCTAssertTrue(uncensoredCaps.hybridDecoderArchitectureVerified)
        XCTAssertEqual(uncensoredCaps.recurrentStateLayout, .inkling2ConvTailFourSlot)
        XCTAssertEqual(uncensoredCaps, baseCaps)

        let layout = try XCTUnwrap(uncensoredCaps.inkling2Layout)
        XCTAssertEqual(layout, try XCTUnwrap(baseCaps.inkling2Layout))
        XCTAssertEqual(layout.expectedCacheKinds.count, 96)

        let caches: [KVCache] = [
            CacheList(KVCacheSimple(), ConvolutionTailCache(size: 4)),
            KVCacheSimple(),
            KVCacheSimple(),
        ]
        XCTAssertEqual(PagedKVInkling2Layout.flattened(caches).count, 4)

        let rateCard = try AutotuneStaticInputs.decodeRateCard(Data(AutotuneStaticInputs.bakedRateCardJSON.utf8))
        let inklingMatch = try XCTUnwrap(rateCard.rowForRecommendation(modelKey: uncensoredID))
        XCTAssertEqual(
            AutotuneModelKeyNormalizer.normalize(uncensoredID),
            "openuncensored/inkling-2-mini-uncensored"
        )
        XCTAssertEqual(
            rateCard.servedModelKey(modelKey: uncensoredID, rateCardKey: inklingMatch.key),
            uncensoredID
        )
        let qwenUncensoredID = "qwen/qwen3.8-27b-uncensored"
        let qwenMatch = try XCTUnwrap(rateCard.rowForRecommendation(modelKey: qwenUncensoredID))
        XCTAssertEqual(
            AutotuneModelKeyNormalizer.normalize(qwenUncensoredID),
            "qwen3.8-27b-uncensored"
        )
        XCTAssertEqual(
            rateCard.servedModelKey(modelKey: qwenUncensoredID, rateCardKey: qwenMatch.key),
            qwenUncensoredID
        )
    }

    private static func makeInklingAdmissionCapability(
        modelID: String,
        modelSHA: String,
        familyAdapter: String = NativeMTPAdmissionSidecar.inkling2DSparkFamilyAdapter,
        sourceLayout: String = "checkpoint_mtp",
        cacheClass: String = NativeMTPAdmissionSidecar.serialNativeCacheClass,
        completeWindowBytesByDepth: [Int]
    ) -> NativeMTPAdmissionCapability {
        NativeMTPAdmissionCapability(
            tupleSHA256: String(repeating: "1", count: 64),
            sidecarSHA256: String(repeating: "0", count: 64),
            modelID: modelID,
            modelRevision: modelSHA,
            targetArtifactSHA256: modelSHA,
            mtpArtifactSHA256: modelSHA,
            tokenizerSHA256: String(repeating: "3", count: 64),
            mtpManifestSHA256: String(repeating: "4", count: 64),
            familyAdapter: familyAdapter,
            sourceLayout: sourceLayout,
            predictionLayerCount: 3,
            maxProposalDepth: 6,
            completeWindowBytesByDepth: completeWindowBytesByDepth,
            throughputDeltaPPM: 10_000,
            maxPromptTokens: 32_768,
            maxCompletionTokens: 4_096,
            cacheClass: cacheClass,
            stateClass: "hybrid_stageable_rewindable",
            quantization: NativeMTPAdmissionSidecar.Quantization(target: "mlx_oq4e", mtp: "bf16"),
            providerRevision: String(repeating: "a", count: 40),
            upstreamMLXSwiftLMRevision: KVBuildIdentity.mlxSwiftLMRevision,
            qualifiedSlots: 1,
            maxNativeActiveRows: 1,
            spec023ReleaseID: "inkling2-startup-test",
            spec023SourceCommit: String(repeating: "a", count: 40),
            spec023BuildDigestSHA256: String(repeating: "b", count: 64),
            spec023LiveExecutableCDHash: String(repeating: "c", count: 40),
            evidenceArtifactSHA256: [String(repeating: "5", count: 64)],
            challengeBankSignerKeyID: "inkling2-test-key",
            revocationSignerKeyID: "inkling2-test-key",
            selfTestChallengeBank: NativeMTPSelfTestChallengeBank(
                releaseID: "inkling2-startup-test",
                challengeBankPath: "native-mtp-selftest-bank.json",
                challengeBankSHA256: String(repeating: "6", count: 64),
                signaturePath: "native-mtp-selftest-bank.json.sig",
                signerKeyID: "inkling2-test-key",
                signatureSHA256: String(repeating: "7", count: 64)
            ),
            capturedArtifacts: nil
        )
    }

    func testFourSlotTailsPackAndSyncByRow() throws {
        try requireMetal()
        try Device.withDefaultDevice(.cpu) {
            let layout = PagedKVRecurrentStateLayout.inkling2ConvTailFourSlot
            XCTAssertEqual(layout.slotCount(layer: 7), 4)
            let rows = (0 ..< 3).map { row -> ArraysCache in
                let cache = layout.makeRecurrentCache(layer: 1)
                XCTAssertTrue(cache is ConvolutionTailCache)
                for slot in 0 ..< 4 {
                    cache[slot] = MLXArray.full([1, 3, 2 + slot], values: MLXArray(Float(10 * row + slot)))
                }
                return cache
            }
            let batch = layout.makeRecurrentCache(layer: 1)
            try PagedKVSharedForwardBackend.packMambaRows(rows, into: batch, stateLayout: layout, layer: 1)
            XCTAssertEqual(batch.state.map(\.shape), (0 ..< 4).map { [3, 3, 2 + $0] })
            batch[3] = batch[3]! + 1
            PagedKVSharedForwardBackend.syncMambaRows(from: batch, into: rows, stateLayout: layout, layer: 1)
            for (row, cache) in rows.enumerated() {
                XCTAssertEqual(cache[3]!.asArray(Float.self), Array(repeating: Float(10 * row + 4), count: 15))
                XCTAssertEqual(cache[0]!.asArray(Float.self), Array(repeating: Float(10 * row), count: 6))
            }
        }
    }

    /// A one-row paged cache hands the model what `RotatingKVCache` returns,
    /// with the rotation `ringRotation` reports, for every update schedule.
    func testRowAttentionMatchesRotatingCacheKeysAndRotation() throws {
        try requireMetal()
        let window = 8
        let schedules: [[Int]] = [[10, 5], [3], [12, 1], [8], [2, 2, 2], [10, 5, 1, 1, 3]]
        Device.withDefaultDevice(.cpu) {
            for chunks in schedules {
                let rotating = RotatingKVCache(maxSize: window, keep: 0)
                let paged = makeCache(windowTokens: window)
                var position = 0
                for (step, count) in (chunks + Array(repeating: 1, count: 3 * window + 3)).enumerated() {
                    let keys = Self.positions(position, count)
                    position += count
                    let expected = rotating.update(keys: keys, values: keys).0
                    let expectedRotation = count == 1 ? rotating.ringRotation ?? -1 : 0
                    XCTAssertEqual(paged.rowOffsets, [position - count])
                    var seen: KVCacheRowAttentionView?
                    _ = paged.updateAndAttendRows(keys: keys, values: keys) { row, view in
                        XCTAssertEqual(row, 0)
                        seen = view
                        return MLXArray.zeros([1, 1, 1])
                    }
                    XCTAssertEqual(
                        seen?.keys.asArray(Float.self), expected.asArray(Float.self),
                        "chunks \(chunks), update \(step)")
                    XCTAssertEqual(seen?.ringRotation, expectedRotation, "chunks \(chunks), update \(step)")
                }
            }
        }
    }

    /// Batched rows at different offsets: every row writes its own cache and
    /// attends over its own serial ring, and the outputs come back in row order.
    func testBatchedRowAttentionGivesEachRowItsSerialRing() throws {
        try requireMetal()
        let window = 8
        Device.withDefaultDevice(.cpu) {
            let rowChunks: [[Int]] = [[10, 5], [3], [12, 1, 1, 1]]
            var references: [RotatingKVCache] = []
            var rows: [PagedKVCache] = []
            var positions: [Int] = []
            for chunks in rowChunks {
                let rotating = RotatingKVCache(maxSize: window, keep: 0)
                let paged = makeCache(windowTokens: window)
                var position = 0
                for count in chunks {
                    let keys = Self.positions(position, count)
                    position += count
                    _ = rotating.update(keys: keys, values: keys)
                    _ = paged.update(keys: keys, values: keys)
                }
                references.append(rotating)
                rows.append(paged)
                positions.append(position)
            }
            let batch = PagedKVSharedForwardBackend.batchLayerCacheForTest(rowCaches: rows, rowAttention: true)
            guard let rowBatch = batch as? KVCacheRowAttentionProtocol else {
                return XCTFail("a row-attention batch conforms to KVCacheRowAttentionProtocol")
            }
            for step in 0 ..< 2 * window + 3 {
                XCTAssertEqual(rowBatch.rowOffsets, positions)
                let keys = concatenated(positions.map { Self.positions($0, 1) }, axis: 0)
                let expected = references.indices.map { row -> ([Float], Int) in
                    let k = Self.positions(positions[row], 1)
                    let presented = references[row].update(keys: k, values: k).0.asArray(Float.self)
                    return (presented, references[row].ringRotation ?? -1)
                }
                let out = rowBatch.updateAndAttendRows(keys: keys, values: keys) { row, view in
                    XCTAssertEqual(view.keys.asArray(Float.self), expected[row].0, "row \(row), step \(step)")
                    XCTAssertEqual(view.ringRotation, expected[row].1, "row \(row), step \(step)")
                    return MLXArray([Float(row)]).reshaped(1, 1)
                }
                XCTAssertEqual(out.asArray(Float.self), [0, 1, 2])
                positions = positions.map { $0 + 1 }
            }
        }
    }

    private static func positions(_ start: Int, _ count: Int) -> MLXArray {
        MLXArray((start ..< start + count).map(Float.init), [1, 1, count, 1])
    }

    /// The batched isolation attach probe prefills on the serve rule: an
    /// Inkling backend reserves the prompt's last token for its own forward
    /// (`schedulerSerialPrefillReservesLastToken`), as `Inkling2Model.prepare`
    /// does for the serial reference. A whole-prompt forward gives the conv
    /// tails a different chunk history than serial and serve, which read as a
    /// cross-row divergence and refused attach on the Studio.
    func testIsolationProbePrefillsOnTheServePartitionForInkling() throws {
        XCTAssertEqual(
            PagedKVRuntimeParityProbe.moeProbePrefillChunks(promptCount: 13, reservesLastToken: true),
            [0 ..< 12, 12 ..< 13]
        )
        XCTAssertEqual(
            PagedKVRuntimeParityProbe.moeProbePrefillChunks(promptCount: 13, reservesLastToken: false),
            [0 ..< 13]
        )
        XCTAssertEqual(
            PagedKVRuntimeParityProbe.moeProbePrefillChunks(promptCount: 1, reservesLastToken: true),
            [0 ..< 1]
        )
        let container = ModelContainer(
            context: ModelContext(
                configuration: ModelConfiguration(id: "thinkingmachines/inkling-2-mini"),
                model: InklingStartupFakeCacheListModel(),
                processor: InklingStartupStubProcessor(),
                tokenizer: InklingStartupStubTokenizer()
            )
        )
        let inkling = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 8,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.pagedAttention, .recurrentMamba],
            recurrentStateLayout: .inkling2ConvTailFourSlot
        )
        XCTAssertTrue(ModelRuntime.schedulerSerialPrefillReservesLastToken(backend: inkling))
        let mamba = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 8,
            poolEpoch: 1,
            layerCount: 2,
            cacheKinds: [.pagedAttention, .recurrentMamba]
        )
        XCTAssertFalse(ModelRuntime.schedulerSerialPrefillReservesLastToken(backend: mamba))
    }

    /// A failed batched isolation probe is named in the attach fallback, not
    /// read as the metallib gate `PagedKVGates.runtimeClosed` closes first.
    func testFailedBatchedIsolationNamesTheIsolationGateInTheAttachFallback() throws {
        let parity = PagedKVRuntimeParityProbeResult(
            established: true, nLayers: 2, nNew: 4, gatherKernelCalls: 8, maxLogicalBlocks: 2,
            nonIdentityPermutation: true
        )
        let diverged = PagedKVRuntimeMoEProbeResult(
            proven: false, rowsDecodedInSharedForward: 2, rowFailures: 0, crossRowDivergences: 10,
            sharedForwardParityProven: true,
            parityTokensCompared: PagedKVRuntimeParityProbe.sharedForwardParityTokens,
            challengeDistinguishing: true
        )
        let passed = PagedKVRuntimeMoEProbeResult(
            proven: true, rowsDecodedInSharedForward: 2, rowFailures: 0, crossRowDivergences: 0,
            sharedForwardParityProven: true,
            parityTokensCompared: PagedKVRuntimeParityProbe.sharedForwardParityTokens,
            challengeDistinguishing: true
        )
        XCTAssertNil(ModelRuntime.pagedKVFailedProbeGate(parity: nil, isolation: nil))
        XCTAssertNil(ModelRuntime.pagedKVFailedProbeGate(parity: parity, isolation: passed))
        XCTAssertEqual(ModelRuntime.pagedKVFailedProbeGate(parity: parity, isolation: diverged), "batched_isolation")
        XCTAssertEqual(ModelRuntime.pagedKVFailedProbeGate(parity: parity, isolation: nil), "batched_isolation")
        XCTAssertEqual(
            ModelRuntime.pagedKVFailedProbeGate(parity: .failClosed(nNew: 4), isolation: passed), "parity"
        )

        let gate = ModelRuntime.pagedKVFailedProbeGate(parity: parity, isolation: diverged)
        let named = ModelRuntime.pagedKVAttachDecisionNamingFailedProbeGate(.fallback(.metallib), gate: gate)
        XCTAssertEqual(named, .fallback(.parity))
        XCTAssertEqual(
            ModelRuntime.pagedKVAttachDecisionLogLine(named, failedProbeGate: gate),
            "event=paged_kv_attach status=fallback reason=paged_fallback_parity detail=batched_isolation"
        )
        // A failed single-row parity probe cannot tell a missing metallib
        // apart, so it keeps the chain's reason; no probe failure, no rename.
        XCTAssertEqual(
            ModelRuntime.pagedKVAttachDecisionNamingFailedProbeGate(.fallback(.metallib), gate: "parity"),
            .fallback(.metallib)
        )
        XCTAssertEqual(
            ModelRuntime.pagedKVAttachDecisionNamingFailedProbeGate(.fallback(.metallib), gate: nil),
            .fallback(.metallib)
        )
    }

    /// The attach probe's 2-row batched decode on the real Inkling layout
    /// (one `CacheList(attention, ConvolutionTailCache(4))` visit, flat in the
    /// batch, row attention, four-slot tails packed by row) is token-exact
    /// against each row's serial `TokenIterator` decode. The fake's tails
    /// fold in each forward's length, as Inkling's convolutions depend on the
    /// prompt partition, and its `prepare` reserves the last token as
    /// `Inkling2Model.prepare` does: a probe that prefills the whole prompt in
    /// one forward diverges from serial and fails this test.
    func testInklingBatchedIsolationProbeIsTokenExactAgainstSerial() async throws {
        try requireMetal()
        let recorder = InklingPartitionRecorder()
        let container = ModelContainer(
            context: ModelContext(
                configuration: ModelConfiguration(id: "thinkingmachines/inkling-2-mini"),
                model: InklingPartitionSensitiveFakeModel(recorder: recorder),
                processor: InklingStartupStubProcessor(),
                tokenizer: InklingStartupStubTokenizer()
            )
        )
        let result = await PagedKVRuntimeParityProbe.runMoEInputIsolationProbe(
            container: container,
            blockSizeTokens: 4,
            maxPhysicalBlocks: 64,
            poolEpoch: 1,
            layerCount: 2,
            promptA: [3, 9, 4, 7, 5],
            promptB: [8, 2, 6],
            // The shared-forward parity probe takes equal-length prompts, as
            // the attach path passes it.
            parityPromptA: [3, 9, 4, 7, 5],
            parityPromptB: [8, 2, 6, 1, 4],
            cacheKinds: [.pagedAttention, .recurrentMamba],
            recurrentStateLayout: .inkling2ConvTailFourSlot
        )
        XCTAssertEqual(result.crossRowDivergences, 0, "batched rows must equal their serial decode token for token")
        XCTAssertEqual(result.rowFailures, 0)
        XCTAssertEqual(result.rowsDecodedInSharedForward, 2)
        XCTAssertTrue(result.challengeDistinguishing)
        XCTAssertTrue(result.sharedForwardParityProven)
        XCTAssertTrue(result.proven)
        XCTAssertNil(
            ModelRuntime.pagedKVFailedProbeGate(
                parity: PagedKVRuntimeParityProbeResult(
                    established: true, nLayers: 2, nNew: 4, gatherKernelCalls: 8, maxLogicalBlocks: 2,
                    nonIdentityPermutation: true
                ),
                isolation: result
            )
        )
        XCTAssertGreaterThan(recorder.batchedForwards(), 0, "the probe must decode both rows in one forward")
    }

    private func requireMetal() throws {
        guard MLXTestDevice.metallibAvailable else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }
    }

    private func makeCache(windowTokens: Int?) -> PagedKVCache {
        let handle = PagedKVBlockTableHandle(id: UUID(), conversationKey: "inkling2-test", poolEpoch: 1)
        return PagedKVCache(
            blockSizeTokens: 4,
            maxPhysicalBlocks: 64,
            poolEpoch: 1,
            binding: PagedKVStorageBinding(
                handle: handle,
                blockSizeTokens: 4,
                maxLogicalTokens: 256,
                currentTable: PagedKVBlockTable(
                    handleID: handle.handleID,
                    blockSizeTokens: 4,
                    logicalTokenCount: 0,
                    physicalBlocks: [],
                    tailValidTokenCount: 0,
                    poolEpoch: 1
                ),
                poolEpoch: 1
            ),
            initialOffset: 0,
            reconstructViaGather: false,
            attentionWindowTokens: windowTokens,
            rollsSlidingRing: true
        )
    }
}

private enum InklingStartupTestError: Error {
    case unexpectedLoaderCall
}

private final class InklingStartupFakeCacheListModel: Module, LanguageModel, KVCacheDimensionProvider {
    let kvHeads = Array(repeating: 1, count: 48)
    private static let globalVisits: Set<Int> = [5, 11, 17, 23, 29, 35, 41, 47]

    func newCache(parameters: GenerateParameters?) -> [KVCache] {
        (0 ..< 48).map { visit in
            let attention: KVCache = Self.globalVisits.contains(visit)
                ? KVCacheSimple()
                : RotatingKVCache(maxSize: 1024, keep: 0)
            return CacheList(attention, ConvolutionTailCache(size: 4))
        }
    }

    func prepare(
        _ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters
    ) throws -> PrepareResult {
        .tokens(input.text)
    }
}

private struct InklingStartupStubTokenizer: Tokenizer {
    let bosToken: String? = nil
    let eosToken: String? = nil
    let unknownToken: String? = nil

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [] }
}

private struct InklingStartupStubProcessor: UserInputProcessor {
    func prepare(input: UserInput) throws -> LMInput {
        LMInput(text: .init(tokens: MLXArray([Int32]()).reshaped([1, 0])))
    }
}

private final class InklingStartupStubSerialDrafter: Module, StatefulMTPDrafterModel {
    let maximumBlockSize: Int? = 8
    let requiresSharedTargetKV = false
    let requiresPromptPrefill = true
    let requiresGreedySampling = true

    func validateCompatibility(with target: any LanguageModel) throws {}

    func makeState(parameters: GenerateParameters?) -> MTPDrafterState {
        MTPDrafterState(cache: [])
    }

    func prepareDrafterState(
        target: any LanguageModel,
        promptTokens: MLXArray,
        targetHidden: MLXArray,
        firstBonus: MLXArray,
        positionDeltas: MLXArray?,
        state: inout MTPDrafterState,
        sampler: any LogitSampler
    ) {}

    func draftBlock(
        target: any LanguageModel,
        lastToken: MLXArray,
        lastHidden: MLXArray,
        sharedKV: [String: (MLXArray, MLXArray)],
        queryOffset: Int,
        blockSize: Int,
        sampler: any LogitSampler
    ) -> MLXArray {
        MLXArray.zeros([1, max(0, blockSize - 1)], dtype: .int32)
    }

    func draftBlock(
        target: any LanguageModel,
        lastToken: MLXArray,
        lastHidden: MLXArray,
        sharedKV: [String: (MLXArray, MLXArray)],
        positionDeltas: MLXArray?,
        queryOffset: Int,
        blockSize: Int,
        state: inout MTPDrafterState,
        sampler: any LogitSampler
    ) -> MLXArray {
        MLXArray.zeros([1, max(0, blockSize - 1)], dtype: .int32)
    }

    func draftBlock(
        target: any LanguageModel,
        lastToken: MLXArray,
        lastHidden: MLXArray,
        sharedKV: [String: (MLXArray, MLXArray)],
        positionDeltas: MLXArray?,
        queryOffset: Int,
        blockSize: Int,
        sampler: any LogitSampler
    ) -> MLXArray {
        MLXArray.zeros([1, max(0, blockSize - 1)], dtype: .int32)
    }
}

private actor InklingStartupStubSchedulerBackend: ContinuousBatchSchedulerBackend {
    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map {
            ContinuousBatchPrefillOutput(
                requestID: $0.requestID,
                sampledToken: $0.sampleFirstToken ? ($0.promptTokens.last ?? 0) : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        rows.map {
            .output(ContinuousBatchDecodeOutput(requestID: $0.requestID, token: $0.currentToken))
        }
    }

    func cancelInFlight() async {}
}

/// Inkling-layout fake: one visit, `CacheList(KVCacheSimple,
/// ConvolutionTailCache(4))` serially and flat `[attention, tails]` in the
/// batch. Each forward folds its length and last token into the row's tail
/// state, so the state (and the next token) depends on how the prompt was
/// split into forwards, as Inkling's short convolutions do.
private final class InklingPartitionSensitiveFakeModel: Module, LanguageModel, KVCacheDimensionProvider {
    let kvHeads = [1]
    private let recorder: InklingPartitionRecorder
    private let vocabularySize = 64

    init(recorder: InklingPartitionRecorder) {
        self.recorder = recorder
        super.init()
    }

    func newCache(parameters: GenerateParameters?) -> [KVCache] {
        [CacheList(KVCacheSimple(), ConvolutionTailCache(size: 4))]
    }

    /// Reserves the last prompt token for the first sampled forward, as
    /// `Inkling2Model.prepare` does.
    func prepare(
        _ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters
    ) throws -> PrepareResult {
        let tokens = input.text.tokens.asArray(Int32.self)
        guard tokens.count > 1 else { return .tokens(input.text) }
        let head = MLXArray(Array(tokens.dropLast())).reshaped([1, tokens.count - 1])
        _ = callAsFunction(LMInput.Text(tokens: head), cache: cache, state: state)
        let last = MLXArray([tokens[tokens.count - 1]])
        return .tokens(LMInput.Text(tokens: input.text.tokens.ndim == 1 ? last : last.reshaped([1, 1])))
    }

    func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        callAsFunction(LMInput.Text(tokens: inputs), cache: cache, state: nil).logits
    }

    func callAsFunction(_ input: LMInput.Text, cache: [KVCache]?, state: LMOutput.State?) -> LMOutput {
        let tokens2D = input.tokens.ndim == 1 ? input.tokens.reshaped([1, -1]) : input.tokens
        let batch = tokens2D.dim(0)
        let length = tokens2D.dim(1)
        let flat = tokens2D.asArray(Int32.self).map(Int.init)
        if batch > 1 { recorder.recordBatchedForward() }

        var layers = cache ?? []
        if layers.count == 1, let list = layers[0] as? CacheList {
            var leaves: [KVCache] = []
            list.mapChildren { leaves.append($0); return $0 }
            layers = leaves
        }
        guard layers.count == 2, let tails = layers[1] as? ArraysCache else {
            preconditionFailure("Inkling fake expects one attention cache and its convolution tails")
        }

        let keys = MLXArray(flat.map(Float.init), [batch, 1, length, 1])
        let values = keys + 100
        let attended: MLXArray
        if let rows = layers[0] as? KVCacheRowAttentionProtocol {
            attended = rows.updateAndAttendRows(keys: keys, values: values) { _, view in
                view.keys.sum().reshaped([1, 1, 1, 1]) * 0 + MLXArray.zeros([1, 1, length, 1])
            }
        } else {
            attended = layers[0].update(keys: keys, values: values).0
        }
        eval(attended)

        let previous: [Float]
        if let slot = tails[0] {
            eval(slot)
            previous = slot.asArray(Float.self)
        } else {
            previous = Array(repeating: 0, count: batch)
        }
        let next = (0 ..< batch).map { row -> Float in
            let s = previous.indices.contains(row) ? Int(previous[row]) : 0
            return Float((s * 31 + length * 7 + flat[row * length + length - 1]) % 997)
        }
        let state = MLXArray(next, [batch, 1, 1])
        for slot in 0 ..< 4 {
            tails[slot] = slot == 0 ? state : MLXArray.zeros([batch, 1, 1])
        }

        var logits = Array(repeating: Float(-1_000), count: batch * length * vocabularySize)
        for row in 0 ..< batch {
            let token = Int(next[row]) % 60 + 2
            for position in 0 ..< length {
                logits[(row * length + position) * vocabularySize + token] = 1_000
            }
        }
        return LMOutput(logits: MLXArray(logits, [batch, length, vocabularySize]))
    }
}

private final class InklingPartitionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var batched = 0

    func recordBatchedForward() {
        lock.lock()
        batched += 1
        lock.unlock()
    }

    func batchedForwards() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return batched
    }
}
