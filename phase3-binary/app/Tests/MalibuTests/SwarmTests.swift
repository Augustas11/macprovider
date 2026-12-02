import Darwin
import Foundation
import XCTest
@testable import Malibu

@MainActor
final class SwarmTests: XCTestCase {
    func testSwarmTagValidationRejectsDotSegmentsAndInvalidChars() {
        XCTAssertTrue(SwarmTagValidation.isValid("malibu-abc_123.v1"))
        XCTAssertFalse(SwarmTagValidation.isValid(""))
        XCTAssertFalse(SwarmTagValidation.isValid("."))
        XCTAssertFalse(SwarmTagValidation.isValid(".."))
        XCTAssertFalse(SwarmTagValidation.isValid(".hidden"))
        XCTAssertFalse(SwarmTagValidation.isValid("bad/path"))
        XCTAssertFalse(SwarmTagValidation.isValid("bad space"))
        XCTAssertFalse(SwarmTagValidation.isValid(String(repeating: "a", count: 65)))
    }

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

        // Verify 0700 directory and 0600 file POSIX permissions.
        var dirStat = stat()
        XCTAssertEqual(lstat(dir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)
        var fileStat = stat()
        let swarmsFile = dir.appendingPathComponent("swarms.json")
        XCTAssertEqual(lstat(swarmsFile.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & 0o777, 0o600)

        let reloaded = SwarmStore(directory: dir)
        XCTAssertEqual(reloaded.swarms, [def])

        store.appendBoardEvent(SwarmBoardEvent(
            seq: 1, timestamp: Date(), type: "swarm_start",
            swarmID: "malibu-test1234", seatID: nil, message: "started"
        ))
        let logFile = dir.appendingPathComponent("runs/malibu-test1234.atif-e.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logFile.path))
        var logStat = stat()
        XCTAssertEqual(lstat(logFile.path, &logStat), 0)
        XCTAssertEqual(logStat.st_mode & 0o777, 0o600)

        try store.remove(def)
        XCTAssertTrue(store.swarms.isEmpty)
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

        // Contradictory gateway payload (usage_complete: true with failed_requests: 1) must fail closed.
        let contradictoryJSON = """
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
          "complete_total_tokens": 125,
          "cache_hit_ratio": 0.0,
          "usage_complete": true,
          "seats": []
        }
        """.data(using: .utf8)!

        let contradictory = try SwarmUsageRollup.decode(contradictoryJSON)
        XCTAssertFalse(contradictory.usageComplete)
        XCTAssertNil(contradictory.completeTotalTokens)
    }

    func testSwarmRunnerPanelPrioritizesPrimaryAndCancelsQueuedSupportingSeat() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-swarm-runner-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SwarmStore(directory: dir)
        let primaryAgent = AgentDefinition(name: "Primary", instructions: "p", target: .thisMac)
        let supportAgent = AgentDefinition(name: "Support", instructions: "s", target: .thisMac)
        // Put supporting seat FIRST with maxConcurrency = 1; primary must still run first and cancel queued support.
        let swarm = SwarmDefinition(
            name: "Panel Test",
            topology: .panel,
            seats: [
                SwarmSeatDefinition(seatID: "support-1", agentID: supportAgent.id, underTest: false),
                SwarmSeatDefinition(seatID: "primary-1", agentID: primaryAgent.id, underTest: true),
            ],
            maxConcurrency: 1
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

    func testSwarmRunnerStopAllFollowedByStartDoesNotClobberNewRun() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-swarm-restart-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SwarmStore(directory: dir)
        let agent = AgentDefinition(name: "Worker", instructions: "w", target: .thisMac)
        let swarm = SwarmDefinition(
            name: "Restart Test",
            topology: .panel,
            seats: [SwarmSeatDefinition(seatID: "seat-1", agentID: agent.id, underTest: true)],
            maxConcurrency: 1
        )

        var callCount = 0
        let runner = SwarmRunner(
            store: store,
            executeSeat: { _, prompt, _, _, _ in
                callCount += 1
                if callCount == 1 {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    return "stale run 1"
                }
                try await Task.sleep(nanoseconds: 100_000_000)
                return "fresh \(prompt)"
            }
        )

        runner.start(swarm: swarm, agents: [agent], goal: "run-1")
        try await Task.sleep(nanoseconds: 30_000_000)
        runner.stopAll()
        runner.start(swarm: swarm, agents: [agent], goal: "run-2")
        while runner.isRunning {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(runner.seatStates.first?.status, .succeeded)
        XCTAssertEqual(runner.seatStates.first?.transcript, "fresh run-2")
    }

    func testSwarmRunnerTeamBoundsPromptsAndFramesUntrustedBoardData() async throws {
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
        var sawUntrustedTag = false
        let bigGoal = String(repeating: "G", count: 7000)
        let runner = SwarmRunner(
            store: store,
            executeSeat: { _, prompt, _, swarmID, seatID in
                XCTAssertTrue(SwarmTagValidation.isValid(swarmID))
                XCTAssertLessThanOrEqual(prompt.utf8.count, ChatStore.maxPromptBytes)
                if prompt.contains("<untrusted_board_data>") { sawUntrustedTag = true }
                seenSeatIDs.append(seatID)
                if seatID == "lead" && prompt.contains("Synthesize") {
                    return "You: ...\nAgent: Final team synthesis"
                }
                return "You: \(prompt)\nAgent: " + String(repeating: "R", count: 6000)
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

        runner.start(swarm: swarm, agents: [leadAgent, workerAgent], goal: bigGoal)
        while runner.isRunning {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(seenSeatIDs, ["lead", "worker-1", "lead"])
        XCTAssertTrue(sawUntrustedTag)
        XCTAssertEqual(runner.finalSynthesis, "Final team synthesis")
        XCTAssertEqual(runner.usageRollup?.completeTotalTokens, 390)
    }

    func testSwarmRunnerFailsClosedWhenNetworkSeatFailsLocallyPreGateway() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-swarm-pregw-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SwarmStore(directory: dir)
        let netAgent = AgentDefinition(name: "Net", instructions: "n", target: .network, model: "qwen3-coder")
        let swarm = SwarmDefinition(
            name: "PreGW Fail",
            topology: .panel,
            seats: [
                SwarmSeatDefinition(seatID: "ok-seat", agentID: netAgent.id, underTest: true),
                SwarmSeatDefinition(seatID: "bad-seat", agentID: netAgent.id, underTest: true),
            ],
            maxConcurrency: 2
        )

        let runner = SwarmRunner(
            store: store,
            executeSeat: { _, _, _, _, seatID in
                if seatID == "bad-seat" { throw ChatFailure.unsupportedTools }
                return "ok"
            },
            fetchUsage: { swarmID in
                // Gateway only saw ok-seat and returned usage_complete: true.
                SwarmUsageRollup(
                    swarmID: swarmID, requests: 1, completedRequests: 1, failedRequests: 0,
                    seatCount: 1, promptTokens: 100, uncachedPromptTokens: 100, cachedPromptTokens: 0,
                    completionTokens: 20, totalTokens: 120, completeTotalTokens: 120,
                    cacheHitRatio: 0.0, usageComplete: true, seats: []
                )
            }
        )

        runner.start(swarm: swarm, agents: [netAgent], goal: "Test")
        while runner.isRunning {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(runner.usageRollup?.usageComplete, false)
        XCTAssertNil(runner.usageRollup?.completeTotalTokens)
    }
}
