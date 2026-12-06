import AppKit
import SwiftTerm
import SwiftUI
import Darwin

/// Owns an ephemeral PTY. Keeping views here preserves scrollback when switching tabs.
@MainActor
final class TerminalSession: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    let harness: TerminalHarness
    let customTitle: String?
    @Published var workingDirectory = FileManager.default.homeDirectoryForCurrentUser
    @Published private(set) var started = false
    @Published private(set) var message: String?
    private(set) var terminalView: EmbeddedProcessTerminalView?
    private var processGroup: pid_t = 0
    private var leaderIdentity: ProcessIdentity?
    private var sessionMembers: [pid_t: ProcessIdentity] = [:]
    private var groupMonitor: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var handoff: URL?
    private var cleanupDirectory: URL?
    private static var active: [UUID: TerminalSession] = [:]
    private var closing = false
    private(set) static var isTerminating = false

    var displayTitle: String { customTitle ?? harness.title }

    /// Test isolation only; production termination is irreversible.
    static func resetTerminationForTesting() {
        precondition(active.isEmpty)
        isTerminating = false
    }

    init(harness: TerminalHarness, customTitle: String? = nil) {
        self.harness = harness
        self.customTitle = customTitle
        super.init()
    }

    /// Keys are checked before any launcher or PTY is created.
    func start(executable: URL?, model: ConnectedModel?, loginPath: String? = nil,
               hasKey: () -> Bool = { ConnectedBuyerKeychain.exists() },
               readKey: @escaping () throws -> String = { try ConnectedBuyerKeychain.read() },
               privateEndpoint: ManagedPrivacyEndpoint? = nil) {
        guard !Self.isTerminating else {
            message = "Malibu is quitting. New terminal sessions cannot start."
            return
        }
        guard !started, !closing else { return }
        guard harness == .shell || hasKey() else {
            message = "Add a buyer key in Other apps"
            return
        }
        if harness != .shell && privateEndpoint == nil {
            guard startupTask == nil else { return }
            guard let executable, let loginPath else { message = "Not installed"; return }
            if harness == .claudeCode && model == nil { message = "Choose a gateway model first."; return }
            if let app = harness.connectedApp {
                do { _ = try ConnectedAppsStore().validateManagedLaunch(app) }
                catch { message = (error as? ConnectedAppsError)?.localizedDescription ?? ConnectedAppsError.conflict.localizedDescription; return }
            }
            message = "Starting the private buyer endpoint…"
            startupTask = Task { [weak self] in
                guard let self, !self.closing, !Self.isTerminating, !Task.isCancelled else { return }
                defer { self.startupTask = nil }
                do {
                    let endpoint = try await ManagedPrivacyConsumer.shared.start(buyerKey: readKey())
                    guard !Task.isCancelled, !self.closing, !Self.isTerminating else { return }
                    self.start(executable: executable, model: model, loginPath: loginPath, hasKey: { true }, privateEndpoint: endpoint)
                } catch {
                    if !Task.isCancelled {
                        self.message = (error as? ConnectedAppsError)?.localizedDescription ?? ConnectedAppsError.privacyUnavailable.localizedDescription
                    }
                }
            }
            return
        }
        do {
            let command: URL
            let arguments: [String]
            let environment: [String: String]
            if harness == .shell {
                let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
                command = executable ?? URL(fileURLWithPath: FileManager.default.isExecutableFile(atPath: shell) ? shell : "/bin/zsh")
                arguments = ["-l"]
                environment = try ProcessEnvironmentSanitizer.sanitized(extraEnvironment: ["TERM": "xterm-256color"])
            } else {
                guard let executable, let loginPath else { message = "Not installed"; return }
                if harness == .claudeCode {
                    guard let model else { message = "Choose a gateway model first."; return }
                    guard let privateEndpoint else { throw ConnectedAppsError.privacyUnavailable }
                    let plan = try ClaudeCodeLauncher.prepare(executable: executable, model: model, endpoint: privateEndpoint, loginPath: loginPath)
                    command = plan.executable
                    arguments = plan.arguments
                    environment = plan.environment
                    handoff = plan.keyHandoff
                    cleanupDirectory = plan.cleanupDirectory
                } else {
                    guard let app = harness.connectedApp else { return }
                    let prepared = try ConnectedAppsStore().prepareEmbeddedLaunch(app, isolated: true, endpoint: privateEndpoint)
                    command = URL(fileURLWithPath: "/bin/sh")
                    arguments = [prepared.launcher.path]
                    handoff = prepared.handoff
                    cleanupDirectory = prepared.cleanupDirectory
                    environment = try HarnessCatalog.launchEnvironment(loginPath: loginPath, extra: ["TERM": "xterm-256color"])
                }
            }
            let view = EmbeddedProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
            view.onTermination = { [weak self] exitCode in
                self?.processTerminated(exitCode: exitCode)
            }
            view.startProcess(executable: command.path, args: arguments,
                              environment: environment.map { "\($0.key)=\($0.value)" },
                              currentDirectory: workingDirectory.path)
            guard view.process.running, view.process.shellPid > 1 else {
                cleanup()
                message = "The terminal could not start."
                return
            }
            processGroup = view.process.shellPid
            leaderIdentity = Self.identity(of: processGroup)
            // forkpty returns in the parent before the child's setsid. Bound
            // this short startup barrier before exposing a running session.
            for _ in 0..<100 {
                sessionMembers = Self.members(ofSession: processGroup)
                if !sessionMembers.isEmpty { break }
                usleep(1_000)
            }
            if sessionMembers.isEmpty, let leaderIdentity { sessionMembers[processGroup] = leaderIdentity }
            monitorGroup()
            terminalView = view
            started = true
            message = harness == .shell ? nil : "Configured. Client compatibility has not been verified."
            Self.active[id] = self
        } catch {
            cleanup()
            message = (error as? ConnectedAppsError)?.localizedDescription ?? "Set up this harness in Apps before launching."
        }
    }

    /// Launches a local coding tool inside an embedded PTY against this Mac's
    /// loopback API, reading the 0600 `~/.config/macprovider/local-api.key`
    /// inside a `set +x` launcher script so no secret appears in argv.
    static func buildLocalLaunchScript(
        spec: LocalHarnessLaunchSpec,
        executablePath: String,
        keyFilePath: String
    ) throws -> String {
        let placeholder = LocalAPIHarness.keyFileSubshellPlaceholder
        var envLines: [String] = []
        for key in spec.env.keys.sorted() {
            guard ProcessEnvironmentSanitizer.isSafeKey(key) else {
                throw ConnectedAppsError.invalidConfiguration
            }
            let value = spec.env[key] ?? ""
            if value == placeholder {
                envLines.append("\(key)=\"$KEY_VALUE\"")
            } else if value.contains(placeholder) {
                let segments = value.components(separatedBy: placeholder).map { segment in
                    segment.isEmpty ? "" : ConnectedAppConfiguration.shell(segment)
                }
                envLines.append("\(key)=\(segments.joined(separator: "\"$KEY_VALUE\""))")
            } else {
                envLines.append("\(key)=\(ConnectedAppConfiguration.shell(value))")
            }
            envLines.append("export \(key)")
        }
        let argPart = spec.args.map(ConnectedAppConfiguration.shell).joined(separator: " ")
        let execLine = argPart.isEmpty
            ? "exec \(ConnectedAppConfiguration.shell(executablePath))"
            : "exec \(ConnectedAppConfiguration.shell(executablePath)) \(argPart)"
        return """
        #!/bin/sh
        set +x
        set -eu
        KEY_FILE=\(ConnectedAppConfiguration.shell(keyFilePath))
        if [ ! -f "$KEY_FILE" ] || [ -L "$KEY_FILE" ]; then exit 1; fi
        KEY_VALUE=$(/bin/cat -- "$KEY_FILE")
        OLD_LC_ALL="${LC_ALL-}"
        LC_ALL=C
        case "$KEY_VALUE" in
          ""|*[!A-Za-z0-9_-]*) exit 1 ;;
        esac
        if [ -n "$OLD_LC_ALL" ]; then LC_ALL="$OLD_LC_ALL"; else unset LC_ALL; fi
        \(envLines.joined(separator: "\n"))
        \(execLine)

        """
    }

    func startLocal(
        harness localHarness: LocalAPIHarness,
        executable: URL?,
        loginPath: String?,
        baseURL: String,
        model: String,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        guard !Self.isTerminating else {
            message = "Malibu is quitting. New terminal sessions cannot start."
            return
        }
        guard !started, !closing else { return }
        guard let executable, let loginPath else {
            message = "\(localHarness.displayName) CLI was not found. Locate its binary to launch."
            return
        }
        guard localHarness != .cursor else {
            message = "Cursor is a desktop app; copy the Base URL and local key into Cursor Settings."
            return
        }
        do {
            let keyURL = LocalAPIKeyReader.keyFileURL(homeDirectory: home)
            guard LocalAPIKeyReader.readLocalKey(homeDirectory: home) != nil else {
                message = "Enable Local API first so \(localHarness.displayName) can authenticate."
                return
            }
            let spec = localHarness.launchSpec(baseURL: baseURL, model: model, apiKey: "")
            let dir = home.appendingPathComponent("Library/Application Support/Malibu/clients/local/\(UUID().uuidString)", isDirectory: true)
            let script = dir.appendingPathComponent("Launch.command")
            let scriptText = try Self.buildLocalLaunchScript(
                spec: spec,
                executablePath: executable.path,
                keyFilePath: keyURL.path
            )
            try ConnectedConfigTransaction.replace(
                script,
                expected: ConnectedConfigSnapshot(bytes: nil, mode: nil),
                bytes: Data(scriptText.utf8),
                mode: 0o700
            )
            cleanupDirectory = dir
            let environment = try HarnessCatalog.launchEnvironment(loginPath: loginPath, extra: ["TERM": "xterm-256color"])
            let view = EmbeddedProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
            view.onTermination = { [weak self] exitCode in
                self?.processTerminated(exitCode: exitCode)
            }
            view.startProcess(
                executable: "/bin/sh",
                args: [script.path],
                environment: environment.map { "\($0.key)=\($0.value)" },
                currentDirectory: workingDirectory.path
            )
            guard view.process.running, view.process.shellPid > 1 else {
                cleanup()
                message = "The terminal could not start."
                return
            }
            processGroup = view.process.shellPid
            leaderIdentity = Self.identity(of: processGroup)
            for _ in 0..<100 {
                sessionMembers = Self.members(ofSession: processGroup)
                if !sessionMembers.isEmpty { break }
                usleep(1_000)
            }
            if sessionMembers.isEmpty, let leaderIdentity { sessionMembers[processGroup] = leaderIdentity }
            monitorGroup()
            terminalView = view
            started = true
            message = "Running against this Mac (\(model)). Customer work keeps priority."
            Self.active[id] = self
        } catch {
            cleanup()
            message = (error as? ConnectedAppsError)?.localizedDescription ?? "Could not start local session."
        }
    }

    func chooseFolder() {
        guard !started else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = workingDirectory
        if panel.runModal() == .OK, let url = panel.url { workingDirectory = url }
    }

    func close() {
        guard !closing else { return }
        closing = true
        startupTask?.cancel()
        startupTask = nil
        signalOwnedSession(SIGHUP)
        terminalView?.process.closeIO()
        cleanup()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            // Keep ownership through escalation, including jobs whose shell has
            // exited and jobs in a different foreground/background process group.
            while self.refreshSessionOwnership() {
                self.signalOwnedSession(SIGKILL)
                try? await Task.sleep(for: .milliseconds(50))
            }
            self.terminalView = nil
        }
    }

    static func terminateAll() async {
        isTerminating = true
        let sessions = Array(active.values)
        for session in sessions { session.close() }
        // App termination must not discard owners before their final children die.
        while sessions.contains(where: { active[$0.id] != nil }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func cleanup() {
        if let handoff { ConnectedBuyerKeychain.removeLaunchHandoff(handoff) }
        if let cleanupDirectory { try? FileManager.default.removeItem(at: cleanupDirectory) }
        handoff = nil
        cleanupDirectory = nil
    }

    private struct ProcessIdentity: Equatable {
        let seconds: UInt64
        let microseconds: UInt64
    }

    private static func identity(of pid: pid_t) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.stride)) > 0 else { return nil }
        return ProcessIdentity(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    /// A PTY owns a session, not just the shell's process group. Interactive
    /// shells give each foreground and background job a separate process group.
    private static func members(ofSession session: pid_t) -> [pid_t: ProcessIdentity] {
        guard session > 1 else { return [:] }
        let required = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard required > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(required) / MemoryLayout<pid_t>.stride + 128)
        let count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids,
                                 Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [:] }
        var result: [pid_t: ProcessIdentity] = [:]
        for pid in pids.prefix(Int(count) / MemoryLayout<pid_t>.stride) where pid > 1 {
            guard let before = identity(of: pid), getsid(pid) == session,
                  identity(of: pid) == before else { continue }
            result[pid] = before
        }
        return result
    }

    @discardableResult
    private func refreshSessionOwnership() -> Bool {
        let current = Self.members(ofSession: processGroup)
        let leader = Self.identity(of: processGroup)
        let overlappingMember = current.contains(where: { sessionMembers[$0.key] == $0.value })
        // A SID cannot be recycled while an identity-checked member remains.
        // Require that anchor or the original leader before adopting new PIDs.
        let originalSession = !current.isEmpty && leaderIdentity != nil && leader == leaderIdentity
        var owned = (overlappingMember || originalSession) ? current : [:]
        // Retain exact identities through a delayed setsid, or a session change.
        for (pid, identity) in sessionMembers where Self.identity(of: pid) == identity {
            owned[pid] = identity
        }
        if let leaderIdentity, leader == leaderIdentity { owned[processGroup] = leaderIdentity }
        sessionMembers = owned
        guard !owned.isEmpty else {
            processGroup = 0
            groupMonitor?.cancel()
            Self.active[id] = nil
            return false
        }
        return true
    }

    private func signalOwnedSession(_ signal: Int32) {
        guard refreshSessionOwnership() else { return }
        // Signal each identity rather than a negative PGID: a group leader may
        // disappear/recycle between enumeration and delivery. This also covers
        // every job-control group without ever signaling Malibu's parent group.
        for (pid, identity) in sessionMembers where Self.identity(of: pid) == identity {
            _ = kill(pid, signal)
        }
    }

    private func monitorGroup() {
        groupMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, self.refreshSessionOwnership() else { return }
            }
        }
    }

    private func processTerminated(exitCode: Int32?) {
        // A leader may exit while job-control children remain in other groups.
        // Keep their identities through close's three-second escalation.
        refreshSessionOwnership()
        cleanup()
        message = "Session ended."
    }

    /// Used to verify group termination with isolated test children.
    func adoptTestProcessGroup(_ group: pid_t) {
        precondition(group > 1 && group != getpgrp())
        processGroup = group
        leaderIdentity = Self.identity(of: group)
        sessionMembers = Self.members(ofSession: group)
        monitorGroup()
        Self.active[id] = self
    }
}

@MainActor
final class TerminalTabs: ObservableObject {
    static let limit = 8
    @Published private(set) var sessions: [TerminalSession] = []
    @Published var selection: UUID?
    private let projectFolder: @MainActor () -> URL?

    /// New tabs start in the active project, else in the home directory.
    init(projectFolder: @escaping @MainActor () -> URL? = { ProjectFolderStore.shared.activeFolder }) {
        self.projectFolder = projectFolder
    }

    @discardableResult
    func add(_ harness: TerminalHarness, customTitle: String? = nil) -> TerminalSession? {
        guard sessions.count < Self.limit else { return nil }
        let session = TerminalSession(harness: harness, customTitle: customTitle)
        if let folder = projectFolder() { session.workingDirectory = folder }
        sessions.append(session)
        selection = session.id
        return session
    }

    func close(_ session: TerminalSession) {
        session.close()
        sessions.removeAll { $0.id == session.id }
        if selection == session.id { selection = sessions.last?.id }
    }
}

/// Window-owned state survives removing the Terminal destination from SwiftUI.
@MainActor
final class TerminalWorkspace: ObservableObject {
    let tabs = TerminalTabs()
    let catalog = HarnessCatalog()
    let models = ConnectedAppsStore()
    @Published var selectedApp: AppsScreen.CodingAppChoice = .claudeCode
    @Published var target: AppsScreen.RunTarget = .thisMac
    @Published var customExecutables: [AppsScreen.CodingAppChoice: URL] = [:]
    @Published var showingSetupOnly = true
    @Published var workingDirectory: URL?
}
