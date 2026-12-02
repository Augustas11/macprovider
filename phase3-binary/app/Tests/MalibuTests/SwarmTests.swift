import Foundation
import XCTest
@testable import Malibu

@MainActor
final class SwarmTests: XCTestCase {
    func testSwarmDefinitionValidationEnforcesBoundsAndTopology() {
        let agentA = UUID()
        let agentB = UUID()

        var validPanel = SwarmDefinition(
            name: "4-Lane Audit",
            topology: .panel,
            seats: [
                SwarmSeatDefinition(seatID: "code", agentID: agentA, underTest: true),
                SwarmSeatDefinition(seatID: "security", agentID: agentB, underTest: true),
            ],
            maxConcurrency: 2
        )
        XCTAssertNoThrow(try validPanel.validate())

        // Duplicate seatIDs rejected.
        validPanel.seats[1].seatID = "code"
        XCTAssertThrowsError(try validPanel.validate())

        // Invalid seatID characters rejected.
        validPanel.seats[1].seatID = "bad seat/id"
        XCTAssertThrowsError(try validPanel.validate())

        // Team topology requires exactly one lead and at least one worker.
        let invalidTeam = SwarmDefinition(
            name: "Team missing lead",
            topology: .team,
            seats: [
                SwarmSeatDefinition(seatID: "w1", agentID: agentA, isLead: false, underTest: true),
                SwarmSeatDefinition(seatID: "w2", agentID: agentB, isLead: false, underTest: true),
            ],
            maxConcurrency: 2
        )
        XCTAssertThrowsError(try invalidTeam.validate())

        let validTeam = SwarmDefinition(
            name: "Lead + Workers",
            topology: .team,
            seats: [
                SwarmSeatDefinition(seatID: "lead", agentID: agentA, isLead: true, underTest: true),
                SwarmSeatDefinition(seatID: "worker-1", agentID: agentB, isLead: false, underTest: true),
            ],
            maxConcurrency: 2
        )
        XCTAssertNoThrow(try validTeam.validate())
    }

    func testSwarmStorePersistsWithRestrictedPermissionsAndReloads() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-swarm-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SwarmStore(directory: dir)
        let def = SwarmDefinition(
            name: "Review Panel",
            topology: .panel,
            seats: [SwarmSeatDefinition(seatID: "reviewer-1", agentID: UUID(), underTest: true)],
            maxConcurrency: 2
        )
        try store.save(def)
        XCTAssertEqual(store.swarms, [def])

        let reloaded = SwarmStore(directory: dir)
        XCTAssertEqual(reloaded.swarms, [def])

        store.appendBoardEvent(SwarmBoardEvent(
            seq: 1, timestamp: Date(), type: "swarm_start",
            swarmID: "malibu-test1234", seatID: nil, message: "started"
        ))
        let logFile = dir.appendingPathComponent("runs/malibu-test1234.atif-e.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logFile.path))
    }

    func testSwarmUsageRollupDecodeCompleteAndFailClosed() throws {
        let completeJSON = """
        {
          "swarm_id": "malibu-abc123",
          "account_id": "acct_1",
          "requests": 2,
          "completed_requests": 2,
          "failed_requests": 0,
          "seat_count": 2,
          "prompt_tokens": 200,
          "uncached_prompt_tokens": 120,
          "cached_prompt_tokens": 80,
          "completion_tokens": 50,
          "total_tokens": 250,
          "complete_total_tokens": 250,
          "cache_hit_ratio": 0.4,
          "usage_complete": true,
          "seats": []
        }
        """.data(using: .utf8)!

        let complete = try SwarmUsageRollup.decode(completeJSON)
        XCTAssertTrue(complete.usageComplete)
        XCTAssertEqual(complete.completeTotalTokens, 250)
        XCTAssertEqual(complete.cachedPromptTokens, 80)

        let incompleteJSON = """
        {
          "swarm_id": "malibu-abc123",
          "account_id": "acct_1",
          "requests": 2,
          "completed_requests": 1,
          "failed_requests": 1,
          "seat_count": 2,
          "prompt_tokens": 100,
          "uncached_prompt_tokens": 100,
          "cached_prompt_tokens": 0,
          "completion_tokens": 25,
          "total_tokens": 125,
          "complete_total_tokens": null,
          "cache_hit_ratio": 0.0,
          "usage_complete": false,
          "seats": []
        }
        """.data(using: .utf8)!

        let incomplete = try SwarmUsageRollup.decode(incompleteJSON)
        XCTAssertFalse(incomplete.usageComplete)
        XCTAssertNil(incomplete.completeTotalTokens)
    }

    func testSwarmRunnerPanelCancelsSupportingSeatWhenPrimaryFinishes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-swarm-runner-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SwarmStore(directory: dir)
        let primaryAgent = AgentDefinition(name: "Primary", instructions: "p", target: .thisMac)
        let supportAgent = AgentDefinition(name: "Support", instructions: "s", target: .thisMac)
        let swarm = SwarmDefinition(
            name: "Panel Test",
            topology: .panel,
            seats: [
                SwarmSeatDefinition(seatID: "primary-1", agentID: primaryAgent.id, underTest: true),
                SwarmSeatDefinition(seatID: "support-1", agentID: supportAgent.id, underTest: false),
            ],
            maxConcurrency: 2
        )

        let runner = SwarmRunner(
            store: store,
            executeSeat: { _, _, _, _, seatID in
                if seatID == "support-1" {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return "late support output"
                }
                return "primary verdict"
            },
            fetchUsage: { _ in
                XCTFail("local-only swarm should not query network usage")
                throw ConnectedAppsError.network
            }
        )

        runner.start(swarm: swarm, agents: [primaryAgent, supportAgent], goal: "Inspect diff")
        while runner.isRunning {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let byID = Dictionary(uniqueKeysWithValues: runner.seatStates.map { ($0.seatID, $0) })
        XCTAssertEqual(byID["primary-1"]?.status, .succeeded)
        XCTAssertEqual(byID["primary-1"]?.transcript, "primary verdict")
        XCTAssertEqual(byID["support-1"]?.status, .cancelled)
    }

    func testSwarmRunnerTeamRunsLeadWorkersAndSynthesisAndFetchesUsage() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-swarm-team-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SwarmStore(directory: dir)
        let leadAgent = AgentDefinition(name: "Lead", instructions: "lead", target: .network, model: "qwen3-coder")
        let workerAgent = AgentDefinition(name: "Worker", instructions: "worker", target: .network, model: "qwen3-coder")
        let swarm = SwarmDefinition(
            name: "Team Test",
            topology: .team,
            seats: [
                SwarmSeatDefinition(seatID: "lead", agentID: leadAgent.id, isLead: true, underTest: true),
                SwarmSeatDefinition(seatID: "worker-1", agentID: workerAgent.id, isLead: false, underTest: true),
            ],
            maxConcurrency: 2
        )

        var seenSeatIDs: [String] = []
        let runner = SwarmRunner(
            store: store,
            executeSeat: { _, prompt, _, swarmID, seatID in
                XCTAssertTrue(SwarmTagValidation.isValid(swarmID))
                seenSeatIDs.append(seatID)
                if seatID == "lead" && prompt.contains("Synthesize") {
                    return "Final team synthesis"
                }
                return "Output from \(seatID)"
            },
            fetchUsage: { swarmID in
                SwarmUsageRollup(
                    swarmID: swarmID, requests: 3, completedRequests: 3, failedRequests: 0,
                    seatCount: 2, promptTokens: 300, uncachedPromptTokens: 120, cachedPromptTokens: 180,
                    completionTokens: 90, totalTokens: 390, completeTotalTokens: 390,
                    cacheHitRatio: 0.6, usageComplete: true, seats: []
                )
            }
        )

        runner.start(swarm: swarm, agents: [leadAgent, workerAgent], goal: "Audit module")
        while runner.isRunning {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(seenSeatIDs, ["lead", "worker-1", "lead"])
        XCTAssertEqual(runner.finalSynthesis, "Final team synthesis")
        XCTAssertEqual(runner.usageRollup?.completeTotalTokens, 390)
        XCTAssertEqual(runner.usageRollup?.cachedPromptTokens, 180)
    }
}
