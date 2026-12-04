import Foundation

struct SwarmHostedExportError: Error, LocalizedError, Equatable, Sendable {
    let reason: String

    var errorDescription: String? { "The hosted Swarms API cannot run this swarm. \(reason)" }
}

/// Body of `POST /v1/swarm/completions`, as `swarmCompletionRequest` in the gateway reads it.
/// `test/fixtures/swarm-hosted-requests.json` pins the format.
struct SwarmHostedRequest: Encodable, Equatable, Sendable {
    struct Agent: Encodable, Equatable, Sendable {
        /// The seat ID: hosted names must be unique, and two seats may share one Named Agent.
        var agentName: String
        var seatID: String
        var systemPrompt: String
        let modelName: String
        let role: String
        let temperature: Double

        enum CodingKeys: String, CodingKey {
            case agentName = "agent_name"
            case seatID = "seat_id"
            case systemPrompt = "system_prompt"
            case modelName = "model_name"
            case role
            case temperature
        }
    }

    /// `maxSwarmSpecBodyBytes` in the gateway.
    static let maxBodyBytes = 256 * 1024

    let name: String
    let swarmType: String
    let agents: [Agent]
    let task: String
    let rearrangeFlow: String?

    enum CodingKeys: String, CodingKey {
        case name
        case swarmType = "swarm_type"
        case agents
        case task
        case rearrangeFlow = "rearrange_flow"
    }

    /// A known key prefix, then 16 letters and digits in a row or 40 characters of mixed case
    /// with a digit (Malibu keys may contain hyphens). Words joined by hyphens match neither.
    private static let credentialPattern = #"(?<![A-Za-z0-9_-])(?:(?:sk-|mp_|wses_|gh[pousr]_|github_pat_|[Bb]earer\s{1,8})(?:[A-Za-z0-9._-]{0,64}?(?=[A-Za-z]{0,64}[0-9])[A-Za-z0-9]{16}|(?=[a-z0-9_-]{0,64}[A-Z])(?=[A-Za-z_-]{0,64}[0-9])(?=[A-Z0-9_-]{0,64}[a-z])[A-Za-z0-9_-]{40})|AKIA[0-9A-Z]{16}(?![A-Za-z0-9])|-----BEGIN [A-Z ]{0,32}PRIVATE KEY-----)"#

    static func containsCredential(_ text: String) -> Bool {
        text.range(of: credentialPattern, options: .regularExpression) != nil
    }

    /// Refuses a swarm the hosted API would run with other settings. Two differences remain:
    /// the API has no `top_p` field, so the app's default of 0.9 is not sent and the model's
    /// own default applies; and it discards an answer cut off at its token limit, so its own
    /// limit applies instead of the agent's.
    static func make(from swarm: SwarmDefinition, agents: [AgentDefinition], task: String) throws -> SwarmHostedRequest {
        func refuse(_ reason: String) -> SwarmHostedExportError { SwarmHostedExportError(reason: reason) }
        guard swarm.topology != .legion else { throw refuse("Legion seats work in folders on this Mac.") }
        guard !swarm.councilEnabled || swarm.topology == .panel else { throw refuse("Only a Panel can have a Council there.") }
        try swarm.validate()
        let goal = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, goal.utf8.count <= ChatStore.maxPromptBytes else {
            throw refuse("The request includes the goal, so describe the swarm goal first.")
        }
        guard !containsCredential(goal), !containsCredential(swarm.name) else {
            throw refuse("Its name or goal contains what looks like a key or token. Remove it first.")
        }

        var seats = try swarm.seats.map { seat -> Agent in
            guard let agent = agents.first(where: { $0.id == seat.agentID }) else {
                throw refuse("Seat \(seat.seatID) has no agent.")
            }
            guard agent.target == .network, !agent.model.isEmpty else {
                throw refuse("Seat \(seat.seatID) needs an agent with a Malibu network model.")
            }
            guard agent.servers.isEmpty, !agent.workspaceTools || agent.folderURLs.isEmpty else {
                throw refuse("Seat \(seat.seatID) uses tools on this Mac.")
            }
            let sampling = agent.sampling
            guard sampling.stop.isEmpty, sampling.seed == nil, sampling.topK == 0, sampling.topP == AgentSampling().topP else {
                throw refuse("Seat \(seat.seatID) sets stop, seed, top-k or top-p, which the API does not accept. Reset them on its agent.")
            }
            guard seat.underTest else { throw refuse("Seat \(seat.seatID) is Supporting, and every hosted seat is Primary.") }
            let prompt = [agent.instructions, seat.instructions ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
            guard !containsCredential(prompt) else {
                throw refuse("The instructions of seat \(seat.seatID) contain what looks like a key or token. Remove it first.")
            }
            return Agent(
                agentName: seat.seatID,
                seatID: seat.seatID,
                systemPrompt: prompt,
                modelName: agent.model,
                // A hosted Panel would turn a lead into a seat that summarises the others.
                role: swarm.topology == .team && seat.isLead ? "lead" : "worker",
                temperature: sampling.temperature
            )
        }

        var flow = swarm.topology == .flow ? swarm.flowExpression : nil
        if swarm.topology == .team, let lead = seats.firstIndex(where: { $0.role == "lead" }) {
            // There is no hosted Team, so the lead plans and concludes as two seats of a Flow.
            guard seats.count < SwarmDefinition.maxSeats else {
                throw refuse("A Team needs one free seat there for the lead's plan. Remove a seat.")
            }
            let workers = seats.filter { $0.role != "lead" }.map(\.seatID).joined(separator: ", ")
            var planner = seats[lead]
            planner.seatID = "plan"
            while seats.contains(where: { $0.seatID == planner.seatID }) { planner.seatID += "-lead" }
            planner.agentName = planner.seatID
            planner.systemPrompt += "\n\nWrite a concise plan assigning concrete responsibilities to each worker seat: \(workers)."
            for index in seats.indices {
                seats[index].systemPrompt += index == lead
                    ? "\n\nSynthesize the final answer for the task from the worker reports."
                    : "\n\nYou are worker seat \(seats[index].seatID). Complete your assigned part of the plan."
            }
            flow = "\(planner.seatID) -> \(workers) -> \(seats[lead].seatID)"
            seats.insert(planner, at: 0)
        }

        let swarmType: String
        switch swarm.topology {
        case .panel, .legion: swarmType = swarm.councilEnabled ? "CouncilAsAJudge" : "ConcurrentWorkflow"
        case .team, .flow: swarmType = "Flow"
        }
        return SwarmHostedRequest(
            name: swarm.name, swarmType: swarmType, agents: seats,
            task: goal, rearrangeFlow: flow
        )
    }

    func encodePrettyJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maxBodyBytes else {
            throw SwarmHostedExportError(reason: "The request is larger than 256 KB. Shorten the agents' instructions.")
        }
        return data
    }
}
