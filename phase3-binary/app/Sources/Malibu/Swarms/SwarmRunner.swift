import Combine
import Foundation

/// Runs a multi-seat Panel or Team swarm over Malibu's existing Named Agents
/// (`AgentSession` + `AgentModelTransport`) with X-Malibu-Swarm-Id / X-Malibu-Seat-Id
/// co-routing, `underTest` supporting-seat cancellation, and fail-closed usage rollup.
@MainActor
final class SwarmRunner: ObservableObject {
    typealias SeatExecutor = @MainActor (
        _ agent: AgentDefinition,
        _ prompt: String,
        _ preapprovedTools: Set<String>,
        _ swarmID: String,
        _ seatID: String
    ) async throws -> String

    typealias UsageFetcher = @Sendable (_ swarmID: String) async throws -> SwarmUsageRollup

    @Published private(set) var isRunning = false
    @Published private(set) var activeSwarmID: String?
    @Published private(set) var activeDefinitionID: UUID?
    @Published private(set) var seatStates: [SwarmSeatRunState] = []
    @Published private(set) var boardEvents: [SwarmBoardEvent] = []
    @Published private(set) var finalSynthesis: String?
    @Published private(set) var usageRollup: SwarmUsageRollup?
    @Published private(set) var usageNotice: String?
    @Published private(set) var notice: String?

    private let store: SwarmStore
    private let executeSeat: SeatExecutor
    private let fetchUsage: UsageFetcher
    private var runTask: Task<Void, Never>?
    private var activeSessions: [UUID: AgentSession] = [:]
    private var activeSeatTasks: [UUID: Task<Void, Never>] = [:]
    private var eventSeq = 0

    init(
        store: SwarmStore,
        executeSeat: SeatExecutor? = nil,
        fetchUsage: UsageFetcher? = nil
    ) {
        self.store = store
        self.fetchUsage = fetchUsage ?? { swarmID in
            let key = try ConnectedBuyerKeychain.read()
            return try await ConnectedGatewayClient().swarmUsage(swarmID: swarmID, key: key)
        }
        if let executeSeat {
            self.executeSeat = executeSeat
        } else {
            self.executeSeat = { agent, prompt, preapprovedTools, swarmID, seatID in
                let transport = AgentModelTransport(swarmContext: (swarmID: swarmID, seatID: seatID))
                let session = AgentSession(transport: transport)
                return try await session.run(agent: agent, prompt: prompt, preapprovedTools: preapprovedTools)
            }
        }
    }

    func start(swarm: SwarmDefinition, agents: [AgentDefinition], goal: String) {
        guard !isRunning else { return }
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedGoal.isEmpty, trimmedGoal.utf8.count <= ChatStore.maxPromptBytes else {
            notice = "Enter a goal prompt within the size limit."
            return
        }
        do {
            try swarm.validate()
        } catch {
            notice = error.localizedDescription
            return
        }

        let agentByID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        var resolved: [(SwarmSeatDefinition, AgentDefinition)] = []
        for seat in swarm.seats {
            guard let agent = agentByID[seat.agentID] else {
                notice = "Seat \"\(seat.seatID)\" references a deleted agent. Edit the swarm to fix it."
                return
            }
            resolved.append((seat, agent))
        }

        let swarmRunID = SwarmTagValidation.makeRunID()
        activeSwarmID = swarmRunID
        activeDefinitionID = swarm.id
        isRunning = true
        notice = nil
        finalSynthesis = nil
        usageRollup = nil
        usageNotice = nil
        boardEvents = []
        eventSeq = 0
        seatStates = resolved.map { seat, agent in
            SwarmSeatRunState(
                id: seat.id,
                seatID: seat.seatID,
                agentName: agent.name,
                target: agent.target,
                underTest: seat.underTest,
                isLead: seat.isLead
            )
        }

        recordEvent(type: "swarm_start", swarmID: swarmRunID, seatID: nil,
                    message: "Started \(swarm.topology.title) swarm \"\(swarm.name)\" with \(resolved.count) seats.")

        runTask = Task { [weak self] in
            guard let self else { return }
            await self.executeRun(swarm: swarm, resolved: resolved, swarmRunID: swarmRunID, goal: trimmedGoal)
        }
    }

    func stopAll() {
        runTask?.cancel()
        for task in activeSeatTasks.values { task.cancel() }
        activeSeatTasks.removeAll()
        for session in activeSessions.values { session.cancel() }
        activeSessions.removeAll()
        for idx in seatStates.indices where seatStates[idx].status == .queued || seatStates[idx].status == .running {
            seatStates[idx].status = .cancelled
            seatStates[idx].endedAt = Date()
        }
        if isRunning, let swarmID = activeSwarmID {
            recordEvent(type: "swarm_end", swarmID: swarmID, seatID: nil, message: "Swarm stopped by user.")
        }
        isRunning = false
        notice = "Stopped."
    }

    private func executeRun(
        swarm: SwarmDefinition,
        resolved: [(SwarmSeatDefinition, AgentDefinition)],
        swarmRunID: String,
        goal: String
    ) async {
        defer {
            activeSeatTasks.removeAll()
            activeSessions.removeAll()
            isRunning = false
            runTask = nil
        }

        switch swarm.topology {
        case .panel:
            await runConcurrentSeats(
                resolved,
                swarmRunID: swarmRunID,
                maxConcurrency: swarm.maxConcurrency,
                promptBuilder: { _, _ in goal }
            )
        case .team:
            guard let leadPair = resolved.first(where: { $0.0.isLead }) else {
                notice = "Team swarm requires one lead seat."
                return
            }
            let workers = resolved.filter { !$0.0.isLead }
            let workerList = workers.map { "- \($0.0.seatID) (\($0.1.name))" }.joined(separator: "\n")
            let planPrompt = """
            You are the lead seat (\(leadPair.0.seatID)) coordinating a Team swarm.
            Goal:
            \(goal)

            Worker seats:
            \(workerList)

            Write a concise plan assigning concrete responsibilities to each worker seat.
            """
            let plan = await runSingleSeat(leadPair.0, agent: leadPair.1, swarmRunID: swarmRunID, prompt: planPrompt)
            guard !Task.isCancelled, let plan else {
                await finalizeAccounting(resolved: resolved, swarmRunID: swarmRunID)
                return
            }
            recordEvent(type: "board_post", swarmID: swarmRunID, seatID: leadPair.0.seatID,
                        message: "Lead posted plan to board (\(plan.count) chars).")

            await runConcurrentSeats(
                workers,
                swarmRunID: swarmRunID,
                maxConcurrency: swarm.maxConcurrency,
                promptBuilder: { seat, _ in
                    """
                    You are worker seat "\(seat.seatID)" in a Team swarm.
                    Goal:
                    \(goal)

                    Lead's plan from the shared board:
                    \(plan)

                    Complete your assigned part concisely and factually.
                    """
                }
            )
            guard !Task.isCancelled else {
                await finalizeAccounting(resolved: resolved, swarmRunID: swarmRunID)
                return
            }

            let workerDigest = seatStates
                .filter { !$0.isLead }
                .map { state in
                    "### Seat \(state.seatID) (\(state.status.label))\n\(state.transcript.isEmpty ? (state.error ?? "(no output)") : state.transcript)"
                }
                .joined(separator: "\n\n")
            let synthPrompt = """
            You are the lead seat (\(leadPair.0.seatID)). Synthesize the final answer for the goal using the worker reports from the shared board.

            Goal:
            \(goal)

            Worker reports:
            \(workerDigest)
            """
            if let synthesis = await runSingleSeat(leadPair.0, agent: leadPair.1, swarmRunID: swarmRunID, prompt: synthPrompt) {
                finalSynthesis = synthesis
                recordEvent(type: "board_post", swarmID: swarmRunID, seatID: leadPair.0.seatID,
                            message: "Lead published final synthesis.")
            }
        }

        await finalizeAccounting(resolved: resolved, swarmRunID: swarmRunID)
        recordEvent(type: "swarm_end", swarmID: swarmRunID, seatID: nil, message: "Swarm run finished.")
    }

    private func runSingleSeat(
        _ seat: SwarmSeatDefinition,
        agent: AgentDefinition,
        swarmRunID: String,
        prompt: String
    ) async -> String? {
        updateSeat(seat.id) {
            $0.status = .running
            $0.startedAt = $0.startedAt ?? Date()
            $0.error = nil
        }
        recordEvent(type: "seat_start", swarmID: swarmRunID, seatID: seat.seatID,
                    message: "Seat \(seat.seatID) started (\(agent.target.title)).")
        do {
            let output = try await executeSeat(agent, prompt, seat.preapprovedTools, swarmRunID, seat.seatID)
            updateSeat(seat.id) {
                $0.status = .succeeded
                $0.transcript = output
                $0.endedAt = Date()
            }
            recordEvent(type: "seat_end", swarmID: swarmRunID, seatID: seat.seatID,
                        message: "Seat \(seat.seatID) completed.")
            return output
        } catch is CancellationError {
            updateSeat(seat.id) {
                $0.status = .cancelled
                $0.endedAt = Date()
            }
            recordEvent(type: "seat_end", swarmID: swarmRunID, seatID: seat.seatID,
                        message: "Seat \(seat.seatID) stopped.")
            return nil
        } catch let failure as ChatFailure where failure == .preempted {
            updateSeat(seat.id) {
                $0.status = .preempted
                $0.error = failure.localizedDescription
                $0.endedAt = Date()
            }
            recordEvent(type: "seat_end", swarmID: swarmRunID, seatID: seat.seatID,
                        message: "Seat \(seat.seatID) preempted for a paying customer.")
            return nil
        } catch {
            let msg = AgentSession.failureText(error)
            updateSeat(seat.id) {
                $0.status = .failed
                $0.error = msg
                $0.endedAt = Date()
            }
            recordEvent(type: "seat_end", swarmID: swarmRunID, seatID: seat.seatID,
                        message: "Seat \(seat.seatID) failed: \(msg)")
            return nil
        }
    }

    /// Runs seats concurrently up to `maxConcurrency`. Once every `underTest` seat
    /// completes, any still-running supporting (`underTest == false`) seats are
    /// cancelled cleanly (harbor-multiagent lifecycle).
    private func runConcurrentSeats(
        _ pairs: [(SwarmSeatDefinition, AgentDefinition)],
        swarmRunID: String,
        maxConcurrency: Int,
        promptBuilder: @escaping (SwarmSeatDefinition, AgentDefinition) -> String
    ) async {
        let primaryIDs = Set(pairs.filter { $0.0.underTest }.map { $0.0.id })
        var completedPrimaryIDs = Set<UUID>()
        var queue = pairs
        var runningTasks: [UUID: Task<Void, Never>] = [:]

        func launchNextIfPossible() {
            while runningTasks.count < maxConcurrency, !queue.isEmpty, !Task.isCancelled {
                let (seat, agent) = queue.removeFirst()
                let prompt = promptBuilder(seat, agent)
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    _ = await self.runSingleSeat(seat, agent: agent, swarmRunID: swarmRunID, prompt: prompt)
                }
                runningTasks[seat.id] = task
                activeSeatTasks[seat.id] = task
            }
        }

        launchNextIfPossible()

        while !runningTasks.isEmpty {
            if Task.isCancelled {
                for task in runningTasks.values { task.cancel() }
                break
            }
            var finishedIDs: [UUID] = []
            for (seatID, _) in runningTasks {
                if let state = seatStates.first(where: { $0.id == seatID }),
                   state.status != .queued && state.status != .running {
                    finishedIDs.append(seatID)
                }
            }
            for finishedID in finishedIDs {
                if let task = runningTasks.removeValue(forKey: finishedID) {
                    _ = await task.value
                }
                activeSeatTasks.removeValue(forKey: finishedID)
                if primaryIDs.contains(finishedID) {
                    completedPrimaryIDs.insert(finishedID)
                }
            }
            // If all primary (underTest) seats are done, cancel remaining supporting seats.
            if !primaryIDs.isEmpty && completedPrimaryIDs == primaryIDs {
                queue.removeAll()
                for (seatID, task) in runningTasks {
                    task.cancel()
                    _ = await task.value
                    activeSeatTasks.removeValue(forKey: seatID)
                    updateSeat(seatID) {
                        if $0.status == .queued || $0.status == .running {
                            $0.status = .cancelled
                            $0.endedAt = Date()
                        }
                    }
                }
                runningTasks.removeAll()
                break
            }
            launchNextIfPossible()
            if !runningTasks.isEmpty {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private func finalizeAccounting(resolved: [(SwarmSeatDefinition, AgentDefinition)], swarmRunID: String) async {
        let hasNetworkSeat = resolved.contains { $0.1.target == .network }
        guard hasNetworkSeat else {
            usageNotice = "All seats ran on This Mac (local work, never earnings)."
            return
        }
        do {
            let rollup = try await fetchUsage(swarmRunID)
            usageRollup = rollup
            if !rollup.usageComplete {
                usageNotice = "Incomplete usage: one or more network seats did not finish with verified usage."
            }
        } catch {
            usageRollup = nil
            usageNotice = "Network usage rollup unavailable."
        }
    }

    private func updateSeat(_ id: UUID, mutate: (inout SwarmSeatRunState) -> Void) {
        guard let idx = seatStates.firstIndex(where: { $0.id == id }) else { return }
        mutate(&seatStates[idx])
    }

    private func recordEvent(type: String, swarmID: String, seatID: String?, message: String) {
        eventSeq += 1
        let event = SwarmBoardEvent(
            seq: eventSeq,
            timestamp: Date(),
            type: type,
            swarmID: swarmID,
            seatID: seatID,
            message: message
        )
        boardEvents.append(event)
        store.appendBoardEvent(event)
    }
}
