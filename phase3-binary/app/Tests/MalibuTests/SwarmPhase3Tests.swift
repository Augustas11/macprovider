import Foundation
import XCTest
@testable import Malibu

@MainActor
final class SwarmPhase3Tests: XCTestCase {
    func testFlowCompilerValidatesStagesCyclesAndUnknownSeats() throws {
        let stages = try SwarmFlowCompiler.compile(
            flow: "research -> draft_a, draft_b -> reviewer",
            validSeatIDs: ["research", "draft_a", "draft_b", "reviewer"]
        )
        XCTAssertEqual(stages, [["research"], ["draft_a", "draft_b"], ["reviewer"]])

        XCTAssertThrowsError(try SwarmFlowCompiler.compile(flow: "a -> b -> a", validSeatIDs: ["a", "b"])) { err in
            XCTAssertEqual(err as? SwarmFlowError, .cyclicOrDuplicateSeat("a"))
        }
        XCTAssertThrowsError(try SwarmFlowCompiler.compile(flow: "a -> ghost", validSeatIDs: ["a"])) { err in
            XCTAssertEqual(err as? SwarmFlowError, .unknownSeat("ghost"))
        }
        XCTAssertThrowsError(try SwarmFlowCompiler.compile(flow: "a -> ", validSeatIDs: ["a"])) { err in
            XCTAssertEqual(err as? SwarmFlowError, .emptyStage(1))
        }
        XCTAssertThrowsError(try SwarmFlowCompiler.compile(flow: "   ", validSeatIDs: ["a"])) { err in
            XCTAssertEqual(err as? SwarmFlowError, .emptyFlow)
        }
    }

    func testCouncilEvaluatorAdversarialPrecedenceAndFailClosed() {
        let passLane = SwarmCouncilEvaluator.parseLaneOutput(
            seatID: "code", role: "worker", succeeded: true,
            transcript: "All checks clean.\nVERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM, 1 LOW)"
        )
        XCTAssertTrue(passLane.valid)
        XCTAssertEqual(passLane.verdict, .pass)
        XCTAssertEqual(passLane.low, 1)

        // Trailing prose mentioning VERDICT: PASS must NOT override earlier VERDICT: FAIL.
        let proseTrick = SwarmCouncilEvaluator.parseLaneOutput(
            seatID: "sec", role: "worker", succeeded: true,
            transcript: "VERDICT: FAIL (1 CRITICAL, 0 HIGH, 0 MEDIUM)\nNote: do not emit VERDICT: PASS until fixed."
        )
        XCTAssertTrue(proseTrick.valid)
        XCTAssertEqual(proseTrick.verdict, .fail)
        XCTAssertEqual(proseTrick.critical, 1)

        // Earlier quoted JSON PASS in prose must NOT override a concluding VERDICT: FAIL line.
        let quotedJSON = SwarmCouncilEvaluator.parseLaneOutput(
            seatID: "adv", role: "worker", succeeded: true,
            transcript: "Schema expects {\"verdict\": \"PASS\", \"critical\": 0, \"high\": 0, \"medium\": 0}.\nFinding 1: bug.\nVERDICT: FAIL (1 CRITICAL, 0 HIGH, 0 MEDIUM)"
        )
        XCTAssertTrue(quotedJSON.valid)
        XCTAssertEqual(quotedJSON.verdict, .fail)
        XCTAssertEqual(quotedJSON.critical, 1)

        // Duplicate severity token on the same line fails closed as ERROR.
        let dupSev = SwarmCouncilEvaluator.parseLaneOutput(
            seatID: "arch", role: "worker", succeeded: true,
            transcript: "VERDICT: PASS (2 CRITICAL, 0 CRITICAL, 0 HIGH, 0 MEDIUM)"
        )
        XCTAssertFalse(dupSev.valid)
        XCTAssertEqual(dupSev.verdict, .error)

        // Multi-line JSON verdict parses cleanly.
        let multiJSON = SwarmCouncilEvaluator.parseLaneOutput(
            seatID: "json-lane", role: "worker", succeeded: true,
            transcript: "```json\n{\n  \"verdict\": \"PASS\",\n  \"critical\": 0,\n  \"high\": 0,\n  \"medium\": 0,\n  \"low\": 3\n}\n```"
        )
        XCTAssertTrue(multiJSON.valid)
        XCTAssertEqual(multiJSON.verdict, .pass)
        XCTAssertEqual(multiJSON.low, 3)

        let passSummary = SwarmCouncilEvaluator.evaluate(lanes: [passLane, multiJSON])
        XCTAssertTrue(passSummary.passed)
        XCTAssertEqual(passSummary.verdict, .pass)
        XCTAssertEqual(passSummary.totalLow, 4)

        let failSummary = SwarmCouncilEvaluator.evaluate(lanes: [passLane, proseTrick])
        XCTAssertFalse(failSummary.passed)
        XCTAssertEqual(failSummary.verdict, .fail)
        XCTAssertEqual(failSummary.totalCritical, 1)
    }

    func testStarterTemplatesAndPortableSwarmSpecRoundTrip() throws {
        let agent = AgentDefinition(name: "Reviewer", instructions: "Review carefully.", target: .network)
        for tpl in SwarmStarterTemplate.allCases {
            let def = tpl.makeDefinition(defaultAgentID: agent.id, defaultWorkspacePath: "/tmp")
            try def.validate()
            let portable = SwarmSpecPortable.from(definition: def, agentsLookup: [agent.id: agent])
            let json = try portable.encodePrettyJSON()
            let decoded = try JSONDecoder().decode(SwarmSpecPortable.self, from: Data(json.utf8))
            XCTAssertEqual(decoded, portable)
            XCTAssertEqual(decoded.schemaVersion, "malibu.swarms.v1")
        }
    }

    func testFlowSwarmRunnerStageOrderAttributionAndCouncilVerdict() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-phase3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SwarmStore(directory: tempDir)
        let agent = AgentDefinition(name: "Worker", instructions: "Help.", target: .network)
        let swarm = SwarmDefinition(
            name: "Flow + Council Test",
            topology: .flow,
            seats: [
                SwarmSeatDefinition(seatID: "research", agentID: agent.id),
                SwarmSeatDefinition(seatID: "review", agentID: agent.id),
            ],
            maxConcurrency: 2,
            flowExpression: "research -> review",
            councilEnabled: true
        )

        var promptsBySeat: [String: String] = [:]
        let runner = SwarmRunner(
            store: store,
            executeSeat: { _, prompt, _, _, seatID in
                promptsBySeat[seatID] = prompt
                if seatID == "research" {
                    return "Agent: research-facts-xyz\nVERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)"
                }
                return "Agent: review-complete\nVERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)"
            },
            fetchUsage: { swarmID in
                SwarmUsageRollup(
                    swarmID: swarmID,
                    requests: 2,
                    completedRequests: 2,
                    failedRequests: 0,
                    seatCount: 2,
                    promptTokens: 100,
                    uncachedPromptTokens: 40,
                    cachedPromptTokens: 60,
                    completionTokens: 30,
                    totalTokens: 130,
                    completeTotalTokens: 130,
                    cacheHitRatio: 0.6,
                    usageComplete: true,
                    seats: []
                )
            }
        )

        runner.start(swarm: swarm, agents: [agent], goal: "Audit module")
        for _ in 0 ..< 100 where runner.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(runner.isRunning)
        XCTAssertTrue(promptsBySeat["review"]?.contains("[research (worker)]:") == true)
        XCTAssertTrue(promptsBySeat["review"]?.contains("research-facts-xyz") == true)
        XCTAssertEqual(runner.councilSummary?.passed, true)
        XCTAssertEqual(runner.councilSummary?.verdict, SwarmCouncilVerdictKind.pass)
        XCTAssertEqual(runner.councilSummary?.passedLanes, 2)
    }
}
