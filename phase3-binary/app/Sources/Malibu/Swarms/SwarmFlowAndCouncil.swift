import Foundation

enum SwarmFlowError: Error, LocalizedError, Equatable, Sendable {
    case emptyFlow
    case emptyStage(Int)
    case emptySeatName(Int)
    case unknownSeat(String)
    case cyclicOrDuplicateSeat(String)

    var errorDescription: String? {
        switch self {
        case .emptyFlow:
            return "Flow expression cannot be empty (example: research -> coder_a, coder_b -> reviewer)."
        case .emptyStage(let idx):
            return "Flow stage \(idx + 1) is empty."
        case .emptySeatName(let idx):
            return "Flow stage \(idx + 1) contains an empty seat ID."
        case .unknownSeat(let seatID):
            return "Flow references unknown seat '\(seatID)'."
        case .cyclicOrDuplicateSeat(let seatID):
            return "Flow references seat '\(seatID)' more than once (cycles are not allowed)."
        }
    }
}

enum SwarmFlowCompiler {
    static let maxFlowBytes = 2048
    static let maxAttributedBlockBytes = 32 * 1024

    /// Compiles an AgentRearrange-style Flow DSL (`a -> b, c -> d`) into ordered concurrent stages.
    /// Rejects empty stages, unknown seat IDs, and duplicate/cyclic seat references upfront.
    static func compile(flow: String, validSeatIDs: Set<String>) throws -> [[String]] {
        let trimmed = flow.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxFlowBytes else {
            throw SwarmFlowError.emptyFlow
        }
        let rawStages = trimmed.components(separatedBy: "->")
        var stages: [[String]] = []
        stages.reserveCapacity(rawStages.count)
        var seen = Set<String>()

        for (stageIdx, rawStage) in rawStages.enumerated() {
            let stageTrimmed = rawStage.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stageTrimmed.isEmpty else {
                throw SwarmFlowError.emptyStage(stageIdx)
            }
            let members = stageTrimmed.components(separatedBy: ",")
            var stageSeats: [String] = []
            stageSeats.reserveCapacity(members.count)
            for rawMember in members {
                let seatID = rawMember.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !seatID.isEmpty else {
                    throw SwarmFlowError.emptySeatName(stageIdx)
                }
                guard validSeatIDs.contains(seatID) else {
                    throw SwarmFlowError.unknownSeat(seatID)
                }
                guard seen.insert(seatID).inserted else {
                    throw SwarmFlowError.cyclicOrDuplicateSeat(seatID)
                }
                stageSeats.append(seatID)
            }
            stages.append(stageSeats)
        }
        return stages
    }

    /// Formats a seat output with explicit speaker attribution to prevent cross-talk between stages.
    static func formatAttributedOutput(seatID: String, role: String, transcript: String) -> String {
        let body = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let clamped = SwarmRunner.boundedUTF8(body, maxBytes: maxAttributedBlockBytes)
        return "[\(seatID) (\(role))]:\n\(clamped)"
    }
}

enum SwarmCouncilVerdictKind: String, Codable, Equatable, Sendable {
    case pass = "PASS"
    case fail = "FAIL"
    case error = "ERROR"
}

struct SwarmCouncilThresholds: Codable, Equatable, Sendable {
    var critical: Int = 0
    var high: Int = 0
    var medium: Int = 0
}

struct SwarmCouncilLaneVerdict: Identifiable, Codable, Equatable, Sendable {
    var id: String { seatID }
    let seatID: String
    let role: String
    let succeeded: Bool
    let valid: Bool
    let verdict: SwarmCouncilVerdictKind
    let critical: Int
    let high: Int
    let medium: Int
    let low: Int
    let info: Int

    /// A lane without a readable verdict has no counts; showing zeros would read as clean.
    var severitySummary: String {
        guard valid else { return succeeded ? "No readable verdict" : "Seat did not finish" }
        return "\(critical) CRITICAL · \(high) HIGH · \(medium) MEDIUM · \(low) LOW"
    }
}

struct SwarmCouncilSummary: Codable, Equatable, Sendable {
    let passed: Bool
    let verdict: SwarmCouncilVerdictKind
    let laneCount: Int
    let passedLanes: Int
    let failedLanes: Int
    let totalCritical: Int
    let totalHigh: Int
    let totalMedium: Int
    let totalLow: Int
    let totalInfo: Int
    let thresholds: SwarmCouncilThresholds
    let lanes: [SwarmCouncilLaneVerdict]
}

enum SwarmCouncilEvaluator {
    private static let anchoredVerdictRegex = try! NSRegularExpression(
        pattern: #"^(?i)(?:\*\*)?VERDICT\s*:\s*(PASS|FAIL)\b"#
    )
    private static let severityRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(\d+)\s+(CRITICAL|HIGH|MEDIUM|LOW|INFO)\b"#
    )

    private struct JSONSpan {
        let raw: String
        let endOffset: Int
    }

    private struct DecodedVerdictJSON: Decodable {
        let verdict: String?
        let critical: Int?
        let high: Int?
        let medium: Int?
        let low: Int?
        let info: Int?
    }

    private static func extractBalancedJSONObjects(from text: String) -> [JSONSpan] {
        let bytes = Array(text.utf8)
        var spans: [JSONSpan] = []
        var depth = 0
        var inStr = false
        var escaped = false
        var start = -1

        for i in 0 ..< bytes.count {
            let b = bytes[i]
            if depth > 0 && inStr {
                if escaped {
                    escaped = false
                    continue
                }
                if b == 0x5C { // '\'
                    escaped = true
                    continue
                }
                if b == 0x22 { // '"'
                    inStr = false
                }
                continue
            }
            switch b {
            case 0x22: // '"'
                if depth > 0 { inStr = true }
            case 0x7B: // '{'
                if depth == 0 { start = i }
                depth += 1
            case 0x7D: // '}'
                if depth > 0 {
                    depth -= 1
                    if depth == 0 && start >= 0 {
                        if let raw = String(bytes: bytes[start ... i], encoding: .utf8) {
                            spans.append(JSONSpan(raw: raw, endOffset: i + 1))
                        }
                        start = -1
                    }
                }
            default:
                break
            }
        }
        return spans
    }

    private static func saturatingAdd(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int.max : sum
    }

    static func parseLaneOutput(
        seatID: String,
        role: String,
        succeeded: Bool,
        transcript: String
    ) -> SwarmCouncilLaneVerdict {
        let errVerdict = SwarmCouncilLaneVerdict(
            seatID: seatID,
            role: role,
            succeeded: succeeded,
            valid: false,
            verdict: .error,
            critical: 0,
            high: 0,
            medium: 0,
            low: 0,
            info: 0
        )
        guard succeeded else { return errVerdict }

        // 1. Find the last JSON verdict object and its UTF-8 end offset.
        var jsonVerdict: SwarmCouncilLaneVerdict?
        var jsonEndOffset = -1
        let spans = extractBalancedJSONObjects(from: transcript)
        for span in spans.reversed() {
            guard let data = span.raw.data(using: .utf8),
                  let obj = try? JSONDecoder().decode(DecodedVerdictJSON.self, from: data),
                  let rawVerdict = obj.verdict?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawVerdict.isEmpty
            else { continue }

            jsonEndOffset = span.endOffset
            let upper = rawVerdict.uppercased()
            let crit = obj.critical ?? 0
            let high = obj.high ?? 0
            let med = obj.medium ?? 0
            let low = obj.low ?? 0
            let info = obj.info ?? 0
            if (upper == "PASS" || upper == "FAIL"),
               crit >= 0, high >= 0, med >= 0, low >= 0, info >= 0
            {
                jsonVerdict = SwarmCouncilLaneVerdict(
                    seatID: seatID,
                    role: role,
                    succeeded: true,
                    valid: true,
                    verdict: upper == "PASS" ? .pass : .fail,
                    critical: crit,
                    high: high,
                    medium: med,
                    low: low,
                    info: info
                )
            } else {
                jsonVerdict = errVerdict
            }
            break
        }

        // 2. Find the last anchored VERDICT: PASS|FAIL line and its UTF-8 end offset.
        var lineVerdict: SwarmCouncilLaneVerdict?
        var lineEndOffset = -1
        var offset = 0
        for rawLine in transcript.components(separatedBy: "\n") {
            let endOffset = offset + rawLine.utf8.count
            offset = endOffset + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let nsLine = trimmed as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            guard let match = anchoredVerdictRegex.firstMatch(in: trimmed, range: fullRange),
                  match.numberOfRanges >= 2
            else { continue }

            lineEndOffset = endOffset
            let verdictStr = nsLine.substring(with: match.range(at: 1)).uppercased()
            var seenSev = Set<String>()
            var counts: [String: Int] = ["CRITICAL": 0, "HIGH": 0, "MEDIUM": 0, "LOW": 0, "INFO": 0]
            var malformed = false
            for sevMatch in severityRegex.matches(in: trimmed, range: fullRange) where sevMatch.numberOfRanges >= 3 {
                let numStr = nsLine.substring(with: sevMatch.range(at: 1))
                let sevStr = nsLine.substring(with: sevMatch.range(at: 2)).uppercased()
                guard let n = Int(numStr), n >= 0, seenSev.insert(sevStr).inserted else {
                    malformed = true
                    break
                }
                counts[sevStr] = n
            }
            if malformed {
                lineVerdict = errVerdict
            } else {
                lineVerdict = SwarmCouncilLaneVerdict(
                    seatID: seatID,
                    role: role,
                    succeeded: true,
                    valid: true,
                    verdict: verdictStr == "PASS" ? .pass : .fail,
                    critical: counts["CRITICAL"] ?? 0,
                    high: counts["HIGH"] ?? 0,
                    medium: counts["MEDIUM"] ?? 0,
                    low: counts["LOW"] ?? 0,
                    info: counts["INFO"] ?? 0
                )
            }
        }

        // Prefer whichever verdict signal appears later in the output.
        switch (jsonVerdict, lineVerdict) {
        case let (jv?, lv?):
            return lineEndOffset >= jsonEndOffset ? lv : jv
        case let (_, lv?):
            return lv
        case let (jv?, _):
            return jv
        default:
            return errVerdict
        }
    }

    static func evaluate(
        lanes: [SwarmCouncilLaneVerdict],
        thresholds: SwarmCouncilThresholds = SwarmCouncilThresholds()
    ) -> SwarmCouncilSummary {
        var crit = 0, high = 0, med = 0, low = 0, info = 0
        var passedLanes = 0
        var failedLanes = 0
        var allOK = !lanes.isEmpty

        for lane in lanes {
            crit = saturatingAdd(crit, lane.critical)
            high = saturatingAdd(high, lane.high)
            med = saturatingAdd(med, lane.medium)
            low = saturatingAdd(low, lane.low)
            info = saturatingAdd(info, lane.info)
            if lane.succeeded && lane.valid && lane.verdict == .pass {
                passedLanes += 1
            } else {
                failedLanes += 1
                allOK = false
            }
        }

        let within = crit <= thresholds.critical && high <= thresholds.high && med <= thresholds.medium
        let overallPass = allOK && within
        return SwarmCouncilSummary(
            passed: overallPass,
            verdict: overallPass ? .pass : .fail,
            laneCount: lanes.count,
            passedLanes: passedLanes,
            failedLanes: failedLanes,
            totalCritical: crit,
            totalHigh: high,
            totalMedium: med,
            totalLow: low,
            totalInfo: info,
            thresholds: thresholds,
            lanes: lanes
        )
    }
}

// MARK: - Portable SwarmSpec & Starter Templates

struct SwarmSpecPortableAgent: Codable, Equatable, Sendable {
    let agentName: String
    let seatID: String
    let role: String
    let runtime: String
    let cliHarness: String?
    let modelName: String?
    /// Absent in specs written before this field existed; treated as primary.
    let underTest: Bool?

    enum CodingKeys: String, CodingKey {
        case agentName = "agent_name"
        case seatID = "seat_id"
        case role
        case runtime
        case cliHarness = "cli_harness"
        case modelName = "model_name"
        case underTest = "under_test"
    }
}

enum SwarmSpecImportError: Error, LocalizedError, Equatable, Sendable {
    case tooLarge
    case malformed
    case unsupportedSchema(String)
    case unsupportedSwarmType(String)
    case contradictoryCouncil
    case invalidSeat(String)
    case unsafeGradeCommand

    var errorDescription: String? {
        switch self {
        case .tooLarge: return "This swarm spec is too large to import."
        case .malformed: return "This file is not a valid Malibu swarm spec."
        case .unsupportedSchema(let version): return "Unsupported swarm spec version '\(version.prefix(64))'."
        case .unsupportedSwarmType(let type): return "Unsupported swarm type '\(type.prefix(64))'."
        case .contradictoryCouncil: return "The spec's swarm type and council setting disagree."
        case .invalidSeat(let seatID): return "Seat '\(seatID.prefix(64))' has an unknown role, runtime, or harness."
        case .unsafeGradeCommand:
            return "The check command must be one line of plain text, at most \(SwarmSpecPortable.maxImportedGradeCommandBytes) characters. Remove it from the file and enter it in the editor."
        }
    }
}

struct SwarmSpecPortable: Codable, Equatable, Sendable {
    static let currentSchema = "malibu.swarms.v1"
    static let maxImportBytes = 256 * 1024
    /// Short enough that the editor shows the whole command before the user saves it.
    static let maxImportedGradeCommandBytes = 240

    let schemaVersion: String
    let name: String
    let swarmType: String
    let rearrangeFlow: String?
    let councilEnabled: Bool
    let maxConcurrency: Int
    let workspacePath: String?
    let gradeCommand: String?
    let agents: [SwarmSpecPortableAgent]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case name
        case swarmType = "swarm_type"
        case rearrangeFlow = "rearrange_flow"
        case councilEnabled = "council_enabled"
        case maxConcurrency = "max_concurrency"
        case workspacePath = "workspace_path"
        case gradeCommand = "grade_command"
        case agents
    }

    static func from(definition: SwarmDefinition, agentsLookup: [UUID: AgentDefinition]) -> SwarmSpecPortable {
        let swarmType: String
        switch definition.topology {
        case .panel: swarmType = definition.councilEnabled ? "CouncilAsAJudge" : "ConcurrentWorkflow"
        case .team: swarmType = "Team"
        case .legion: swarmType = "Legion"
        case .flow: swarmType = "Flow"
        }
        let portableAgents = definition.seats.map { seat -> SwarmSpecPortableAgent in
            let named = agentsLookup[seat.agentID]
            let role = seat.isLead ? "lead" : "worker"
            let modelName: String? = seat.runtime == .cliHarness ? seat.cliModel : named.flatMap { $0.model.isEmpty ? nil : $0.model }
            return SwarmSpecPortableAgent(
                agentName: named?.name ?? seat.seatID,
                seatID: seat.seatID,
                role: role,
                runtime: seat.runtime.rawValue,
                cliHarness: seat.cliHarness,
                modelName: modelName,
                underTest: seat.underTest
            )
        }
        return SwarmSpecPortable(
            schemaVersion: currentSchema,
            name: definition.name,
            swarmType: swarmType,
            rearrangeFlow: definition.flowExpression,
            councilEnabled: definition.councilEnabled,
            maxConcurrency: definition.maxConcurrency,
            workspacePath: definition.workspacePath,
            gradeCommand: definition.gradeCommand,
            agents: portableAgents
        )
    }

    static func decode(_ data: Data) throws -> SwarmSpecPortable {
        guard data.count <= maxImportBytes else { throw SwarmSpecImportError.tooLarge }
        do {
            return try JSONDecoder().decode(SwarmSpecPortable.self, from: data)
        } catch {
            throw SwarmSpecImportError.malformed
        }
    }

    /// Builds a new, unsaved definition. A seat whose agent name does not match exactly one
    /// Named Agent stays unassigned, and the editor refuses to save until the user picks one.
    /// Fields the topology does not use are dropped, so nothing hidden is imported.
    func makeDefinition(agents: [AgentDefinition]) throws -> SwarmDefinition {
        guard schemaVersion == Self.currentSchema else {
            throw SwarmSpecImportError.unsupportedSchema(schemaVersion)
        }
        let topology: SwarmTopology
        switch swarmType {
        case "ConcurrentWorkflow", "CouncilAsAJudge":
            guard councilEnabled == (swarmType == "CouncilAsAJudge") else {
                throw SwarmSpecImportError.contradictoryCouncil
            }
            topology = .panel
        case "Team": topology = .team
        case "Legion": topology = .legion
        case "Flow": topology = .flow
        default: throw SwarmSpecImportError.unsupportedSwarmType(swarmType)
        }

        if topology == .legion, let gradeCommand {
            guard gradeCommand.utf8.count <= Self.maxImportedGradeCommandBytes,
                  gradeCommand.utf8.allSatisfy({ (0x20 ... 0x7E).contains($0) })
            else { throw SwarmSpecImportError.unsafeGradeCommand }
        }

        let seats = try self.agents.map { spec -> SwarmSeatDefinition in
            guard let runtime = SwarmSeatRuntime(rawValue: spec.runtime),
                  ["lead", "worker"].contains(spec.role)
            else { throw SwarmSpecImportError.invalidSeat(spec.seatID) }
            let isCLI = runtime == .cliHarness
            let matches = agents.filter { $0.name == spec.agentName }
            let seat = SwarmSeatDefinition(
                seatID: spec.seatID,
                agentID: !isCLI && matches.count == 1 ? matches[0].id : UUID(),
                runtime: runtime,
                cliHarness: isCLI ? spec.cliHarness : nil,
                cliModel: isCLI ? spec.modelName : nil,
                isLead: spec.role == "lead",
                underTest: spec.underTest ?? true
            )
            guard !isCLI || seat.resolvedHarness != nil else {
                throw SwarmSpecImportError.invalidSeat(spec.seatID)
            }
            return seat
        }

        let definition = SwarmDefinition(
            name: name,
            topology: topology,
            seats: seats,
            maxConcurrency: maxConcurrency,
            workspacePath: topology == .legion ? workspacePath : nil,
            gradeCommand: topology == .legion ? gradeCommand : nil,
            flowExpression: topology == .flow ? rearrangeFlow : nil,
            councilEnabled: councilEnabled
        )
        if topology == .flow {
            // Surface the specific flow error; validate() reports only a generic one.
            _ = try SwarmFlowCompiler.compile(flow: rearrangeFlow ?? "", validSeatIDs: Set(seats.map(\.seatID)))
        }
        try definition.validate()
        return definition
    }

    func encodePrettyJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        return (String(data: data, encoding: .utf8) ?? "{}") + "\n"
    }
}

enum SwarmStarterTemplate: String, CaseIterable, Identifiable, Sendable {
    case fourLaneAudit
    case researchDraftReview
    case architectureCouncil
    case legionTestDrivenFix

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fourLaneAudit: return "4-Lane Code Audit"
        case .researchDraftReview: return "Research -> Draft -> Review"
        case .architectureCouncil: return "Architecture Council"
        case .legionTestDrivenFix: return "Legion Test-Driven Fix"
        }
    }

    var subtitle: String {
        switch self {
        case .fourLaneAudit: return "Panel + Council-as-a-Judge (Code, Security, Architecture, Adversarial)"
        case .researchDraftReview: return "Flow DAG: research -> draft_a, draft_b -> reviewer"
        case .architectureCouncil: return "Panel + Council-as-a-Judge (Systems, Security, Product)"
        case .legionTestDrivenFix: return "Best-of-N isolated git worktrees (Claude Code + Codex) + test grader"
        }
    }

    func makeDefinition(defaultAgentID: UUID?, defaultWorkspacePath: String = "/tmp") -> SwarmDefinition {
        let agentID = defaultAgentID ?? UUID()
        switch self {
        case .fourLaneAudit:
            return SwarmDefinition(
                name: "4-Lane Code Audit",
                topology: .panel,
                seats: [
                    SwarmSeatDefinition(seatID: "code", agentID: agentID),
                    SwarmSeatDefinition(seatID: "security", agentID: agentID),
                    SwarmSeatDefinition(seatID: "architecture", agentID: agentID),
                    SwarmSeatDefinition(seatID: "adversarial", agentID: agentID),
                ],
                maxConcurrency: 4,
                councilEnabled: true
            )
        case .researchDraftReview:
            return SwarmDefinition(
                name: "Research -> Draft -> Review",
                topology: .flow,
                seats: [
                    SwarmSeatDefinition(seatID: "research", agentID: agentID),
                    SwarmSeatDefinition(seatID: "draft_a", agentID: agentID),
                    SwarmSeatDefinition(seatID: "draft_b", agentID: agentID),
                    SwarmSeatDefinition(seatID: "reviewer", agentID: agentID),
                ],
                maxConcurrency: 4,
                flowExpression: "research -> draft_a, draft_b -> reviewer",
                councilEnabled: false
            )
        case .architectureCouncil:
            return SwarmDefinition(
                name: "Architecture Council",
                topology: .panel,
                seats: [
                    SwarmSeatDefinition(seatID: "systems", agentID: agentID),
                    SwarmSeatDefinition(seatID: "security", agentID: agentID),
                    SwarmSeatDefinition(seatID: "product", agentID: agentID),
                ],
                maxConcurrency: 3,
                councilEnabled: true
            )
        case .legionTestDrivenFix:
            return SwarmDefinition(
                name: "Legion Test-Driven Fix",
                topology: .legion,
                seats: [
                    SwarmSeatDefinition(
                        seatID: "claude-seat",
                        runtime: .cliHarness,
                        cliHarness: TerminalHarness.claudeCode.rawValue
                    ),
                    SwarmSeatDefinition(
                        seatID: "codex-seat",
                        runtime: .cliHarness,
                        cliHarness: TerminalHarness.codex.rawValue
                    ),
                ],
                maxConcurrency: 2,
                workspacePath: defaultWorkspacePath,
                gradeCommand: "swift test"
            )
        }
    }
}
