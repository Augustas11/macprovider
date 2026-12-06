import Foundation
import MLXLMCommon
@testable import MacProviderCore
@testable import MacProviderCLILib
import XCTest

final class DeepseekV4ContinuousBatchTests: XCTestCase {
    private static func config(_ overrides: [String: Any] = [:]) -> Data {
        var object: [String: Any] = [
            "model_type": "deepseek_v4", "architectures": ["DeepseekV4ForCausalLM"],
            "num_hidden_layers": 4, "compress_ratios": [0, 4, 128, 4, 0],
            "sliding_window": 128, "n_routed_experts": 8, "num_experts_per_tok": 2,
        ]
        object.merge(overrides) { _, new in new }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    func testDeepseekV4PoolTopologyRecognizesWindowCompressorAndIndexer() throws {
        typealias Kind = PagedKVSharedForwardBackend.CacheKind
        let capabilities = ModelRuntime.pagedKVModelCapabilities(
            modelID: "deepseek/deepseek-v4-flash", configJSONData: Self.config())
        XCTAssertEqual(capabilities.modelFamily, "deepseek_v4")
        XCTAssertTrue(capabilities.requiresMoEDispatch)
        XCTAssertTrue(capabilities.hybridDecoderArchitectureVerified)
        let layout = try XCTUnwrap(capabilities.deepseekV4Pool)
        XCTAssertEqual(layout.ratios, [0, 4, 128, 4])
        let caches: [KVCache] = [
            RotatingKVCache(maxSize: 128),
            CacheList(RotatingKVCache(maxSize: 128), DeepseekV4PoolCache(ratio: 4), DeepseekV4PoolCache(ratio: 4)),
            CacheList(RotatingKVCache(maxSize: 128), DeepseekV4PoolCache(ratio: 128)),
            CacheList(RotatingKVCache(maxSize: 128), DeepseekV4PoolCache(ratio: 4), DeepseekV4PoolCache(ratio: 4)),
        ]
        let kinds = try XCTUnwrap(Kind.kinds(from: caches))
        XCTAssertEqual(kinds, layout.expectedCacheKinds)
        XCTAssertTrue(ModelRuntime.measuredMixedPagedKVTopology(kinds, modelCapabilities: capabilities))
        XCTAssertFalse(Kind.deepseekV4Pool(ratio: 4, windowTokens: 128).usesPagedKVCache)
        XCTAssertEqual(ModelRuntime.servePathDecodeLockstepWindow(cacheKinds: kinds),
                       ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow)
        XCTAssertEqual(ModelRuntime.effectiveDecodeRowBound(deviceBound: 16, cacheKinds: kinds), 8)
        XCTAssertEqual(ModelRuntime.effectiveDecodeRowBound(deviceBound: 4, cacheKinds: kinds), 4)
        XCTAssertNil(Kind.recognized(from: CacheList(RotatingKVCache(maxSize: 128), DeepseekV4PoolCache(ratio: 4))))
        XCTAssertNil(Kind.recognized(from: CacheList(RotatingKVCache(maxSize: 128), DeepseekV4PoolCache(ratio: 128), DeepseekV4PoolCache(ratio: 128))))
    }

    func testDeepseekV4AbliteratedRowGetsTheBaseVerifiedLayoutAndNearMissIdsDoNot() throws {
        let base = ModelRuntime.pagedKVModelCapabilities(
            modelID: "deepseek/deepseek-v4-flash", configJSONData: Self.config())
        let abliterated = ModelRuntime.pagedKVModelCapabilities(
            modelID: "deepseek/deepseek-v4-flash-abliterated", configJSONData: Self.config())
        XCTAssertEqual(abliterated.modelFamily, "deepseek_v4")
        XCTAssertTrue(abliterated.hybridDecoderArchitectureVerified)
        let layout = try XCTUnwrap(abliterated.deepseekV4Pool)
        XCTAssertEqual(layout.expectedCacheKinds, try XCTUnwrap(base.deepseekV4Pool).expectedCacheKinds)
        // The variant passes the same exact config checks as the base row.
        let wrongTopology = ModelRuntime.pagedKVModelCapabilities(
            modelID: "deepseek/deepseek-v4-flash-abliterated", configJSONData: Self.config(["sliding_window": 256]))
        XCTAssertNil(wrongTopology.deepseekV4Pool)
        XCTAssertFalse(wrongTopology.hybridDecoderArchitectureVerified)
        // Only the exact listed variant is admitted, never a prefix match.
        for id in ["deepseek/deepseek-v4-flash-abliterated-v2", "deepseek/deepseek-v4-flash-uncensored",
                   "someone/deepseek-v4-flash-abliterated"] {
            let caps = ModelRuntime.pagedKVModelCapabilities(modelID: id, configJSONData: Self.config())
            XCTAssertNil(caps.deepseekV4Pool, id)
            XCTAssertFalse(caps.hybridDecoderArchitectureVerified, id)
        }
    }

    func testDeepseekV4AdmissionRejectsUnverifiedIdentityAndTopology() {
        for (id, data) in [
            ("TensorFold/DeepSeek-V4-Flash-0731-MXFP4-MLX", Self.config()),
            ("deepseek/deepseek-v4-flash", Self.config(["model_type": "deepseek_v41"])),
            ("deepseek/deepseek-v4-flash", Self.config(["architectures": ["DeepseekV4ForCausalLM", "Other"]])),
            ("deepseek/deepseek-v4-flash", Self.config(["sliding_window": 256])),
            ("deepseek/deepseek-v4-flash", Self.config(["compress_ratios": [0, 4, 2, 4]])),
            ("deepseek/deepseek-v4-flash", Self.config(["compress_ratios": [0, 4]])),
        ] {
            let caps = ModelRuntime.pagedKVModelCapabilities(modelID: id, configJSONData: data)
            XCTAssertFalse(caps.hybridDecoderArchitectureVerified, id)
            XCTAssertNil(caps.deepseekV4Pool)
        }
    }

    func testDeepseekV4ReferencePrefillKeepsFullFinalChunk() {
        for (count, expected) in [(1, [1]), (1024, [1024]), (2048, [2048]),
                                  (8192, [8192]), (32768, [32768]), (32769, [32768, 1]),
                                  (65536, [32768, 32768]), (65537, [32768, 32768, 1])] {
            var cursor = 0
            var chunks: [Int] = []
            while cursor < count {
                let end = DeepseekV4ContinuousBatchBackend.prefillEnd(offset: cursor, promptCount: count)
                chunks.append(end - cursor)
                cursor = end
            }
            XCTAssertEqual(chunks, expected)
        }
    }

    func testDeepseekV4RequiresSignedPositiveRuntimeTuple() {
        let tuple = Self.tuple()
        var selection = ContinuousBatchingPolicySelection.emptyOff
        XCTAssertFalse(selection.admitsDeepseekV4Pool(tuple))
        let accepted = ContinuousBatchingAcceptedTuple(
            modelID: tuple.modelID, modelSHA256: tuple.modelSHA256, cacheClass: tuple.cacheClass,
            kvDType: tuple.kvDType, requiresMoE: tuple.requiresMoE, hardwareClass: tuple.hardwareClass,
            metallibSHA256: tuple.metallibSHA256, kernelIdentifier: tuple.kernelIdentifier)
        let provenance = ContinuousBatchingPolicyProvenance(source: "test", status: "test", evidenceID: "test",
            packageManifestSHA256: "test", studioCampaignSHA256: "test", providerCLIVersion: "test", liveExecutableCDHash: "test")
        func policy(_ rollout: ContinuousBatchingMode) -> ContinuousBatchingPolicySelection {
            .init(releaseID: "test", policyVersion: "test", generatedAt: .distantPast, expiresAt: .distantFuture,
                  candidateCatalogSHA256: "test", signerKeyID: "test", source: "test",
                  entries: [.init(tupleSHA256: "test", modelKey: tuple.modelID, rollout: rollout, tuple: accepted, provenance: provenance)])
        }
        selection = policy(.off)
        XCTAssertFalse(selection.admitsDeepseekV4Pool(tuple))
        selection = policy(.canary)
        XCTAssertTrue(selection.admitsDeepseekV4Pool(tuple))
        var otherRuntime = Self.tuple(kernel: "different-runtime")
        XCTAssertFalse(selection.admitsDeepseekV4Pool(otherRuntime))
        otherRuntime = Self.tuple(modelSHA: "other-model")
        XCTAssertFalse(selection.admitsDeepseekV4Pool(otherRuntime))
        selection.revocations = [.init(modelKey: tuple.modelID, modelSHA256: tuple.modelSHA256,
            metallibSHA256: tuple.metallibSHA256, kernelIdentifier: tuple.kernelIdentifier)]
        XCTAssertFalse(selection.admitsDeepseekV4Pool(tuple))
    }

    /// SPEC-038 v0.3.75 (#2548 item 8): DeepSeek V4 is admitted to
    /// continuous batching like every other family, whatever the signed
    /// policy holds or whether it verified; the self-check then decides the
    /// width, and a signed revocation still switches the tuple off through
    /// the default-on coverage.
    func testDeepseekV4BatchingIsDefaultOnLikeEveryFamily() {
        let tuple = Self.tuple()
        func load(_ status: ContinuousBatchingPolicyLoadStatus, _ selection: ContinuousBatchingPolicySelection)
            -> ContinuousBatchingPolicyLoadResult {
            .init(selection: selection, status: status, policySHA256: nil, signerKeyID: nil)
        }
        for status in [ContinuousBatchingPolicyLoadStatus.liveVerified, .absentFallback, .integrityFailureFallback, .updateRequiredFallback] {
            let result = load(status, .emptyOff)
            XCTAssertTrue(result.admitsContinuousBatching(modelFamily: "deepseek_v4", tuple: tuple), status.rawValue)
            XCTAssertTrue(result.admitsContinuousBatching(modelFamily: "deepseek_v4", tuple: Self.tuple(kernel: "new-hardware")))
            XCTAssertTrue(result.admitsContinuousBatching(modelFamily: "deepseek_v4", tuple: nil))
            XCTAssertTrue(result.admitsContinuousBatching(modelFamily: "qwen3", tuple: nil))
        }
        var coverage = ContinuousBatchingAcceptanceCoverage.defaultOn(revocations: [
            .init(modelKey: tuple.modelID, modelSHA256: tuple.modelSHA256,
                  metallibSHA256: tuple.metallibSHA256, kernelIdentifier: tuple.kernelIdentifier)
        ], acceptedTuples: [])
        XCTAssertTrue(coverage.isRevoked(tuple))
        coverage = ContinuousBatchingAcceptanceCoverage.defaultOn(revocations: [], acceptedTuples: [])
        XCTAssertFalse(coverage.isRevoked(tuple))
    }

    private static func tuple(modelSHA: String = "model", kernel: String = "deepseek-v4-row-pool-decode-v1") -> ContinuousBatchingRequestedTuple {
        .init(modelID: "deepseek/deepseek-v4-flash", modelSHA256: modelSHA, tokenizerSHA256: nil,
              chatTemplateSHA256: nil, cacheClass: "mixed", kvDType: .fp16, requiresMoE: true,
              hardwareClass: "test-hardware", metallibSHA256: "test-metallib", kernelIdentifier: kernel,
              parityLabel: "test-parity", poolEpoch: 1)
    }
}
