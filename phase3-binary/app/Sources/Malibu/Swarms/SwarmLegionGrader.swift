import Foundation

struct SwarmGradeResult: Codable, Equatable, Sendable {
    let seatID: String
    let passed: Bool
    let exitCode: Int32
    let score: Double?
    let output: String
    let durationSeconds: Double
    let diff: String
    /// Set when judges graded the diff instead of a check command.
    var council: SwarmCouncilSummary? = nil
}

/// Deterministic Best-of-N (Legion) grader matching Harbor PR #4299 and scripts/swarm-ride.py.
enum SwarmLegionGrader {
    static let maxGradeCommandBytes = 1024
    static let defaultGradeTimeoutSeconds: TimeInterval = 300

    /// Parses the last finite numeric score from either a JSON line (`{"score": 12.5}`)
    /// or `SCORE=12.5`. Rejects booleans and non-finite (`NaN`/`inf`) values.
    static func parseScore(from stdout: String) -> Double? {
        for rawLine in stdout.split(whereSeparator: \.isNewline).reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("{"), let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rawVal = obj["score"] {
                if let num = rawVal as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                    let val = num.doubleValue
                    if val.isFinite { return val }
                }
            }
            if line.hasPrefix("SCORE=") {
                let raw = String(line.dropFirst("SCORE=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let val = Double(raw), val.isFinite {
                    return val
                }
            }
        }
        return nil
    }

    /// Selects the highest-scoring passing primary (`underTest`) candidate.
    /// Ties break deterministically by seat order (lowest index wins).
    static func selectWinner(
        candidates: [(seatID: String, status: SwarmSeatStatus, underTest: Bool, grade: SwarmGradeResult?)]
    ) -> String? {
        var bestSeatID: String?
        var bestScore: Double = -.infinity
        for candidate in candidates {
            guard candidate.underTest,
                  candidate.status == .succeeded,
                  let grade = candidate.grade,
                  grade.passed
            else { continue }
            let effectiveScore = (grade.score?.isFinite == true) ? (grade.score ?? 0.0) : 0.0
            if bestSeatID == nil || effectiveScore > bestScore {
                bestSeatID = candidate.seatID
                bestScore = effectiveScore
            }
        }
        return bestSeatID
    }

    static func runGradeCommand(
        _ command: String,
        seatID: String,
        in directory: URL,
        diff: String,
        timeoutSeconds: TimeInterval = defaultGradeTimeoutSeconds
    ) async -> SwarmGradeResult {
        let started = Date()
        do {
            let output = try await SwarmSubprocessRunner.run(
                executablePath: "/bin/zsh",
                arguments: ["-lc", command],
                workingDirectory: directory,
                extraEnvironment: ["MALIBU_SEAT_ID": seatID],
                timeoutSeconds: timeoutSeconds,
                maxOutputBytes: 65_536
            )
            let combined = output.stderr.isEmpty ? output.stdout : "\(output.stdout)\n\(output.stderr)"
            return SwarmGradeResult(
                seatID: seatID,
                passed: output.exitCode == 0,
                exitCode: output.exitCode,
                score: parseScore(from: output.stdout),
                output: SwarmRunner.boundedUTF8(combined, maxBytes: 32_768),
                durationSeconds: Date().timeIntervalSince(started),
                diff: diff
            )
        } catch is CancellationError {
            return SwarmGradeResult(
                seatID: seatID,
                passed: false,
                exitCode: 130,
                score: nil,
                output: "Grading cancelled.",
                durationSeconds: Date().timeIntervalSince(started),
                diff: diff
            )
        } catch {
            return SwarmGradeResult(
                seatID: seatID,
                passed: false,
                exitCode: 1,
                score: nil,
                output: "Grading failed to start: \(error.localizedDescription)",
                durationSeconds: Date().timeIntervalSince(started),
                diff: diff
            )
        }
    }
}

/// Launches managed R016 CLI coding harnesses (`Claude Code`, `Codex`, `OpenCode`, `Crush`)
/// non-interactively inside an isolated git worktree with sanitized environment and
/// process-group reaping. Never places API keys or secrets in argv.
enum SwarmCLIHarnessSeatRunner {
    static let supportedHarnesses: [TerminalHarness] = [.claudeCode, .codex, .openCode, .crush]

    static func commandArguments(for harness: TerminalHarness, model: String?) -> [String] {
        switch harness {
        case .claudeCode:
            var args = ["-p"]
            if let model, !model.isEmpty { args += ["--model", model] }
            return args
        case .codex:
            var args = ["exec"]
            if let model, !model.isEmpty { args += ["-m", model] }
            args.append("-")
            return args
        case .openCode:
            var args = ["run"]
            if let model, !model.isEmpty { args += ["-m", model] }
            return args
        case .crush:
            return ["run"]
        default:
            return []
        }
    }

    static func run(
        harness: TerminalHarness,
        model: String?,
        prompt: String,
        in worktreeURL: URL,
        swarmID: String,
        seatID: String,
        timeoutSeconds: TimeInterval = 900
    ) async throws -> String {
        guard supportedHarnesses.contains(harness) else {
            throw ConnectedAppsError.invalidConfiguration
        }
        guard let resolved = await HarnessCatalog.resolve(harness.command) else {
            throw SwarmWorktreeError.commandFailed("\(harness.title) (\(harness.command)) is not installed on PATH.")
        }
        if let model, !model.isEmpty, !ProcessEnvironmentSanitizer.isSafeValue(model) {
            throw ConnectedAppsError.invalidConfiguration
        }
        let args = commandArguments(for: harness, model: model)
        var extraEnv: [String: String] = [
            "PATH": resolved.loginPath,
            "MALIBU_SWARM_ID": swarmID,
            "MALIBU_SEAT_ID": seatID,
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "OPENCODE_DISABLE_PROJECT_CONFIG": "1",
            "OPENCODE_CONFIG_PROJECT_DISABLE": "1",
        ]
        if let model, !model.isEmpty {
            extraEnv["MALIBU_MODEL"] = model
        }
        let output = try await SwarmSubprocessRunner.run(
            executablePath: resolved.url.path,
            arguments: args,
            workingDirectory: worktreeURL,
            extraEnvironment: extraEnv,
            stdin: Data(prompt.utf8),
            timeoutSeconds: timeoutSeconds,
            maxOutputBytes: 65_536
        )
        let combined = output.stderr.isEmpty ? output.stdout : "\(output.stdout)\n\(output.stderr)"
        guard output.exitCode == 0 else {
            let safeDetail = SwarmATIFExport.redactSecrets(SwarmRunner.boundedUTF8(combined, maxBytes: 512))
            throw SwarmWorktreeError.commandFailed("\(harness.title) exited with code \(output.exitCode): \(safeDetail)")
        }
        return combined
    }
}
