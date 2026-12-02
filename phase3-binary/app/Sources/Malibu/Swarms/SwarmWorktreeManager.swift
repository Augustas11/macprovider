import Darwin
import Foundation

struct SwarmWorktreeHandle: Equatable, Sendable {
    let seatID: String
    let repoRoot: URL
    let worktreeURL: URL
}

enum SwarmWorktreeError: Error, LocalizedError, Equatable {
    case notAGitRepository
    case invalidIdentifier
    case unsafeDirectory
    case commandFailed(String)
    case emptyDiff
    case applyConflict(String)

    var errorDescription: String? {
        switch self {
        case .notAGitRepository:
            return "The selected workspace folder is not a Git repository."
        case .invalidIdentifier:
            return "Invalid swarm or seat identifier for worktree isolation."
        case .unsafeDirectory:
            return "Could not prepare a private worktree directory in Application Support."
        case .commandFailed(let detail):
            return "Git worktree operation failed: \(detail)"
        case .emptyDiff:
            return "This seat produced no file changes to apply."
        case .applyConflict(let detail):
            return "Could not apply diff cleanly to the workspace: \(detail)"
        }
    }
}

/// Manages isolated per-seat `git worktree` checkouts for Legion coding swarms.
/// Every git invocation uses argv arrays (never a shell), sanitized environment,
/// bounded output, and process-group reaping on timeout/cancellation.
enum SwarmWorktreeManager {
    static let maxDiffBytes = 262_144

    static func validateGitRepository(at root: URL) async throws -> URL {
        let result = try await runGit(arguments: ["-C", root.path, "rev-parse", "--show-toplevel"], timeoutSeconds: 10)
        guard result.exitCode == 0 else { throw SwarmWorktreeError.notAGitRepository }
        let top = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !top.isEmpty else { throw SwarmWorktreeError.notAGitRepository }
        return URL(fileURLWithPath: top, isDirectory: true)
    }

    static func createWorktree(
        repoRoot: URL,
        swarmRunID: String,
        seatID: String,
        baseDirectory: URL
    ) async throws -> SwarmWorktreeHandle {
        guard SwarmTagValidation.isValid(swarmRunID), SwarmTagValidation.isValid(seatID) else {
            throw SwarmWorktreeError.invalidIdentifier
        }
        let runDir = baseDirectory.appendingPathComponent(swarmRunID, isDirectory: true)
        try preparePrivateDirectory(baseDirectory)
        try preparePrivateDirectory(runDir)
        let worktreeURL = runDir.appendingPathComponent(seatID, isDirectory: true)
        let result = try await runGit(
            arguments: ["-C", repoRoot.path, "worktree", "add", "--detach", worktreeURL.path, "HEAD"],
            timeoutSeconds: 30
        )
        guard result.exitCode == 0 else {
            throw SwarmWorktreeError.commandFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return SwarmWorktreeHandle(seatID: seatID, repoRoot: repoRoot, worktreeURL: worktreeURL)
    }

    static func captureDiff(handle: SwarmWorktreeHandle, maxBytes: Int = maxDiffBytes) async throws -> String {
        let result = try await runGit(
            arguments: ["-C", handle.worktreeURL.path, "diff", "--no-color", "HEAD"],
            timeoutSeconds: 30,
            maxOutputBytes: maxBytes
        )
        guard result.exitCode == 0 else {
            throw SwarmWorktreeError.commandFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result.stdout
    }

    /// Validates patch applicability with `git apply --check` before modifying the user's workspace.
    static func applyDiff(_ diff: String, to repoRoot: URL) async throws {
        let trimmed = diff.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SwarmWorktreeError.emptyDiff }
        let patchData = Data(diff.utf8)
        let check = try await runGit(
            arguments: ["-C", repoRoot.path, "apply", "--check", "-"],
            stdin: patchData,
            timeoutSeconds: 15
        )
        guard check.exitCode == 0 else {
            throw SwarmWorktreeError.applyConflict(check.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let apply = try await runGit(
            arguments: ["-C", repoRoot.path, "apply", "-"],
            stdin: patchData,
            timeoutSeconds: 15
        )
        guard apply.exitCode == 0 else {
            throw SwarmWorktreeError.applyConflict(apply.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static func cleanupWorktree(_ handle: SwarmWorktreeHandle) async {
        _ = try? await runGit(
            arguments: ["-C", handle.repoRoot.path, "worktree", "remove", "--force", handle.worktreeURL.path],
            timeoutSeconds: 15
        )
        try? FileManager.default.removeItem(at: handle.worktreeURL)
        _ = try? await runGit(
            arguments: ["-C", handle.repoRoot.path, "worktree", "prune"],
            timeoutSeconds: 10
        )
    }

    private static func preparePrivateDirectory(_ dir: URL) throws {
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SwarmWorktreeError.unsafeDirectory }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), fchmod(fd, 0o700) == 0
        else { throw SwarmWorktreeError.unsafeDirectory }
    }

    struct ProcessOutput: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func runGit(
        arguments: [String],
        stdin: Data? = nil,
        timeoutSeconds: TimeInterval,
        maxOutputBytes: Int = 65_536
    ) async throws -> ProcessOutput {
        try await SwarmSubprocessRunner.run(
            executablePath: "/usr/bin/git",
            arguments: arguments,
            workingDirectory: nil,
            extraEnvironment: ["GIT_TERMINAL_PROMPT": "0"],
            stdin: stdin,
            timeoutSeconds: timeoutSeconds,
            maxOutputBytes: maxOutputBytes
        )
    }
}

/// Reusable bounded subprocess runner with its own process group (`setpgid`)
/// and clean `SIGTERM -> 2s -> SIGKILL` reaping on cancellation or timeout.
enum SwarmSubprocessRunner {
    static func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        extraEnvironment: [String: String] = [:],
        stdin: Data? = nil,
        timeoutSeconds: TimeInterval,
        maxOutputBytes: Int = 65_536
    ) async throws -> SwarmWorktreeManager.ProcessOutput {
        let baseEnv = (try? ProcessEnvironmentSanitizer.sanitized(from: ProcessInfo.processInfo.environment)) ?? ["PATH": "/usr/bin:/bin"]
        var env = baseEnv
        for (k, v) in extraEnvironment { env[k] = v }

        return try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            if let workingDirectory {
                process.currentDirectoryURL = workingDirectory
            }
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            var inPipe: Pipe?
            if stdin != nil {
                let p = Pipe()
                process.standardInput = p
                inPipe = p
            } else {
                process.standardInput = FileHandle.nullDevice
            }

            try process.run()
            // Put child in its own process group so termination reaps descendants cleanly.
            _ = setpgid(process.processIdentifier, process.processIdentifier)

            if let stdin, let inPipe {
                inPipe.fileHandleForWriting.write(stdin)
                try? inPipe.fileHandleForWriting.close()
            }

            let outFD = outPipe.fileHandleForReading.fileDescriptor
            let errFD = errPipe.fileHandleForReading.fileDescriptor
            _ = fcntl(outFD, F_SETFL, O_NONBLOCK)
            _ = fcntl(errFD, F_SETFL, O_NONBLOCK)
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()

            var outData = Data()
            var errData = Data()
            func drain(_ fd: Int32, into buf: inout Data) {
                var chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.read(fd, &chunk, chunk.count)
                    if n <= 0 { break }
                    let remaining = max(0, maxOutputBytes - buf.count)
                    if remaining > 0 {
                        buf.append(contentsOf: chunk.prefix(min(n, remaining)))
                    }
                }
            }

            let deadline = Date().addingTimeInterval(max(1.0, timeoutSeconds))
            var timedOut = false
            var cancelled = false
            while process.isRunning {
                drain(outFD, into: &outData)
                drain(errFD, into: &errData)
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                if Date() >= deadline {
                    timedOut = true
                    break
                }
                usleep(25_000)
            }

            if timedOut || cancelled {
                let pgid = process.processIdentifier
                if pgid > 0 {
                    _ = kill(-pgid, SIGTERM)
                    let graceEnd = Date().addingTimeInterval(2.0)
                    while process.isRunning && Date() < graceEnd {
                        usleep(25_000)
                    }
                    if process.isRunning {
                        _ = kill(-pgid, SIGKILL)
                    }
                }
                process.waitUntilExit()
            }

            drain(outFD, into: &outData)
            drain(errFD, into: &errData)
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()

            if cancelled {
                throw CancellationError()
            }
            let code: Int32 = timedOut ? 124 : process.terminationStatus
            let stdout = String(decoding: outData, as: UTF8.self)
            var stderr = String(decoding: errData, as: UTF8.self)
            if timedOut && stderr.isEmpty {
                stderr = "Command timed out after \(Int(timeoutSeconds))s."
            }
            return SwarmWorktreeManager.ProcessOutput(exitCode: code, stdout: stdout, stderr: stderr)
        }.value
    }
}
