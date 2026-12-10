import Foundation
import MLXHuggingFace
import MLXLMCommon
import Tokenizers
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

final class ModelRuntimeSwapTests: XCTestCase {
    func testNativeMTPAdmissionIgnoresRecordedBuildIdentityButPinsTargetArtifact() {
        let source = String(repeating: "a", count: 40)
        let build = String(repeating: "b", count: 64)
        let cdHash = String(repeating: "1", count: 40)
        let target = String(repeating: "c", count: 64)
        let capability = makeNativeMTPAdmissionCapability(
            providerRevision: source,
            targetArtifactSHA256: target,
            spec023SourceCommit: source,
            spec023BuildDigestSHA256: build,
            spec023LiveExecutableCDHash: cdHash
        )
        // A later signed CLI release: different source commit, build digest
        // and live CDHash than the admission recorded.
        let laterRelease = ModelRuntime.NativeMTPRunningBuildIdentity(
            sourceCommit: String(repeating: "d", count: 40),
            reproducibleBuildSHA256: String(repeating: "e", count: 64),
            liveExecutableCDHash: String(repeating: "9", count: 40)
        )

        XCTAssertTrue(ModelRuntime.nativeMTPAdmissionMatchesRunningBuildForTest(
            capability,
            targetModelRevision: target,
            runningBuildIdentity: ModelRuntime.NativeMTPRunningBuildIdentity(
                sourceCommit: source,
                reproducibleBuildSHA256: build,
                liveExecutableCDHash: cdHash
            )
        ))
        XCTAssertTrue(ModelRuntime.nativeMTPAdmissionMatchesRunningBuildForTest(
            capability,
            targetModelRevision: target,
            runningBuildIdentity: laterRelease
        ))
        // SPEC-048-R013 (v0.1.32): the upstream MLX revision of the running
        // build or of the admission is provenance (a fork bump keeps native
        // MTP; the on-device self-check qualifies it). The target artifact
        // stays pinned.
        XCTAssertTrue(ModelRuntime.nativeMTPAdmissionMatchesRunningBuildForTest(
            capability,
            targetModelRevision: target,
            runningBuildIdentity: ModelRuntime.NativeMTPRunningBuildIdentity(
                sourceCommit: source,
                reproducibleBuildSHA256: build,
                liveExecutableCDHash: cdHash,
                upstreamMLXSwiftLMRevision: String(repeating: "f", count: 40)
            )
        ))
        XCTAssertTrue(ModelRuntime.nativeMTPAdmissionMatchesRunningBuildForTest(
            makeNativeMTPAdmissionCapability(
                providerRevision: source,
                upstreamRevision: String(repeating: "f", count: 40),
                targetArtifactSHA256: target
            ),
            targetModelRevision: target,
            runningBuildIdentity: laterRelease
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPAdmissionMatchesRunningBuildForTest(
            capability,
            targetModelRevision: String(repeating: "0", count: 64),
            runningBuildIdentity: laterRelease
        ))
    }

    func testNativeMTPRunningBuildIdentityRejectsMalformedLiveCDHash() {
        let source = String(repeating: "a", count: 40)
        let installedArtifactDigest = String(repeating: "1", count: 64)
        let liveExecutableCDHash = String(repeating: "3", count: 40)
        let compatibilitySetID = "Augustas11/macprovider:v1.2.3@\(source)"
        let running = try! XCTUnwrap(ModelRuntime.nativeMTPRunningBuildIdentityForTest(
            compatibilitySetID: compatibilitySetID,
            reproducibleBuildSHA256: installedArtifactDigest,
            liveExecutableCDHash: liveExecutableCDHash
        ))

        XCTAssertEqual(running.sourceCommit, source)
        XCTAssertEqual(running.reproducibleBuildSHA256, installedArtifactDigest)
        XCTAssertEqual(running.liveExecutableCDHash, liveExecutableCDHash)
        XCTAssertNil(ModelRuntime.nativeMTPRunningBuildIdentityForTest(
            compatibilitySetID: compatibilitySetID,
            reproducibleBuildSHA256: installedArtifactDigest,
            liveExecutableCDHash: String(repeating: "4", count: 64)
        ))
        XCTAssertNil(ModelRuntime.nativeMTPRunningBuildIdentityForTest(
            compatibilitySetID: compatibilitySetID,
            reproducibleBuildSHA256: installedArtifactDigest,
            liveExecutableCDHash: String(repeating: "G", count: 40)
        ))
    }

    /// #2537: a strict signature check that blocks returns within the bound
    /// and yields no live identity, so native MTP is not admitted; a finished
    /// verdict then serves the CDHash, and a failed one never does.
    func testNativeMTPLiveCodeIdentityBoundsABlockingCheckAndFailsClosed() {
        let release = DispatchSemaphore(value: 0)
        let cdHash = String(repeating: "c", count: 40)
        var valid = PrivacyCodeIdentity.unavailable
        valid.signatureValid = true
        valid.cdhashHex = cdHash
        let verdict = valid
        let reader = PrivacyCodeIdentityReader(timeout: 0.2) {
            release.wait()
            return verdict
        }

        let started = Date()
        XCTAssertNil(ModelRuntime.nativeMTPLiveProcessCDHashForTest(reader: reader))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)

        release.signal()
        XCTAssertEqual(ModelRuntime.nativeMTPLiveProcessCDHashForTest(reader: reader), cdHash)

        var invalid = valid
        invalid.signatureValid = false
        let invalidVerdict = invalid
        let failed = PrivacyCodeIdentityReader(timeout: 5) { invalidVerdict }
        XCTAssertNil(ModelRuntime.nativeMTPLiveProcessCDHashForTest(reader: failed))
    }

    func testNativeMTPCapabilityRejectsSignedFieldMismatches() {
        let modelCapabilities = PagedKVRuntimeModelCapabilities(
            modelFamily: "qwen",
            requiresMoEDispatch: false,
            hybridDecoderArchitectureVerified: true
        )
        func supported(_ capability: NativeMTPAdmissionCapability) -> Bool {
            ModelRuntime.nativeMTPAdmissionCapabilitySupportedForTest(
                capability,
                canonicalCacheClass: "paged_kv",
                modelCapabilities: modelCapabilities
            )
        }

        XCTAssertTrue(supported(makeNativeMTPAdmissionCapability()))
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(familyAdapter: "qwen3_mtp_v1")))
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(sourceLayout: "checkpoint_mtp")))
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(predictionLayerCount: 2)))
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(cacheClass: "kv_cache_simple")))
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(stateClass: "stageable_rewindable")))
    }

    /// SPEC-048 MTP-2 / T5.3: `glm5_next_mtp_v1` pairs only with
    /// `checkpoint_mtp`, and admits only with its drafter present, the exact
    /// KDA + pagedMLA topology, and the 8-token forward bound in force with a
    /// row's verification inside it.
    func testGLM5NextNativeMTPAdmissionGate() throws {
        let glm = ModelRuntime.pagedKVModelCapabilities(
            modelID: "zai-org/glm-5.3-flash",
            configJSONData: GLM5NextPagedKVWiringTests.config()
        )
        let layout = try XCTUnwrap(glm.sparseAttention)
        let kinds = layout.expectedCacheKinds
        func supported(
            _ capability: NativeMTPAdmissionCapability,
            modelCapabilities: PagedKVRuntimeModelCapabilities? = nil,
            cacheKinds: [PagedKVSharedForwardBackend.CacheKind]? = nil,
            drafterPresent: Bool = true
        ) -> Bool {
            ModelRuntime.nativeMTPAdmissionCapabilitySupportedForTest(
                capability,
                canonicalCacheClass: "paged_kv",
                modelCapabilities: modelCapabilities ?? glm,
                cacheKinds: cacheKinds ?? kinds,
                drafterPresent: drafterPresent
            )
        }
        let embedded = makeNativeMTPAdmissionCapability(
            familyAdapter: "glm5_next_mtp_v1",
            sourceLayout: "checkpoint_mtp"
        )
        XCTAssertTrue(supported(embedded))
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(
            familyAdapter: "glm5_next_mtp_v1", sourceLayout: "separate_artifact"
        )))
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(
            familyAdapter: "qwen3_5_mtp_v1", sourceLayout: "checkpoint_mtp"
        )))
        XCTAssertFalse(supported(embedded, drafterPresent: false))
        XCTAssertFalse(supported(embedded, cacheKinds: kinds.map { kind -> PagedKVSharedForwardBackend.CacheKind in
            kind.isPagedMLA ? .pagedAttention : kind
        }))
        XCTAssertFalse(supported(embedded, cacheKinds: Array(kinds.dropLast())))
        XCTAssertFalse(supported(embedded, cacheKinds: kinds.map { kind -> PagedKVSharedForwardBackend.CacheKind in
            kind.isPagedMLA ? .pagedMLA(kpool: 2) : kind
        }))
        XCTAssertFalse(supported(embedded, modelCapabilities: PagedKVRuntimeModelCapabilities(
            modelFamily: "glm5_next", requiresMoEDispatch: true, hybridDecoderArchitectureVerified: true
        )))
        // A row's verification (depth + 1 tokens) must fit the 8-token bound.
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(
            familyAdapter: "glm5_next_mtp_v1", sourceLayout: "checkpoint_mtp",
            predictionLayerCount: 8, maxProposalDepth: 8
        )))
        // The Qwen tuple is unaffected by the new parameters.
        let qwen = PagedKVRuntimeModelCapabilities(
            modelFamily: "qwen", requiresMoEDispatch: false, hybridDecoderArchitectureVerified: true
        )
        XCTAssertTrue(supported(makeNativeMTPAdmissionCapability(), modelCapabilities: qwen,
                                cacheKinds: [.recurrentMamba, .pagedAttention]))
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(), modelCapabilities: qwen,
                                 cacheKinds: [.recurrentMamba, .pagedAttention], drafterPresent: false))
    }

    func testDeepseekDSparkAdmissionSeparatesStageCountFromProposalDepth() throws {
        let layout = try XCTUnwrap(DeepseekV4PoolLayout(config: [
            "model_type": "deepseek_v4", "num_hidden_layers": 3,
            "compress_ratios": [0, 4, 128, 0, 0, 0], "sliding_window": 128,
        ]))
        let capabilities = PagedKVRuntimeModelCapabilities(
            modelFamily: "deepseek_v4", requiresMoEDispatch: true,
            deepseekV4Pool: layout
        )
        func supported(depth: Int, stages: Int = 3, present: Bool = true,
                       kinds: [PagedKVSharedForwardBackend.CacheKind]? = nil) -> Bool {
            ModelRuntime.nativeMTPAdmissionCapabilitySupportedForTest(
                makeNativeMTPAdmissionCapability(
                    familyAdapter: "deepseek_v4_dspark_v1", sourceLayout: "checkpoint_mtp",
                    predictionLayerCount: stages, maxProposalDepth: depth,
                    stateClass: "stageable_rewindable"
                ),
                canonicalCacheClass: "paged_kv", modelCapabilities: capabilities,
                cacheKinds: kinds ?? layout.expectedCacheKinds, drafterPresent: present
            )
        }
        for depth in 1...5 { XCTAssertTrue(supported(depth: depth)) }
        XCTAssertFalse(supported(depth: 0))
        XCTAssertFalse(supported(depth: 6))
        XCTAssertFalse(supported(depth: 2, stages: 2))
        XCTAssertFalse(supported(depth: 2, present: false))
        XCTAssertFalse(supported(depth: 2, kinds: [.pagedAttention]))
    }

    /// SPEC-048 0.1.111: `gemma4_mtp_v1` pairs only with `checkpoint_mtp`,
    /// drafts 1...3 tokens from one position whatever its decoder depth, owns
    /// no drafter cache, and admits only the exact SPEC-039 v0.1.35 `gemma4`
    /// mixed class with the runtime caches in its config layout.
    func testGemma4NativeMTPAdmissionGate() throws {
        let gemma4 = PagedKVRuntimeModelCapabilities(
            modelFamily: "gemma4", requiresMoEDispatch: false, hybridDecoderArchitectureVerified: false
        )
        let layerTypes: [String] = (0 ..< 48).map {
            ($0 + 1).isMultiple(of: 6) ? "full_attention" : "sliding_attention"
        }
        let admitted = ModelRuntime.pagedKVModelCapabilities(
            modelID: "google/gemma-4-12b-it",
            configJSONData: try JSONSerialization.data(withJSONObject: [
                "model_type": "gemma4_unified",
                "architectures": ["Gemma4UnifiedForConditionalGeneration"],
                "text_config": [
                    "model_type": "gemma4_unified_text", "num_hidden_layers": 48, "layer_types": layerTypes,
                    "sliding_window": 1024, "num_kv_shared_layers": 0,
                ] as [String: Any],
            ])
        )
        let admittedKinds = try XCTUnwrap(admitted.slidingWindowAttention?.expectedCacheKinds)
        func supported(
            _ capability: NativeMTPAdmissionCapability,
            modelCapabilities: PagedKVRuntimeModelCapabilities? = nil,
            cacheKinds: [PagedKVSharedForwardBackend.CacheKind]? = nil,
            drafterPresent: Bool = true
        ) -> Bool {
            ModelRuntime.nativeMTPAdmissionCapabilitySupportedForTest(
                capability,
                canonicalCacheClass: "paged_kv",
                modelCapabilities: modelCapabilities ?? gemma4,
                cacheKinds: cacheKinds,
                drafterPresent: drafterPresent
            )
        }
        func capability(
            sourceLayout: String = "checkpoint_mtp",
            predictionLayerCount: Int = 4,
            maxProposalDepth: Int = 1
        ) -> NativeMTPAdmissionCapability {
            makeNativeMTPAdmissionCapability(
                familyAdapter: "gemma4_mtp_v1",
                sourceLayout: sourceLayout,
                predictionLayerCount: predictionLayerCount,
                maxProposalDepth: maxProposalDepth,
                completeWindowBytesByDepth: Array(repeating: 8, count: maxProposalDepth + 1),
                stateClass: "stageable_rewindable",
                maxNativeActiveRows: 1
            )
        }
        XCTAssertTrue(PagedKVAttachGate.recognizedModelFamilies.contains("gemma4"))
        // The exact mixed class with its config-layout caches is admitted.
        for depth in 1...3 {
            XCTAssertTrue(supported(capability(maxProposalDepth: depth), modelCapabilities: admitted, cacheKinds: admittedKinds))
        }
        XCTAssertFalse(supported(capability(), modelCapabilities: admitted, cacheKinds: admittedKinds, drafterPresent: false))
        // Sliding-window layers are not recurrent, so the hybrid state class is refused.
        XCTAssertFalse(supported(makeNativeMTPAdmissionCapability(
            familyAdapter: "gemma4_mtp_v1", sourceLayout: "checkpoint_mtp", predictionLayerCount: 4,
            maxProposalDepth: 1, completeWindowBytesByDepth: [8, 8], stateClass: "hybrid_stageable_rewindable",
            maxNativeActiveRows: 1
        ), modelCapabilities: admitted, cacheKinds: admittedKinds))
        // Missing, reordered or unverified topology fails closed.
        var reordered = admittedKinds
        reordered.swapAt(4, 5)
        XCTAssertFalse(supported(capability(), modelCapabilities: admitted, cacheKinds: nil))
        XCTAssertFalse(supported(capability(), modelCapabilities: admitted, cacheKinds: reordered))
        XCTAssertFalse(supported(capability(), modelCapabilities: admitted, cacheKinds: Array(admittedKinds.dropLast(8))))
        for depth in 1...3 {
            XCTAssertFalse(supported(capability(maxProposalDepth: depth), cacheKinds: admittedKinds))
        }
        XCTAssertFalse(supported(capability(sourceLayout: "separate_artifact"), modelCapabilities: admitted, cacheKinds: admittedKinds))
        XCTAssertFalse(supported(capability(), modelCapabilities: PagedKVRuntimeModelCapabilities(
            modelFamily: "qwen", requiresMoEDispatch: false, hybridDecoderArchitectureVerified: false
        )))

        XCTAssertEqual(ModelRuntime.gemma4NativeMTPMaximumProposalDepth, 3)
        for depth in 1...3 {
            XCTAssertTrue(ModelRuntime.nativeMTPProposalDepthSupported(
                familyAdapter: "gemma4_mtp_v1", predictionLayerCount: 4, maxProposalDepth: depth
            ))
        }
        XCTAssertFalse(ModelRuntime.nativeMTPProposalDepthSupported(
            familyAdapter: "gemma4_mtp_v1", predictionLayerCount: 4, maxProposalDepth: 0
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPProposalDepthSupported(
            familyAdapter: "gemma4_mtp_v1", predictionLayerCount: 4, maxProposalDepth: 4
        ))
        // Qwen and GLM keep one drafted token per prediction layer.
        XCTAssertTrue(ModelRuntime.nativeMTPProposalDepthSupported(
            familyAdapter: "glm5_next_mtp_v1", predictionLayerCount: 1, maxProposalDepth: 1
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPProposalDepthSupported(
            familyAdapter: "qwen3_5_mtp_v1", predictionLayerCount: 1, maxProposalDepth: 2
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPProposalDepthSupported(
            familyAdapter: "unknown_mtp_v1", predictionLayerCount: 1, maxProposalDepth: 1
        ))

        XCTAssertEqual(ModelRuntime.nativeMTPDrafterStateLayerCount(
            familyAdapter: "gemma4_mtp_v1", predictionLayerCount: 4
        ), 0)
        XCTAssertEqual(ModelRuntime.nativeMTPDrafterStateLayerCount(
            familyAdapter: "glm5_next_mtp_v1", predictionLayerCount: 1
        ), 1)
        XCTAssertEqual(ModelRuntime.nativeMTPDrafterStateLayerCount(
            familyAdapter: "qwen3_5_mtp_v1", predictionLayerCount: 1
        ), 1)
    }

    func testNativeMTPDrafterSourceFollowsTheAdapter() {
        XCTAssertEqual(ModelRuntime.nativeMTPDrafterSource(familyAdapter: "qwen3_5_mtp_v1"), .separateArtifact)
        XCTAssertEqual(ModelRuntime.nativeMTPDrafterSource(familyAdapter: "glm5_next_mtp_v1"), .targetEmbedded)
        XCTAssertEqual(ModelRuntime.nativeMTPDrafterSource(familyAdapter: "deepseek_v4_dspark_v1"), .targetEmbedded)
        XCTAssertEqual(ModelRuntime.nativeMTPDrafterSource(familyAdapter: "gemma4_mtp_v1"), .targetEmbeddedAssistant)
        XCTAssertEqual(ModelRuntime.nativeMTPDrafterSource(familyAdapter: "inkling2_dspark_v1"), .targetEmbedded)
        XCTAssertNil(ModelRuntime.nativeMTPDrafterSource(familyAdapter: "qwen3_mtp_v1"))
        XCTAssertEqual(ModelRuntime.nativeMTPSupportedAdapterLayouts, [
            .init(familyAdapter: "qwen3_5_mtp_v1", sourceLayout: "separate_artifact"),
            .init(familyAdapter: "glm5_next_mtp_v1", sourceLayout: "checkpoint_mtp"),
            .init(familyAdapter: "deepseek_v4_dspark_v1", sourceLayout: "checkpoint_mtp"),
            .init(familyAdapter: "gemma4_mtp_v1", sourceLayout: "checkpoint_mtp"),
            .init(familyAdapter: "inkling2_dspark_v1", sourceLayout: "checkpoint_mtp"),
        ])
        // Each adapter's admitted layout is the one the sidecar derives from it.
        for layout in ModelRuntime.nativeMTPSupportedAdapterLayouts {
            XCTAssertEqual(
                NativeMTPAdmissionSidecar.sourceLayout(forFamilyAdapter: layout.familyAdapter),
                layout.sourceLayout
            )
        }
    }

    /// SPEC-048 0.1.130: `inkling2_dspark_v1` pairs only with
    /// `checkpoint_mtp`, has exactly three draft layers, drafts 1...7 tokens
    /// per round (block 8), owns one drafter cache per draft layer, signs the
    /// `serial_native` cache class and admits only a loaded Inkling 2 target.
    func testInkling2SerialNativeMTPAdmissionGate() throws {
        let inkling2 = ModelRuntime.pagedKVModelCapabilities(
            modelID: "mlx-community/Inkling-2-Mini-oQ4e-mtp",
            configJSONData: try JSONSerialization.data(withJSONObject: [
                "model_type": "inkling2_loop",
                "architectures": ["Inkling2LoopForConditionalGeneration"],
            ])
        )
        XCTAssertEqual(inkling2.modelFamily, "inkling2")
        func capability(
            sourceLayout: String = "checkpoint_mtp",
            predictionLayerCount: Int = 3,
            maxProposalDepth: Int = 4,
            cacheClass: String = NativeMTPAdmissionSidecar.serialNativeCacheClass,
            stateClass: String = "hybrid_stageable_rewindable"
        ) -> NativeMTPAdmissionCapability {
            makeNativeMTPAdmissionCapability(
                familyAdapter: "inkling2_dspark_v1",
                sourceLayout: sourceLayout,
                predictionLayerCount: predictionLayerCount,
                maxProposalDepth: maxProposalDepth,
                completeWindowBytesByDepth: Array(repeating: 8, count: maxProposalDepth + 1),
                cacheClass: cacheClass,
                stateClass: stateClass,
                maxNativeActiveRows: 1
            )
        }
        func supported(
            _ capability: NativeMTPAdmissionCapability,
            modelCapabilities: PagedKVRuntimeModelCapabilities? = nil,
            drafterPresent: Bool = true
        ) -> Bool {
            let model = modelCapabilities ?? inkling2
            guard let canonical = ModelRuntime.nativeMTPAdmissionCacheClass(
                runtimeCacheClass: "mixed", modelCapabilities: model
            ) else { return false }
            return ModelRuntime.nativeMTPAdmissionCapabilitySupportedForTest(
                capability,
                canonicalCacheClass: canonical,
                modelCapabilities: model,
                drafterPresent: drafterPresent
            )
        }
        XCTAssertEqual(
            ModelRuntime.nativeMTPAdmissionCacheClass(runtimeCacheClass: "mixed", modelCapabilities: inkling2),
            "serial_native"
        )
        for depth in 1...7 {
            XCTAssertTrue(supported(capability(maxProposalDepth: depth)), "depth \(depth)")
        }
        XCTAssertFalse(supported(capability(maxProposalDepth: 8)))
        XCTAssertFalse(supported(capability(), drafterPresent: false))
        XCTAssertFalse(supported(capability(predictionLayerCount: 4)))
        XCTAssertFalse(supported(capability(sourceLayout: "separate_artifact")))
        XCTAssertFalse(supported(capability(cacheClass: "paged_kv")))
        XCTAssertFalse(supported(capability(stateClass: "stageable_rewindable")))
        // Another target never admits the Inkling tuple.
        XCTAssertFalse(supported(capability(), modelCapabilities: PagedKVRuntimeModelCapabilities(
            modelFamily: "qwen", requiresMoEDispatch: false, hybridDecoderArchitectureVerified: false
        )))

        XCTAssertEqual(ModelRuntime.inkling2NativeMTPMaximumProposalDepth, 7)
        XCTAssertFalse(ModelRuntime.nativeMTPProposalDepthSupported(
            familyAdapter: "inkling2_dspark_v1", predictionLayerCount: 3, maxProposalDepth: 0
        ))
        XCTAssertTrue(ModelRuntime.nativeMTPProposalDepthSupported(
            familyAdapter: "inkling2_dspark_v1", predictionLayerCount: 3, maxProposalDepth: 7
        ))
        XCTAssertEqual(ModelRuntime.nativeMTPDrafterStateLayerCount(
            familyAdapter: "inkling2_dspark_v1", predictionLayerCount: 3
        ), 3)
    }

    /// SPEC-048 0.1.130: only a serial native adapter may load its drafter in
    /// a serial-only process; every other adapter keeps the refusal.
    func testSerialOnlyRefusalAppliesToEveryAdapterButSerialNativeTuples() {
        XCTAssertTrue(ModelRuntime.nativeMTPSerialAdmitted(familyAdapter: "inkling2_dspark_v1"))
        for adapter in ["glm5_next_mtp_v1", "deepseek_v4_dspark_v1", "gemma4_mtp_v1", "qwen3_5_mtp_v1"] {
            XCTAssertFalse(ModelRuntime.nativeMTPSerialAdmitted(familyAdapter: adapter), adapter)
        }
        XCTAssertFalse(ModelRuntime.nativeMTPSerialAdmitted(familyAdapter: nil))
        XCTAssertEqual(
            ModelRuntime.nativeMTPActivationRefusal(mode: .auto, route: .serialOnly, mixed: false, serialAdmitted: false),
            "small_m_route_serial_only"
        )
        XCTAssertNil(ModelRuntime.nativeMTPActivationRefusal(mode: .auto, route: .serialOnly, mixed: false, serialAdmitted: true))
        // A serial adapter does not lift any other refusal.
        XCTAssertEqual(
            ModelRuntime.nativeMTPActivationRefusal(mode: .off, route: .serialOnly, mixed: false, serialAdmitted: true),
            "mode_not_auto"
        )
        XCTAssertEqual(
            ModelRuntime.nativeMTPActivationRefusal(mode: .auto, route: .stockOrder, mixed: false, serialAdmitted: true),
            "small_m_route_stock_order"
        )
    }

    /// #2530 2.6: a route refusal found before any set is read reports
    /// `sidecar_missing` when the target has no admission set, and keeps the
    /// route reason when a set exists. `mode_not_auto` is never rewritten.
    func testEarlyRouteRefusalWithNoSetReportsSidecarMissing() {
        for route in ["small_m_route_stock_order", "small_m_route_serial_only"] {
            let missing = ModelRuntime.nativeMTPEarlyRefusal(reasonCode: route, sidecarPresent: false)
            XCTAssertEqual(missing.reasonCode, "sidecar_missing", route)
            XCTAssertEqual(missing.artifactRole, "sidecar", route)
            let present = ModelRuntime.nativeMTPEarlyRefusal(reasonCode: route, sidecarPresent: true)
            XCTAssertEqual(present.reasonCode, route)
            XCTAssertEqual(present.artifactRole, "runtime", route)
        }
        for present in [false, true] {
            let modeOff = ModelRuntime.nativeMTPEarlyRefusal(reasonCode: "mode_not_auto", sidecarPresent: present)
            XCTAssertEqual(modeOff.reasonCode, "mode_not_auto")
            XCTAssertEqual(modeOff.artifactRole, "runtime")
        }
    }

    /// The serial-only refusal waits for the signed adapter only for an
    /// Inkling 2 target; any other target is refused before its sidecar is read.
    func testSerialOnlyRefusalWaitsForTheAdapterOnlyForInklingTargets() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("serial-target-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for (modelType, expected) in [("inkling2_loop", true), ("glm_moe_dsa", false), ("qwen3_5_moe", false)] {
            let directory = root.appendingPathComponent(modelType)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["model_type": modelType])
                .write(to: directory.appendingPathComponent("config.json"))
            XCTAssertEqual(ModelRuntime.nativeMTPTargetMayRunSerial(targetDirectory: directory), expected, modelType)
        }
        XCTAssertFalse(ModelRuntime.nativeMTPTargetMayRunSerial(targetDirectory: root.appendingPathComponent("missing")))
    }

    /// SPEC-048-R004 on the serial path: only a plain greedy text request
    /// with no carried state takes the native iterator.
    func testSerialNativeMTPEligibility() {
        func eligible(
            hasLease: Bool = false, resumedPrefix: Bool = false, hasInitialState: Bool = false,
            grammarConstrained: Bool = false, labHooks: Bool = false, containsNonText: Bool = false,
            greedy: Bool = true
        ) -> Bool {
            ModelRuntime.serialNativeMTPEligible(
                hasLease: hasLease, resumedPrefix: resumedPrefix, hasInitialState: hasInitialState,
                grammarConstrained: grammarConstrained, labHooks: labHooks, containsNonText: containsNonText,
                greedy: greedy
            )
        }
        XCTAssertTrue(eligible())
        XCTAssertFalse(eligible(hasLease: true))
        XCTAssertFalse(eligible(resumedPrefix: true))
        XCTAssertFalse(eligible(hasInitialState: true))
        XCTAssertFalse(eligible(grammarConstrained: true))
        XCTAssertFalse(eligible(labHooks: true))
        XCTAssertFalse(eligible(containsNonText: true))
        XCTAssertFalse(eligible(greedy: false))
    }

    /// SPEC-048-R002 (0.1.130) `inkling2_dspark_v1`: the oQ4e target and bf16
    /// draft pair is recomputed from the observed artifact; the kind admits
    /// only the Inkling adapter and no exceptions.
    func testInkling2ObservationMustMatchSignedCapability() throws {
        func observation(
            target: NativeMTPObservedArtifactFormat = .mlxOQ4e(groupSize: 64, quantizationManifest: #"{"bits":4}"#),
            mtp: NativeMTPObservedArtifactFormat = .unquantized(dtype: "bf16"),
            layers: Int = 3
        ) -> NativeMTPArtifactPairObservation {
            NativeMTPArtifactPairObservation(
                target: NativeMTPArtifactObservation(format: target, mtpPredictionLayerCount: layers, tensorPairs: []),
                mtp: NativeMTPArtifactObservation(format: mtp, mtpPredictionLayerCount: layers, tensorPairs: []),
                embedded: true
            )
        }
        let representation = try NativeMTPArtifactObserver.inkling2DSparkRepresentation(for: observation())
        func capability(
            familyAdapter: String = "inkling2_dspark_v1",
            manifest: String? = nil, groupSize: Int? = 64, perLayer: [String] = []
        ) -> NativeMTPAdmissionCapability {
            makeNativeMTPAdmissionCapability(
                familyAdapter: familyAdapter,
                sourceLayout: "checkpoint_mtp",
                predictionLayerCount: 3,
                quantization: NativeMTPAdmissionSidecar.Quantization(
                    target: "mlx_oq4e",
                    mtp: "bf16",
                    blockSizeElements: groupSize,
                    representationManifestSHA256: manifest ?? representation.manifestSHA256,
                    unquantizedExceptions: [],
                    perLayerExceptions: perLayer
                )
            )
        }
        func matches(_ observation: NativeMTPArtifactPairObservation, _ capability: NativeMTPAdmissionCapability) -> Bool {
            ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(observation, admissionCapability: capability)
        }
        XCTAssertTrue(matches(observation(), capability()))
        XCTAssertFalse(matches(observation(), capability(familyAdapter: "glm5_next_mtp_v1")))
        XCTAssertFalse(matches(observation(), capability(manifest: String(repeating: "f", count: 64))))
        XCTAssertFalse(matches(observation(), capability(groupSize: 32)))
        XCTAssertFalse(matches(observation(), capability(perLayer: ["target/model.layers.0.mlp.down_proj"])))
        // A different quantization object is a different signed digest.
        XCTAssertFalse(matches(
            observation(target: .mlxOQ4e(groupSize: 64, quantizationManifest: #"{"bits":8}"#)), capability()
        ))
        XCTAssertFalse(matches(observation(mtp: .unquantized(dtype: "f16")), capability()))
        XCTAssertFalse(matches(observation(layers: 2), capability()))
    }

    func testEmbeddedDrafterLoadRejectsAnUnknownAdapter() async {
        do {
            _ = try await ModelRuntime.loadNativeMTPDrafterContainer(
                familyAdapter: "unknown_mtp_v1",
                targetDirectory: URL(fileURLWithPath: "/nonexistent"),
                drafterDirectory: URL(fileURLWithPath: "/nonexistent"),
                tokenizerLoader: #huggingFaceTokenizerLoader()
            )
            XCTFail("expected unsupportedAdapter")
        } catch let error as NativeMTPDrafterLoadError {
            XCTAssertEqual(error, .unsupportedAdapter("unknown_mtp_v1"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testEmbeddedDrafterLoadNeedsTheTargetModelType() async throws {
        // A config without `model_type` fails before any model is created.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("glm5-next-drafter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"architectures":["Glm5NextForConditionalGeneration"]}"#.utf8)
            .write(to: directory.appendingPathComponent("config.json"))
        do {
            _ = try await ModelRuntime.loadNativeMTPDrafterContainer(
                familyAdapter: "glm5_next_mtp_v1",
                targetDirectory: directory,
                drafterDirectory: directory,
                tokenizerLoader: #huggingFaceTokenizerLoader()
            )
            XCTFail("a config without model_type must not load a drafter")
        } catch let error as NativeMTPDrafterLoadError {
            XCTAssertEqual(error, .unsupportedAdapter("glm5_next_mtp_v1"))
        }
    }

    /// SPEC-048-R002 (0.1.111) `gemma4_mtp_v1`: the 8-bit target and bf16
    /// assistant pair is recomputed from the observed artifact and matched
    /// field by field; no exceptions are admissible.
    func testGemma4EmbeddedAssistantObservationMustMatchSignedCapability() throws {
        func observation(
            target: NativeMTPObservedArtifactFormat = .mlxAffine4(bits: 8, groupSize: 64),
            mtp: NativeMTPObservedArtifactFormat = .unquantized(dtype: "bf16"),
            layers: Int = 4,
            embedded: Bool = true
        ) -> NativeMTPArtifactPairObservation {
            NativeMTPArtifactPairObservation(
                target: NativeMTPArtifactObservation(format: target, mtpPredictionLayerCount: layers, tensorPairs: []),
                mtp: NativeMTPArtifactObservation(format: mtp, mtpPredictionLayerCount: layers, tensorPairs: []),
                embedded: embedded
            )
        }
        let representation = try NativeMTPArtifactObserver.embeddedAssistantRepresentation(for: observation())
        func capability(
            manifest: String? = nil, groupSize: Int? = 64, perLayer: [String] = [], unquantized: [String] = []
        ) -> NativeMTPAdmissionCapability {
            makeNativeMTPAdmissionCapability(
                familyAdapter: "gemma4_mtp_v1",
                sourceLayout: "checkpoint_mtp",
                predictionLayerCount: 4,
                quantization: NativeMTPAdmissionSidecar.Quantization(
                    target: "mlx_affine_8bit",
                    mtp: "bf16",
                    blockSizeElements: groupSize,
                    representationManifestSHA256: manifest ?? representation.manifestSHA256,
                    unquantizedExceptions: unquantized,
                    perLayerExceptions: perLayer
                )
            )
        }
        func matches(_ observation: NativeMTPArtifactPairObservation, _ capability: NativeMTPAdmissionCapability) -> Bool {
            ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(observation, admissionCapability: capability)
        }
        XCTAssertTrue(matches(observation(), capability()))
        XCTAssertFalse(matches(observation(), capability(manifest: String(repeating: "f", count: 64))))
        XCTAssertFalse(matches(observation(), capability(groupSize: 32)))
        XCTAssertFalse(matches(observation(), capability(perLayer: ["target/language_model.model.layers.0.mlp.down_proj"])))
        XCTAssertFalse(matches(observation(), capability(unquantized: ["mtp/language_model.mtp.model.norm"])))
        XCTAssertFalse(matches(observation(target: .mlxAffine4(bits: 4, groupSize: 64)), capability()))
        XCTAssertFalse(matches(observation(mtp: .unquantized(dtype: "f16")), capability()))
        XCTAssertFalse(matches(observation(layers: 2), capability()))
        XCTAssertFalse(matches(observation(embedded: false), capability()))
        XCTAssertThrowsError(try NativeMTPArtifactObserver.embeddedAssistantRepresentation(
            for: observation(target: .mlxAffine4(bits: 4, groupSize: 64))
        ))
    }

    func testNativeMTPArtifactObservationMustMatchSignedCapability() {
        func observation(
            targetFormat: NativeMTPObservedArtifactFormat = .mlxAffine4(bits: 4, groupSize: 32),
            mtpFormat: NativeMTPObservedArtifactFormat = .mlxAffine4(bits: 4, groupSize: 32),
            targetLayerCount: Int = 2,
            mtpLayerCount: Int = 2,
            targetOverrides: [String: NativeMTPAffineModuleOverride] = [
                "model.layers.0.mlp.gate": .init(bits: 8, groupSize: 32),
            ]
        ) -> NativeMTPArtifactPairObservation {
            NativeMTPArtifactPairObservation(
                target: NativeMTPArtifactObservation(
                    format: targetFormat,
                    mtpPredictionLayerCount: targetLayerCount,
                    tensorPairs: [],
                    affineModuleOverrides: targetOverrides
                ),
                mtp: NativeMTPArtifactObservation(
                    format: mtpFormat,
                    mtpPredictionLayerCount: mtpLayerCount,
                    tensorPairs: []
                )
            )
        }
        let representation = try! NativeMTPArtifactObserver.affineRepresentation(for: observation())
        let capability = makeNativeMTPAdmissionCapability(
            predictionLayerCount: 2,
            maxProposalDepth: 2,
            quantization: NativeMTPAdmissionSidecar.Quantization(
                target: "mlx_affine_4bit",
                mtp: "mlx_affine_4bit",
                blockSizeElements: representation.groupSize,
                representationManifestSHA256: representation.manifestSHA256,
                unquantizedExceptions: representation.unquantizedExceptions,
                perLayerExceptions: representation.perLayerExceptions
            )
        )

        XCTAssertTrue(ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(
            observation(),
            admissionCapability: capability
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(
            nil,
            admissionCapability: capability
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(
            observation(targetFormat: .mlxMXFP8(bits: 8, groupSize: 32)),
            admissionCapability: capability
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(
            observation(mtpLayerCount: 1),
            admissionCapability: capability
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(
            observation(targetOverrides: [:]),
            admissionCapability: capability
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(
            observation(),
            admissionCapability: makeNativeMTPAdmissionCapability(
                predictionLayerCount: 2,
                maxProposalDepth: 2,
                quantization: NativeMTPAdmissionSidecar.Quantization(
                    target: "mlx_affine_4bit",
                    mtp: "mlx_affine_4bit",
                    blockSizeElements: 64,
                    representationManifestSHA256: representation.manifestSHA256,
                    unquantizedExceptions: representation.unquantizedExceptions,
                    perLayerExceptions: representation.perLayerExceptions
                )
            )
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(
            observation(),
            admissionCapability: makeNativeMTPAdmissionCapability(
                predictionLayerCount: 2,
                maxProposalDepth: 2,
                quantization: NativeMTPAdmissionSidecar.Quantization(
                    target: "mlx_affine_4bit",
                    mtp: "mlx_affine_4bit",
                    blockSizeElements: representation.groupSize,
                    representationManifestSHA256: String(repeating: "f", count: 64),
                    unquantizedExceptions: representation.unquantizedExceptions,
                    perLayerExceptions: representation.perLayerExceptions
                )
            )
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(
            observation(),
            admissionCapability: makeNativeMTPAdmissionCapability(
                predictionLayerCount: 2,
                maxProposalDepth: 2,
                quantization: NativeMTPAdmissionSidecar.Quantization(
                    target: "mlx_affine_4bit",
                    mtp: "mlx_affine_4bit",
                    blockSizeElements: representation.groupSize,
                    representationManifestSHA256: representation.manifestSHA256,
                    unquantizedExceptions: ["mtp/norm"],
                    perLayerExceptions: representation.perLayerExceptions
                )
            )
        ))
    }

    func testNativeMTPBaseRepresentationIsRecomputedNotTrusted() throws {
        func observation(
            format: NativeMTPObservedArtifactFormat = .unquantized(dtype: "bf16"),
            unquantized: [String] = []
        ) -> NativeMTPArtifactPairObservation {
            NativeMTPArtifactPairObservation(
                target: NativeMTPArtifactObservation(
                    format: format,
                    mtpPredictionLayerCount: 2,
                    tensorPairs: [],
                    unquantizedModules: unquantized
                ),
                mtp: NativeMTPArtifactObservation(format: format, mtpPredictionLayerCount: 2, tensorPairs: [])
            )
        }
        func capability(
            target: String = "bf16",
            digest: String?,
            unquantized: [String] = [],
            perLayer: [String] = []
        ) -> NativeMTPAdmissionCapability {
            makeNativeMTPAdmissionCapability(
                predictionLayerCount: 2,
                maxProposalDepth: 2,
                quantization: NativeMTPAdmissionSidecar.Quantization(
                    target: target,
                    mtp: target,
                    blockSizeElements: nil,
                    representationManifestSHA256: digest,
                    unquantizedExceptions: unquantized,
                    perLayerExceptions: perLayer
                )
            )
        }
        let base = try NativeMTPArtifactObserver.baseRepresentation(for: observation())
        XCTAssertEqual(
            String(decoding: base.manifestBytes, as: UTF8.self),
            #"{"mtp":{"dtype":"bfloat16"},"schema":"macprovider.native-mtp-representation.v1","target":{"dtype":"bfloat16"}}"#
        )
        func matches(_ observed: NativeMTPArtifactPairObservation, _ admitted: NativeMTPAdmissionCapability) -> Bool {
            ModelRuntime.nativeMTPArtifactObservationMatchesAdmissionForTest(observed, admissionCapability: admitted)
        }
        XCTAssertTrue(matches(observation(), capability(digest: base.manifestSHA256)))
        // A signed digest that is not the recomputed base manifest.
        XCTAssertFalse(matches(observation(), capability(digest: String(repeating: "7", count: 64))))
        XCTAssertFalse(matches(observation(), capability(digest: nil)))
        // Signed exceptions the observed base artifacts do not carry.
        XCTAssertFalse(matches(observation(), capability(digest: base.manifestSHA256, unquantized: ["target/model.norm"])))
        XCTAssertFalse(matches(observation(), capability(digest: base.manifestSHA256, perLayer: ["mtp/fc"])))
        // Observed config exceptions on a base artifact.
        XCTAssertFalse(matches(observation(unquantized: ["model.norm"]), capability(digest: base.manifestSHA256)))
        // fp16 is not base, and a kind the observer cannot recompute never admits.
        XCTAssertFalse(matches(observation(format: .unquantized(dtype: "fp16")), capability(target: "fp16", digest: base.manifestSHA256)))
        XCTAssertFalse(matches(
            observation(format: .mlxMXFP8(bits: 8, groupSize: 32)),
            capability(target: "mlx_mxfp8", digest: base.manifestSHA256)
        ))
    }

    func testNativeMTPServePathRejectionLogIsSingleStructuredPathFreeLine() throws {
        let line = ModelRuntime.nativeMTPServePathRejectionLogLine(
            reasonCode: "artifact_quantization_unsupported",
            artifactRole: "pair"
        )
        XCTAssertEqual(line.filter(\.isNewline).count, 1)
        XCTAssertTrue(line.hasSuffix("\n"))
        XCTAssertFalse(line.contains("/"))

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String]
        )
        XCTAssertEqual(object, [
            "artifact_role": "pair",
            "event": "native_mtp_serve_path_admission",
            "reason_code": "artifact_quantization_unsupported",
            "status": "rejected",
        ])
    }

    /// Regression for the serve-path hardware e2e that always rejected with
    /// the catch-all reason: its challenge bank was not a production bank.
    func testNativeMTPHardwareE2EChallengeBankSatisfiesProductionParser() throws {
        let legacyPlaceholder = Data(#"{"schema":"native_mtp_selftest_bank.v1","release_id":"native-mtp-hardware-e2e-selftest","prompts":[[1,2,3]]}"#.utf8)
        XCTAssertThrowsError(try NativeMTPSelfTest.parseChallengeBank(legacyPlaceholder)) { error in
            XCTAssertEqual(
                ModelRuntime.nativeMTPServePathRejection(for: error).reasonCode,
                "selftest_challenge_bank_rejected"
            )
        }

        let modelID = "mlx-community/Qwen3.6-35B-A3B-4bit"
        let targetSHA = String(repeating: "a", count: 64)
        let mtpSHA = String(repeating: "b", count: 64)
        let tokenizerSHA = String(repeating: "c", count: 64)
        let manifestSHA = String(repeating: "d", count: 64)
        let runner = NativeMTPHardwareE2ERunner(rootPath: NSTemporaryDirectory(), modelID: modelID)
        let data = try runner.selfTestChallengeBankData(
            targetSHA: targetSHA,
            mtpSHA: mtpSHA,
            tokenizerSHA: tokenizerSHA,
            manifestSHA: manifestSHA,
            signerKeyID: "native-mtp-hardware-e2e"
        )
        let bank = try NativeMTPSelfTest.parseChallengeBank(data)
        XCTAssertEqual(bank.releaseID, "native-mtp-hardware-e2e")
        XCTAssertEqual(bank.signerKeyID, "native-mtp-hardware-e2e")
        XCTAssertEqual(bank.entries.count, 1)
        let entry = try XCTUnwrap(bank.entries.first)
        XCTAssertEqual(entry.modelID, modelID)
        XCTAssertEqual(entry.modelHash, targetSHA)
        XCTAssertEqual(entry.tokenizerSHA256, tokenizerSHA)
        XCTAssertEqual(entry.artifactSHA256, mtpSHA)
        XCTAssertEqual(entry.mtpManifestSHA256, manifestSHA)
        XCTAssertEqual(entry.fixedProposalDepth, 1)
        XCTAssertEqual(try NativeMTPSelfTest.selectChallenge(bank, challengeID: entry.challengeID), entry)
    }

    func testNativeMTPServePathRejectionReasonNeverEchoesErrorPayload() {
        let secretPath = "/Users/someone/models/target/model.safetensors"
        let cases: [(Error, String, String)] = [
            (NativeMTPArtifactObservationError.unsupportedQuantization(secretPath), "artifact_quantization_unsupported", "pair"),
            (NativeMTPArtifactObservationError.missingQuantizationMetadata(secretPath), "artifact_quantization_metadata_missing", "pair"),
            (NativeMTPArtifactObservationError.incompatibleSafetensorsHeaders(secretPath), "artifact_tensor_representation_rejected", "pair"),
            (NativeMTPArtifactObservationError.unsupportedDType(secretPath), "artifact_tensor_representation_rejected", "pair"),
            (NativeMTPArtifactObservationError.observationDrift(secretPath), "artifact_observation_drift", "pair"),
            (NativeMTPArtifactObservationError.malformedConfig(secretPath), "artifact_observation_invalid", "pair"),
            (ModelRuntimeLoadError(target: secretPath), "artifact_load_failed", "pair"),
            (NativeMTPSelfTestError.unknownField(secretPath), "selftest_challenge_bank_rejected", "challenge_bank"),
            (NativeMTPSelfTestError.missingOrInvalidField(secretPath), "selftest_challenge_bank_rejected", "challenge_bank"),
            (NativeMTPSelfTestError.challengeBankMismatch, "selftest_challenge_bank_rejected", "challenge_bank"),
            (ModelFactoryError.unsupportedModelType(secretPath), "model_factory_load_failed", "pair"),
            (ModelFactoryError.invalidConfiguration(secretPath), "model_factory_load_failed", "pair"),
            (CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: secretPath]), "artifact_io_failed", "pair"),
            (URLError(.badURL), "serve_path_admission_failed", "runtime"),
        ]
        for (error, reasonCode, artifactRole) in cases {
            let rejection = ModelRuntime.nativeMTPServePathRejection(for: error)
            XCTAssertEqual(rejection.reasonCode, reasonCode)
            XCTAssertEqual(rejection.artifactRole, artifactRole)
            let line = ModelRuntime.nativeMTPServePathRejectionLogLine(
                reasonCode: rejection.reasonCode,
                artifactRole: rejection.artifactRole
            )
            XCTAssertFalse(line.contains(secretPath))
        }
    }

    func testNativeMTPCapturedTokenizerMustBeCanonicalTargetTokenizer() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelRuntimeSwapTests-\(UUID().uuidString)", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        let nested = target.appendingPathComponent("nested", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try? FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(
            ModelRuntime.nativeMTPCapturedTokenizerDirectoryForTest(
                targetURL: target,
                tokenizerURL: target.appendingPathComponent("tokenizer.json")
            ),
            target
        )
        XCTAssertNil(ModelRuntime.nativeMTPCapturedTokenizerDirectoryForTest(
            targetURL: target,
            tokenizerURL: nested.appendingPathComponent("tokenizer.json")
        ))
        XCTAssertNil(ModelRuntime.nativeMTPCapturedTokenizerDirectoryForTest(
            targetURL: target,
            tokenizerURL: target.appendingPathComponent("tokenizer.model")
        ))
        XCTAssertNil(ModelRuntime.nativeMTPCapturedTokenizerDirectoryForTest(
            targetURL: target,
            tokenizerURL: outside.appendingPathComponent("tokenizer.json")
        ))
    }

    func testNativeMTPCapturedManifestMustBeMTPConfig() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelRuntimeSwapTests-\(UUID().uuidString)", isDirectory: true)
        let mtp = root.appendingPathComponent("mtp", isDirectory: true)
        let nested = mtp.appendingPathComponent("nested", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try? FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertTrue(ModelRuntime.nativeMTPCapturedManifestPathMatchesMTPForTest(
            mtpURL: mtp,
            manifestURL: mtp.appendingPathComponent("config.json")
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPCapturedManifestPathMatchesMTPForTest(
            mtpURL: mtp,
            manifestURL: mtp.appendingPathComponent("mtp-manifest.json")
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPCapturedManifestPathMatchesMTPForTest(
            mtpURL: mtp,
            manifestURL: nested.appendingPathComponent("config.json")
        ))
        XCTAssertFalse(ModelRuntime.nativeMTPCapturedManifestPathMatchesMTPForTest(
            mtpURL: mtp,
            manifestURL: outside.appendingPathComponent("config.json")
        ))
    }

    func testRuntimeNeverInfersCanonicalAlgorithmFromHashPresence() async {
        let hash = String(repeating: "a", count: 64)
        let legacy = makeRuntime(modelID: "model-a", modelHash: hash, warmSwapEnabled: false)
        let canonical = makeRuntime(
            modelID: "model-a",
            modelHash: hash,
            modelHashAlgorithm: ModelArtifactIdentity.snapshotManifestV1,
            warmSwapEnabled: false
        )

        let legacySnapshot = await legacy.currentSnapshot()
        let canonicalSnapshot = await canonical.currentSnapshot()
        XCTAssertNil(legacySnapshot.modelHashAlgorithm)
        XCTAssertEqual(canonicalSnapshot.modelHashAlgorithm, ModelArtifactIdentity.snapshotManifestV1)
    }

    func testDisabledModeRejectsSwap() async throws {
        let runtime = try await ModelRuntime(modelID: nil, warmSwapEnabled: false)

        do {
            _ = try await runtime.beginSwap(targetModelID: "new-model")
            XCTFail("Expected warm-swap disabled error")
        } catch let error as WarmSwapDisabledError {
            XCTAssertEqual(error.description, "warm swap is not enabled (start serve with --enable-warm-swap)")
        }
    }

    func testProductionSwapRejectsMissingTargetAuthorityBeforeLoading() async throws {
        let runtime = try await ModelRuntime(modelID: nil, warmSwapEnabled: true)

        do {
            _ = try await runtime.beginSwap(targetModelID: "unsigned-target")
            XCTFail("Expected missing signed target authority")
        } catch let error as ModelRuntimeLoadError {
            XCTAssertEqual(error.reason, "signed catalog identity unavailable")
            let snapshot = await runtime.currentSnapshot()
            XCTAssertEqual(snapshot.state, .ready)
        }
    }

    func testPrepareModelAdoptionResolvesATargetVerifiedAfterStartup() async throws {
        let authority = makeAdoptionAuthority()
        let verified = ModelRuntimeTargetAuthority(
            modelArgument: authority.targetArtifactPath,
            artifactSHA256: authority.targetArtifactSHA256,
            catalogRevision: authority.targetCatalogRevision
        )
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "other-model": ModelRuntimeTargetAuthority(
                    modelArgument: "/verified/other-model",
                    artifactSHA256: String(repeating: "e", count: 64),
                    catalogRevision: "catalog-r1"
                )
            ],
            authorizedSwitchModelIDs: ["other-model"],
            loader: { target in (target, "new-hash") }
        )
        // Not verified at startup and no late resolver: refused.
        let refused = await runtime.prepareModelAdoption(authority)
        XCTAssertFalse(refused.accepted)
        XCTAssertEqual(refused.reason, ModelRuntimeAdoptionError.unsupportedTarget.description)

        // A resolver result that does not name the target admits nothing.
        await runtime.setLateSwitchTargetResolver { _ in ["unrelated-model": verified] }
        let unrelated = await runtime.prepareModelAdoption(authority)
        XCTAssertFalse(unrelated.accepted)
        XCTAssertEqual(unrelated.reason, ModelRuntimeAdoptionError.unsupportedTarget.description)
        let unrelatedIDs = await runtime.authorizedSwitchModelIDList()
        XCTAssertEqual(unrelatedIDs, ["other-model"])

        // Verified after startup: the same authority checks then apply.
        await runtime.setLateSwitchTargetResolver { target in
            target == "new-model" ? ["new-model": verified] : [:]
        }
        let prepared = await runtime.prepareModelAdoption(authority)
        XCTAssertTrue(prepared.accepted, prepared.reason ?? "")
        let ids = await runtime.authorizedSwitchModelIDList()
        XCTAssertEqual(ids, ["other-model", "new-model"])
    }

    func testLateTargetAuthorityMustMatchTheAdoptionRequest() async throws {
        let authority = makeAdoptionAuthority()
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            loader: { target in (target, "new-hash") }
        )
        await runtime.setLateSwitchTargetResolver { _ in
            ["new-model": ModelRuntimeTargetAuthority(
                modelArgument: authority.targetArtifactPath,
                artifactSHA256: String(repeating: "c", count: 64),
                catalogRevision: authority.targetCatalogRevision
            )]
        }
        let result = await runtime.prepareModelAdoption(authority)
        XCTAssertFalse(result.accepted)
        XCTAssertEqual(result.reason, ModelRuntimeAdoptionError.authorityMismatch.description)
    }

    func testPlainSwitchUnderAGeneratedContextDoesNotResolveALateTarget() async throws {
        let calls = LateResolverCallCounter()
        let runtime = ModelRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            switchMaxContextByTarget: ["old-model": 8_192],
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in (target, "\(target)-hash") }
        )
        await runtime.setLateSwitchTargetResolver { _ in
            await calls.increment()
            return ["late-model": ModelRuntimeTargetAuthority(
                modelArgument: "/verified/late-model",
                artifactSHA256: String(repeating: "b", count: 64),
                catalogRevision: "catalog-r1"
            )]
        }
        // The per-target context is computed at startup only, so a plain
        // switch (no serve knobs) never resolves a late target here.
        let task = try await runtime.beginSwap(targetModelID: "late-model")
        try await task.value
        let count = await calls.count
        XCTAssertEqual(count, 0)
        let ids = await runtime.authorizedSwitchModelIDList()
        XCTAssertTrue(ids.isEmpty)
    }

    func testPagedKVPoolCoversTheServedContextAndRowsAndOnlyGrows() {
        let startup = PagedKVConfig(enabled: true, blockSizeTokens: 32, maxPhysicalBlocks: 64)
        let grown = ModelRuntime.pagedKVConfigCoveringServedRows(startup, contextTokens: 32_768, rows: 3)
        XCTAssertEqual(grown.maxResidentTokens, 32_768 + 2 * AutotuneModelContextCap.minimumServeContext)
        XCTAssertEqual(grown.blockSizeTokens, 32)
        // A smaller served model keeps the larger pool, as startup sizing does.
        XCTAssertEqual(ModelRuntime.pagedKVConfigCoveringServedRows(grown, contextTokens: 4_096, rows: 1), grown)
        // An explicit operator block count is never changed.
        let pinned = PagedKVConfig(enabled: true, blockSizeTokens: 32, maxPhysicalBlocks: 64, maxPhysicalBlocksExplicit: true)
        XCTAssertEqual(ModelRuntime.pagedKVConfigCoveringServedRows(pinned, contextTokens: 32_768, rows: 3), pinned)
        // Never past the engine's block cap.
        XCTAssertEqual(
            ModelRuntime.pagedKVConfigCoveringServedRows(startup, contextTokens: Int.max, rows: 2).maxPhysicalBlocks,
            PagedKVConfig.maximumPhysicalBlocks)
    }

    /// #2548 H1: a memory-sized pool (at least slots x context) must not
    /// become the retention reserve. Llama-3.1-8B at 32K with 4 rows on a
    /// 32 GB Mac keeps the retention it had under the promised pool.
    func testConversationCacheReserveUsesThePromisedPoolNotTheMemoryBudgetPool() {
        let gib = 1024 * 1024 * 1024
        let context = 32_768
        let rows = 4
        let promised = AutotuneModelContextCap.pagedPoolTokens(contextTokens: context, rows: rows)
        let oldPool = PagedKVConfig(enabled: true).sizedToCover(contextTokens: promised)
        let budgetPool = PagedKVConfig(enabled: true).sizedToCover(contextTokens: 200_000)
        XCTAssertGreaterThanOrEqual(budgetPool.maxResidentTokens, context * rows)
        XCTAssertEqual(
            ModelRuntime.conversationCacheResidentTokens(budgetPool, contextTokens: context, rows: rows),
            oldPool.maxResidentTokens)
        XCTAssertEqual(
            ModelRuntime.conversationCacheResidentTokens(oldPool, contextTokens: context, rows: rows),
            oldPool.maxResidentTokens)
        let pinned = PagedKVConfig(enabled: true, maxPhysicalBlocks: 20_000, maxPhysicalBlocksExplicit: true)
        XCTAssertEqual(
            ModelRuntime.conversationCacheResidentTokens(pinned, contextTokens: context, rows: rows),
            pinned.maxResidentTokens, "an explicit operator pool is reserved as set")

        let geometry = ConversationCacheMemoryBudget.Geometry(
            fixedRowBytes: 0, bytesPerToken: 32 * 8 * 128 * 2 * 2, windowedBytesPerToken: 0, windowTokens: 0)
        func hotLimit(residentTokens: Int, identity: String) -> Int {
            let budget = ConversationCacheMemoryBudget(probe: .init(identity: identity) {
                .init(availableBytes: 18 * gib, physicalBytes: 32 * gib)
            })
            budget.configure(maxContextTokens: context, slots: rows, residentTokens: residentTokens, verifyBytes: 0)
            budget.observe(geometry: geometry)
            return budget.hotByteLimit()
        }
        let before = hotLimit(residentTokens: oldPool.maxResidentTokens, identity: "h1-promised")
        XCTAssertGreaterThan(before, 0)
        XCTAssertEqual(
            hotLimit(
                residentTokens: ModelRuntime.conversationCacheResidentTokens(
                    budgetPool, contextTokens: context, rows: rows),
                identity: "h1-budget"),
            before)
        XCTAssertEqual(hotLimit(residentTokens: budgetPool.maxResidentTokens, identity: "h1-raw-budget"), 0,
                       "reserving the memory-sized pool drops retention to zero")
    }

    func testAdoptionThatRaisesTheServedContextGrowsThePagedKVPool() async throws {
        let authority = makeAdoptionAuthority(targetMaxContext: 65_536)
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: ["new-model"],
            loader: { target in (target, "new-hash") }
        )
        let before = await runtime.pagedKVMaxResidentTokensForTest()
        XCTAssertLessThan(before, 65_536)
        let prepared = await runtime.prepareModelAdoption(authority)
        XCTAssertTrue(prepared.accepted, prepared.reason ?? "")
        let (_, task) = try await runtime.beginPreparedModelAdoption(transactionID: authority.transactionID)
        try await task.value
        let servedContext = await runtime.maxContextTokensForTest()
        let servedRows = await runtime.maxBatchForTest()
        XCTAssertEqual(servedContext, 65_536)
        let after = await runtime.pagedKVMaxResidentTokensForTest()
        XCTAssertGreaterThanOrEqual(
            after, AutotuneModelContextCap.pagedPoolTokens(contextTokens: servedContext, rows: servedRows))
    }

    func testPrepareModelAdoptionRejectsIncumbentMismatch() async throws {
        let runtime = makeRuntime(
            modelID: "actual-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: "/verified/new-model",
                    artifactSHA256: String(repeating: "b", count: 64),
                    catalogRevision: "catalog-r1"
                )
            ],
            authorizedSwitchModelIDs: ["new-model"]
        )

        let result = await runtime.prepareModelAdoption(makeAdoptionAuthority(expectedIncumbentModelID: "expected-model"))

        XCTAssertFalse(result.accepted)
        XCTAssertEqual(result.reason, "incumbent_mismatch: expected expected-model, actual actual-model")
    }

    func testPrepareModelAdoptionRejectsRuntimeAuthorityMismatch() async throws {
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: "/verified/new-model",
                    artifactSHA256: String(repeating: "c", count: 64),
                    catalogRevision: "catalog-r1"
                )
            ],
            authorizedSwitchModelIDs: ["new-model"]
        )

        let result = await runtime.prepareModelAdoption(makeAdoptionAuthority())

        XCTAssertFalse(result.accepted)
        XCTAssertEqual(result.reason, ModelRuntimeAdoptionError.authorityMismatch.description)
    }

    func testPreparedModelAdoptionIsScopedAndReservedUntilFinalized() async throws {
        let authority = makeAdoptionAuthority()
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: ["new-model"],
            loader: { target in (target, "new-hash") }
        )
        await runtime.setProviderStatus(providerStatus)

        let prepare = await runtime.prepareModelAdoption(authority)
        XCTAssertTrue(prepare.accepted)

        do {
            _ = try await runtime.beginPreparedModelAdoption(transactionID: "tx-other")
            XCTFail("Expected transaction-scoped adoption rejection")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .transactionNotPrepared)
        }

        let applyStartedAt = Date()
        let (_, task) = try await runtime.beginPreparedModelAdoption(
            transactionID: authority.transactionID,
            now: applyStartedAt
        )
        try await task.value
        let snapshot = await runtime.currentSnapshot()
        let adoptedKVBits = await runtime.kvBitsOverrideForTest()
        let adoptedMaxContext = await runtime.maxContextTokensForTest()
        let adoptedMaxBatch = await runtime.maxBatchForTest()
        XCTAssertEqual(snapshot.modelID, "new-model")
        XCTAssertEqual(adoptedKVBits, authority.targetKVBits)
        XCTAssertEqual(adoptedMaxContext, authority.targetMaxContext)
        XCTAssertEqual(adoptedMaxBatch, authority.targetMaxBatch)
        let providerSnapshot = await providerStatus.snapshot()
        XCTAssertEqual(providerSnapshot.capacity.maxContextTokens, authority.targetMaxContext)
        XCTAssertEqual(providerSnapshot.capacity.maxConcurrency, authority.targetMaxBatch)

        do {
            _ = try await runtime.beginSwap(targetModelID: "manual-model")
            XCTFail("Expected adoption reservation to remain through CLI verification")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .adoptionReservationConflict)
        }

        do {
            _ = try await runtime.beginPreparedModelAdoption(transactionID: authority.transactionID)
            XCTFail("Expected duplicate adoption apply rejection")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .transactionConsumed)
        }

        let finalized = await runtime.finalizePreparedModelAdoption(
            transactionID: authority.transactionID,
            now: applyStartedAt.addingTimeInterval(10 * 60 + 1)
        )
        let finalizedRetry = await runtime.finalizePreparedModelAdoption(
            transactionID: authority.transactionID,
            now: applyStartedAt.addingTimeInterval(10 * 60 + 2)
        )
        XCTAssertTrue(finalized)
        XCTAssertTrue(finalizedRetry)
        do {
            _ = try await runtime.beginPreparedModelAdoption(transactionID: authority.transactionID)
            XCTFail("Expected finalized adoption transaction rejection")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .transactionNotPrepared)
        }
    }

    func testPreparedModelAdoptionReservesSwitchLaneUntilCancelled() async throws {
        let authority = makeAdoptionAuthority()
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: ["new-model"],
            loader: { target in (target, "new-hash") }
        )

        let prepared = await runtime.prepareModelAdoption(authority)
        XCTAssertTrue(prepared.accepted)
        do {
            _ = try await runtime.beginSwap(targetModelID: "manual-model")
            XCTFail("Expected adoption reservation to block a manual switch")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .adoptionReservationConflict)
        }

        let cancelled = await runtime.cancelPreparedModelAdoption(transactionID: authority.transactionID)
        XCTAssertTrue(cancelled)
        let task = try await runtime.beginSwap(targetModelID: "manual-model")
        try await task.value
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.modelID, "manual-model")
    }

    func testRecoveryClaimFencesManualSwitchUntilTargetIsFinalized() async throws {
        let transactionID = UUID().uuidString.lowercased()
        let runtime = makeRuntime(
            modelID: "new-model",
            modelHash: "new-hash",
            warmSwapEnabled: true,
            authorizedSwitchModelIDs: ["manual-model"],
            loader: { target in (target, "manual-hash") }
        )

        let claimed = await runtime.claimModelAdoptionRecovery(
            transactionID: transactionID,
            fromModelID: "old-model",
            targetModelID: "new-model"
        )
        let claimedSnapshot = await runtime.currentSnapshot()
        XCTAssertTrue(claimed, "snapshot=\(claimedSnapshot)")
        do {
            _ = try await runtime.beginSwap(targetModelID: "manual-model")
            XCTFail("Expected recovery claim to fence manual switching")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .adoptionReservationConflict)
        }

        let finalized = await runtime.finalizePreparedModelAdoption(transactionID: transactionID)
        XCTAssertTrue(finalized)
        let task = try await runtime.beginSwap(targetModelID: "manual-model")
        try await task.value
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.modelID, "manual-model")
    }

    func testRecoveryClaimRenewalFencesForFullActiveTransactionWindow() async throws {
        let transactionID = UUID().uuidString.lowercased()
        let claimedAt = Date()
        let runtime = makeRuntime(
            modelID: "new-model",
            modelHash: "new-hash",
            warmSwapEnabled: true,
            authorizedSwitchModelIDs: ["manual-model"],
            loader: { target in (target, "manual-hash") }
        )

        let claimed = await runtime.claimModelAdoptionRecovery(
            transactionID: transactionID,
            fromModelID: "old-model",
            targetModelID: "new-model",
            now: claimedAt
        )
        let renewed = await runtime.claimModelAdoptionRecovery(
            transactionID: transactionID,
            fromModelID: "old-model",
            targetModelID: "new-model",
            now: claimedAt.addingTimeInterval(4 * 60)
        )
        XCTAssertTrue(claimed)
        XCTAssertTrue(renewed)
        do {
            _ = try await runtime.beginSwap(
                targetModelID: "manual-model",
                now: claimedAt.addingTimeInterval(16 * 60)
            )
            XCTFail("Expected renewed recovery claim to remain active")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .adoptionReservationConflict)
        }
        let finalized = await runtime.finalizePreparedModelAdoption(
            transactionID: transactionID,
            now: claimedAt.addingTimeInterval(16 * 60)
        )
        XCTAssertTrue(finalized)
        let replay = await runtime.claimModelAdoptionRecovery(
            transactionID: transactionID,
            fromModelID: "old-model",
            targetModelID: "new-model",
            now: claimedAt.addingTimeInterval(16 * 60 + 1)
        )
        XCTAssertFalse(replay)
    }

    func testPreparedModelAdoptionRetryIsExactAndConsumedIDsCannotReplay() async throws {
        let authority = makeAdoptionAuthority()
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: ["new-model"],
            loader: { target in (target, "new-hash") }
        )

        let firstPrepare = await runtime.prepareModelAdoption(authority)
        let retryPrepare = await runtime.prepareModelAdoption(authority)
        XCTAssertTrue(firstPrepare.accepted)
        XCTAssertTrue(retryPrepare.accepted)
        let conflicting = makeAdoptionAuthority(targetMaxBatch: 3)
        let conflictResult = await runtime.prepareModelAdoption(conflicting)
        XCTAssertFalse(conflictResult.accepted)
        XCTAssertEqual(conflictResult.reason, ModelRuntimeAdoptionError.authorityMismatch.description)

        let (_, task) = try await runtime.beginPreparedModelAdoption(transactionID: authority.transactionID)
        try await task.value
        let finalized = await runtime.finalizePreparedModelAdoption(transactionID: authority.transactionID)
        XCTAssertTrue(finalized)
        let replay = await runtime.prepareModelAdoption(authority)
        XCTAssertFalse(replay.accepted)
        XCTAssertEqual(replay.reason, ModelRuntimeAdoptionError.transactionConsumed.description)
    }

    func testConsumedAdoptionReplayWindowFailsClosedAtBound() async throws {
        let authority = makeAdoptionAuthority()
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: ["new-model"]
        )

        for _ in 0..<64 {
            let transaction = makeAdoptionAuthority(transactionID: UUID().uuidString.lowercased())
            let prepared = await runtime.prepareModelAdoption(transaction)
            XCTAssertTrue(prepared.accepted)
            let cancelled = await runtime.cancelPreparedModelAdoption(transactionID: transaction.transactionID)
            XCTAssertTrue(cancelled)
        }

        let overflow = makeAdoptionAuthority(transactionID: UUID().uuidString.lowercased())
        let result = await runtime.prepareModelAdoption(overflow)
        XCTAssertFalse(result.accepted)
        XCTAssertEqual(result.reason, "model_adoption_replay_window_full")
    }

    func testCancelledPreparedModelAdoptionCannotBeApplied() async throws {
        let authority = makeAdoptionAuthority()
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: ["new-model"]
        )

        let prepared = await runtime.prepareModelAdoption(authority)
        let firstCancellation = await runtime.cancelPreparedModelAdoption(transactionID: authority.transactionID)
        let secondCancellation = await runtime.cancelPreparedModelAdoption(transactionID: authority.transactionID)
        XCTAssertTrue(prepared.accepted)
        XCTAssertTrue(firstCancellation)
        XCTAssertTrue(secondCancellation, "cancel retries are idempotent for durable cleanup")

        do {
            _ = try await runtime.beginPreparedModelAdoption(transactionID: authority.transactionID)
            XCTFail("Expected cancelled adoption transaction rejection")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .transactionNotPrepared)
        }
    }

    func testPreparedModelAdoptionExpiresBeforeApply() async throws {
        let authority = makeAdoptionAuthority()
        let preparedAt = Date(timeIntervalSince1970: 1_754_611_200)
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            targetAuthorities: [
                "new-model": ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: ["new-model"]
        )

        let prepared = await runtime.prepareModelAdoption(authority, now: preparedAt)
        XCTAssertTrue(prepared.accepted)

        do {
            _ = try await runtime.beginPreparedModelAdoption(
                transactionID: authority.transactionID,
                now: preparedAt.addingTimeInterval(5 * 60 + 1)
            )
            XCTFail("Expected expired adoption transaction rejection")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .transactionNotPrepared)
        }
    }

    func testEnabledModeAcceptsSwap() async throws {
        let runtime = makeRuntime(modelID: nil, warmSwapEnabled: true) { target in
            try await Task.sleep(nanoseconds: 50_000_000)
            return (target, "new-hash")
        }

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        try await task.value
        let snapshot = await runtime.currentSnapshot()

        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.modelID, "new-model")
        XCTAssertEqual(snapshot.modelHash, "new-hash")
    }

    func testCrossFamilySwapResetsRetentionGeometryAfterPurgingOldModel() async throws {
        let gib = 1024 * 1024 * 1024
        let budget = ConversationCacheMemoryBudget(probe: .init(identity: "cross-family-swap") {
            .init(availableBytes: 80 * gib, physicalBytes: 256 * gib)
        })
        let runtime = ModelRuntime(
            modelID: "llama-dense", modelHash: "old-hash", warmSwapEnabled: true,
            testConversationCacheMemoryBudget: budget,
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in (target, "new-hash") }
        )
        // A 32-layer, eight-KV-head fp16 dense model charges 128 KiB/token.
        // Those maxima must not contaminate the next family's reserve.
        budget.observe(geometry: .init(fixedRowBytes: 0, bytesPerToken: 131_072))
        budget.configure(maxContextTokens: 200_000, slots: 4, residentTokens: 65_536, verifyBytes: 0)
        XCTAssertEqual(budget.hotByteLimit(), 0)

        let task = try await runtime.beginSwap(targetModelID: "glm-sparse")
        try await task.value
        XCTAssertEqual(budget.hotByteLimit(), 0, "new geometry remains unknown until observed")
        let layer = ConversationCacheMemoryBudget.glmGeometry(
            latentBytesPerToken: 1_024, pooledBytesPerKey: 256,
            rawKeyBytesPerToken: 256, rawGateBytesPerToken: 256,
            kpool: 4, maxTrim: 16, step: 256)
        budget.configure(maxContextTokens: 200_000, slots: 4, residentTokens: 65_536, verifyBytes: 0)
        budget.observe(geometry: .init(fixedRowBytes: layer.fixedRowBytes * 48,
                                       bytesPerToken: layer.bytesPerToken * 48))
        XCTAssertEqual(budget.hotByteLimit(), 8 * gib,
                       "a drained model swap must use only the new family's geometry")
        XCTAssertTrue(budget.admitsStaging(bytes: gib))
    }

    func testProviderStatusIdentityFollowsSuccessfulWarmSwap() async throws {
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(modelID: "old-model", modelHash: "old-hash", warmSwapEnabled: true) { target in
            (target, "new-hash")
        }
        await runtime.setProviderStatus(providerStatus)

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        try await task.value

        let runtimeSnapshot = await runtime.currentSnapshot()
        let statusSnapshot = await providerStatus.snapshot()
        XCTAssertEqual(runtimeSnapshot.modelID, "new-model")
        XCTAssertEqual(statusSnapshot.modelID, "new-model")
        XCTAssertEqual(statusSnapshot.modelHash, "new-hash")
        XCTAssertFalse(statusSnapshot.specDecodeEnabled)
        XCTAssertEqual(statusSnapshot.specDecodeDraftedTokensSinceLast, 0)
        XCTAssertEqual(statusSnapshot.specDecodeAcceptedTokensSinceLast, 0)
    }

    /// #1689 FR-20b: a recommendation-generated context follows the served
    /// model through a warm switch and returns when switching back.
    func testWarmSwapServesTheContextRecomputedForTheTarget() async throws {
        let providerStatus = ProviderStatus(
            modelID: "old-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 32_768, maxConcurrencyOverride: 1, maxContextSource: .recommendationApply),
            modelHash: "old-hash"
        )
        let runtime = ModelRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            maxContextTokensOverride: 32_768,
            warmSwapEnabled: true,
            switchMaxContextByTarget: ["new-model": 200_000, "old-model": 32_768],
            switchContextProvenanceModelIDs: ["old-model"],
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in (target, "\(target)-hash") }
        )
        await runtime.setProviderStatus(providerStatus)

        try await runtime.beginSwap(targetModelID: "New-Model", adoptionKnobs: await runtime.switchKnobs(for: "New-Model")).value
        var capacity = await providerStatus.snapshot().capacity
        XCTAssertEqual(capacity.maxContextTokens, 200_000)
        XCTAssertEqual(capacity.maxContextSource, .recommendationAdoption)
        XCTAssertEqual(capacity.maxConcurrency, 1)
        let served = await runtime.servedContext()
        XCTAssertEqual(served?.tokens, 200_000, "the switch terminal frame reports what /v1/status reports")
        XCTAssertEqual(served?.source, .recommendationAdoption)

        try await runtime.beginSwap(targetModelID: "old-model", adoptionKnobs: await runtime.switchKnobs(for: "old-model")).value
        capacity = await providerStatus.snapshot().capacity
        XCTAssertEqual(capacity.maxContextTokens, 32_768)
        XCTAssertEqual(
            capacity.maxContextSource,
            .recommendationApply,
            "switching back serves the configured generated value, not an adopted one"
        )
    }

    /// SPEC-023-R018 item 9 (e): a switch target whose floor context does not
    /// fit the served slots is served with fewer slots, and switching back
    /// restores the configured model's slot count.
    func testWarmSwapLowersSlotsForATargetWhoseFloorDoesNotFitAndRestoresThem() async throws {
        let providerStatus = ProviderStatus(
            modelID: "old-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 32_768, maxConcurrencyOverride: 8, maxContextSource: .recommendationApply),
            modelHash: "old-hash"
        )
        let runtime = ModelRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            maxContextTokensOverride: 32_768,
            maxBatch: 8,
            warmSwapEnabled: true,
            switchMaxContextByTarget: ["new-model": 4_000, "old-model": 32_768],
            switchMaxBatchByTarget: ["new-model": 2, "old-model": 8],
            switchContextProvenanceModelIDs: ["old-model"],
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in (target, "\(target)-hash") }
        )
        await runtime.setProviderStatus(providerStatus)

        try await runtime.beginSwap(targetModelID: "New-Model", adoptionKnobs: await runtime.switchKnobs(for: "New-Model")).value
        var capacity = await providerStatus.snapshot().capacity
        XCTAssertEqual(capacity.maxContextTokens, 4_000)
        XCTAssertEqual(capacity.maxConcurrency, 2)
        let lowered = await runtime.maxBatchForTest()
        XCTAssertEqual(lowered, 2)

        try await runtime.beginSwap(targetModelID: "old-model", adoptionKnobs: await runtime.switchKnobs(for: "old-model")).value
        capacity = await providerStatus.snapshot().capacity
        XCTAssertEqual(capacity.maxContextTokens, 32_768)
        XCTAssertEqual(capacity.maxConcurrency, 8)
        let restored = await runtime.maxBatchForTest()
        XCTAssertEqual(restored, 8)
    }

    /// SPEC-038 FR-CB11 (v0.3.22): a warm swap rebuilds the scheduler with
    /// rows under the target model's own signed ceiling, never the startup
    /// model's, and swapping back to an uncapped model restores the rows.
    func testWarmSwapAppliesOnlyTheTargetModelsPolicyCeilingToSchedulerRows() async throws {
        func entry(modelKey: String, modelSHA256: String, ceiling: Int?) -> ContinuousBatchingPolicyEntry {
            var entry = ContinuousBatchingPolicyEntry(
                tupleSHA256: String(repeating: "a", count: 64),
                modelKey: modelKey,
                rollout: .on,
                tuple: ContinuousBatchingAcceptedTuple(
                    modelID: modelKey, modelSHA256: modelSHA256, cacheClass: "", kvDType: .fp16,
                    requiresMoE: false, hardwareClass: ContinuousBatchingPolicySelection.thisMacHardwareClass,
                    metallibSHA256: "", kernelIdentifier: ""
                ),
                provenance: ContinuousBatchingPolicyProvenance(
                    source: "", status: "", evidenceID: "", packageManifestSHA256: "",
                    studioCampaignSHA256: "", providerCLIVersion: "", liveExecutableCDHash: ""
                )
            )
            entry.maxServedSlots = ceiling
            return entry
        }
        let policy = ContinuousBatchingPolicyLoadResult(
            selection: ContinuousBatchingPolicySelection(
                releaseID: "r", policyVersion: "v", generatedAt: .distantPast, expiresAt: .distantFuture,
                candidateCatalogSHA256: "", signerKeyID: "k", source: "coordinator",
                entries: [
                    entry(modelKey: "old-model", modelSHA256: "old-model-hash", ceiling: 4),
                    entry(modelKey: "capped-model", modelSHA256: "capped-model-hash", ceiling: 2),
                ]
            ),
            status: .liveVerified, policySHA256: "p", signerKeyID: "k"
        )
        let runtime = ModelRuntime(
            modelID: "old-model",
            modelHash: "old-model-hash",
            maxBatch: 4,
            continuousBatchingPolicyLoadResult: policy,
            warmSwapEnabled: true,
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in (target, "\(target)-hash") }
        )
        // Startup planned 16 rows, capped to 4 by the startup model's ceiling.
        await runtime.configureServedSlots(managed: true, ownerPinned: nil, rowsBeforePolicyCeiling: 16)
        let baseline = await runtime.maxBatchBeforePolicyCeilingForTest()
        XCTAssertEqual(baseline, 16)

        try await runtime.beginSwap(targetModelID: "free-model", adoptionKnobs: ModelRuntimeAdoptionServeKnobs?.none).value
        let uncapped = await runtime.maxBatchForTest()
        XCTAssertEqual(uncapped, 16, "the startup model's ceiling does not follow a swap")

        try await runtime.beginSwap(targetModelID: "capped-model", adoptionKnobs: ModelRuntimeAdoptionServeKnobs?.none).value
        let capped = await runtime.maxBatchForTest()
        XCTAssertEqual(capped, 2)

        try await runtime.beginSwap(targetModelID: "old-model", adoptionKnobs: ModelRuntimeAdoptionServeKnobs?.none).value
        let back = await runtime.maxBatchForTest()
        XCTAssertEqual(back, 4)
    }

    /// #1689 L2: a draft-capped context recomputes to the same number for
    /// another model; that switch is still an adoption, not the configured
    /// value, because the record names a different model.
    func testWarmSwapToAnotherModelWithAnEqualContextIsLabelledAnAdoption() async throws {
        let providerStatus = ProviderStatus(
            modelID: "old-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 120_000, maxConcurrencyOverride: 1, maxContextSource: .recommendationApply),
            modelHash: "old-hash"
        )
        let runtime = ModelRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            maxContextTokensOverride: 120_000,
            warmSwapEnabled: true,
            switchMaxContextByTarget: ["new-model": 120_000, "old-model": 120_000],
            switchContextProvenanceModelIDs: ["Old-Model"],
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in (target, "\(target)-hash") }
        )
        await runtime.setProviderStatus(providerStatus)

        try await runtime.beginSwap(targetModelID: "new-model", adoptionKnobs: await runtime.switchKnobs(for: "new-model")).value
        var capacity = await providerStatus.snapshot().capacity
        XCTAssertEqual(capacity.maxContextTokens, 120_000)
        XCTAssertEqual(capacity.maxContextSource, .recommendationAdoption)

        try await runtime.beginSwap(targetModelID: "old-model", adoptionKnobs: await runtime.switchKnobs(for: "old-model")).value
        capacity = await providerStatus.snapshot().capacity
        XCTAssertEqual(capacity.maxContextSource, .recommendationApply)
    }

    func testWarmSwapKeepsAnOperatorContextForEveryModel() async throws {
        let providerStatus = ProviderStatus(
            modelID: "old-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 16_000, maxConcurrencyOverride: 1, maxContextSource: .operatorConfig),
            modelHash: "old-hash"
        )
        let runtime = ModelRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            maxContextTokensOverride: 16_000,
            warmSwapEnabled: true,
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in (target, "\(target)-hash") }
        )
        await runtime.setProviderStatus(providerStatus)

        let knobs = await runtime.switchKnobs(for: "new-model")
        XCTAssertNil(knobs)
        try await runtime.beginSwap(targetModelID: "new-model", adoptionKnobs: knobs).value
        let capacity = await providerStatus.snapshot().capacity
        XCTAssertEqual(capacity.maxContextTokens, 16_000)
        XCTAssertEqual(capacity.maxContextSource, .operatorConfig)
    }

    func testProviderStatusBecomesLoadedAfterSuccessfulWarmSwapFromIdle() async throws {
        let providerStatus = ProviderStatus(
            modelID: nil,
            modelLoaded: false,
            capacity: ProviderCapacity(maxContextOverride: 1024, maxConcurrencyOverride: 1)
        )
        let runtime = makeRuntime(modelID: nil, warmSwapEnabled: true) { target in
            (target, "new-hash")
        }
        await runtime.setProviderStatus(providerStatus)

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        try await task.value

        let statusSnapshot = await providerStatus.snapshot()
        XCTAssertEqual(statusSnapshot.status, .ready)
        XCTAssertEqual(statusSnapshot.modelID, "new-model")
        XCTAssertTrue(statusSnapshot.modelLoaded)
    }

    func testInFlightInferenceUsesOldSnapshot() async throws {
        let probe = InFlightProbe()
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(modelID: "old-model", modelHash: "old-hash", warmSwapEnabled: true, loader: { target in
            (target, "new-hash")
        }, completion: { snapshot, _ in
            await probe.markStarted(modelID: snapshot.modelID)
            while await !probe.canFinish {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return CompletionResult(content: snapshot.modelID ?? "<nil>", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
        })
        await runtime.setProviderStatus(providerStatus)

        let request = try makeRequest(model: "old-model")
        let completionTask = Task {
            try await runtime.complete(request)
        }
        try await waitUntil {
            await probe.startedModelID != nil
        }

        let swapTask = try await runtime.beginSwap(targetModelID: "new-model")
        await probe.allowFinish()
        try await swapTask.value
        let postSwap = await runtime.currentSnapshot()
        let completion = try await completionTask.value
        let startedModelID = await probe.startedModelID

        XCTAssertEqual(startedModelID, "old-model")
        XCTAssertEqual(postSwap.modelID, "new-model")
        XCTAssertEqual(completion.content, "old-model")
    }

    func testInFlightInferenceUsesOldSnapshotAndDraftPair() async throws {
        let probe = InFlightProbe()
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            draftModelID: "old-draft",
            warmSwapEnabled: true,
            loader: { target in
                try await Task.sleep(nanoseconds: 50_000_000)
                return (target, "new-hash")
            },
            completion: { snapshot, _ in
                await probe.markStarted(modelID: snapshot.modelID, draftModelID: snapshot.draftModelID)
                while await !probe.canFinish {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                return CompletionResult(content: "\(snapshot.modelID ?? "<nil>"):\(snapshot.draftModelID ?? "<nil>")", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )

        let request = try makeRequest(model: "old-model")
        let completionTask = Task {
            try await runtime.complete(request)
        }
        try await waitUntil {
            await probe.startedModelID != nil
        }
        let swapTask = try await runtime.beginSwap(targetModelID: "new-model")
        try await swapTask.value
        let postSwap = await runtime.currentSnapshot()
        await probe.allowFinish()
        let completion = try await completionTask.value
        let startedModelID = await probe.startedModelID
        let startedDraftModelID = await probe.startedDraftModelID

        XCTAssertEqual(startedModelID, "old-model")
        XCTAssertEqual(startedDraftModelID, "old-draft")
        XCTAssertEqual(postSwap.modelID, "new-model")
        XCTAssertEqual(postSwap.draftModelID, "old-draft")
        XCTAssertEqual(postSwap.draftTargetModelID, "new-model")
        XCTAssertEqual(completion.content, "old-model:old-draft")
    }

    func testLFMCachePolicyFinalizesBeforeReadyAndCannotOverwriteNewerSwap() async throws {
        let lfm = "liquidai/lfm2.5-24b-a2b"
        let gate = CachePolicyReadyGate()
        let recorder = CachePolicySwapRecorder()
        let runtime = makeRuntime(modelID: lfm, warmSwapEnabled: true)
        await runtime.setMLXCacheLimitSwapHooksForTest(application: { modelID, state in
            recorder.apply(modelID: modelID, state: state)
        }) { modelID in
            if modelID == "other-model" { await gate.pause() }
        }
        defer { Task { await gate.release() } }

        let oldSwap = try await runtime.beginSwap(targetModelID: "other-model")
        try await waitUntil { await gate.isPaused }
        let first = await runtime.currentSnapshot()
        XCTAssertEqual(first.state, .ready)
        XCTAssertEqual(recorder.modelIDs, ["other-model"])
        XCTAssertEqual(recorder.states, [.draining], "Cache policy must finalize before readiness")

        // The old completion is still suspended after readiness while a new
        // generation finishes loading LFM. Releasing it must not restore the
        // old model's larger cache budget.
        let newerSwap = try await runtime.beginSwap(targetModelID: lfm)
        try await newerSwap.value
        XCTAssertEqual(recorder.limitBytes, 512 * 1024 * 1024)
        await gate.release()
        try await oldSwap.value
        let final = await runtime.currentSnapshot()
        XCTAssertEqual(final.modelID, lfm)
        XCTAssertEqual(recorder.modelIDs, ["other-model", lfm])
        XCTAssertEqual(recorder.states, [.draining, .draining])
        XCTAssertEqual(recorder.limitBytes, 512 * 1024 * 1024)
    }

    func testLFMCachePolicyRestoresIncumbentBeforeFailedSwapPublishesReady() async throws {
        let lfm = "liquidai/lfm2.5-24b-a2b"
        let recorder = CachePolicySwapRecorder()
        let runtime = makeRuntime(modelID: lfm, warmSwapEnabled: true) { _ in
            throw TestError.loadFailed
        }
        await runtime.setMLXCacheLimitSwapHooksForTest(application: { modelID, state in
            recorder.apply(modelID: modelID, state: state)
        })
        try await runtime.beginSwap(targetModelID: "failed-model").value
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.modelID, lfm)
        XCTAssertEqual(recorder.modelIDs, [lfm])
        XCTAssertEqual(recorder.states, [.loading])
        XCTAssertEqual(recorder.limitBytes, 512 * 1024 * 1024)
    }

    func testLFMCachePolicyReleasesForCreativeHoldAndReappliesOnRestore() async throws {
        let lfm = "liquidai/lfm2.5-24b-a2b"
        let recorder = CachePolicySwapRecorder()
        let runtime = makeRuntime(modelID: "other-model", warmSwapEnabled: true,
                                  completion: { _, _ in throw TestError.loadFailed })
        await runtime.setMLXCacheLimitSwapHooksForTest(application: { modelID, state in
            recorder.apply(modelID: modelID, state: state)
        })
        try await runtime.beginSwap(targetModelID: lfm).value
        XCTAssertEqual(recorder.limitBytes, 512 * 1024 * 1024)

        try await runtime.unloadForLocalCreativeHold()
        let unloaded = await runtime.currentSnapshot()
        XCTAssertNil(unloaded.modelID)
        XCTAssertEqual(recorder.modelIDs, [lfm, nil])
        XCTAssertEqual(recorder.limitBytes, 4 * 1024 * 1024 * 1024)

        try await runtime.restoreAfterLocalCreativeHold()
        let restored = await runtime.currentSnapshot()
        XCTAssertEqual(restored.modelID, lfm)
        XCTAssertEqual(recorder.modelIDs, [lfm, nil, lfm])
        XCTAssertEqual(recorder.limitBytes, 512 * 1024 * 1024)
    }

    func testLFMCachePolicyReleasesAfterFailedCreativeRestore() async throws {
        let lfm = "liquidai/lfm2.5-24b-a2b"
        let recorder = CachePolicySwapRecorder()
        let runtime = makeRuntime(modelID: lfm, warmSwapEnabled: true) { _ in
            throw TestError.loadFailed
        }
        await runtime.setMLXCacheLimitSwapHooksForTest(application: { modelID, state in
            recorder.apply(modelID: modelID, state: state)
        })
        try await runtime.unloadForLocalCreativeHold()
        XCTAssertEqual(recorder.modelIDs, [nil])

        do {
            try await runtime.restoreAfterLocalCreativeHold()
            XCTFail("The failed restoration must keep the language model unloaded")
        } catch {}
        let snapshot = await runtime.currentSnapshot()
        XCTAssertNil(snapshot.modelID)
        XCTAssertEqual(recorder.modelIDs, [nil, nil, nil],
                       "Both swap failure and partial-restore cleanup must release the policy")
        XCTAssertEqual(recorder.limitBytes, 4 * 1024 * 1024 * 1024)
        await runtime.abandonLocalCreativeHold()
        XCTAssertEqual(recorder.modelIDs.last, .some(nil))
        XCTAssertEqual(recorder.limitBytes, 4 * 1024 * 1024 * 1024)
    }

    func testLoadFailureRollsBack() async throws {
        let runtime = makeRuntime(modelID: "old-model", modelHash: "old-hash", warmSwapEnabled: true) { _ in
            try await Task.sleep(nanoseconds: 50_000_000)
            throw TestError.loadFailed
        }
        var signals = await runtime.swapSignals().makeAsyncIterator()

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        try await task.value
        let snapshot = await runtime.currentSnapshot()
        let signal = await signals.next()

        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.modelID, "old-model")
        XCTAssertEqual(snapshot.modelHash, "old-hash")
        guard case let .failed(reason) = signal?.outcome else {
            XCTFail("Expected failed signal")
            return
        }
        XCTAssertTrue(reason.contains("loadFailed"))
    }

    func testNoStarveSnapshotRespondsDuringLoad() async throws {
        let runtime = makeRuntime(modelID: "old-model", warmSwapEnabled: true) { target in
            try await Task.sleep(nanoseconds: 100_000_000)
            return (target, "new-hash")
        }

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        for _ in 0 ..< 20 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = await runtime.currentSnapshot()
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            XCTAssertLessThan(elapsed, 10_000_000)
        }
        try await task.value
    }

    func testServingDecodeRunsThroughBlockingInferenceExecutor() throws {
        let source = try String(contentsOfFile: "Sources/macprovider-cli/ModelRuntime.swift", encoding: .utf8)
        let pattern = #"let result: BlockingGenerateResult = try await blockingInferenceExecutor\.run \{ inferenceCancellation in\s+(?:(?!blockingInferenceExecutor)[\s\S]){0,1200}?BlockingGenerateResult\((?:Self\.runSerialDecode|generate)\(input: iteratorInput, context: generationContext, iterator: iterator\)"#
        // The closure may bracket the decode in a GPU turn (SPEC-001-R018) before
        // it calls `generate` (or `runSerialDecode`, which runs the same loop over
        // an ordinary or serial native iterator); the call must still sit inside
        // the executor closure.
        let matches = try NSRegularExpression(pattern: pattern).numberOfMatches(
            in: source,
            range: NSRange(source.startIndex..., in: source)
        )

        XCTAssertGreaterThanOrEqual(matches, 2, "non-streaming and streaming serving decode must not block Swift cooperative tasks")
        XCTAssertFalse(source.contains("let result: GenerateResult = generate(input: iteratorInput"))
        // SPEC-001-R013: the speculative iterator (its prompt prefill) is built in
        // the request task so a cancel stops it; its decode loop stays on the executor.
        XCTAssertTrue(source.contains("let draftCache = try draftContext.model.newCache(parameters: parameters)\n                var iterator = try SpeculativeTokenIterator("))
        XCTAssertTrue(source.contains("try prefillScope.markPrefillDone()\n                return try await blockingInferenceExecutor.run { inferenceCancellation in\n                    defer { gpuTurn?.end() }\n                    let stopTokenIDs = Self.generationStopTokenIDs(for: targetContext)"))
        XCTAssertTrue(source.contains("SpeculativeTokenIterator("), "speculative decode must use the blocking iterator route")
        XCTAssertFalse(source.contains("let stream = try generate(\n                    input: input,\n                    cache: cache"))
        XCTAssertFalse(source.contains("generateTokens("), "raw speculative startup/canary generation must not use AsyncStream token generation")
        XCTAssertTrue(source.contains("Thread.detachNewThread"), "blocking inference executor must use dedicated OS threads")
        XCTAssertTrue(source.contains("inferenceCancellation.isCancelled"), "blocking inference callbacks must observe task cancellation")
    }

    func testGenerationConfigStopStringFilterMatchesStreamingHoldback() {
        var filter = GenerationConfigStopStringFilter(stopStrings: ["STOP"])

        let first = filter.process("hello ST")
        XCTAssertEqual(first.text, "hello ")
        XCTAssertFalse(first.stopped)

        let second = filter.process("OP hidden")
        XCTAssertNil(second.text)
        XCTAssertTrue(second.stopped)
        XCTAssertNil(filter.finish())
    }

    func testGenerationConfigStopStringFilterUsesEarliestStop() {
        var filter = GenerationConfigStopStringFilter(stopStrings: ["STOP", "HALT"])

        let result = filter.process("abcHALTdefSTOP")

        XCTAssertEqual(result.text, "abc")
        XCTAssertTrue(result.stopped)
    }

    func testSerialDecodeRequestStopObserverStopsAtCrossTokenStop() throws {
        let decoded = [
            1: "answer ",
            2: "ST",
            3: "OP",
            4: " ignored",
        ]
        var observer = ModelRuntime.SerialDecodeRequestStopObserver(
            modelID: "mlx-community/Qwen3-32B-4bit",
            stopTokenFilter: StopTokenFilter(tokens: []),
            requestStops: ["STOP"],
            reasoningOpen: .whole,
            decode: { tokenIDs in tokenIDs.map { decoded[$0] ?? "" }.joined() },
            decodeLookbackScalars: 64
        )

        var stoppedTokens: [Int] = []
        for tokenID in [1, 2, 3, 4] {
            stoppedTokens.append(tokenID)
            if try observer.observe(generatedTokenIDs: stoppedTokens) {
                break
            }
        }
        XCTAssertEqual(stoppedTokens, [1, 2, 3])
        XCTAssertEqual(stoppedTokens.count, 3)

        let filtered = ModelRuntime.applyOutputFilters(
            decoded[1]! + decoded[2]! + decoded[3]!,
            stopTokenFilter: StopTokenFilter(tokens: []),
            requestStops: ["STOP"]
        )
        XCTAssertEqual(filtered.text, "answer ")
        let parsed = try ModelRuntime.parseGeneratedOutput(
            filteredText: filtered.text,
            generatedTokenIDs: stoppedTokens,
            decode: { tokenIDs in tokenIDs.map { decoded[$0] ?? "" }.joined() },
            request: makeRequest(model: "mlx-community/Qwen3-32B-4bit"),
            mode: .complete(finishReason: "request_stop"),
            defaultCompletionTokens: stoppedTokens.count, toolCallPrefill: nil
        )
        XCTAssertEqual(parsed.content, "answer ")
        XCTAssertEqual(parsed.completionTokens, stoppedTokens.count)
        XCTAssertEqual(parsed.generatedCompletionTokens, stoppedTokens.count)
        let completion = CompletionResult(
            content: parsed.content,
            finishReason: "stop",
            promptTokens: 1,
            completionTokens: parsed.completionTokens,
            generatedCompletionTokens: parsed.generatedCompletionTokens,
            settlementDisposition: .eligibleOwner
        )
        XCTAssertEqual(completion.content, "answer ")
        XCTAssertEqual(completion.completionTokens, stoppedTokens.count)
        XCTAssertEqual(completion.generatedCompletionTokens, stoppedTokens.count)
    }

    func testSerialDecodeRequestStopObserverHandlesUnicodeAndMultipleStops() throws {
        let decoded = [
            1: "hello ",
            2: "🙂",
            3: " ignored",
            4: "prefix ",
            5: "β",
            6: "ST",
            7: "OP",
        ]
        let decode: ([Int]) -> String = { tokenIDs in tokenIDs.map { decoded[$0] ?? "" }.joined() }
        var emojiObserver = ModelRuntime.SerialDecodeRequestStopObserver(
            modelID: "mlx-community/Qwen3-32B-4bit",
            stopTokenFilter: StopTokenFilter(tokens: []),
            requestStops: ["🙂", "βSTOP"],
            reasoningOpen: .whole,
            decode: decode,
            decodeLookbackScalars: 64
        )
        XCTAssertFalse(try emojiObserver.observe(generatedTokenIDs: [1]))
        XCTAssertTrue(try emojiObserver.observe(generatedTokenIDs: [1, 2]))

        var betaObserver = ModelRuntime.SerialDecodeRequestStopObserver(
            modelID: "mlx-community/Qwen3-32B-4bit",
            stopTokenFilter: StopTokenFilter(tokens: []),
            requestStops: ["🙂", "βSTOP"],
            reasoningOpen: .whole,
            decode: decode,
            decodeLookbackScalars: 64
        )
        XCTAssertFalse(try betaObserver.observe(generatedTokenIDs: [4, 5, 6]))
        XCTAssertTrue(try betaObserver.observe(generatedTokenIDs: [4, 5, 6, 7]))
    }

    func testSerialDecodeRequestStopObserverIsInertWithoutRequestStops() throws {
        var decodeCalls = 0
        var observer = ModelRuntime.SerialDecodeRequestStopObserver(
            modelID: "mlx-community/Qwen3-32B-4bit",
            stopTokenFilter: StopTokenFilter(tokens: []),
            requestStops: [],
            reasoningOpen: .whole,
            decode: { tokenIDs in
                decodeCalls += 1
                return tokenIDs.map(String.init).joined()
            },
            decodeLookbackScalars: 64
        )

        XCTAssertFalse(try observer.observe(generatedTokenIDs: [1, 2, 3]))
        XCTAssertEqual(decodeCalls, 0)
    }

    func testBlockingInferenceExecutorDoesNotStarveRuntimeActor() async throws {
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: false)
        let task = Task {
            try await runtime.runBlockingInferenceProbeForTest(milliseconds: 250)
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        for _ in 0 ..< 10 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = await runtime.currentSnapshot()
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            XCTAssertLessThan(elapsed, 50_000_000)
        }
        try await task.value
    }

    func testBlockingInferenceExecutorObservesTaskCancellation() async throws {
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: false)
        let task = Task {
            try await runtime.runBlockingInferenceProbeForTest(milliseconds: 5_000)
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        task.cancel()

        do {
            try await task.value
            XCTFail("Expected blocking inference probe to observe cancellation")
        } catch is CancellationError {
        }
    }

    func testBootPathDoesNotPassThroughLoading() async throws {
        let runtime = try await ModelRuntime(modelID: nil)

        let snapshot = await runtime.currentSnapshot()

        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertNil(snapshot.container)
        XCTAssertNil(snapshot.modelID)
    }

    func testSwapDrainTimeoutSurvivesPlumbing() {
        let runtime = makeRuntime(modelID: nil, warmSwapEnabled: true, swapDrainTimeoutSeconds: 42)

        XCTAssertEqual(runtime.swapDrainTimeoutForTest(), 42)
    }

    func testDrainWaitsForRequestsInFlightBeforeAtomicSwap() async throws {
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(modelID: "old-model", modelHash: "old-hash", warmSwapEnabled: true) { target in
            (target, "new-hash")
        }
        await runtime.setProviderStatus(providerStatus)
        var signals = await runtime.swapSignals().makeAsyncIterator()
        let requestStartedAt = await providerStatus.beginRequest()

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        let loadSignal = await signals.next()
        try await Task.sleep(nanoseconds: 120_000_000)
        let drainingSnapshot = await runtime.currentSnapshot()

        guard case .loadFinished = loadSignal?.outcome else {
            XCTFail("Expected loadFinished signal")
            return
        }
        XCTAssertEqual(drainingSnapshot.state, .draining)
        XCTAssertEqual(drainingSnapshot.modelID, "old-model")
        XCTAssertEqual(drainingSnapshot.modelHash, "old-hash")

        await providerStatus.finishRequest(startedAt: requestStartedAt, completion: nil, failed: false)
        try await task.value
        let completedSignal = await signals.next()
        let finalSnapshot = await runtime.currentSnapshot()

        guard case let .completed(newModelID, newModelHash) = completedSignal?.outcome else {
            XCTFail("Expected completed signal")
            return
        }
        XCTAssertEqual(newModelID, "new-model")
        XCTAssertEqual(newModelHash, "new-hash")
        XCTAssertEqual(finalSnapshot.state, .ready)
        XCTAssertEqual(finalSnapshot.modelID, "new-model")
        XCTAssertEqual(finalSnapshot.modelHash, "new-hash")
    }

    func testDrainWithNoRequestsInFlightCompletesImmediately() async throws {
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(modelID: "old-model", modelHash: "old-hash", warmSwapEnabled: true) { target in
            (target, "new-hash")
        }
        await runtime.setProviderStatus(providerStatus)
        var signals = await runtime.swapSignals().makeAsyncIterator()

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        try await task.value
        let loadSignal = await signals.next()
        let completedSignal = await signals.next()
        let finalSnapshot = await runtime.currentSnapshot()

        guard case .loadFinished = loadSignal?.outcome else {
            XCTFail("Expected loadFinished signal")
            return
        }
        guard case .completed = completedSignal?.outcome else {
            XCTFail("Expected completed signal")
            return
        }
        XCTAssertEqual(finalSnapshot.state, .ready)
        XCTAssertEqual(finalSnapshot.modelID, "new-model")
    }

    func testDrainTimeoutFailsSwapAndKeepsOldGeneration() async throws {
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            swapDrainTimeoutSeconds: 0
        ) { target in
            (target, "new-hash")
        }
        await runtime.setProviderStatus(providerStatus)
        _ = await providerStatus.beginRequest()

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        try await task.value
        let snapshot = await runtime.currentSnapshot()

        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.modelID, "old-model")
        XCTAssertEqual(snapshot.modelHash, "old-hash")
    }

    func testDrainTimeoutCancelsInFlightRequests() async throws {
        let probe = InFlightProbe()
        let clock = DrainDeadlineTestClock()
        let (completionGate, completionContinuation) = AsyncStream<Void>.makeStream()
        defer { completionContinuation.finish() }
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            swapDrainTimeoutSeconds: 5,
            drainClock: clock,
            loader: { target in (target, "new-hash") },
            completion: { snapshot, _ in
                await probe.markStarted(modelID: snapshot.modelID)
                // Cancellation ends the suspended stream; it has no natural
                // completion deadline that could race the drain deadline.
                for await _ in completionGate { }
                await probe.markCancelled()
                throw CancellationError()
            }
        )
        await runtime.setProviderStatus(providerStatus)
        let startedAt = await providerStatus.beginRequest()
        let request = try makeRequest(model: "old-model")
        let completionTask = Task {
            do {
                let completion = try await runtime.complete(request)
                await providerStatus.finishRequest(startedAt: startedAt, completion: completion, failed: false)
                return completion
            } catch {
                await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true)
                throw error
            }
        }
        try await waitUntil {
            await probe.startedModelID != nil
        }

        let swapTask = try await runtime.beginSwap(targetModelID: "new-model")
        defer {
            swapTask.cancel()
            clock.resumePending()
            completionTask.cancel()
        }
        try await waitUntil { clock.sleepCount == 1 }
        guard clock.sleepCount == 1 else { return }
        clock.wake(at: 4_999)
        // A second suspended poll proves the real drain loop evaluated the
        // pre-deadline instant and kept this request alive.
        try await waitUntil {
            let cancelled = await probe.wasCancelled
            return clock.sleepCount == 2 || cancelled
        }
        guard clock.sleepCount == 2 else {
            XCTFail("drain cancelled before the configured deadline")
            return
        }
        let cancelledBeforeDeadline = await probe.wasCancelled
        XCTAssertFalse(cancelledBeforeDeadline)
        let drainingSnapshot = await runtime.currentSnapshot()
        XCTAssertEqual(drainingSnapshot.state, .draining)
        XCTAssertEqual(drainingSnapshot.modelID, "old-model")
        clock.wake(at: 5_000)
        try await waitUntil {
            let cancelled = await probe.wasCancelled
            return cancelled || clock.sleepCount > 2
        }
        guard await probe.wasCancelled else {
            XCTFail("drain did not cancel at the configured deadline")
            return
        }
        try await swapTask.value

        do {
            _ = try await completionTask.value
            XCTFail("Expected drain-timeout cancellation")
        } catch is DrainCancelledError {
            let cancelledAtDeadline = await probe.wasCancelled
            XCTAssertTrue(cancelledAtDeadline)
        }
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.modelID, "old-model")
        XCTAssertEqual(snapshot.modelHash, "old-hash")
    }

    func testInFlightCompletesIfWithinDrainWindow() async throws {
        let probe = InFlightProbe()
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            swapDrainTimeoutSeconds: 5,
            loader: { target in (target, "new-hash") },
            completion: { snapshot, _ in
                await probe.markStarted(modelID: snapshot.modelID)
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return CompletionResult(content: snapshot.modelID ?? "<nil>", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        await runtime.setProviderStatus(providerStatus)
        let startedAt = await providerStatus.beginRequest()
        let request = try makeRequest(model: "old-model")
        let completionTask = Task {
            do {
                let completion = try await runtime.complete(request)
                await providerStatus.finishRequest(startedAt: startedAt, completion: completion, failed: false)
                return completion
            } catch {
                await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true)
                throw error
            }
        }
        try await waitUntil {
            await probe.startedModelID != nil
        }

        let swapTask = try await runtime.beginSwap(targetModelID: "new-model")
        let completion = try await completionTask.value
        try await swapTask.value
        let snapshot = await runtime.currentSnapshot()

        XCTAssertEqual(completion.content, "old-model")
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.modelID, "new-model")
        XCTAssertEqual(snapshot.modelHash, "new-hash")
    }

    func testConstructorNativeCapabilityDoesNotAdmitNewRequestAfterWarmSwap() async throws {
        let recorder = ModelRuntimeSwapNativeMTPAdmissionRecorder()
        let probe = InFlightProbe()
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = ModelRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            nativeMTPMode: .auto,
            nativeMTPCapability: makeNativeMTPCapability(maximumProposalDepth: 2),
            nativeMTPSchedulerSupported: true,
            testNativeMTPAdmissionObserver: { admission in
                recorder.append(admission)
            },
            warmSwapEnabled: true,
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in (target, "new-hash") },
            testCompletion: { snapshot, _ in
                await probe.markStarted(modelID: snapshot.modelID)
                while await !probe.canFinish {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                return CompletionResult(
                    content: snapshot.modelID ?? "<nil>",
                    finishReason: "stop",
                    promptTokens: 1,
                    completionTokens: 1,
                    settlementDisposition: .eligibleOwner
                )
            }
        )
        await runtime.setProviderStatus(providerStatus)
        let startedAt = await providerStatus.beginRequest()
        let oldRequest = try makeRequest(model: "old-model")
        let oldTask = Task {
            do {
                let completion = try await runtime.complete(oldRequest)
                await providerStatus.finishRequest(startedAt: startedAt, completion: completion, failed: false)
                return completion
            } catch {
                await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true)
                throw error
            }
        }
        try await waitUntil {
            await probe.startedModelID != nil
        }

        let swapTask = try await runtime.beginSwap(targetModelID: "new-model")
        await probe.allowFinish()
        let oldCompletion = try await oldTask.value
        try await swapTask.value
        let postSwap = await runtime.currentSnapshot()

        XCTAssertEqual(oldCompletion.content, "old-model")
        XCTAssertEqual(postSwap.modelID, "new-model")
        XCTAssertFalse(postSwap.nativeMTPStatus.supported)
        XCTAssertFalse(postSwap.nativeMTPStatus.enabled)
        XCTAssertEqual(postSwap.nativeMTPStatus.lastReason, .warmSwap)

        await probe.allowFinish()
        let newRequest = try makeRequest(model: "new-model")
        _ = try await runtime.complete(newRequest)
        let postSwapAdmission = try XCTUnwrap(recorder.last())
        XCTAssertEqual(postSwapAdmission.effectivePath, .ordinary)
        XCTAssertEqual(postSwapAdmission.selection.nativeMTPReason, .capabilityMismatch)
    }

    func testNativeMTPSwapReloadsOnlyTheAdmittedModelID() {
        let admitted = "mlx-community/Inkling-2-Mini-oQ4e-mtp"
        let alias = admitted + "-warm-swap-alias"
        XCTAssertEqual(
            ModelRuntime.nativeMTPSwapAdmissionAction(
                reload: .republishMatchingAdmission,
                swappedModelID: admitted,
                retainedAdmissionModelID: admitted,
                diskLoadAllowed: false
            ),
            .republish
        )
        XCTAssertEqual(
            ModelRuntime.nativeMTPSwapAdmissionAction(
                reload: .republishMatchingAdmission,
                swappedModelID: alias,
                retainedAdmissionModelID: admitted,
                diskLoadAllowed: true
            ),
            .stayOff
        )
        XCTAssertEqual(
            ModelRuntime.nativeMTPSwapAdmissionAction(
                reload: .republishMatchingAdmission,
                swappedModelID: admitted,
                retainedAdmissionModelID: nil,
                diskLoadAllowed: true
            ),
            .stayOff
        )
        XCTAssertEqual(
            ModelRuntime.nativeMTPSwapAdmissionAction(
                reload: .loadAndQualify,
                swappedModelID: admitted,
                retainedAdmissionModelID: admitted,
                diskLoadAllowed: true
            ),
            .loadAndQualify
        )
        XCTAssertEqual(
            ModelRuntime.nativeMTPSwapAdmissionAction(
                reload: .loadAndQualify,
                swappedModelID: alias,
                retainedAdmissionModelID: admitted,
                diskLoadAllowed: false
            ),
            .stayOff
        )
        XCTAssertEqual(
            ModelRuntime.nativeMTPSwapAdmissionAction(
                reload: .skip,
                swappedModelID: admitted,
                retainedAdmissionModelID: admitted,
                diskLoadAllowed: true
            ),
            .stayOff
        )
    }

    func testHandleAcquiredInReadyStateSurvivesSwapToLoading() async throws {
        let probe = InFlightProbe()
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            loader: { target in
                try await Task.sleep(nanoseconds: 150_000_000)
                return (target, "new-hash")
            },
            completion: { snapshot, _ in
                await probe.markStarted(modelID: snapshot.modelID)
                return CompletionResult(content: snapshot.modelID ?? "<nil>", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        let request = try makeRequest(model: "old-model")
        let handle = try await runtime.acquireRequestHandle(request)

        do {
            let swapTask = try await runtime.beginSwap(targetModelID: "new-model")
            let loadingSnapshot = await runtime.currentSnapshot()
            XCTAssertEqual(loadingSnapshot.state, .loading)

            try await runtime.preflight(request, with: handle)
            let completion = try await runtime.stream(request, with: handle) { _ in }
            let startedModelID = await probe.startedModelID

            await runtime.unregisterInFlight(handle.registrationID)
            try await swapTask.value
            XCTAssertEqual(startedModelID, "old-model")
            XCTAssertEqual(completion.content, "old-model")
        } catch {
            await runtime.unregisterInFlight(handle.registrationID)
            throw error
        }
    }

    func testHandleAcquiredInLoadingStateUsesOldTargetWithoutDraft() async throws {
        let speculativeCalls = LockedCounter()
        let fallbackCalls = LockedCounter()
        let runtime = ModelRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            draftModelID: "old-draft",
            warmSwapEnabled: true,
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: { target in
                try await Task.sleep(nanoseconds: target == "new-model" ? 100_000_000 : 0)
                return (target, "new-hash")
            },
            testCompletion: { snapshot, _ in
                fallbackCalls.increment()
                return CompletionResult(content: "\(snapshot.modelID ?? "<nil>"):\(snapshot.draftModelID ?? "<nil>")", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            },
            testSpeculativeCompletion: { _, _ in
                speculativeCalls.increment()
                return CompletionResult(content: "speculative", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        let swapTask = try await runtime.beginSwap(targetModelID: "new-model")
        let loadingSnapshot = await runtime.currentSnapshot()
        XCTAssertEqual(loadingSnapshot.state, .loading)

        let request = try makeRequest(model: "old-model")
        let handle = try await runtime.acquireRequestHandle(request)
        do {
            let completion = try await runtime.stream(request, with: handle) { _ in }
            await runtime.unregisterInFlight(handle.registrationID)
            XCTAssertEqual(completion.content, "old-model:<nil>")
        } catch {
            await runtime.unregisterInFlight(handle.registrationID)
            throw error
        }
        XCTAssertEqual(fallbackCalls.value, 1)
        XCTAssertEqual(speculativeCalls.value, 0)

        try await swapTask.value
    }

    func testDraftLoadFailureDuringTargetSwapDoesNotRollBackTarget() async throws {
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            draftModelID: "failing-draft",
            warmSwapEnabled: true,
            loader: { target in
                if target == "failing-draft" {
                    throw TestError.loadFailed
                }
                return (target, "new-hash")
            }
        )
        await runtime.setProviderStatus(providerStatus)

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        try await task.value
        let runtimeSnapshot = await runtime.currentSnapshot()
        let statusSnapshot = await providerStatus.snapshot()

        XCTAssertEqual(runtimeSnapshot.state, .ready)
        XCTAssertEqual(runtimeSnapshot.modelID, "new-model")
        XCTAssertEqual(runtimeSnapshot.modelHash, "new-hash")
        XCTAssertNil(runtimeSnapshot.draftModelID)
        XCTAssertNil(runtimeSnapshot.draftTargetModelID)
        XCTAssertFalse(statusSnapshot.specDecodeEnabled)
        XCTAssertNil(statusSnapshot.specDecodeDraftModelID)
        XCTAssertNil(statusSnapshot.specDecodeNumDraftTokens)
    }

    func testSuccessfulTargetSwapKeepsUnvalidatedSpeculationUnadvertised() async throws {
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            draftModelID: "mlx-community/configured-draft",
            warmSwapEnabled: true,
            loader: { target in (target, target == "mlx-community/configured-draft" ? "draft-hash" : "new-hash") }
        )
        await runtime.setProviderStatus(providerStatus)

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        try await task.value
        let runtimeSnapshot = await runtime.currentSnapshot()
        let statusSnapshot = await providerStatus.snapshot()

        XCTAssertEqual(runtimeSnapshot.modelID, "new-model")
        XCTAssertEqual(runtimeSnapshot.draftModelID, "mlx-community/configured-draft")
        XCTAssertEqual(runtimeSnapshot.draftTargetModelID, "new-model")
        XCTAssertFalse(statusSnapshot.specDecodeEnabled)
        XCTAssertNil(statusSnapshot.specDecodeDraftModelID)
        XCTAssertNil(statusSnapshot.specDecodeNumDraftTokens)
    }

    func testHandleDrainCancellationStillFiresEvenIfStateAlreadyChanged() async throws {
        let probe = InFlightProbe()
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(
            modelID: "old-model",
            modelHash: "old-hash",
            warmSwapEnabled: true,
            swapDrainTimeoutSeconds: 0,
            loader: { target in (target, "new-hash") },
            completion: { snapshot, _ in
                await probe.markStarted(modelID: snapshot.modelID)
                try await Task.sleep(nanoseconds: 15_000_000_000)
                return CompletionResult(content: "too-late", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        await runtime.setProviderStatus(providerStatus)
        let startedAt = await providerStatus.beginRequest()
        let request = try makeRequest(model: "old-model")
        let handle = try await runtime.acquireRequestHandle(request)
        let streamTask = Task {
            try await runtime.stream(request, with: handle) { _ in }
        }

        do {
            try await waitUntil {
                await probe.startedModelID != nil
            }
            let swapTask = try await runtime.beginSwap(targetModelID: "new-model")
            try await swapTask.value

            do {
                _ = try await streamTask.value
                XCTFail("Expected drain-timeout cancellation")
            } catch is DrainCancelledError {
                await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true)
            }

            await runtime.unregisterInFlight(handle.registrationID)
            let snapshot = await runtime.currentSnapshot()
            XCTAssertEqual(snapshot.state, .ready)
            XCTAssertEqual(snapshot.modelID, "old-model")
            XCTAssertEqual(snapshot.modelHash, "old-hash")
        } catch {
            await providerStatus.finishRequest(startedAt: startedAt, completion: nil, failed: true)
            await runtime.unregisterInFlight(handle.registrationID)
            streamTask.cancel()
            throw error
        }
    }

    func testConcurrentSnapshotsDoNotObserveMixedSwapState() async throws {
        let providerStatus = makeProviderStatus(modelID: "old-model", modelHash: "old-hash")
        let runtime = makeRuntime(modelID: "old-model", modelHash: "old-hash", warmSwapEnabled: true) { target in
            try await Task.sleep(nanoseconds: 100_000_000)
            return (target, "new-hash")
        }
        await runtime.setProviderStatus(providerStatus)
        let requestStartedAt = await providerStatus.beginRequest()

        let task = try await runtime.beginSwap(targetModelID: "new-model")
        var observedMixedSnapshots: [RuntimeSnapshot] = []
        for _ in 0 ..< 1000 {
            let snapshot = await runtime.currentSnapshot()
            if snapshot.state != .ready && snapshot.modelID == "new-model" {
                observedMixedSnapshots.append(snapshot)
            }
            if snapshot.state == .ready && snapshot.modelID == "old-model" {
                observedMixedSnapshots.append(snapshot)
            }
        }

        await providerStatus.finishRequest(startedAt: requestStartedAt, completion: nil, failed: false)
        try await task.value
        let finalSnapshot = await runtime.currentSnapshot()

        XCTAssertTrue(observedMixedSnapshots.isEmpty)
        XCTAssertEqual(finalSnapshot.state, .ready)
        XCTAssertEqual(finalSnapshot.modelID, "new-model")
    }

    func testWarmSwapConfigUsesCLIOverEnvironmentOverYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(enableWarmSwap: false, swapDrainTimeoutSeconds: 44),
            environment: [
                "MACPROVIDER_ENABLE_WARM_SWAP": "true",
                "MACPROVIDER_SWAP_DRAIN_TIMEOUT_S": "33",
            ],
            fileExists: { _ in true },
            readFile: { _ in "enable_warm_swap: false\nswap_drain_timeout_s: 22\n" }
        )

        XCTAssertEqual(config.enableWarmSwap, false)
        XCTAssertEqual(config.swapDrainTimeoutSeconds, 44)
    }

    func testWarmSwapConfigReadsEnvironmentBeforeYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [
                "MACPROVIDER_ENABLE_WARM_SWAP": "true",
                "MACPROVIDER_SWAP_DRAIN_TIMEOUT_S": "33",
            ],
            fileExists: { _ in true },
            readFile: { _ in "enable_warm_swap: false\nswap_drain_timeout_s: 22\n" }
        )

        XCTAssertEqual(config.enableWarmSwap, true)
        XCTAssertEqual(config.swapDrainTimeoutSeconds, 33)
    }

    // MARK: - #2772 operator pause model release

    func testOperatorPauseReleaseUnloadsAndResumeReloadsTheSameModel() async throws {
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true,
                                  completion: { _, _ in throw TestError.loadFailed })
        try await runtime.beginSwap(targetModelID: "model-b").value
        let status = ProviderStatus(
            modelID: "model-b", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1))
        await runtime.setProviderStatus(status)
        await status.setOperatorPauseFence(true)

        let released = try await runtime.releaseForOperatorPause()
        XCTAssertTrue(released)
        let unloaded = await runtime.currentSnapshot()
        XCTAssertNil(unloaded.modelID)
        var releasedFlag = await runtime.isReleasedForOperatorPause
        XCTAssertTrue(releasedFlag)
        let releasedAgain = try await runtime.releaseForOperatorPause()
        XCTAssertFalse(releasedAgain, "a second pause release is a no-op")
        let statusSnapshot = await status.snapshot()
        XCTAssertFalse(statusSnapshot.modelLoaded)

        let restored = try await runtime.restoreAfterOperatorPause()
        XCTAssertTrue(restored)
        let reloaded = await runtime.currentSnapshot()
        XCTAssertEqual(reloaded.modelID, "model-b")
        releasedFlag = await runtime.isReleasedForOperatorPause
        XCTAssertFalse(releasedFlag)
        let restoredAgain = try await runtime.restoreAfterOperatorPause()
        XCTAssertFalse(restoredAgain, "nothing left to restore")
    }

    func testReleasedModelStaysDiscoverableForLocalClients() async throws {
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true)
        try await runtime.beginSwap(targetModelID: "model-b").value
        _ = try await runtime.releaseForOperatorPause()

        let capabilities = await runtime.localResponsesCapabilities()
        XCTAssertTrue(capabilities.available)
        XCTAssertEqual(capabilities.model, "model-b")

        let providerStatus = ProviderStatus(modelID: "model-b", modelLoaded: false,
                                            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1))
        let status = RouterHandler.statusResponse(
            await providerStatus.snapshot(), providerID: nil, coordinatorURL: nil, modelReleasedForOperatorPause: true)
        XCTAssertEqual(status["model_released_for_operator_pause"] as? Bool, true)
        XCTAssertEqual(status["model_loaded"] as? Bool, true, "older clients keep local chat while paused")
    }

    func testConcurrentOperatorPauseRestoresShareOneReload() async throws {
        let loads = LoadCounter()
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true, loader: { target in
            await loads.increment()
            try await Task.sleep(nanoseconds: 20_000_000)
            return (target, nil)
        }, completion: { _, _ in throw TestError.loadFailed })
        try await runtime.beginSwap(targetModelID: "model-b").value
        let loadsBefore = await loads.value
        _ = try await runtime.releaseForOperatorPause()

        async let first = runtime.restoreAfterOperatorPause()
        async let second = runtime.restoreAfterOperatorPause()
        let results = try await [first, second]
        XCTAssertEqual(results, [true, true])
        let loadsAfter = await loads.value
        XCTAssertEqual(loadsAfter - loadsBefore, 1)
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.modelID, "model-b")
    }

    func testCreativeHoldTakesOverAnOperatorPauseRelease() async throws {
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true,
                                  completion: { _, _ in throw TestError.loadFailed })
        try await runtime.beginSwap(targetModelID: "model-b").value
        _ = try await runtime.releaseForOperatorPause()

        // The weights are already gone; the hold adopts the saved target.
        try await runtime.unloadForLocalCreativeHold()
        let releasedFlag = await runtime.isReleasedForOperatorPause
        XCTAssertFalse(releasedFlag)
        let pauseRestore = try await runtime.restoreAfterOperatorPause()
        XCTAssertFalse(pauseRestore, "the creative hold now owns restoration")

        try await runtime.restoreAfterLocalCreativeHold()
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.modelID, "model-b")
    }

    func testCreativeHoldOwnershipBlocksOperatorPauseRelease() async throws {
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true,
                                  completion: { _, _ in throw TestError.loadFailed })
        try await runtime.beginSwap(targetModelID: "model-b").value
        try await runtime.unloadForLocalCreativeHold()

        let released = try await runtime.releaseForOperatorPause()
        XCTAssertFalse(released)
        try await runtime.restoreAfterLocalCreativeHold()
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.modelID, "model-b")
    }

    func testModelSwitchWhilePauseReleasedReloadsThenSwitches() async throws {
        let loads = LoadCounter()
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true, loader: { target in
            await loads.increment()
            return (target, nil)
        }, completion: { _, _ in throw TestError.loadFailed })
        try await runtime.beginSwap(targetModelID: "model-b").value
        _ = try await runtime.releaseForOperatorPause()

        let loadsBefore = await loads.value
        try await runtime.beginSwap(targetModelID: "model-c").value
        let loadsAfter = await loads.value
        XCTAssertEqual(loadsAfter - loadsBefore, 2, "reload the paused model, then switch")
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.modelID, "model-c")
        let releasedFlag = await runtime.isReleasedForOperatorPause
        XCTAssertFalse(releasedFlag)
    }

    func testFailedOperatorPauseRestoreKeepsTheReleaseForRetry() async throws {
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true) { _ in
            throw TestError.loadFailed
        }
        _ = try await runtime.releaseForOperatorPause()
        do {
            try await runtime.restoreAfterOperatorPause()
            XCTFail("a failed reload must throw")
        } catch {}
        let releasedFlag = await runtime.isReleasedForOperatorPause
        XCTAssertTrue(releasedFlag, "a later local request, resume or switch retries the reload")
        let snapshot = await runtime.currentSnapshot()
        XCTAssertNil(snapshot.modelID)
    }

    func testSwitchIsAWayOutWhenThePausedModelCannotBeReloaded() async throws {
        // The released model's reload fails; a switch to another model gives
        // up the release and loads the new target.
        let runtime = makeRuntime(modelID: "model-a", warmSwapEnabled: true) { target in
            if target == "model-a" { throw TestError.loadFailed }
            return (target, nil)
        }
        _ = try await runtime.releaseForOperatorPause()
        try await runtime.beginSwap(targetModelID: "model-b").value
        let released = await runtime.isReleasedForOperatorPause
        let snapshot = await runtime.currentSnapshot()
        XCTAssertFalse(released)
        XCTAssertEqual(snapshot.modelID, "model-b")
    }

    private func makeRuntime(
        modelID: String?,
        modelHash: String? = nil,
        modelHashAlgorithm: String? = nil,
        draftModelID: String? = nil,
        warmSwapEnabled: Bool,
        swapDrainTimeoutSeconds: Int = 30,
        drainClock: DrainDeadlineTestClock? = nil,
        targetAuthorities: [String: ModelRuntimeTargetAuthority] = [:],
        authorizedSwitchModelIDs: [String] = [],
        loader: @escaping @Sendable (String) async throws -> (String, String?) = { target in (target, nil) },
        completion: (@Sendable (RuntimeSnapshot, ChatCompletionRequest) async throws -> CompletionResult)? = nil,
        speculativeCompletion: (@Sendable (RuntimeSnapshot, ChatCompletionRequest) async throws -> CompletionResult)? = nil
    ) -> ModelRuntime {
        ModelRuntime(
            modelID: modelID,
            modelHash: modelHash,
            modelHashAlgorithm: modelHashAlgorithm,
            draftModelID: draftModelID,
            warmSwapEnabled: warmSwapEnabled,
            swapDrainTimeoutSeconds: swapDrainTimeoutSeconds,
            testDrainTiming: drainClock.map { clock in
                ModelRuntime.DrainTiming(
                    nowMilliseconds: { clock.nowMilliseconds },
                    pollSleep: { await clock.sleep() }
                )
            },
            targetAuthorities: targetAuthorities,
            authorizedSwitchModelIDs: authorizedSwitchModelIDs,
            loader: { _ in throw TestError.unexpectedContainerLoader },
            testLoader: loader,
            testCompletion: completion,
            testSpeculativeCompletion: speculativeCompletion
        )
    }

    private func makeAdoptionAuthority(
        transactionID: String = "d13c5d4c-3e4f-47ac-b72d-7f8f172747a0",
        expectedIncumbentModelID: String = "old-model",
        targetMaxBatch: Int = 2,
        targetMaxContext: Int = 4_000
    ) -> ModelAdoptionAuthorityWire {
        ModelAdoptionAuthorityWire(
            transactionID: transactionID,
            recommendationSHA256: String(repeating: "a", count: 64),
            expectedIncumbentModelID: expectedIncumbentModelID,
            targetModelID: "new-model",
            targetArtifactPath: "/verified/new-model",
            targetArtifactSHA256: String(repeating: "b", count: 64),
            targetCatalogRevision: "catalog-r1",
            targetKVBits: 4,
            targetMaxContext: targetMaxContext,
            targetMaxBatch: targetMaxBatch,
            targetDonorMode: false,
            serveKnobsSHA256: ModelAdoptionAuthorityWire.serveKnobsDigest(
                kvBits: 4,
                maxContext: targetMaxContext,
                maxBatch: targetMaxBatch,
                donorMode: false
            ),
            catalogIdentitySHA256: String(repeating: "d", count: 64)
        )
    }

    private func makeRequest(model: String) throws -> ChatCompletionRequest {
        let body: [String: Any] = [
            "model": model,
            "messages": [
                [
                    "role": "user",
                    "content": "hello",
                ]
            ],
            "temperature": 0,
            "top_p": 1.0,
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        return try ChatCompletionRequest.parse(data: data)
    }

    private func makeNativeMTPCapability(maximumProposalDepth: Int) -> NativeMTPCapability {
        NativeMTPCapability(
            admitted: true,
            revoked: false,
            revocationStateAvailable: true,
            supportsCurrentProcessor: true,
            supportsCurrentStateCache: true,
            supportsStreaming: true,
            supportsNonStreaming: true,
            supportsStopSequences: false,
            hasQualifiedRowMappedTransactions: true,
            maximumProposalDepth: maximumProposalDepth,
            maximumPromptTokens: 4096,
            maximumCompletionTokens: 256,
            maximumNativeActiveRows: 2,
            supportsSampling: false
        )
    }

    private func makeProviderStatus(modelID: String?, modelHash: String?) -> ProviderStatus {
        ProviderStatus(
            modelID: modelID,
            modelLoaded: modelID != nil,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1),
            modelHash: modelHash
        )
    }

    private func makeNativeMTPAdmissionCapability(
        providerRevision: String = String(repeating: "a", count: 40),
        upstreamRevision: String = KVBuildIdentity.mlxSwiftLMRevision,
        targetArtifactSHA256: String = String(repeating: "c", count: 64),
        familyAdapter: String = "qwen3_5_mtp_v1",
        sourceLayout: String = "separate_artifact",
        predictionLayerCount: Int = 1,
        maxProposalDepth: Int = 1,
        completeWindowBytesByDepth: [Int] = [8, 32],
        throughputDeltaPPM: Int = 0,
        maxPromptTokens: Int = 4096,
        maxCompletionTokens: Int = 256,
        cacheClass: String = "paged_kv",
        stateClass: String = "hybrid_stageable_rewindable",
        quantization: NativeMTPAdmissionSidecar.Quantization = NativeMTPAdmissionSidecar.Quantization(
            target: "mlx_affine_4bit",
            mtp: "mlx_affine_4bit"
        ),
        spec023SourceCommit: String = String(repeating: "a", count: 40),
        spec023BuildDigestSHA256: String = String(repeating: "b", count: 64),
        spec023LiveExecutableCDHash: String = String(repeating: "1", count: 40),
        maxNativeActiveRows: Int = 2
    ) -> NativeMTPAdmissionCapability {
        NativeMTPAdmissionCapability(
            tupleSHA256: String(repeating: "1", count: 64),
            sidecarSHA256: String(repeating: "0", count: 64),
            modelID: "mlx-community/Qwen3.5-9B-4bit",
            modelRevision: targetArtifactSHA256,
            targetArtifactSHA256: targetArtifactSHA256,
            mtpArtifactSHA256: String(repeating: "2", count: 64),
            tokenizerSHA256: String(repeating: "3", count: 64),
            mtpManifestSHA256: String(repeating: "4", count: 64),
            familyAdapter: familyAdapter,
            sourceLayout: sourceLayout,
            predictionLayerCount: predictionLayerCount,
            maxProposalDepth: maxProposalDepth,
            completeWindowBytesByDepth: completeWindowBytesByDepth,
            throughputDeltaPPM: throughputDeltaPPM,
            maxPromptTokens: maxPromptTokens,
            maxCompletionTokens: maxCompletionTokens,
            cacheClass: cacheClass,
            stateClass: stateClass,
            quantization: quantization,
            providerRevision: providerRevision,
            upstreamMLXSwiftLMRevision: upstreamRevision,
            qualifiedSlots: 2,
            maxNativeActiveRows: maxNativeActiveRows,
            spec023ReleaseID: "native-mtp-test",
            spec023SourceCommit: spec023SourceCommit,
            spec023BuildDigestSHA256: spec023BuildDigestSHA256,
            spec023LiveExecutableCDHash: spec023LiveExecutableCDHash,
            evidenceArtifactSHA256: [String(repeating: "5", count: 64)],
            challengeBankSignerKeyID: "native-mtp-selftest-test",
            revocationSignerKeyID: "native-mtp-revocation-test",
            selfTestChallengeBank: NativeMTPSelfTestChallengeBank(
                releaseID: "native-mtp-test",
                challengeBankPath: "native-mtp-selftest-bank.json",
                challengeBankSHA256: String(repeating: "6", count: 64),
                signaturePath: "native-mtp-selftest-bank.json.sig",
                signerKeyID: "native-mtp-selftest-test",
                signatureSHA256: String(repeating: "7", count: 64)
            ),
            capturedArtifacts: nil
        )
    }

}

private actor InFlightProbe {
    private var _startedModelID: String?
    private var _startedDraftModelID: String?
    private var _canFinish = false
    private(set) var wasCancelled = false

    var startedModelID: String? { _startedModelID }
    var startedDraftModelID: String? { _startedDraftModelID }
    var canFinish: Bool { _canFinish }

    func markStarted(modelID: String?, draftModelID: String? = nil) {
        _startedModelID = modelID
        _startedDraftModelID = draftModelID
    }

    func allowFinish() {
        _canFinish = true
    }

    func markCancelled() { wasCancelled = true }
}

/// The test controls only drain polling; completion cancellation still travels
/// through the runtime's real in-flight registration and cancellation handler.
private final class DrainDeadlineTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: Int64 = 0
    private var sleeps = 0
    private var pending: CheckedContinuation<Void, Never>?
    private var closed = false

    var nowMilliseconds: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return milliseconds
    }

    var sleepCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sleeps
    }

    func sleep() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.resume()
                return
            }
            precondition(pending == nil)
            pending = continuation
            sleeps += 1
            lock.unlock()
        }
    }

    func wake(at milliseconds: Int64) {
        lock.lock()
        precondition(pending != nil)
        self.milliseconds = milliseconds
        let continuation = pending
        pending = nil
        lock.unlock()
        continuation?.resume()
    }

    func resumePending() {
        lock.lock()
        closed = true
        let continuation = pending
        pending = nil
        lock.unlock()
        continuation?.resume()
    }
}

private actor CachePolicyReadyGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isPaused = false
    private var released = false

    func pause() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            isPaused = true
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class CachePolicySwapRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var applications: [(String?, SwapState)] = []
    private var bytes = 4 * 1024 * 1024 * 1024

    func apply(modelID: String?, state: SwapState) {
        lock.lock()
        defer { lock.unlock() }
        applications.append((modelID, state))
        bytes = ModelRuntime.modelScopedMLXCacheLimitBytes(
            modelID: modelID, baselineBytes: 4 * 1024 * 1024 * 1024)
    }

    var modelIDs: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return applications.map { $0.0 }
    }

    var states: [SwapState] {
        lock.lock()
        defer { lock.unlock() }
        return applications.map { $0.1 }
    }

    var limitBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }
}

private actor LoadCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private enum TestError: Error {
    case unexpectedContainerLoader
    case loadFailed
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class ModelRuntimeSwapNativeMTPAdmissionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var admissions: [NativeMTPRuntimeAdmission] = []

    func append(_ admission: NativeMTPRuntimeAdmission) {
        lock.lock()
        admissions.append(admission)
        lock.unlock()
    }

    func last() -> NativeMTPRuntimeAdmission? {
        lock.lock()
        defer { lock.unlock() }
        return admissions.last
    }
}

private func waitUntil(
    timeoutNanoseconds: UInt64 = 2_000_000_000,
    _ predicate: () async -> Bool
) async throws {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await predicate() {
            return
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for condition")
}

private actor LateResolverCallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
