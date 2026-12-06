import MLX
import MLXLMCommon
@testable import MacProviderCLILib
import XCTest

final class ContinuousBatchStopTokenTests: XCTestCase {
    override func invokeTest() {
        Device.withDefaultDevice(Device(.cpu)) {
            XCTAssertEqual(Device.defaultDevice().deviceType, .cpu)
            super.invokeTest()
        }
    }

    override class func setUp() {
        super.setUp()
        MLXTestDevice.pinProcessCPUDefaultWithoutMetallib()
    }

    func testTrailingModelStopIsDroppedOnlyWhenTheRowStoppedOnIt() {
        let stops: Set<Int> = [151645, 151643]

        XCTAssertEqual(
            ModelRuntime.droppingTrailingModelStop([10, 11, 151645], terminalStatus: .stop, modelStopTokenIDs: stops),
            [10, 11],
            "an end-of-turn token ends the row and is neither shown nor billed, as on the serial path"
        )
        XCTAssertEqual(
            ModelRuntime.droppingTrailingModelStop([10, 11, 12], terminalStatus: .stop, modelStopTokenIDs: stops),
            [10, 11, 12],
            "a buyer stop sequence keeps the existing accounting"
        )
        XCTAssertEqual(
            ModelRuntime.droppingTrailingModelStop([10, 151645], terminalStatus: .length, modelStopTokenIDs: stops),
            [10, 151645],
            "a length-terminated row did not stop on the model token"
        )
        XCTAssertEqual(
            ModelRuntime.droppingTrailingModelStop([], terminalStatus: .stop, modelStopTokenIDs: stops),
            []
        )
    }

    /// MLX advances recurrent state through EOS before returning, while the
    /// canonical cache drops EOS: a hybrid turn that ended on the model's own
    /// stop publishes only its prompt checkpoints, never a terminal one.
    func testSerialHybridModelStopCommitsOnlyPromptCheckpoints() {
        let prompt = [RecurrentStateCheckpoint(tokenCount: 1024, states: [0: []])]
        guard case .commit(let kept) = ModelRuntime.serialConversationCacheCheckpoints(
            promptCheckpoints: prompt, cache: [MambaCache()], tokenCount: 1500, terminalModelStopStripped: true, unreturnedTokenCount: 0
        ) else {
            return XCTFail("prompt checkpoints survive a stripped model stop")
        }
        XCTAssertEqual(kept.map(\.tokenCount), [1024], "no terminal checkpoint at 1500")

        guard case .abort(let reason) = ModelRuntime.serialConversationCacheCheckpoints(
            promptCheckpoints: [], cache: [MambaCache()], tokenCount: 1500, terminalModelStopStripped: true, unreturnedTokenCount: 0
        ) else {
            return XCTFail("a hybrid turn with nothing exact to publish aborts")
        }
        XCTAssertEqual(reason, "hybrid_terminal_stop_stripped")

        guard case .commit(let attentionOnly) = ModelRuntime.serialConversationCacheCheckpoints(
            promptCheckpoints: [], cache: [KVCacheSimple()], tokenCount: 1500, terminalModelStopStripped: true, unreturnedTokenCount: 0
        ) else {
            return XCTFail("an attention-only cache is unaffected by the stripped stop")
        }
        XCTAssertTrue(attentionOnly.isEmpty)

        guard case .commit(let unreturned) = ModelRuntime.serialConversationCacheCheckpoints(
            promptCheckpoints: prompt, cache: [MambaCache()], tokenCount: 1500,
            terminalModelStopStripped: false, unreturnedTokenCount: 1
        ) else {
            return XCTFail("an unreturned decode token keeps the prompt checkpoints")
        }
        XCTAssertEqual(
            unreturned.map(\.tokenCount), [1024],
            "a token fed to the recurrent state but not returned is never captured as a terminal checkpoint")
    }

    func testSerialTerminalModelStopIgnoresBuyerFinishReasonRewrites() {
        XCTAssertTrue(ModelRuntime.serialTerminalModelStopStripped(
            rawLengthFinish: false,
            hitStop: false,
            parsedHitStop: false,
            harmonyTerminalFinish: false,
            stoppedBySerialToolCall: false
        ))
        XCTAssertFalse(ModelRuntime.serialTerminalModelStopStripped(
            rawLengthFinish: true,
            hitStop: false,
            parsedHitStop: false,
            harmonyTerminalFinish: false,
            stoppedBySerialToolCall: false
        ))
        XCTAssertFalse(ModelRuntime.serialTerminalModelStopStripped(
            rawLengthFinish: false,
            hitStop: false,
            parsedHitStop: false,
            harmonyTerminalFinish: false,
            stoppedBySerialToolCall: true
        ))
        XCTAssertFalse(ModelRuntime.serialTerminalModelStopStripped(
            rawLengthFinish: false,
            hitStop: true,
            parsedHitStop: false,
            harmonyTerminalFinish: false,
            stoppedBySerialToolCall: false
        ))
    }
}
