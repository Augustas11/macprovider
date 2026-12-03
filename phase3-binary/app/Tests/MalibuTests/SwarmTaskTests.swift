import Foundation
import XCTest
@testable import Malibu

@MainActor
final class SwarmTaskTests: XCTestCase {
    private struct SeatError: LocalizedError { var errorDescription: String? { "tool refused" } }

    private func runner(_ execute: @escaping SwarmRunner.SeatExecutor) -> SwarmRunner {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-task-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return SwarmRunner(store: SwarmStore(directory: path), executeSeat: execute,
                           fetchUsage: { _ in throw ChatFailure.unavailable })
    }

    private func panel(_ agent: AgentDefinition, seats: Int, concurrency: Int = 8) -> SwarmDefinition {
        SwarmDefinition(name: "Panel", topology: .panel,
                        seats: (1 ... seats).map { SwarmSeatDefinition(seatID: "seat-\($0)", agentID: agent.id, preapprovedTools: ["seat_tool"]) },
                        maxConcurrency: concurrency)
    }

    func testTaskRunReturnsEverySeatAndUsesOnlyTheTasksTools() async throws {
        let agent = AgentDefinition(name: "Worker", target: .network)
        var tools: [Set<String>] = []
        let runner = runner { _, _, approved, _, seatID in
            tools.append(approved)
            return "You: goal\nAgent: answer from \(seatID)"
        }
        let report = try await runner.runUnattended(swarm: panel(agent, seats: 2), agents: [agent], goal: "Review", preapprovedTools: ["task_tool"])
        XCTAssertTrue(report.contains("answer from seat-1") && report.contains("answer from seat-2"))
        XCTAssertEqual(tools, [["task_tool"], ["task_tool"]])
    }

    func testTaskRunReportsTheFailedSeatAndKeepsFinishedWork() async throws {
        let agent = AgentDefinition(name: "Worker", target: .network)
        let runner = runner { _, _, _, _, seatID in
            if seatID == "seat-2" { throw SeatError() }
            return "Agent: finished work"
        }
        do {
            _ = try await runner.runUnattended(swarm: panel(agent, seats: 2), agents: [agent], goal: "Review", preapprovedTools: [])
            XCTFail("A failed seat must fail the task")
        } catch let failure as TaskExecutionFailure {
            XCTAssertEqual(failure.underlying.localizedDescription, "Seat seat-2 failed: tool refused")
            XCTAssertTrue(failure.transcript.contains("finished work"))
        }
    }

    func testTaskRunRefusesLegionAndABusyRunner() async throws {
        let agent = AgentDefinition(name: "Worker", target: .network)
        let runner = runner { _, _, _, _, _ in
            try await Task.sleep(for: .seconds(30))
            return "Agent: late"
        }
        func reason(_ swarm: SwarmDefinition) async -> String? {
            do { _ = try await runner.runUnattended(swarm: swarm, agents: [agent], goal: "Go", preapprovedTools: []); return nil }
            catch { return error.localizedDescription }
        }
        let legion = SwarmStarterTemplate.legionTestDrivenFix.makeDefinition(defaultAgentID: agent.id)
        let legionReason = await reason(legion)
        XCTAssertEqual(legionReason, "Legion swarms cannot run as tasks.")

        runner.start(swarm: panel(agent, seats: 1), agents: [agent], goal: "Manual")
        let busyReason = await reason(panel(agent, seats: 1))
        XCTAssertEqual(busyReason, "Another swarm is running.")
        runner.stopAll()
    }

    func testStoppedTeamIsNotASuccessBecauseItsLeadPlanned() async throws {
        let agent = AgentDefinition(name: "Worker", target: .network)
        let runner = runner { _, _, _, _, seatID in
            if seatID == "lead" { return "Agent: the plan" }
            try await Task.sleep(for: .seconds(30))
            return "Agent: late"
        }
        let team = SwarmDefinition(name: "Team", topology: .team, seats: [
            SwarmSeatDefinition(seatID: "lead", agentID: agent.id, isLead: true, underTest: true),
            SwarmSeatDefinition(seatID: "worker", agentID: agent.id, underTest: false),
        ])
        let run = Task { try await runner.runUnattended(swarm: team, agents: [agent], goal: "Go", preapprovedTools: []) }
        while !runner.seatStates.contains(where: { $0.seatID == "worker" && $0.status == .running }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        runner.stopAll()
        do { _ = try await run.value; XCTFail("A stopped run must not succeed") }
        catch let failure as TaskExecutionFailure { XCTAssertTrue(failure.underlying is CancellationError) }
    }

    func testReportKeepsTheAnswerAfterLongToolOutput() async throws {
        let agent = AgentDefinition(name: "Worker", target: .thisMac)
        let runner = runner { _, _, _, _, _ in
            "You: go\nAgent: reading\n" + String(repeating: "tool output ", count: 10_000) + "\nAgent: the final answer"
        }
        let report = try await runner.runUnattended(swarm: panel(agent, seats: 1), agents: [agent], goal: "Go", preapprovedTools: [])
        XCTAssertTrue(report.contains("the final answer"))
    }

    func testADueTaskWaitsWhileBlocked() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-wait-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var task = ScheduledTask(agentID: UUID())
        task.name = "Once"; task.prompt = "Go"; task.enabled = true
        task.schedule.kind = .once; task.schedule.date = now.addingTimeInterval(-1)
        let store = TaskStore(directory: path, clock: { now.addingTimeInterval(-60) })
        try store.save(task)
        var busy = true, runs = 0
        let scheduler = TaskScheduler(store: store, clock: { now }, blocked: { _ in busy ? "Another swarm is running." : nil },
                                      execute: { _ in runs += 1; return "done" })
        scheduler.tick()
        XCTAssertNil(scheduler.runningTaskID)
        XCTAssertEqual(store.tasks.first?.enabled, true)
        busy = false
        scheduler.tick()
        while scheduler.runningTaskID != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(runs, 1)
    }

    func testReportFitsTheStoredTranscript() async throws {
        let agent = AgentDefinition(name: "Worker", target: .thisMac)
        let runner = runner { _, _, _, _, _ in "Agent: " + String(repeating: "é", count: 60_000) }
        let goal = String(repeating: "g", count: ChatStore.maxPromptBytes)
        let report = try await runner.runUnattended(swarm: panel(agent, seats: 8), agents: [agent], goal: goal, preapprovedTools: [])
        XCTAssertLessThanOrEqual(report.utf8.count + goal.utf8.count + 64, TaskStore.transcriptByteLimit)
    }

    func testNetworkSeatsStayWithinTheAccountLimit() async throws {
        for (target, expected) in [(AgentModelTarget.network, SwarmRunner.maxConcurrentNetworkSeats), (.thisMac, 8)] {
            let agent = AgentDefinition(name: "Worker", target: target)
            var running = 0, peak = 0
            let runner = runner { _, _, _, _, _ in
                running += 1; peak = max(peak, running)
                try await Task.sleep(for: .milliseconds(80))
                running -= 1
                return "Agent: done"
            }
            _ = try await runner.runUnattended(swarm: panel(agent, seats: 8), agents: [agent], goal: "Go", preapprovedTools: [])
            XCTAssertEqual(peak, expected, "\(target)")
        }
    }

    func testTasksSavedBeforeSwarmsStillLoad() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ScheduledTask(agentID: UUID()))) as? [String: Any])
        object.removeValue(forKey: "swarmID")
        XCTAssertNil(try JSONDecoder().decode(ScheduledTask.self, from: JSONSerialization.data(withJSONObject: object)).swarmID)
    }
}
