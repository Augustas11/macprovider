import Foundation
import MacProviderCore
import MLX
import MLXLMCommon
import MLXNN
@testable import MacProviderCLILib
import XCTest

/// SPEC-018 §3.12 (v0.3.30): the GLM reasoning loop guard.
final class ReasoningLoopGuardTests: XCTestCase {
    override func invokeTest() {
        Device.withDefaultDevice(Device(.cpu)) {
            super.invokeTest()
        }
    }

    private static let close = 1500
    private static let onset = 20
    /// Distinct reasoning tokens before the loop begins.
    private static let prefix = (0 ..< ReasoningLoopGuardTests.onset).map { 1000 + $0 }

    /// The tokens the guard yields for `sampled`, one commit at a time.
    private static func guarded(_ sampled: [Int]) -> (tokens: [Int], loopGuard: ReasoningLoopGuard) {
        var loopGuard = ReasoningLoopGuard(closeTokenID: close)
        let tokens = sampled.map { loopGuard.commit($0) }
        return (tokens, loopGuard)
    }

    /// Reasoning that starts looping with `cycle` at `onset` and never stops.
    private static func loopingStream(cycle: [Int], length: Int = 400) -> [Int] {
        prefix + (0 ..< (length - onset)).map { cycle[$0 % cycle.count] }
    }

    private func assertCut(cycle: [Int], file: StaticString = #filePath, line: UInt = #line) {
        let sampled = Self.loopingStream(cycle: cycle)
        let (tokens, loopGuard) = Self.guarded(sampled)
        let period = cycle.count
        guard let cut = loopGuard.cutPosition else {
            return XCTFail("period \(period) loop was not cut", file: file, line: line)
        }
        XCTAssertEqual(cut - Self.onset, 256 + period, file: file, line: line)
        XCTAssertLessThanOrEqual(cut - Self.onset, 256 + period, file: file, line: line)
        XCTAssertEqual(tokens[cut], Self.close, file: file, line: line)
        var expected = sampled
        expected[cut] = Self.close
        XCTAssertEqual(tokens, expected, "only the cut position changes", file: file, line: line)
        XCTAssertEqual(loopGuard.cutPosition(replaying: tokens), cut, file: file, line: line)
    }

    func testPeriodOneLoopIsCutWithin257Tokens() {
        assertCut(cycle: [7])
    }

    func testPeriodTwoLoopIsCutWithin258Tokens() {
        assertCut(cycle: [7, 8])
    }

    func testPeriodEightLoopIsCutWithin264Tokens() {
        assertCut(cycle: Array(50 ..< 58))
    }

    func testThresholdBoundary() {
        let tail = (0 ..< 40).map { 2000 + $0 }
        let short = Self.prefix + Array(repeating: 7, count: 255) + tail + [Self.close] + tail
        let (shortTokens, shortGuard) = Self.guarded(short)
        XCTAssertEqual(shortTokens, short, "255 identical tokens are not a loop")
        XCTAssertNil(shortGuard.cutPosition)
        XCTAssertNil(shortGuard.cutPosition(replaying: shortTokens))

        let long = Self.prefix + Array(repeating: 7, count: 256) + tail
        let (longTokens, longGuard) = Self.guarded(long)
        XCTAssertEqual(longGuard.cutPosition, Self.onset + 257)
        XCTAssertEqual(longTokens[Self.onset + 257], Self.close)
    }

    func testRepeatsAfterTheThinkBlockAreNeverTouched() {
        // Content and tool-call arguments repeat far past the threshold.
        let content = Array(repeating: 42, count: 600)
        let toolArguments = (0 ..< 900).map { [91, 92, 93][$0 % 3] }
        let stream = Self.prefix + [Self.close] + content + toolArguments
        let (tokens, loopGuard) = Self.guarded(stream)
        XCTAssertEqual(tokens, stream)
        XCTAssertNil(loopGuard.cutPosition)
        XCTAssertNil(loopGuard.maximumSampledRun)
    }

    func testShortReasoningRepeatIsUntouched() {
        let repeats = (0 ..< 200).map { [5, 6][$0 % 2] }
        let stream = Self.prefix + repeats + (0 ..< 300).map { 3000 + $0 } + [Self.close] + Array(repeating: 9, count: 400)
        let (tokens, loopGuard) = Self.guarded(stream)
        XCTAssertEqual(tokens, stream)
        XCTAssertNil(loopGuard.cutPosition)
    }

    func testNaturalCloseAtTheFreePositionCancelsTheForce() {
        var stream = Self.loopingStream(cycle: [7])
        // The guard fires on index 275 and forces 277; the model closes on 276.
        stream[Self.onset + 256] = Self.close
        let (tokens, loopGuard) = Self.guarded(stream)
        XCTAssertEqual(tokens, stream)
        XCTAssertNil(loopGuard.cutPosition)
        XCTAssertNil(loopGuard.cutPosition(replaying: tokens))
    }

    /// Audit ADV-5: the model sampling `</think>` itself at the forced
    /// position is not a cut. A replay of the output cannot tell the two
    /// apart, so it still names the position; the serial report and the
    /// scheduler rule it out from what was sampled.
    func testNaturalCloseAtTheForcedPositionIsNotACut() {
        var stream = Self.loopingStream(cycle: [7])
        stream[Self.onset + 257] = Self.close
        let (tokens, loopGuard) = Self.guarded(stream)
        XCTAssertEqual(tokens, stream)
        XCTAssertNil(loopGuard.cutPosition)
        XCTAssertNil(loopGuard.maximumSampledRun, "the block closed")
        XCTAssertEqual(loopGuard.cutPosition(replaying: tokens), Self.onset + 257)
    }

    func testReplayIgnoresAnOutputWithoutTheForcedToken() {
        let loopGuard = ReasoningLoopGuard(closeTokenID: Self.close)
        XCTAssertNil(loopGuard.cutPosition(replaying: Self.loopingStream(cycle: [7])))
    }

    func testMaximumSampledRunStopsAtTheForcedPosition() {
        var loopGuard = ReasoningLoopGuard(closeTokenID: Self.close)
        XCTAssertEqual(loopGuard.maximumSampledRun, 257)
        let stream = Self.loopingStream(cycle: [7])
        for index in 0 ..< (Self.onset + 255) {
            _ = loopGuard.commit(stream[index])
        }
        XCTAssertEqual(loopGuard.maximumSampledRun, 3)
        _ = loopGuard.commit(stream[Self.onset + 255])
        XCTAssertEqual(loopGuard.forcedPosition, Self.onset + 257)
        XCTAssertEqual(loopGuard.maximumSampledRun, 2)
        _ = loopGuard.commit(stream[Self.onset + 256])
        XCTAssertEqual(loopGuard.maximumSampledRun, 1)
        XCTAssertEqual(loopGuard.commit(stream[Self.onset + 257]), Self.close)
        XCTAssertNil(loopGuard.maximumSampledRun)
    }

    /// Batched windows capped at `maximumSampledRun` yield the per-token
    /// result, and a forced token is always the last step of its window.
    func testWindowsCappedByMaximumSampledRunMatchPerTokenCommit() {
        for cycle in [[7], [7, 8], Array(50 ..< 58)] {
            let stream = Self.loopingStream(cycle: cycle)
            let expected = Self.guarded(stream).tokens
            var loopGuard = ReasoningLoopGuard(closeTokenID: Self.close)
            var output: [Int] = []
            while output.count < stream.count {
                let window = min(8, stream.count - output.count, loopGuard.maximumSampledRun ?? Int.max)
                for step in 0 ..< window {
                    let index = output.count
                    let token = loopGuard.commit(stream[index])
                    if token != stream[index] {
                        XCTAssertEqual(step, window - 1, "forced token mid-window for period \(cycle.count)")
                    }
                    output.append(token)
                }
            }
            XCTAssertEqual(output, expected)
        }
    }

    /// Native MTP rounds: a forced token becomes a correction that commits
    /// only the proposals before it and ends the round.
    func testNativeMTPRoundsMatchPerTokenCommit() {
        for cycle in [[7], [7, 8], Array(50 ..< 58)] {
            let stream = Self.loopingStream(cycle: cycle)
            let expected = Self.guarded(stream).tokens
            var loopGuard = ReasoningLoopGuard(closeTokenID: Self.close)
            var output: [Int] = []
            var sawForcedCorrection = false
            while output.count < stream.count {
                // Three accepted proposals and a bonus token per round.
                let roundLength = min(4, stream.count - output.count)
                let start = output.count
                for roundIndex in 0 ..< roundLength {
                    let candidate = NativeMTPTokenCandidate(
                        tokenID: stream[start + roundIndex],
                        source: roundIndex == roundLength - 1 ? .bonus : .acceptedProposal,
                        cumulativeProposalCommitCount: roundIndex == roundLength - 1 ? roundIndex : roundIndex + 1
                    )
                    let step = loopGuard.committing(candidate, roundIndex: roundIndex)
                    output.append(step.candidate.tokenID)
                    if step.endsRound {
                        XCTAssertEqual(step.candidate, NativeMTPTokenCandidate(
                            tokenID: Self.close, source: .correction, cumulativeProposalCommitCount: roundIndex))
                        sawForcedCorrection = true
                        break
                    }
                    XCTAssertEqual(step.candidate, candidate)
                }
            }
            XCTAssertTrue(sawForcedCorrection)
            XCTAssertEqual(output, expected)
        }
    }

    /// The serial `TokenIterator` processor, driven the way the iterator
    /// drives it (process, sample, didSample, with the host reading each
    /// token one step late), yields the per-token result.
    func testSerialProcessorMatchesPerTokenCommit() throws {
        try requireMetal()
        let vocabulary = 3100
        func oneHot(_ token: Int) -> MLXArray {
            var values = [Float](repeating: 0, count: vocabulary)
            values[token] = 10
            return MLXArray(values).reshaped([1, vocabulary])
        }
        var cancelled = Self.loopingStream(cycle: [7], length: 320)
        cancelled[Self.onset + 256] = Self.close
        let fixtures: [[Int]] = [
            Self.loopingStream(cycle: [7], length: 320),
            Self.loopingStream(cycle: [7, 8], length: 320),
            Self.loopingStream(cycle: Array(50 ..< 58), length: 320),
            cancelled,
            Self.prefix + [Self.close] + Array(repeating: 42, count: 300),
        ]
        for stream in fixtures {
            let expected = Self.guarded(stream).tokens
            let components = GenerationComponents()
                .appendingReasoningLoopGuard(ReasoningLoopSerialReport(ReasoningLoopGuard(closeTokenID: Self.close)))
            guard var processor = components.logitProcessorFactory?() else {
                return XCTFail("the guard installs no processor")
            }
            processor.prompt(MLXArray([Int32(1)]))
            var output: [Int] = []
            for token in stream {
                let logits = processor.process(logits: oneHot(token))
                let sampled = argMax(logits, axis: -1)
                processor.didSample(token: sampled)
                eval(sampled)
                output.append(sampled.item(Int.self))
            }
            XCTAssertEqual(output, expected)
        }
    }

    func testAbsentGuardLeavesComponentsUnchanged() {
        XCTAssertNil(GenerationComponents().appendingReasoningLoopGuard(nil).logitProcessorFactory)
    }

    func testCutIsRecordedOnTheTimelineOnce() {
        let report = ReasoningLoopSerialReport(ReasoningLoopGuard(closeTokenID: Self.close))
        let tokens = Self.guarded(Self.loopingStream(cycle: [7])).tokens
        let timeline = RequestTimeline()
        ModelRuntime.noteReasoningLoopCut(at: report.cutPosition(generatedTokens: tokens), path: "test", on: timeline)
        XCTAssertEqual(timeline.reasoningLoopCutPosition, Self.onset + 257)
        timeline.noteReasoningLoopCut(at: 3)
        XCTAssertEqual(timeline.reasoningLoopCutPosition, Self.onset + 257)

        let untouched = RequestTimeline()
        ModelRuntime.noteReasoningLoopCut(
            at: report.cutPosition(generatedTokens: Self.prefix + [Self.close]), path: "test", on: untouched)
        ModelRuntime.noteReasoningLoopCut(at: nil, path: "test", on: untouched)
        XCTAssertNil(untouched.reasoningLoopCutPosition)
    }

    /// Audit ADV-10: the guard inside the real serial `TokenIterator` (its
    /// one-step-late host reads included) yields the per-token result, and
    /// the serial report names the cut only when the guard changed a token.
    func testGuardInsideATokenIteratorMatchesPerTokenCommit() throws {
        try requireMetal()
        var naturalClose = Self.loopingStream(cycle: [7], length: 320)
        naturalClose[Self.onset + 257] = Self.close
        var freeClose = Self.loopingStream(cycle: [7], length: 320)
        freeClose[Self.onset + 256] = Self.close
        let fixtures: [(stream: [Int], cut: Int?)] = [
            (Self.loopingStream(cycle: [7], length: 320), Self.onset + 257),
            (Self.loopingStream(cycle: [7, 8], length: 320), Self.onset + 258),
            (Self.loopingStream(cycle: Array(50 ..< 58), length: 320), Self.onset + 264),
            (naturalClose, nil),
            (freeClose, nil),
            (Self.prefix + [Self.close] + Array(repeating: 42, count: 300), nil),
        ]
        for (stream, cut) in fixtures {
            let report = ReasoningLoopSerialReport(ReasoningLoopGuard(closeTokenID: Self.close))
            var iterator = try TokenIterator(
                input: LMInput(tokens: MLXArray([Int32(1)])),
                model: ScriptedLogitsModel(script: stream, vocabulary: 1600),
                parameters: GenerateParameters(maxTokens: stream.count, temperature: 0),
                components: GenerationComponents().appendingReasoningLoopGuard(report))
            var output: [Int] = []
            while output.count < stream.count, let token = iterator.next() {
                output.append(token)
            }
            XCTAssertEqual(output, Self.guarded(stream).tokens)
            XCTAssertEqual(report.cutPosition(generatedTokens: output), cut)
        }
    }

    // MARK: - Request wiring (audit ADV-10)

    private func requireMetal() throws {
        guard MLXTestDevice.metallibAvailable else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }
    }

    func testKillSwitchIsExactlyOne() {
        XCTAssertTrue(ReasoningLoopGuard.isDisabled(environment: ["MACPROVIDER_REASONING_LOOP_GUARD_OFF": "1"]))
        XCTAssertFalse(ReasoningLoopGuard.isDisabled(environment: ["MACPROVIDER_REASONING_LOOP_GUARD_OFF": "0"]))
        XCTAssertFalse(ReasoningLoopGuard.isDisabled(environment: ["MACPROVIDER_REASONING_LOOP_GUARD_OFF": "true"]))
        XCTAssertFalse(ReasoningLoopGuard.isDisabled(environment: [:]))
    }

    /// Audit A-3 / ADV-2 / L1: a request the guard covers (GLM grammar,
    /// open `<think>`) never reaches the serial native-MTP iterator or the
    /// draft-model speculative iterator, which take no guard. Serial native
    /// MTP serves only the Inkling 2 DSpark tuple (`inkling2_dspark_v1`); the
    /// GLM tuple (`glm5_next_mtp_v1`) is served native only by continuous
    /// batching. The draft-model route needs the whole output as content,
    /// which an open think block is not.
    func testGuardedRequestsNeverTakeASerialNativeOrDraftModelIterator() throws {
        XCTAssertEqual(
            NativeMTPAdmissionSidecar.serialNativeFamilyAdapters,
            [NativeMTPAdmissionSidecar.inkling2DSparkFamilyAdapter],
            "a new serial native tuple must install the reasoning loop guard or prove GLM never reaches it")
        XCTAssertFalse(ModelRuntime.nativeMTPSerialAdmitted(familyAdapter: NativeMTPAdmissionSidecar.embeddedMTPFamilyAdapter))

        func request(reasoningOpen: Bool) throws -> ChatCompletionRequest {
            let request = try ChatCompletionRequest.parse(data: JSONSerialization.data(withJSONObject: [
                "model": "Jundot/GLM-5.3-Flash-oQ4e-mtp",
                "messages": [["role": "user", "content": "go"]],
                "temperature": 0,
                "top_p": 1,
            ]))
            request.outputState.resolve(RequestOutputTraits(toolGrammar: .glm, reasoningOpen: reasoningOpen))
            return request
        }
        XCTAssertEqual(
            ModelRuntime.speculativeRoute(for: try request(reasoningOpen: false), draftLoaded: true, numDraftTokens: 3),
            .speculative, "the same request without an open think block is draft-eligible")
        XCTAssertEqual(
            ModelRuntime.speculativeRoute(for: try request(reasoningOpen: true), draftLoaded: true, numDraftTokens: 3),
            .tokenIterator)
    }
}

/// Logits that make greedy sampling emit `script[i]` at output position `i`:
/// the first forward (the prompt) is position 0, each later one the next.
private final class ScriptedLogitsModel: Module, LanguageModel, KVCacheDimensionProvider {
    let kvHeads = [1]
    let script: [Int]
    let vocabulary: Int
    private var forwards = 0

    init(script: [Int], vocabulary: Int) {
        self.script = script
        self.vocabulary = vocabulary
        super.init()
    }

    func prepare(
        _ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters
    ) throws -> PrepareResult { .tokens(input.text) }

    func callAsFunction(_ input: LMInput.Text, cache: [KVCache]?, state: LMOutput.State?) -> LMOutput {
        let width = input.tokens.dim(1)
        var row = [Float](repeating: 0, count: vocabulary)
        row[script[min(forwards, script.count - 1)]] = 10
        forwards += 1
        let values = Array(repeating: row, count: width).flatMap { $0 }
        return LMOutput(logits: MLXArray(values, [1, width, vocabulary]))
    }
}
