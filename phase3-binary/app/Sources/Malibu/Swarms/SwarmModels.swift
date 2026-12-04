import Combine
import Darwin
import Foundation

struct SwarmRequestContext: Equatable, Sendable {
    let swarmID: String
    let seatID: String
}

enum SwarmTopology: String, Codable, CaseIterable, Identifiable, Sendable {
    case panel
    case team
    case legion
    case flow

    var id: String { rawValue }

    var title: String {
        switch self {
        case .panel: return "Panel"
        case .team: return "Team"
        case .legion: return "Legion"
        case .flow: return "Flow"
        }
    }

    var summary: String {
        switch self {
        case .panel: return "Independent seats run in parallel against the same goal."
        case .team: return "Lead plans on a shared board, workers execute in parallel, then lead synthesizes."
        case .legion: return "Best-of-N coding seats run in isolated git worktrees and are ranked by a local check command."
        case .flow: return "Seats run in stages. Each stage reads what the stages before it wrote."
        }
    }
}

enum SwarmSeatRuntime: String, Codable, CaseIterable, Identifiable, Sendable {
    case namedAgent
    case cliHarness

    var id: String { rawValue }

    var title: String {
        switch self {
        case .namedAgent: return "Named Agent"
        case .cliHarness: return "CLI Harness"
        }
    }
}

enum SwarmTagValidation {
    static let maxLength = 64

    /// Matches Malibu gateway X-Malibu-Swarm-Id / X-Malibu-Seat-Id contract:
    /// 1..64 ASCII characters in [A-Za-z0-9._-], and never starts with '.'
    /// (rejects ".", "..", and hidden dotfiles for URL and filesystem safety).
    static func isValid(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw, trimmed.utf8.count <= maxLength,
              !trimmed.hasPrefix(".") else { return false }
        for byte in trimmed.utf8 {
            let ok = (byte >= 0x30 && byte <= 0x39) // 0-9
                || (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || byte == 0x2E // .
                || byte == 0x5F // _
                || byte == 0x2D // -
            if !ok { return false }
        }
        return true
    }

    static func makeRunID() -> String {
        let compact = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        return "malibu-\(compact)"
    }
}

struct SwarmSeatDefinition: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var seatID: String
    var agentID: UUID
    var runtime: SwarmSeatRuntime = .namedAgent
    /// Raw value of `TerminalHarness` when `runtime == .cliHarness` (claudeCode, codex, openCode, crush).
    var cliHarness: String? = nil
    var cliModel: String? = nil
    var isLead: Bool = false
    /// Primary seats (`underTest = true`) govern completion; supporting seats
    /// (`underTest = false`) are cancelled cleanly once all primary seats finish.
    var underTest: Bool = true
    var preapprovedTools: Set<String> = []
    /// What this seat does in the swarm, added to its agent's own instructions.
    var instructions: String? = nil
    /// Short enough that the editor shows all of it.
    static let maxInstructionBytes = 240
    /// In a Legion, this seat reviews the diffs of the others instead of writing one.
    var isJudge: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, seatID, agentID, runtime, cliHarness, cliModel, isLead, underTest, preapprovedTools, instructions, isJudge
    }

    init(
        id: UUID = UUID(),
        seatID: String,
        agentID: UUID = UUID(),
        runtime: SwarmSeatRuntime = .namedAgent,
        cliHarness: String? = nil,
        cliModel: String? = nil,
        isLead: Bool = false,
        underTest: Bool = true,
        preapprovedTools: Set<String> = [],
        instructions: String? = nil,
        isJudge: Bool = false
    ) {
        self.id = id
        self.seatID = seatID
        self.agentID = agentID
        self.runtime = runtime
        self.cliHarness = cliHarness
        self.cliModel = cliModel
        self.isLead = isLead
        self.underTest = underTest
        self.preapprovedTools = preapprovedTools
        self.instructions = instructions
        self.isJudge = isJudge
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        seatID = try c.decode(String.self, forKey: .seatID)
        agentID = try c.decodeIfPresent(UUID.self, forKey: .agentID) ?? UUID()
        runtime = try c.decodeIfPresent(SwarmSeatRuntime.self, forKey: .runtime) ?? .namedAgent
        cliHarness = try c.decodeIfPresent(String.self, forKey: .cliHarness)
        cliModel = try c.decodeIfPresent(String.self, forKey: .cliModel)
        isLead = try c.decodeIfPresent(Bool.self, forKey: .isLead) ?? false
        underTest = try c.decodeIfPresent(Bool.self, forKey: .underTest) ?? true
        preapprovedTools = try c.decodeIfPresent(Set<String>.self, forKey: .preapprovedTools) ?? []
        instructions = try c.decodeIfPresent(String.self, forKey: .instructions)
        isJudge = try c.decodeIfPresent(Bool.self, forKey: .isJudge) ?? false
    }

    var resolvedHarness: TerminalHarness? {
        guard runtime == .cliHarness, let raw = cliHarness,
              let harness = TerminalHarness(rawValue: raw),
              SwarmCLIHarnessSeatRunner.supportedHarnesses.contains(harness)
        else { return nil }
        return harness
    }
}

struct SwarmDefinition: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String = "New swarm"
    var topology: SwarmTopology = .panel
    var seats: [SwarmSeatDefinition] = []
    var maxConcurrency: Int = 4
    /// Git repository root used for isolated per-seat worktrees in Legion / CLI coding swarms.
    var workspacePath: String? = nil
    /// Optional local check command run inside each candidate worktree in Legion mode.
    var gradeCommand: String? = nil
    /// AgentRearrange-style Flow DSL (`a -> b, c -> d`) when `topology == .flow`.
    var flowExpression: String? = nil
    /// Enables fail-closed Council-as-a-Judge verdict aggregation across seat outputs.
    var councilEnabled: Bool = false

    static let maxSeats = 8
    var canRunAsTask: Bool { topology != .legion }

    /// Seats whose answers the Council judges: the last stage of a Flow, else every primary seat.
    var councilSeatIDs: Set<String> {
        guard councilEnabled, topology != .legion else { return [] }
        let primary = Set(seats.filter(\.underTest).map(\.seatID))
        guard topology == .flow else { return primary }
        let stages = try? SwarmFlowCompiler.compile(flow: flowExpression ?? "", validSeatIDs: Set(seats.map(\.seatID)))
        return primary.intersection(stages?.last ?? [])
    }

    /// Fills in the project folder for a coding swarm that has none. Only the editor calls
    /// this, so a saved swarm keeps its folder when the project changes.
    mutating func offerWorkspace(_ projectPath: String?) {
        guard topology == .legion,
              (workspacePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        workspacePath = projectPath
    }

    /// Seats that review Legion diffs. A check command is exact, so it replaces them.
    var judgeSeatIDs: Set<String> {
        guard topology == .legion,
              (gradeCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return Set(seats.filter(\.isJudge).map(\.seatID))
    }

    enum CodingKeys: String, CodingKey {
        case id, name, topology, seats, maxConcurrency, workspacePath, gradeCommand, flowExpression, councilEnabled
    }

    init(
        id: UUID = UUID(),
        name: String = "New swarm",
        topology: SwarmTopology = .panel,
        seats: [SwarmSeatDefinition] = [],
        maxConcurrency: Int = 4,
        workspacePath: String? = nil,
        gradeCommand: String? = nil,
        flowExpression: String? = nil,
        councilEnabled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.topology = topology
        self.seats = seats
        self.maxConcurrency = maxConcurrency
        self.workspacePath = workspacePath
        self.gradeCommand = gradeCommand
        self.flowExpression = flowExpression
        self.councilEnabled = councilEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "New swarm"
        topology = try c.decodeIfPresent(SwarmTopology.self, forKey: .topology) ?? .panel
        seats = try c.decodeIfPresent([SwarmSeatDefinition].self, forKey: .seats) ?? []
        maxConcurrency = try c.decodeIfPresent(Int.self, forKey: .maxConcurrency) ?? 4
        workspacePath = try c.decodeIfPresent(String.self, forKey: .workspacePath)
        gradeCommand = try c.decodeIfPresent(String.self, forKey: .gradeCommand)
        flowExpression = try c.decodeIfPresent(String.self, forKey: .flowExpression)
        councilEnabled = try c.decodeIfPresent(Bool.self, forKey: .councilEnabled) ?? false
    }

    func validate() throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, name.utf8.count <= 200,
              !seats.isEmpty, seats.count <= Self.maxSeats,
              (1 ... Self.maxSeats).contains(maxConcurrency)
        else { throw SwarmStoreFailure.invalid }

        if let workspacePath {
            guard workspacePath.utf8.count <= 4096, !workspacePath.contains("\0") else {
                throw SwarmStoreFailure.invalid
            }
        }
        if let gradeCommand {
            guard gradeCommand.utf8.count <= SwarmLegionGrader.maxGradeCommandBytes,
                  !gradeCommand.contains("\0") else {
                throw SwarmStoreFailure.invalid
            }
        }

        let requiresWorkspace = topology == .legion || seats.contains(where: { $0.runtime == .cliHarness })
        if requiresWorkspace {
            guard let ws = workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty else {
                throw SwarmStoreFailure.invalid
            }
        }

        var seenSeatIDs = Set<String>()
        var seenUUIDs = Set<UUID>()
        for seat in seats {
            guard SwarmTagValidation.isValid(seat.seatID),
                  seenSeatIDs.insert(seat.seatID).inserted,
                  seenUUIDs.insert(seat.id).inserted,
                  seat.preapprovedTools.count <= 64,
                  (seat.instructions?.utf8.count ?? 0) <= SwarmSeatDefinition.maxInstructionBytes,
                  seat.instructions?.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
            else { throw SwarmStoreFailure.invalid }
            if topology == .legion, seat.isJudge, seat.runtime != .namedAgent { throw SwarmStoreFailure.invalid }
            if seat.runtime == .cliHarness {
                // CLI coding harnesses MUST run inside isolated git worktrees (Legion only).
                guard topology == .legion, seat.resolvedHarness != nil else { throw SwarmStoreFailure.invalid }
                if let model = seat.cliModel, !model.isEmpty {
                    guard model.utf8.count <= 512,
                          !model.hasPrefix("-"),
                          ProcessEnvironmentSanitizer.isSafeValue(model) else {
                        throw SwarmStoreFailure.invalid
                    }
                }
            }
        }
        guard seats.contains(where: { $0.underTest && !(topology == .legion && $0.isJudge) }) else { throw SwarmStoreFailure.invalid }
        if topology == .team {
            let leads = seats.filter(\.isLead)
            let workers = seats.filter { !$0.isLead }
            guard leads.count == 1, !workers.isEmpty else { throw SwarmStoreFailure.invalid }
        }
        if topology == .flow {
            guard let expr = flowExpression else { throw SwarmStoreFailure.invalid }
            do {
                _ = try SwarmFlowCompiler.compile(flow: expr, validSeatIDs: seenSeatIDs)
            } catch {
                throw SwarmStoreFailure.invalid
            }
        }
    }
}

enum SwarmStoreFailure: Error, LocalizedError, Equatable {
    case unsafeFile, invalid, limit

    var errorDescription: String? {
        switch self {
        case .unsafeFile: return "Swarms could not be read or saved in Application Support."
        case .invalid: return "Check the swarm name, seats (unique 1-64 ASCII IDs, roles on one line of at most 240 characters), and topology requirements."
        case .limit: return "The swarm collection reached its storage limit."
        }
    }
}

enum SwarmSeatStatus: String, Codable, Equatable, Sendable {
    case queued, running, succeeded, failed, cancelled, preempted

    var label: String {
        switch self {
        case .queued: return "Queued"
        case .running: return "Running"
        case .succeeded: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Stopped"
        case .preempted: return "Preempted"
        }
    }
}

struct SwarmSeatRunState: Identifiable, Equatable, Sendable {
    let id: UUID
    let seatID: String
    let agentName: String
    let target: AgentModelTarget
    let underTest: Bool
    let isLead: Bool
    /// A coding CLI uses its own account, so `target` does not apply to it.
    var isCLI = false
    var runsOn: String { isCLI ? agentName : target.title }
    var status: SwarmSeatStatus = .queued
    var transcript: String = ""
    /// Final answer only: a transcript also holds tool output, which must not pass for the answer.
    var answer: String = ""
    var error: String?
    var startedAt: Date?
    var endedAt: Date?
}

struct SwarmBoardEvent: Codable, Identifiable, Equatable, Sendable {
    let seq: Int
    let timestamp: Date
    let type: String
    let swarmID: String
    let seatID: String?
    let message: String

    var id: Int { seq }
}

struct SwarmSeatUsageRollup: Equatable, Sendable {
    let seatID: String
    let requests: Int
    let completedRequests: Int
    let failedRequests: Int
    let promptTokens: Int
    let uncachedPromptTokens: Int
    let cachedPromptTokens: Int
    let completionTokens: Int
    let totalTokens: Int
    let completeTotalTokens: Int?
    let cacheHitRatio: Double
    let usageComplete: Bool
    let models: [String]
    let receiptIDs: [String]
}

struct SwarmUsageRollup: Equatable, Sendable {
    let swarmID: String
    let requests: Int
    let completedRequests: Int
    let failedRequests: Int
    let seatCount: Int
    let promptTokens: Int
    let uncachedPromptTokens: Int
    let cachedPromptTokens: Int
    let completionTokens: Int
    let totalTokens: Int
    let completeTotalTokens: Int?
    let cacheHitRatio: Double
    let usageComplete: Bool
    let seats: [SwarmSeatUsageRollup]

    func failingClosed() -> SwarmUsageRollup {
        SwarmUsageRollup(
            swarmID: swarmID,
            requests: requests,
            completedRequests: completedRequests,
            failedRequests: failedRequests,
            seatCount: seatCount,
            promptTokens: promptTokens,
            uncachedPromptTokens: uncachedPromptTokens,
            cachedPromptTokens: cachedPromptTokens,
            completionTokens: completionTokens,
            totalTokens: totalTokens,
            completeTotalTokens: nil,
            cacheHitRatio: cacheHitRatio,
            usageComplete: false,
            seats: seats
        )
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= ConnectedGatewayClient.maximumResponseBytes else {
            throw ConnectedAppsError.invalidResponse
        }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch {
            throw ConnectedAppsError.invalidResponse
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let swarmID = root["swarm_id"] as? String, SwarmTagValidation.isValid(swarmID),
              let requests = root["requests"] as? Int, requests >= 0,
              let completed = root["completed_requests"] as? Int, completed >= 0,
              let failed = root["failed_requests"] as? Int, failed >= 0,
              let seatCount = root["seat_count"] as? Int, seatCount >= 0,
              let promptTokens = root["prompt_tokens"] as? Int, promptTokens >= 0,
              let uncachedPromptTokens = root["uncached_prompt_tokens"] as? Int, uncachedPromptTokens >= 0,
              let cachedPromptTokens = root["cached_prompt_tokens"] as? Int, cachedPromptTokens >= 0,
              let completionTokens = root["completion_tokens"] as? Int, completionTokens >= 0,
              let totalTokens = root["total_tokens"] as? Int, totalTokens >= 0,
              let reportedComplete = root["usage_complete"] as? Bool,
              let rawSeats = root["seats"] as? [[String: Any]], rawSeats.count <= 256
        else { throw ConnectedAppsError.invalidResponse }

        let rawCompleteTotal = root["complete_total_tokens"] as? Int
        if let rawCompleteTotal, rawCompleteTotal < 0 {
            throw ConnectedAppsError.invalidResponse
        }
        let ratio = (root["cache_hit_ratio"] as? NSNumber)?.doubleValue ?? 0.0
        let seats: [SwarmSeatUsageRollup] = try rawSeats.map { row in
            guard let sid = row["seat_id"] as? String, SwarmTagValidation.isValid(sid),
                  let sReq = row["requests"] as? Int, sReq >= 0,
                  let sComp = row["completed_requests"] as? Int, sComp >= 0,
                  let sFail = row["failed_requests"] as? Int, sFail >= 0,
                  let sPrompt = row["prompt_tokens"] as? Int, sPrompt >= 0,
                  let sUncached = row["uncached_prompt_tokens"] as? Int, sUncached >= 0,
                  let sCached = row["cached_prompt_tokens"] as? Int, sCached >= 0,
                  let sOut = row["completion_tokens"] as? Int, sOut >= 0,
                  let sTotal = row["total_tokens"] as? Int, sTotal >= 0,
                  let sReportedComplete = row["usage_complete"] as? Bool
            else { throw ConnectedAppsError.invalidResponse }
            let sRawComplete = row["complete_total_tokens"] as? Int
            if let sRawComplete, sRawComplete < 0 {
                throw ConnectedAppsError.invalidResponse
            }
            let sEffectiveComplete = sReportedComplete && sReq > 0 && sFail == 0 && sComp == sReq && sRawComplete != nil
            let sRawRatio = (row["cache_hit_ratio"] as? NSNumber)?.doubleValue ?? 0.0
            return SwarmSeatUsageRollup(
                seatID: sid,
                requests: sReq,
                completedRequests: sComp,
                failedRequests: sFail,
                promptTokens: sPrompt,
                uncachedPromptTokens: sUncached,
                cachedPromptTokens: sCached,
                completionTokens: sOut,
                totalTokens: sTotal,
                completeTotalTokens: sEffectiveComplete ? sRawComplete : nil,
                cacheHitRatio: sRawRatio.isFinite ? min(1.0, max(0.0, sRawRatio)) : 0.0,
                usageComplete: sEffectiveComplete,
                models: row["models"] as? [String] ?? [],
                receiptIDs: row["receipt_ids"] as? [String] ?? []
            )
        }
        // Fail closed if reported fields contradict completeness.
        let effectiveComplete = reportedComplete
            && requests > 0
            && failed == 0
            && completed == requests
            && rawCompleteTotal != nil
            && !seats.contains(where: { !$0.usageComplete })
        return SwarmUsageRollup(
            swarmID: swarmID,
            requests: requests,
            completedRequests: completed,
            failedRequests: failed,
            seatCount: seatCount,
            promptTokens: promptTokens,
            uncachedPromptTokens: uncachedPromptTokens,
            cachedPromptTokens: cachedPromptTokens,
            completionTokens: completionTokens,
            totalTokens: totalTokens,
            completeTotalTokens: effectiveComplete ? rawCompleteTotal : nil,
            cacheHitRatio: ratio.isFinite ? min(1.0, max(0.0, ratio)) : 0.0,
            usageComplete: effectiveComplete,
            seats: seats
        )
    }
}

@MainActor
final class SwarmStore: ObservableObject {
    @Published private(set) var swarms: [SwarmDefinition] = []
    @Published private(set) var notice: String?

    let directory: URL
    private var file: URL { directory.appendingPathComponent("swarms.json") }
    private var runsDirectory: URL { directory.appendingPathComponent("runs", isDirectory: true) }
    var worktreesDirectory: URL { directory.appendingPathComponent("worktrees", isDirectory: true) }
    private static let byteLimit = 1_048_576
    private static let maxRunLogBytes: off_t = 1_048_576
    private static let maxRunLogs = 20

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Malibu/Swarms", isDirectory: true)
        do { try prepareDirectory(self.directory); try load() }
        catch { notice = "Swarms could not be loaded. Check Application Support permissions." }
    }

    func save(_ swarm: SwarmDefinition) throws {
        try swarm.validate()
        var next = swarms
        if let index = next.firstIndex(where: { $0.id == swarm.id }) { next[index] = swarm }
        else { next.append(swarm) }
        guard next.count <= 100 else { throw SwarmStoreFailure.limit }
        try persist(next)
        swarms = next
        notice = nil
    }

    func remove(_ swarm: SwarmDefinition) throws {
        let next = swarms.filter { $0.id != swarm.id }
        try persist(next)
        swarms = next
        notice = nil
    }

    /// Appends one ATIF v2.0-style board event to a 0600 NDJSON file inside a 0700 directory.
    func appendBoardEvent(_ event: SwarmBoardEvent) {
        guard SwarmTagValidation.isValid(event.swarmID) else { return }
        do {
            try prepareDirectory(directory)
            try prepareDirectory(runsDirectory)
            let logFile = runsDirectory.appendingPathComponent("\(event.swarmID).atif-e.jsonl")
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var line = try encoder.encode(event)
            line.append(0x0A)
            let fd = open(logFile.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(),
                  info.st_nlink == 1,
                  info.st_size <= Self.maxRunLogBytes,
                  fchmod(fd, 0o600) == 0
            else { return }
            line.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                var written = 0
                while written < line.count {
                    let n = write(fd, base.advanced(by: written), line.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
            if event.type == "swarm_start" {
                pruneOldRunLogs()
            }
        } catch {
            // Board logging is best-effort local telemetry; never fail a swarm run.
        }
    }

    private func pruneOldRunLogs() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: runsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let logs = urls.filter { $0.lastPathComponent.hasSuffix(".atif-e.jsonl") }
        guard logs.count > Self.maxRunLogs else { return }
        let sorted = logs.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for stale in sorted.dropFirst(Self.maxRunLogs) {
            try? fm.removeItem(at: stale)
        }
    }

    private func prepareDirectory(_ dir: URL) throws {
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SwarmStoreFailure.unsafeFile }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), fchmod(fd, 0o700) == 0
        else { throw SwarmStoreFailure.unsafeFile }
    }

    private func load() throws {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { swarms = []; return }
            throw SwarmStoreFailure.unsafeFile
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1,
              info.st_size <= Self.byteLimit, fchmod(fd, 0o600) == 0
        else { throw SwarmStoreFailure.unsafeFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: Self.byteLimit + 1) ?? Data()
        guard data.count <= Self.byteLimit else { throw SwarmStoreFailure.unsafeFile }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch { throw SwarmStoreFailure.unsafeFile }
        let decoded = try JSONDecoder().decode([SwarmDefinition].self, from: data)
        guard decoded.count <= 100, Set(decoded.map(\.id)).count == decoded.count else { throw SwarmStoreFailure.limit }
        for item in decoded { try item.validate() }
        swarms = decoded
    }

    private func persist(_ items: [SwarmDefinition]) throws {
        try prepareDirectory(directory)
        let data = try JSONEncoder().encode(items)
        guard data.count <= Self.byteLimit else { throw SwarmStoreFailure.limit }
        let temp = directory.appendingPathComponent(".swarms-\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SwarmStoreFailure.unsafeFile }
        var closed = false
        defer {
            if !closed { close(fd) }
            try? FileManager.default.removeItem(at: temp)
        }
        let ok = data.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return true }
            var written = 0
            while written < data.count {
                let n = write(fd, base.advanced(by: written), data.count - written)
                if n <= 0 { return false }
                written += n
            }
            return true
        }
        guard ok, fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw SwarmStoreFailure.unsafeFile }
        close(fd)
        closed = true
        guard rename(temp.path, file.path) == 0 else { throw SwarmStoreFailure.unsafeFile }
    }
}
