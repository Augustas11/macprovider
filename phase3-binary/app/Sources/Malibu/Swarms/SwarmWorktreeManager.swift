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
    case diffTooLarge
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
        case .diffTooLarge:
            return "This seat's diff exceeded the 256 KiB safety limit and cannot be applied automatically."
        case .applyConflict(let detail):
            return "Could not apply diff cleanly to the workspace: \(detail)"
        }
    }
}

/// Manages isolated per-seat `git worktree` checkouts for Legion coding swarms.
/// Every git invocation uses argv arrays (never a shell), sanitized environment,
/// bounded output, and atomic process-group reaping via `posix_spawn`.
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
        let handle = SwarmWorktreeHandle(seatID: seatID, repoRoot: repoRoot, worktreeURL: worktreeURL)
        do {
            let result = try await runGit(
                arguments: ["-C", repoRoot.path, "worktree", "add", "--detach", worktreeURL.path, "HEAD"],
                timeoutSeconds: 30
            )
            guard result.exitCode == 0 else {
                await cleanupWorktree(handle)
                throw SwarmWorktreeError.commandFailed(SwarmATIFExport.redactSecrets(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            return handle
        } catch {
            await cleanupWorktree(handle)
            throw error
        }
    }

    /// Captures tracked AND newly created (untracked, non-ignored) file changes inside the
    /// disposable worktree by running `git add -N -- .` before `git diff --no-color HEAD`.
    /// Fails closed with `.diffTooLarge` if output exceeds `maxBytes`.
    static func captureDiff(handle: SwarmWorktreeHandle, maxBytes: Int = maxDiffBytes) async throws -> String {
        _ = try? await runGit(
            arguments: ["-C", handle.worktreeURL.path, "add", "-N", "--", "."],
            timeoutSeconds: 15
        )
        let result = try await runGit(
            arguments: ["-C", handle.worktreeURL.path, "diff", "--no-color", "HEAD"],
            timeoutSeconds: 30,
            maxOutputBytes: maxBytes
        )
        guard result.exitCode == 0 else {
            throw SwarmWorktreeError.commandFailed(SwarmATIFExport.redactSecrets(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        guard !result.stdoutTruncated else {
            throw SwarmWorktreeError.diffTooLarge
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
            throw SwarmWorktreeError.applyConflict(SwarmATIFExport.redactSecrets(check.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let apply = try await runGit(
            arguments: ["-C", repoRoot.path, "apply", "-"],
            stdin: patchData,
            timeoutSeconds: 15
        )
        guard apply.exitCode == 0 else {
            throw SwarmWorktreeError.applyConflict(SwarmATIFExport.redactSecrets(apply.stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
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

    static func cleanupRun(repoRoot: URL, handles: [SwarmWorktreeHandle], runDirectory: URL) async {
        for handle in handles {
            _ = try? await runGit(
                arguments: ["-C", repoRoot.path, "worktree", "remove", "--force", handle.worktreeURL.path],
                timeoutSeconds: 15
            )
            try? FileManager.default.removeItem(at: handle.worktreeURL)
        }
        try? FileManager.default.removeItem(at: runDirectory)
        _ = try? await runGit(
            arguments: ["-C", repoRoot.path, "worktree", "prune"],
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

    private static func runGit(
        arguments: [String],
        stdin: Data? = nil,
        timeoutSeconds: TimeInterval,
        maxOutputBytes: Int = 65_536
    ) async throws -> SwarmSubprocessRunner.ProcessOutput {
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

/// Bounded subprocess runner using `posix_spawn` with atomic `POSIX_SPAWN_SETPGROUP`,
/// non-blocking `stdin`/`stdout`/`stderr` I/O (`F_SETNOSIGPIPE`), caller cancellation
/// forwarding (`withTaskCancellationHandler`), and `SIGTERM -> 2s -> SIGKILL` reaping.
enum SwarmSubprocessRunner {
    struct ProcessOutput: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let stdoutTruncated: Bool
    }

    static func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        extraEnvironment: [String: String] = [:],
        stdin: Data? = nil,
        timeoutSeconds: TimeInterval,
        maxOutputBytes: Int = 65_536
    ) async throws -> ProcessOutput {
        let baseEnv = (try? ProcessEnvironmentSanitizer.sanitized(from: ProcessInfo.processInfo.environment)) ?? ["PATH": "/usr/bin:/bin"]
        var env = baseEnv
        for (k, v) in extraEnvironment {
            guard ProcessEnvironmentSanitizer.isSafeValue(v) else {
                throw ConnectedAppsError.invalidConfiguration
            }
            env[k] = v
        }

        let worker = Task.detached(priority: .utility) { () throws -> ProcessOutput in
            var outFDs: [Int32] = [-1, -1]
            var errFDs: [Int32] = [-1, -1]
            var inFDs: [Int32] = [-1, -1]
            guard pipe(&outFDs) == 0 else { throw SwarmWorktreeError.commandFailed("pipe(stdout) failed") }
            defer {
                if outFDs[0] >= 0 { close(outFDs[0]) }
                if outFDs[1] >= 0 { close(outFDs[1]) }
            }
            guard pipe(&errFDs) == 0 else { throw SwarmWorktreeError.commandFailed("pipe(stderr) failed") }
            defer {
                if errFDs[0] >= 0 { close(errFDs[0]) }
                if errFDs[1] >= 0 { close(errFDs[1]) }
            }
            if stdin != nil {
                guard pipe(&inFDs) == 0 else { throw SwarmWorktreeError.commandFailed("pipe(stdin) failed") }
            }
            defer {
                if inFDs[0] >= 0 { close(inFDs[0]) }
                if inFDs[1] >= 0 { close(inFDs[1]) }
            }

            var attr: posix_spawnattr_t?
            var actions: posix_spawn_file_actions_t?
            guard posix_spawnattr_init(&attr) == 0 else { throw SwarmWorktreeError.commandFailed("posix_spawnattr_init failed") }
            defer { posix_spawnattr_destroy(&attr) }
            guard posix_spawn_file_actions_init(&actions) == 0 else { throw SwarmWorktreeError.commandFailed("posix_spawn_file_actions_init failed") }
            defer { posix_spawn_file_actions_destroy(&actions) }

            let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
            guard posix_spawnattr_setflags(&attr, flags) == 0,
                  posix_spawnattr_setpgroup(&attr, 0) == 0
            else { throw SwarmWorktreeError.commandFailed("posix_spawnattr_setpgroup failed") }

            if stdin != nil {
                guard posix_spawn_file_actions_adddup2(&actions, inFDs[0], STDIN_FILENO) == 0 else {
                    throw SwarmWorktreeError.commandFailed("dup2(stdin) failed")
                }
            } else {
                guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0 else {
                    throw SwarmWorktreeError.commandFailed("open(/dev/null) failed")
                }
            }
            guard posix_spawn_file_actions_adddup2(&actions, outFDs[1], STDOUT_FILENO) == 0,
                  posix_spawn_file_actions_adddup2(&actions, errFDs[1], STDERR_FILENO) == 0
            else { throw SwarmWorktreeError.commandFailed("dup2(stdout/stderr) failed") }

            if let workingDirectory {
                guard posix_spawn_file_actions_addchdir_np(&actions, workingDirectory.path) == 0 else {
                    throw SwarmWorktreeError.commandFailed("chdir failed")
                }
            }

            let allArgs = [executablePath] + arguments
            let argv = allArgs.map { strdup($0) } + [nil]
            let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer {
                for ptr in argv { free(ptr) }
                for ptr in envp { free(ptr) }
            }

            var pid: pid_t = 0
            let spawnErr = argv.withUnsafeBufferPointer { argBuf in
                envp.withUnsafeBufferPointer { envBuf in
                    posix_spawn(
                        &pid,
                        executablePath,
                        &actions,
                        &attr,
                        UnsafeMutablePointer(mutating: argBuf.baseAddress!),
                        UnsafeMutablePointer(mutating: envBuf.baseAddress!)
                    )
                }
            }
            guard spawnErr == 0, pid > 0 else {
                throw SwarmWorktreeError.commandFailed("posix_spawn failed with errno \(spawnErr)")
            }

            // Close child-side pipe ends in parent immediately.
            close(outFDs[1]); outFDs[1] = -1
            close(errFDs[1]); errFDs[1] = -1
            if inFDs[0] >= 0 { close(inFDs[0]); inFDs[0] = -1 }

            _ = fcntl(outFDs[0], F_SETFL, O_NONBLOCK)
            _ = fcntl(errFDs[0], F_SETFL, O_NONBLOCK)
            if inFDs[1] >= 0 {
                _ = fcntl(inFDs[1], F_SETFL, O_NONBLOCK)
                _ = fcntl(inFDs[1], F_SETNOSIGPIPE, 1)
            }

            var outData = Data()
            var errData = Data()
            var stdoutTruncated = false
            var stdinOffset = 0
            let stdinBytes = stdin ?? Data()

            func drain(_ fd: Int32, into buf: inout Data, trackTruncation: Bool) {
                var chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.read(fd, &chunk, chunk.count)
                    if n <= 0 { break }
                    let remaining = max(0, maxOutputBytes - buf.count)
                    if remaining > 0 {
                        buf.append(contentsOf: chunk.prefix(min(n, remaining)))
                    }
                    if trackTruncation && n > remaining {
                        stdoutTruncated = true
                    }
                }
            }

            func pumpStdin() {
                guard inFDs[1] >= 0 else { return }
                if stdinOffset >= stdinBytes.count {
                    close(inFDs[1]); inFDs[1] = -1
                    return
                }
                stdinBytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    while stdinOffset < stdinBytes.count {
                        let n = Darwin.write(inFDs[1], base.advanced(by: stdinOffset), stdinBytes.count - stdinOffset)
                        if n > 0 {
                            stdinOffset += n
                        } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                            break
                        } else {
                            // Child closed stdin (EPIPE) or error: close write end cleanly.
                            close(inFDs[1]); inFDs[1] = -1
                            break
                        }
                    }
                }
                if inFDs[1] >= 0 && stdinOffset >= stdinBytes.count {
                    close(inFDs[1]); inFDs[1] = -1
                }
            }

            let deadline = Date().addingTimeInterval(max(1.0, timeoutSeconds))
            var status: Int32 = 0
            var exited = false
            var timedOut = false
            var cancelled = false

            while !exited {
                pumpStdin()
                drain(outFDs[0], into: &outData, trackTruncation: true)
                drain(errFDs[0], into: &errData, trackTruncation: false)

                let w = waitpid(pid, &status, WNOHANG)
                if w == pid {
                    exited = true
                    break
                }
                if w < 0 && errno == ECHILD {
                    exited = true
                    break
                }
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                if Date() >= deadline {
                    timedOut = true
                    break
                }
                usleep(20_000)
            }

            if inFDs[1] >= 0 { close(inFDs[1]); inFDs[1] = -1 }

            if !exited {
                _ = kill(-pid, SIGTERM)
                _ = kill(pid, SIGTERM)
                let graceEnd = Date().addingTimeInterval(2.0)
                while Date() < graceEnd {
                    drain(outFDs[0], into: &outData, trackTruncation: true)
                    drain(errFDs[0], into: &errData, trackTruncation: false)
                    let w = waitpid(pid, &status, WNOHANG)
                    if w == pid || (w < 0 && errno == ECHILD) {
                        exited = true
                        break
                    }
                    usleep(20_000)
                }
                // Always SIGKILL the entire process group to reap any surviving descendants.
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
                if !exited {
                    _ = waitpid(pid, &status, 0)
                }
            } else {
                // Reap any stray background descendants left in the child's process group.
                _ = kill(-pid, SIGKILL)
            }

            drain(outFDs[0], into: &outData, trackTruncation: true)
            drain(errFDs[0], into: &errData, trackTruncation: false)

            if cancelled {
                throw CancellationError()
            }
            let exitCode: Int32
            if timedOut {
                exitCode = 124
            } else if (status & 0x7F) == 0 {
                exitCode = (status >> 8) & 0xFF
            } else {
                exitCode = 128 + (status & 0x7F)
            }
            let stdout = String(decoding: outData, as: UTF8.self)
            var stderr = String(decoding: errData, as: UTF8.self)
            if timedOut && stderr.isEmpty {
                stderr = "Command timed out after \(Int(timeoutSeconds))s."
            }
            return ProcessOutput(exitCode: exitCode, stdout: stdout, stderr: stderr, stdoutTruncated: stdoutTruncated)
        }

        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
