import Darwin
import Foundation
import XCTest
@testable import Malibu

@MainActor
final class SwarmPhase2Tests: XCTestCase {
    func testLegionAndCLIHarnessValidationAndPhase1DecodeCompatibility() throws {
        // Phase 1 JSON without runtime/workspacePath/gradeCommand decodes cleanly as namedAgent.
        let phase1JSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy Panel",
          "topology": "panel",
          "seats": [
            {
              "id": "22222222-2222-2222-2222-222222222222",
              "seatID": "seat-1",
              "agentID": "33333333-3333-3333-3333-333333333333",
              "isLead": false,
              "underTest": true,
              "preapprovedTools": []
            }
          ],
          "maxConcurrency": 2
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SwarmDefinition.self, from: phase1JSON)
        XCTAssertEqual(decoded.seats.first?.runtime, .namedAgent)
        XCTAssertNoThrow(try decoded.validate())

        // Legion requires workspacePath.
        var legion = SwarmDefinition(
            name: "Coding Legion",
            topology: .legion,
            seats: [
                SwarmSeatDefinition(seatID: "cand-1", runtime: .cliHarness, cliHarness: TerminalHarness.claudeCode.rawValue, underTest: true),
            ],
            maxConcurrency: 2,
            workspacePath: nil,
            gradeCommand: "swift test"
        )
        XCTAssertThrowsError(try legion.validate())

        legion.workspacePath = "/tmp/repo"
        XCTAssertNoThrow(try legion.validate())

        // Unsupported CLI harness (e.g. shell) rejected.
        legion.seats[0].cliHarness = TerminalHarness.shell.rawValue
        XCTAssertThrowsError(try legion.validate())
    }

    func testLegionGraderParsesScoresRejectsNonFiniteAndBreaksTiesByOrder() {
        XCTAssertEqual(SwarmLegionGrader.parseScore(from: "ok\nSCORE=42.5\n"), 42.5)
        XCTAssertEqual(SwarmLegionGrader.parseScore(from: "{\"score\": 18.25}\n"), 18.25)
        XCTAssertNil(SwarmLegionGrader.parseScore(from: "{\"score\": true}\n"))
        XCTAssertNil(SwarmLegionGrader.parseScore(from: "SCORE=nan\n"))
        XCTAssertNil(SwarmLegionGrader.parseScore(from: "SCORE=inf\n"))

        let g1 = SwarmGradeResult(seatID: "cand-1", passed: true, exitCode: 0, score: 10.0, output: "", durationSeconds: 1, diff: "d1")
        let g2 = SwarmGradeResult(seatID: "cand-2", passed: true, exitCode: 0, score: 10.0, output: "", durationSeconds: 1, diff: "d2")
        let g3 = SwarmGradeResult(seatID: "cand-3", passed: true, exitCode: 0, score: 99.0, output: "", durationSeconds: 1, diff: "d3")
        // cand-3 is supporting (underTest: false), so tie between cand-1 and cand-2 breaks to cand-1.
        let winner = SwarmLegionGrader.selectWinner(candidates: [
            ("cand-1", .succeeded, true, g1),
            ("cand-2", .succeeded, true, g2),
            ("cand-3", .succeeded, false, g3),
        ])
        XCTAssertEqual(winner, "cand-1")
    }

    func testLegionEndToEndIsolatedWorktreesGradingAndDiffApply() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-legion-e2e-\(UUID().uuidString)", isDirectory: true)
        let repoDir = tmp.appendingPathComponent("repo", isDirectory: true)
        let storeDir = tmp.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Initialize a real git repo with one committed file.
        _ = try await SwarmSubprocessRunner.run(executablePath: "/usr/bin/git", arguments: ["-C", repoDir.path, "init"], workingDirectory: nil, timeoutSeconds: 10)
        _ = try await SwarmSubprocessRunner.run(executablePath: "/usr/bin/git", arguments: ["-C", repoDir.path, "config", "user.email", "test@malibu.local"], workingDirectory: nil, timeoutSeconds: 10)
        _ = try await SwarmSubprocessRunner.run(executablePath: "/usr/bin/git", arguments: ["-C", repoDir.path, "config", "user.name", "Malibu Test"], workingDirectory: nil, timeoutSeconds: 10)
        let targetFile = repoDir.appendingPathComponent("hello.txt")
        try "base\n".write(to: targetFile, atomically: true, encoding: .utf8)
        _ = try await SwarmSubprocessRunner.run(executablePath: "/usr/bin/git", arguments: ["-C", repoDir.path, "add", "hello.txt"], workingDirectory: nil, timeoutSeconds: 10)
        _ = try await SwarmSubprocessRunner.run(executablePath: "/usr/bin/git", arguments: ["-C", repoDir.path, "commit", "-m", "init"], workingDirectory: nil, timeoutSeconds: 10)

        let store = SwarmStore(directory: storeDir)
        let swarm = SwarmDefinition(
            name: "Legion E2E",
            topology: .legion,
            seats: [
                SwarmSeatDefinition(seatID: "cand-1", runtime: .cliHarness, cliHarness: TerminalHarness.claudeCode.rawValue, underTest: true),
                SwarmSeatDefinition(seatID: "cand-2", runtime: .cliHarness, cliHarness: TerminalHarness.codex.rawValue, underTest: true),
            ],
            maxConcurrency: 2,
            workspacePath: repoDir.path,
            gradeCommand: "if grep -q v2 hello.txt; then echo SCORE=25; else echo SCORE=10; fi"
        )

        let runner = SwarmRunner(
            store: store,
            executeCLISeat: { _, _, _, worktreeURL, _, seatID in
                let file = worktreeURL.appendingPathComponent("hello.txt")
                let content = seatID == "cand-2" ? "v2\n" : "v1\n"
                try content.write(to: file, atomically: true, encoding: .utf8)
                if seatID == "cand-2" {
                    // Create a brand-new untracked file to verify git add -N captures it.
                    let newFile = worktreeURL.appendingPathComponent("created.txt")
                    try "new file\n".write(to: newFile, atomically: true, encoding: .utf8)
                }
                return "edited \(seatID)"
            },
            fetchUsage: { swarmID in
                SwarmUsageRollup(
                    swarmID: swarmID, requests: 2, completedRequests: 2, failedRequests: 0,
                    seatCount: 2, promptTokens: 200, uncachedPromptTokens: 100, cachedPromptTokens: 100,
                    completionTokens: 40, totalTokens: 240, completeTotalTokens: 240,
                    cacheHitRatio: 0.5, usageComplete: true, seats: []
                )
            }
        )

        runner.start(swarm: swarm, agents: [], goal: "Update hello.txt")
        while runner.isRunning {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(runner.winnerSeatID, "cand-2")
        // Original repo must remain untouched until user clicks Apply.
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "base\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("created.txt").path))

        try await runner.applyWinningDiff(seatID: "cand-2")
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "v2\n")
        XCTAssertEqual(try String(contentsOf: repoDir.appendingPathComponent("created.txt"), encoding: .utf8), "new file\n")

        // Re-applying the same diff must fail cleanly with applyConflict.
        do {
            try await runner.applyWinningDiff(seatID: "cand-2")
            XCTFail("expected applyConflict on duplicate apply")
        } catch let err as SwarmWorktreeError {
            if case .applyConflict = err { /* expected */ } else { XCTFail("unexpected error: \(err)") }
        }
    }

    func testSubprocessRunnerPropagatesCancellationAndEnforcesTimeout() async throws {
        // Cancellation reaps child promptly and throws CancellationError.
        let started = Date()
        let task = Task {
            try await SwarmSubprocessRunner.run(
                executablePath: "/bin/sleep",
                arguments: ["30"],
                workingDirectory: nil,
                timeoutSeconds: 30
            )
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(started), 4.0)
        }

        // Timeout returns exitCode 124.
        let timed = try await SwarmSubprocessRunner.run(
            executablePath: "/bin/sleep",
            arguments: ["10"],
            workingDirectory: nil,
            timeoutSeconds: 1.0
        )
        XCTAssertEqual(timed.exitCode, 124)
    }

    func testATIFv2ExportRedactsSecretsAndWritesAtomic0600() throws {
        let seatID = UUID()
        let state = SwarmSeatRunState(
            id: seatID, seatID: "cand-1", agentName: "Codex bearer secret_token_12345",
            target: .network, underTest: true, isLead: false, status: .succeeded
        )
        let event = SwarmBoardEvent(
            seq: 1, timestamp: Date(), type: "seat_end", swarmID: "malibu-atif1",
            seatID: "cand-1", message: "used key mp_supersecretkey99 and sk-live1234567890"
        )
        let grade = SwarmGradeResult(seatID: "cand-1", passed: true, exitCode: 0, score: 99.5, output: "ok", durationSeconds: 1.2, diff: "")
        let seatUsage = SwarmSeatUsageRollup(
            seatID: "cand-1", requests: 1, completedRequests: 1, failedRequests: 0,
            promptTokens: 100, uncachedPromptTokens: 40, cachedPromptTokens: 60,
            completionTokens: 20, totalTokens: 120, completeTotalTokens: 120,
            cacheHitRatio: 0.6, usageComplete: true, models: ["qwen3-coder"], receiptIDs: ["rcpt_abc"]
        )
        let rollup = SwarmUsageRollup(
            swarmID: "malibu-atif1", requests: 1, completedRequests: 1, failedRequests: 0,
            seatCount: 1, promptTokens: 100, uncachedPromptTokens: 40, cachedPromptTokens: 60,
            completionTokens: 20, totalTokens: 120, completeTotalTokens: 120,
            cacheHitRatio: 0.6, usageComplete: true, seats: [seatUsage]
        )

        let data = try SwarmATIFExport.encode(
            swarmID: "malibu-atif1",
            swarmName: "Audit Swarm",
            topology: .legion,
            seatStates: [state],
            boardEvents: [event],
            gradeResults: [seatID: grade],
            winnerSeatID: "cand-1",
            usageRollup: rollup
        )
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("secret_token_12345"))
        XCTAssertFalse(text.contains("mp_supersecretkey99"))
        XCTAssertFalse(text.contains("sk-live1234567890"))
        XCTAssertTrue(text.contains("[REDACTED]"))
        XCTAssertTrue(text.contains("\"schema_version\":\"2.0\""))
        XCTAssertTrue(text.contains("\"rcpt_abc\""))
        XCTAssertTrue(text.contains("\"winner_seat_id\":\"cand-1\""))

        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 5) // meta, session, 1 trajectory, 1 step, 1 extension
        for line in lines {
            _ = try JSONSerialization.jsonObject(with: Data(line.utf8))
        }

        // Verify atomic 0600 export write.
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("malibu-atif-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }
        let dest = outDir.appendingPathComponent("run.atif.jsonl")
        try SwarmATIFExport.write(data, to: dest)
        var st = stat()
        XCTAssertEqual(lstat(dest.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }
}
