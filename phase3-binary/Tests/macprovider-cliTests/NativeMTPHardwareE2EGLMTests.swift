#if DEBUG || MACPROVIDER_LAB_HARNESS
import Foundation
@testable import MacProviderCLILib
import XCTest

/// The lab `native-mtp-hardware-e2e` harness on a GLM-5.3-Flash fixture: the
/// family comes from `target/config.json`, and the lab throughput phase is
/// an opt-in, bounded option.
final class NativeMTPHardwareE2EGLMTests: XCTestCase {
    func testGLMTargetSelectsTheEmbeddedGLM5NextFamily() throws {
        let family = try XCTUnwrap(NativeMTPHardwareE2EFamily.detect(configJSONData: GLM5NextPagedKVWiringTests.config()))
        XCTAssertEqual(family, .glm5Next)
        XCTAssertEqual(family.familyAdapter, "glm5_next_mtp_v1")
        XCTAssertTrue(family.embeddedMTP)
        XCTAssertEqual(family.mtpDirectoryName, "target")
        XCTAssertEqual(family.blockSizeTokens, 256)
        XCTAssertTrue(family.matchesPagedKind(.pagedMLA(kpool: 4)))
        XCTAssertFalse(family.matchesPagedKind(.pagedAttention))
        // The GLM drafter proposes greedily; target-match verification signs the sampled
        // profile, and Qwen3.5's lab tuple keeps the sampled one.
        XCTAssertEqual(family.requestFeatureProfile, "native_mtp_sampled_text_v1")
        XCTAssertTrue(family.admitsSampledRows)
        XCTAssertEqual(NativeMTPHardwareE2EFamily.qwen35.requestFeatureProfile, "native_mtp_sampled_text_v1")
        XCTAssertTrue(NativeMTPHardwareE2EFamily.qwen35.admitsSampledRows)
    }

    /// The Gemma 4 12B fixture: embedded bfloat16 assistant, 8-bit target,
    /// paged attention with no recurrent layers, one native row.
    func testGemma4TargetSelectsTheEmbeddedGemma4Family() throws {
        let config = try JSONSerialization.data(withJSONObject: [
            "model_type": "gemma4_unified",
            "architectures": ["Gemma4UnifiedForConditionalGeneration"],
            "text_config": ["model_type": "gemma4_unified_text"],
        ])
        let family = try XCTUnwrap(NativeMTPHardwareE2EFamily.detect(configJSONData: config))
        XCTAssertEqual(family, .gemma4)
        XCTAssertEqual(family.familyAdapter, "gemma4_mtp_v1")
        XCTAssertTrue(family.embeddedMTP)
        XCTAssertEqual(family.mtpDirectoryName, "target")
        XCTAssertEqual(family.quantization, "8bit")
        XCTAssertFalse(family.hasRecurrentLayers)
        XCTAssertEqual(family.stateClass, "stageable_rewindable")
        XCTAssertEqual(family.signedMaxNativeActiveRows, 1)
        XCTAssertTrue(family.matchesPagedKind(.pagedAttention))
        // Existing families keep their 4-bit width and hybrid state class.
        XCTAssertEqual(NativeMTPHardwareE2EFamily.qwen35.quantization, "4bit")
        XCTAssertEqual(NativeMTPHardwareE2EFamily.glm5Next.quantization, "4bit")
        XCTAssertEqual(NativeMTPHardwareE2EFamily.qwen35.stateClass, "hybrid_stageable_rewindable")
        XCTAssertEqual(NativeMTPHardwareE2EFamily.glm5Next.stateClass, "hybrid_stageable_rewindable")
    }

    /// JOURNEY step-05 places forced rejections at the fixture's real block
    /// boundaries; Qwen3.5 keeps exactly its 32-token, 256-row, crossing-only
    /// behaviour.
    func testJourneyBoundaryFollowsTheFamilyBlockAndKeepsQwen() {
        XCTAssertEqual(NativeMTPJourneyRunner.boundaryBlockTokens(family: .qwen35), 32)
        XCTAssertEqual(NativeMTPJourneyRunner.boundaryRowTokens(blockTokens: 32), 256)
        XCTAssertEqual(NativeMTPJourneyRunner.boundaryMode(family: .qwen35), .blockBoundary(blockTokens: 32, includeBlockStart: false))
        XCTAssertEqual(NativeMTPJourneyRunner.boundaryBlockTokens(family: .glm5Next), 256)
        XCTAssertEqual(NativeMTPJourneyRunner.boundaryRowTokens(blockTokens: 256), 1024)
        XCTAssertEqual(NativeMTPJourneyRunner.boundaryMode(family: .glm5Next), .blockBoundary(blockTokens: 256, includeBlockStart: true))
    }

    /// Window A2: without the serve path's resident-weights ticket and MLX
    /// command-buffer budget the harness decoded GLM-5.3-Flash at ~2.2 s per
    /// step. Both harnesses take that setup from the fixture family; Qwen3.5
    /// keeps none of it, as serve does.
    func testHarnessUsesTheServeProcessSetupOfTheFamily() {
        XCTAssertEqual(NativeMTPHardwareE2EFamily.glm5Next.commandBufferBudgetMB, 65536)
        XCTAssertTrue(NativeMTPHardwareE2EFamily.glm5Next.holdsResidentWeights)
        XCTAssertNil(NativeMTPHardwareE2EFamily.qwen35.commandBufferBudgetMB)
        XCTAssertFalse(NativeMTPHardwareE2EFamily.qwen35.holdsResidentWeights)
        XCTAssertEqual(
            ModelRuntime.commandBufferBudgetMB(modelFamily: NativeMTPHardwareE2EFamily.glm5Next.modelFamily, configured: nil),
            65536
        )
        XCTAssertNotNil(ModelRuntime.residentWeightsTicket(
            modelFamily: NativeMTPHardwareE2EFamily.glm5Next.modelFamily,
            recommendedWorkingSetBytes: 239 * 1_073_741_824,
            residentBytes: 172 * 1_073_741_824
        ))
        XCTAssertNil(ModelRuntime.residentWeightsTicket(
            modelFamily: NativeMTPHardwareE2EFamily.qwen35.modelFamily,
            recommendedWorkingSetBytes: 239 * 1_073_741_824,
            residentBytes: 172 * 1_073_741_824
        ))
    }

    /// SPEC-048 R012 round reservation for glm5_next at the 4-slot design
    /// point: 4 rows x 2 verify columns (depth 1) at 64k context. Each row
    /// stages its 12 sparse latents (1,088 bytes per token) and two KDA state
    /// sets; the scheduler admits the four rounds only when available memory
    /// covers them above the 10% physical floor, never below it.
    func testGLMRoundReservationAtFourRowsTwoColumns64k() {
        let window = NativeMTPHardwareE2EFamily.glm5Next.completeWindowBytesByDepth(maxContextTokens: 65_536)
        XCTAssertEqual(window, [1_003_257_856, 1_150_877_696])
        XCTAssertEqual(window[1] - window[0], 147_619_840, "one KDA state set: 34 x 4,341,760")
        let reserved = 4 * window[1]
        XCTAssertEqual(reserved, 4_603_510_784)
        let physical = 274_877_906_944 // 256 GiB
        let floor = physical / 10
        func admits(_ available: Int) -> Bool {
            ContinuousBatchScheduler.nativeMTPSystemMemoryHeadroomAdmits(
                reservedAfter: reserved,
                sample: NativeMTPRoundSystemMemorySample(availableBytes: available, physicalBytes: physical)
            )
        }
        XCTAssertTrue(admits(reserved + floor))
        XCTAssertFalse(admits(reserved + floor - 1))
        XCTAssertFalse(ContinuousBatchScheduler.nativeMTPSystemMemoryHeadroomAdmits(reservedAfter: reserved, sample: nil))
        // The runtime's staged-round bytes are the same model: the live tuple's
        // signed ceiling is the 64k-context value, a 32k row stages less and a
        // 128k row more.
        for depth in 0 ... 1 {
            XCTAssertEqual(NativeMTPStagedRoundBytes.bytes(
                familyAdapter: "glm5_next_mtp_v1", contextTokens: 65_536, depth: depth), window[depth])
        }
        XCTAssertEqual(NativeMTPStagedRoundBytes.bytes(
            familyAdapter: "glm5_next_mtp_v1", contextTokens: 32_768 + 2, depth: 1), 723_084_800)
        XCTAssertGreaterThan(NativeMTPStagedRoundBytes.bytes(
            familyAdapter: "glm5_next_mtp_v1", contextTokens: 131_072, depth: 1)!, window[1])
        XCTAssertNil(NativeMTPStagedRoundBytes.bytes(familyAdapter: "qwen3_5_mtp_v1", contextTokens: 65_536, depth: 1))
        XCTAssertNil(NativeMTPStagedRoundBytes.bytes(familyAdapter: "glm5_next_mtp_v1", contextTokens: Int.max, depth: 1))
        // Qwen3.5's harness keeps its placeholder window.
        XCTAssertEqual(NativeMTPHardwareE2EFamily.qwen35.completeWindowBytesByDepth(maxContextTokens: 65_536), [1_048_576, 2_097_152])
    }

    func testJourneySelfTestOptionsKeepTheRecordedChallengeByDefault() throws {
        let defaults = try NativeMTPJourneyE2ECommand.parse(["--root", "/fixture"])
        XCTAssertFalse(defaults.selfTestOnly)
        XCTAssertEqual(defaults.selfTestPrompts, [])
        XCTAssertEqual(defaults.selfTestChallengeID, "native-mtp-selftest-journey-0001")
        let glm = try NativeMTPJourneyE2ECommand.parse([
            "--root", "/fixture", "--selftest-only",
            "--selftest-prompt", "first", "--selftest-prompt", "second",
            "--selftest-challenge-id", "native-mtp-selftest-glm53-flash-0001",
        ])
        XCTAssertTrue(glm.selfTestOnly)
        XCTAssertEqual(glm.selfTestPrompts, ["first", "second"])
        XCTAssertEqual(glm.selfTestChallengeID, "native-mtp-selftest-glm53-flash-0001")
    }

    func testThroughputPhaseIsOptInAndBounded() throws {
        XCTAssertEqual(try NativeMTPHardwareE2ECommand.parse([]).throughputTokens, 0)
        XCTAssertEqual(
            try NativeMTPHardwareE2ECommand.parse(["--throughput-tokens", "256", "--max-batch", "4"]).throughputTokens,
            256
        )
    }
}
#endif
