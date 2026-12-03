import Foundation

/// App lifetime ownership keeps schedules running when their screen is closed.
@MainActor
final class AgentTaskRuntime {
    static let shared = AgentTaskRuntime()
    let agents = AgentStore()
    let swarms = SwarmStore()
    lazy var swarmRunner = SwarmRunner(store: swarms)
    let tasks = TaskStore()
    private var taskSession: AgentSession?
    private var taskSwarmRunning = false
    lazy var scheduler = TaskScheduler(store: tasks, blocked: { [weak self] task in
        task.swarmID != nil && self?.swarmRunner.isRunning == true ? "Another swarm is running." : nil
    }, execute: { [weak self] task in
        guard let self else { throw ChatFailure.unavailable }
        if let swarmID = task.swarmID {
            guard let swarm = self.swarms.swarms.first(where: { $0.id == swarmID }) else {
                throw TaskRunFailure.swarm("The selected swarm no longer exists.")
            }
            guard !self.swarmRunner.isRunning else { throw TaskRunFailure.swarm("Another swarm is running.") }
            self.taskSwarmRunning = true
            defer { self.taskSwarmRunning = false }
            return try await self.swarmRunner.runUnattended(
                swarm: swarm, agents: self.agents.agents, goal: task.prompt, preapprovedTools: task.preapprovedTools)
        }
        guard let definition = self.agents.agents.first(where: { $0.id == task.agentID }) else {
            throw ChatFailure.unavailable
        }
        let session = AgentSession(); self.taskSession = session
        defer { self.taskSession = nil }
        do { return try await session.run(agent: definition, prompt: task.prompt, preapprovedTools: task.preapprovedTools) }
        catch {
            let underlying: Error = error as? MCPFailure == .denied ? TaskRunFailure.unapprovedTool : error
            throw TaskExecutionFailure(underlying: underlying, transcript: session.transcript)
        }
    }, partialTranscript: { [weak self] in
        guard let self else { return "" }
        return self.taskSwarmRunning ? self.swarmRunner.seatReport() : self.taskSession?.transcript ?? ""
    }, cancel: { [weak self] in
        self?.taskSession?.cancel()
        if self?.taskSwarmRunning == true { self?.swarmRunner.stopAll() }
    })
    func start() { scheduler.start() }
    func stop() { scheduler.stop(); swarmRunner.stopAll(); taskSession?.cancel(); AgentSession.terminateAll() }
}
