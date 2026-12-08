import Darwin
import Foundation

/// Only fixed app-owned command names reach the login-shell resolver.
enum TerminalHarness: String, CaseIterable, Identifiable {
    case shell, claudeCode, codex, openCode, crush, goose

    var id: String { rawValue }
    var title: String {
        switch self {
        case .shell: return "Shell"
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .openCode: return "OpenCode"
        case .crush: return "Crush"
        case .goose: return "Goose"
        }
    }
    var command: String {
        switch self {
        case .shell: return "zsh"
        case .claudeCode: return "claude"
        case .codex: return "codex"
        case .openCode: return "opencode"
        case .crush: return "crush"
        case .goose: return "goose"
        }
    }
    var connectedApp: ConnectedApp? {
        switch self {
        case .codex: return .codex
        case .openCode: return .openCode
        case .crush: return .crush
        case .goose: return .goose
        default: return nil
        }
    }
}

struct HarnessExecutable: Sendable {
    let url: URL
    let loginPath: String
}

@MainActor
final class HarnessCatalog: ObservableObject {
    @Published private(set) var executables: [TerminalHarness: HarnessExecutable] = [:]
    @Published private(set) var commandExecutables: [String: HarnessExecutable] = [:]
    @Published private(set) var detected = false
    @Published private(set) var detecting = false
    private var detection: Task<([TerminalHarness: HarnessExecutable], [String: HarnessExecutable]), Never>?
    private var detectionToken = UUID()
    private let resolver: @Sendable (String) async -> HarnessExecutable?

    init(resolver: @escaping @Sendable (String) async -> HarnessExecutable? = HarnessCatalog.resolve) {
        self.resolver = resolver
    }

    func isInstalled(_ harness: TerminalHarness) -> Bool {
        harness == .shell || executables[harness] != nil
    }

    func executable(for command: String) -> HarnessExecutable? {
        commandExecutables[command]
    }

    /// Concurrent callers share the same detection, including negative results.
    func detect() async {
        if detected { return }
        if detection == nil {
            detectionToken = UUID()
            let resolver = resolver
            detection = Task {
                var result: [TerminalHarness: HarnessExecutable] = [:]
                var byCommand: [String: HarnessExecutable] = [:]
                for harness in TerminalHarness.allCases where harness != .shell {
                    if Task.isCancelled { return (result, byCommand) }
                    if let executable = await resolver(harness.command) {
                        result[harness] = executable
                        byCommand[harness.command] = executable
                    }
                }
                for extra in ["pi", "hermes"] {
                    if Task.isCancelled { return (result, byCommand) }
                    if let executable = await resolver(extra) {
                        byCommand[extra] = executable
                    }
                }
                return (result, byCommand)
            }
        }
        let token = detectionToken
        let task = detection
        detecting = true
        if let task {
            let resolved = await task.value
            guard token == detectionToken else { return }
            executables = resolved.0
            commandExecutables = resolved.1
        }
        guard token == detectionToken else { return }
        detected = true
        detecting = false
    }

    /// Drops the session cache, including negative results, and resolves again.
    func redetect() async {
        detectionToken = UUID()
        detection?.cancel()
        detection = nil
        detected = false
        await detect()
    }

    nonisolated static func resolve(_ command: String) async -> HarnessExecutable? {
        await resolve(command, environment: ProcessInfo.processInfo.environment)
    }

    static let resolvableCommands: Set<String> = Set(
        TerminalHarness.allCases.filter { $0 != .shell }.map(\.command) + ["pi", "hermes"]
    )

    nonisolated static func resolve(_ command: String, environment inherited: [String: String]) async -> HarnessExecutable? {
        guard resolvableCommands.contains(command) else { return nil }
        return await Task.detached(priority: .utility) {
            let pipe = Pipe()
            var outputBytes = Data()
            var overflowed = false
            guard let environment = try? ProcessEnvironmentSanitizer.sanitized(from: inherited) else { return nil }
            let descriptor = pipe.fileHandleForReading.fileDescriptor
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
            defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
            func drain() {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    if count <= 0 { return }
                    guard outputBytes.count + count <= 16_384 else { overflowed = true; return }
                    outputBytes.append(contentsOf: buffer.prefix(count))
                }
            }
            // Establish the process group atomically at spawn, before any
            // login startup script can launch children.
            var attributes: posix_spawnattr_t?
            var actions: posix_spawn_file_actions_t?
            guard posix_spawnattr_init(&attributes) == 0 else { return nil }
            defer { posix_spawnattr_destroy(&attributes) }
            guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
            defer { posix_spawn_file_actions_destroy(&actions) }
            var noncePipe = [Int32](repeating: -1, count: 2)
            guard Darwin.pipe(&noncePipe) == 0 else { return nil }
            defer {
                if noncePipe[0] >= 0 { close(noncePipe[0]) }
                if noncePipe[1] >= 0 { close(noncePipe[1]) }
            }
            guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP)) == 0,
                  posix_spawnattr_setpgroup(&attributes, 0) == 0,
                  posix_spawn_file_actions_adddup2(&actions, noncePipe[0], STDIN_FILENO) == 0,
                  posix_spawn_file_actions_addclose(&actions, noncePipe[0]) == 0,
                  posix_spawn_file_actions_addclose(&actions, noncePipe[1]) == 0,
                  posix_spawn_file_actions_adddup2(&actions, pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
                  posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
                  posix_spawn_file_actions_addclose(&actions, descriptor) == 0,
                  posix_spawn_file_actions_addclose(&actions, pipe.fileHandleForWriting.fileDescriptor) == 0 else { return nil }
            // The nonce stays off argv. The script reads it from stdin, so a login
            // profile that only inspects the command line cannot seal a block.
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let arguments = ["/bin/zsh", "-lc", loginProbeScript()]
            let argv = arguments.map { strdup($0) } + [nil]
            let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer {
                for pointer in argv { free(pointer) }
                for pointer in envp { free(pointer) }
            }
            var pid: pid_t = 0
            let spawned = argv.withUnsafeBufferPointer { args in
                envp.withUnsafeBufferPointer { env in
                    posix_spawn(&pid, "/bin/zsh", &actions, &attributes,
                                UnsafeMutablePointer(mutating: args.baseAddress!),
                                UnsafeMutablePointer(mutating: env.baseAddress!))
                }
            }
            guard spawned == 0 else { return nil }
            let nonceBytes = Array(nonce.utf8)
            let wrote = nonceBytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(noncePipe[1], base, raw.count)
            }
            close(noncePipe[0]); noncePipe[0] = -1
            close(noncePipe[1]); noncePipe[1] = -1
            let nonceDelivered = wrote == nonceBytes.count
            try? pipe.fileHandleForWriting.close()
            let deadline = Date().addingTimeInterval(5)
            // WNOWAIT preserves the leader's identity until group cleanup is
            // complete, including when it exits before an overflowing child.
            var info = siginfo_t()
            var exited = false
            while Date() < deadline && !overflowed {
                drain()
                if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid {
                    exited = true
                    break
                }
                usleep(10_000)
            }
            drain()
            // Successful startup scripts can also leave background children.
            // Keep the unreaped leader's PID reserved through both signals.
            _ = kill(-pid, SIGTERM)
            usleep(100_000)
            _ = kill(-pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            // Lossy decode keeps a non-UTF-8 startup byte from hiding the ASCII block.
            guard nonceDelivered, exited, status == 0, !overflowed else { return nil }
            let output = String(decoding: outputBytes, as: UTF8.self)
            // Startup text cannot name an executable. The shell only returns PATH,
            // inside the one block sealed by the stdin nonce.
            return finishResolution(command: command, output: output, nonce: nonce, environment: environment)

        }.value
    }
    nonisolated static func validatedLoginPath(_ path: String) -> String? {
        guard ProcessEnvironmentSanitizer.isSafeValue(path) else { return nil }
        let entries = path.split(separator: ":", omittingEmptySubsequences: false)
        guard !entries.isEmpty, entries.allSatisfy({ $0.hasPrefix("/") }) else { return nil }
        return path
    }

    /// Directories checked when the login shell's PATH does not contain the CLI.
    /// User install roots come before the system prefixes. `~/bin` is intentionally absent.
    static let homeRelativeFallbackSuffixes: [String] = [
        ".local/bin",
        ".claude/local",
        ".hermes/bin",
        ".npm-global/bin",
        ".bun/bin",
        ".volta/bin",
        ".cargo/bin",
        ".mise/shims",
        ".asdf/shims",
    ]
    static let absoluteFallbackDirectories: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
    ]

    /// Constant script. The command name and the nonce are not interpolated, so a
    /// login-profile function cannot replace `whence`, `printf`, or `true`.
    nonisolated static func loginProbeScript() -> String {
        """
        expected=$(/bin/dd bs=32 count=1 2>/dev/null) || exit 1
        /usr/bin/printf '%s' "$expected" | /usr/bin/grep -Eq '^[0-9a-f]{32}$' || exit 1
        /usr/bin/printf '\\0%s\\0' "MALIBU_HARNESS_BEGIN_${expected}"
        /usr/bin/printf '%s\\0' "$PATH"
        /usr/bin/printf '%s\\0' "MALIBU_HARNESS_END_${expected}"
        """
    }

    nonisolated static func probeMarker(begin: Bool, nonce: String) -> String {
        (begin ? "MALIBU_HARNESS_BEGIN_" : "MALIBU_HARNESS_END_") + nonce
    }

    /// Returns the login PATH from the single NUL-framed block. The block carries
    /// no executable path: startup stdout cannot choose the binary. Zero matches,
    /// or more than one, fail closed.
    nonisolated static func parseLoginProbe(_ output: String, nonce: String) -> String? {
        guard isProbeNonce(nonce) else { return nil }
        let begin = probeMarker(begin: true, nonce: nonce)
        let end = probeMarker(begin: false, nonce: nonce)
        let fields = output.split(separator: "\u{0}", omittingEmptySubsequences: false).map(String.init)
        guard fields.count >= 3 else { return nil }
        var matches: [String] = []
        for index in 0..<(fields.count - 2) where fields[index] == begin && fields[index + 2] == end {
            matches.append(fields[index + 1])
        }
        guard matches.count == 1 else { return nil }
        return validatedLoginPath(matches[0])
    }

    nonisolated static func finishResolution(command: String, output: String, nonce: String, environment: [String: String]) -> HarnessExecutable? {
        guard isResolvableCommandToken(command),
              let loginPath = parseLoginProbe(output, nonce: nonce) else { return nil }
        if let found = executableOnLoginPath(command: command, loginPath: loginPath) {
            return found
        }
        return fallbackExecutable(command: command, home: environment["HOME"], loginPath: loginPath)
    }

    nonisolated static func executableOnLoginPath(command: String, loginPath: String) -> HarnessExecutable? {
        guard isResolvableCommandToken(command), validatedLoginPath(loginPath) != nil else { return nil }
        for raw in loginPath.split(separator: ":") {
            var directory = String(raw)
            while directory.count > 1 && directory.hasSuffix("/") { directory.removeLast() }
            guard isSafeDirectory(directory) else { continue }
            if let found = executable(atPath: directory + "/" + command, loginPath: loginPath) {
                return found
            }
        }
        return nil
    }

    nonisolated static func fallbackExecutable(command: String, home: String?, loginPath: String) -> HarnessExecutable? {
        guard isResolvableCommandToken(command), validatedLoginPath(loginPath) != nil else { return nil }
        var directories: [String] = []
        if let root = validatedFallbackHome(home) {
            for suffix in homeRelativeFallbackSuffixes {
                guard let directory = fallbackDirectory(root: root, suffix: suffix) else { continue }
                directories.append(directory)
            }
        }
        for directory in absoluteFallbackDirectories where isSafeDirectory(directory) {
            directories.append(directory)
        }
        for directory in directories {
            guard let prepended = loginPathPrepending(directory, to: loginPath) else { continue }
            let candidate = directory + "/" + command
            if let found = executable(atPath: candidate, loginPath: prepended) {
                return found
            }
        }
        return nil
    }

    nonisolated static func loginPathPrepending(_ directory: String, to loginPath: String) -> String? {
        guard isSafeDirectory(directory), let base = validatedLoginPath(loginPath) else { return nil }
        let entries = base.split(separator: ":").map(String.init)
        if entries.contains(directory) { return base }
        return validatedLoginPath(directory + ":" + base)
    }

    nonisolated static func executable(atPath path: String, loginPath: String) -> HarnessExecutable? {
        guard let loginPath = validatedLoginPath(loginPath), isExecutableRegularFile(atPath: path) else { return nil }
        return HarnessExecutable(url: URL(fileURLWithPath: path).resolvingSymlinksInPath(), loginPath: loginPath)
    }

    nonisolated static func isExecutableRegularFile(atPath path: String) -> Bool {
        guard isSafeProbePath(path) else { return false }
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    nonisolated static func parseResolution(_ output: String) -> HarnessExecutable? {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 3, lines[2].isEmpty else { return nil }
        let path = String(lines[0])
        guard path.hasPrefix("/"), ProcessEnvironmentSanitizer.isSafeValue(path),
              FileManager.default.isExecutableFile(atPath: path),
              let loginPath = validatedLoginPath(String(lines[1])) else { return nil }
        return HarnessExecutable(url: URL(fileURLWithPath: path).resolvingSymlinksInPath(), loginPath: loginPath)
    }

    nonisolated private static func isResolvableCommandToken(_ command: String) -> Bool {
        guard resolvableCommands.contains(command),
              let first = command.unicodeScalars.first,
              first.value >= 0x61 && first.value <= 0x7A else { return false }
        return command.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x61 && scalar.value <= 0x7A) || (scalar.value >= 0x30 && scalar.value <= 0x39)
        }
    }

    nonisolated private static func isProbeNonce(_ nonce: String) -> Bool {
        nonce.count == 32 && nonce.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
        }
    }

    nonisolated private static func isSafeProbePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"),
              !path.contains(":"),
              !path.contains("\\"),
              ProcessEnvironmentSanitizer.isSafeValue(path),
              parts.count >= 2,
              parts.first?.isEmpty == true else { return false }
        return parts.dropFirst().allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    nonisolated private static func isSafeDirectory(_ directory: String) -> Bool {
        isSafeProbePath(directory) && !directory.hasSuffix("/")
    }

    nonisolated private static func validatedFallbackHome(_ home: String?) -> String? {
        guard var home else { return nil }
        while home.count > 1 && home.hasSuffix("/") { home.removeLast() }
        guard isSafeDirectory(home) else { return nil }
        return home
    }

    nonisolated private static func fallbackDirectory(root: String, suffix: String) -> String? {
        guard isSafeDirectory(root),
              !suffix.isEmpty,
              !suffix.hasPrefix("/"),
              !suffix.hasSuffix("/"),
              suffix.split(separator: "/").allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let directory = root + "/" + suffix
        guard isSafeDirectory(directory), directory.hasPrefix(root + "/") else { return nil }
        return directory
    }

    nonisolated static func launchEnvironment(loginPath: String,
                                             inherited: [String: String] = ProcessInfo.processInfo.environment,
                                             extra: [String: String] = [:]) throws -> [String: String] {
        guard let path = validatedLoginPath(loginPath) else { throw ConnectedAppsError.invalidConfiguration }
        var environment = extra
        environment["PATH"] = path
        return try ProcessEnvironmentSanitizer.sanitized(from: inherited, extraEnvironment: environment)
    }

}
