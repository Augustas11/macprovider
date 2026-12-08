import Darwin
import Foundation

struct LocalStarterModel: Identifiable, Equatable, Sendable {
    enum Fit: String, Equatable, Sendable {
        case fits
        case tight
        case wontFit

        var label: String {
            switch self {
            case .fits: return "Fits this Mac"
            case .tight: return "Tight fit"
            case .wontFit: return "Needs larger Mac (or Malibu Network)"
            }
        }
    }

    let id: String
    let displayName: String
    let tierLabel: String
    let uncensored: Bool
    let minRAMGB: Int
    let recommendedRAMGB: Int
    let summary: String

    func fit(forRAMGB ramGB: Int) -> Fit {
        if ramGB >= recommendedRAMGB { return .fits }
        if ramGB >= minRAMGB { return .tight }
        return .wontFit
    }

    static let catalog: [LocalStarterModel] = [
        LocalStarterModel(
            id: "mlx-community/Qwen3-8B-4bit",
            displayName: "Qwen3 8B (4-bit)",
            tierLabel: "Fastest",
            uncensored: false,
            minRAMGB: 8,
            recommendedRAMGB: 16,
            summary: "Fast everyday coding and chat on any Apple Silicon Mac."
        ),
        LocalStarterModel(
            id: "mlx-community/Inkling-2-Mini-oQ4e-mtp",
            displayName: "Inkling 2 Mini",
            tierLabel: "Balanced",
            uncensored: false,
            minRAMGB: 24,
            recommendedRAMGB: 32,
            summary: "Strong reasoning and tool use with fast speculative decode."
        ),
        LocalStarterModel(
            id: "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
            displayName: "GLM 5.3 Flash Uncensored",
            tierLabel: "Uncensored",
            uncensored: true,
            minRAMGB: 48,
            recommendedRAMGB: 64,
            summary: "Abliterated flagship coding and writing model with zero refusals."
        ),
        LocalStarterModel(
            id: "aug11/DeepSeek-V4-Flash-0731-MXFP4-MLX-abliterated",
            displayName: "DeepSeek V4 Flash Abliterated",
            tierLabel: "Flagship Uncensored",
            uncensored: true,
            minRAMGB: 192,
            recommendedRAMGB: 256,
            summary: "Full abliterated DeepSeek V4 Flash MoE for Mac Studio Ultra."
        ),
    ]

    static func currentMacRAMGB() -> Int {
        Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
    }

    /// Selects the highest-tier model that fits this Mac's unified memory,
    /// preferring uncensored models when memory allows.
    static func recommended(forRAMGB ramGB: Int = currentMacRAMGB()) -> LocalStarterModel {
        let fitting = catalog.filter { $0.fit(forRAMGB: ramGB) != .wontFit }
        if let bestUncensored = fitting.last(where: \.uncensored) {
            return bestUncensored
        }
        return fitting.last ?? catalog[0]
    }
}

/// Sets up and starts `macprovider-cli serve --local-only` via a user LaunchAgent
/// without requiring coordinator registration or an invite code.
enum LocalOnlySetupRunner {
    enum Error: Swift.Error, LocalizedError {
        case cliBinaryNotFound
        case launchctlFailed(Int32, String)

        var errorDescription: String? {
            switch self {
            case .cliBinaryNotFound:
                return "Could not locate macprovider-cli inside Malibu.app or ~/.local/bin."
            case let .launchctlFailed(code, detail):
                return "Could not start local Malibu engine (launchctl exit \(code)): \(detail)"
            }
        }
    }

    static func resolveCLIBinary(
        bundleURL: URL = Bundle.main.bundleURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default,
        codesignValidator: ProviderCLIResolver.CodesignValidator = ProviderCLIResolver.defaultCodesignValidator
    ) -> URL? {
        ProviderCLIResolver.resolve(
            bundleURL: bundleURL,
            homeDirectory: homeDirectory,
            fileManager: fileManager,
            includeUserLocal: true,
            codesignValidator: codesignValidator
        )
    }

    static func launchAgentPlistData(
        cliPath: String,
        configPath: String,
        logDirectory: String
    ) throws -> Data {
        let plist: [String: Any] = [
            "Label": InstalledProviderMonitor.providerLaunchdLabel,
            "ProgramArguments": [
                cliPath,
                "serve",
                "--local-only",
                "--config",
                configPath,
            ],
            "RunAtLoad": true,
            "KeepAlive": true,
            "StandardOutPath": "\(logDirectory)/provider.log",
            "StandardErrorPath": "\(logDirectory)/provider.err.log",
            "EnvironmentVariables": [
                "MACPROVIDER_LOCAL_ONLY": "1",
            ],
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    static func installAndStart(
        model: String,
        port: Int = 8080,
        paths: ProviderPaths = .current,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        onLogLine: @escaping @Sendable @MainActor (String) -> Void
    ) async throws {
        let cliURL: URL
        if let resolved = resolveCLIBinary(homeDirectory: homeDirectory) {
            cliURL = resolved
        } else {
            await onLogLine("[malibu-local] Local runtime not found; downloading signed Malibu CLI + Engine...")
            cliURL = try await SignedCLIBootstrapper.ensureInstalled(
                homeDirectory: homeDirectory,
                onLogLine: onLogLine
            )
        }
        // #2735: if the daemon is already running in local-only mode on ctl.sock,
        // switch models over authenticated ctl.sock without bouncing launchd.
        if case let .serviceStatusResponse(status) = try? await ControlSocketClient.request(
            .serviceStatusRequest,
            socketPath: paths.controlSocket.path,
            connectTimeout: 0.5,
            responseTimeout: 1.5
        ), status.localOnly {
            await onLogLine("[malibu-local] Local engine already running (PID \(status.providerPID)); requesting model switch via ctl.sock.")
            let requestedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            if case let .switchAck(accepted, _, _, _) = try? await ControlSocketClient.request(
                .switchRequest(targetModelID: model, requestedAtMs: requestedAtMs),
                socketPath: paths.controlSocket.path,
                connectTimeout: 0.5,
                responseTimeout: 3.0
            ), accepted {
                await onLogLine("[malibu-local] Model switch accepted over ctl.sock without daemon restart.")
                return
            }
        }
        await onLogLine("[malibu-local] Writing local-only configuration for \(model) on 127.0.0.1:\(port).")
        try ProviderConfig.writeLocalOnlyConfig(model: model, port: port, paths: paths)

        let fm = FileManager.default
        let logDir = homeDirectory.appendingPathComponent("Library/Logs/macprovider", isDirectory: true)
        try fm.createDirectory(at: logDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let launchAgentsDir = homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try fm.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)
        guard InstalledProviderMonitor.isSafePrivateDirectoryChain(launchAgentsDir, under: homeDirectory) else {
            throw Error.launchctlFailed(-1, "LaunchAgents directory failed owner-private safety check")
        }
        let plistURL = launchAgentsDir.appendingPathComponent("\(InstalledProviderMonitor.providerLaunchdLabel).plist")
        let plistData = try launchAgentPlistData(
            cliPath: cliURL.path,
            configPath: paths.configFile.path,
            logDirectory: logDir.path
        )
        try plistData.write(to: plistURL, options: .atomic)
        _ = Darwin.chmod(plistURL.path, 0o600)
        await onLogLine("[malibu-local] Starting background local engine via LaunchAgent.")

        let uid = getuid()
        let domain = "gui/\(uid)"
        let service = "\(domain)/\(InstalledProviderMonitor.providerLaunchdLabel)"
        let engine = "\(domain)/\(InstalledProviderMonitor.engineLaunchdLabel)"
        let watchdog = "\(domain)/\(InstalledProviderMonitor.watchdogLaunchdLabel)"
        _ = runLaunchctl(["bootout", watchdog])
        _ = runLaunchctl(["bootout", service])
        _ = runLaunchctl(["bootout", engine])
        for _ in 0..<10 {
            if runLaunchctl(["print", service]).0 != 0 { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        let (code, stderr) = runLaunchctl(["bootstrap", domain, plistURL.path])
        if code != 0 {
            throw Error.launchctlFailed(code, stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        await onLogLine("[malibu-local] Local engine started. Loading model weights...")
    }

    private static func runLaunchctl(_ arguments: [String], timeoutSeconds: Int = 15) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
            let timeout = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .seconds(timeoutSeconds),
                execute: timeout
            )
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeout.cancel()
            return (process.terminationStatus, String(data: errData, encoding: .utf8) ?? "")
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
