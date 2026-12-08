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
        fileManager: FileManager = .default
    ) -> URL? {
        let bundled = bundleURL.appendingPathComponent("Contents/MacOS/macprovider-cli")
        if isSafeExecutable(at: bundled, fileManager: fileManager, requireOwnerPrivateChainUnder: nil) {
            return bundled
        }
        let providerHome = homeDirectory.appendingPathComponent("macprovider/macprovider-cli")
        if isSafeExecutable(at: providerHome, fileManager: fileManager, requireOwnerPrivateChainUnder: homeDirectory) {
            return providerHome
        }
        let userLocal = homeDirectory.appendingPathComponent(".local/bin/macprovider-cli")
        if isSafeExecutable(at: userLocal, fileManager: fileManager, requireOwnerPrivateChainUnder: homeDirectory) {
            return userLocal
        }
        return nil
    }

    private static func isSafeExecutable(
        at url: URL,
        fileManager: FileManager,
        requireOwnerPrivateChainUnder homeDirectory: URL?
    ) -> Bool {
        guard fileManager.isExecutableFile(atPath: url.path) else { return false }
        if let homeDirectory,
           !InstalledProviderMonitor.isSafePrivateDirectoryChain(url.deletingLastPathComponent(), under: homeDirectory) {
            return false
        }
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              (info.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            return false
        }
        if homeDirectory != nil, info.st_uid != getuid() {
            return false
        }
        return true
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
        await onLogLine("[malibu-local] Writing local-only configuration for \(model) on 127.0.0.1:\(port).")
        try ProviderConfig.writeLocalOnlyConfig(model: model, port: port, paths: paths)

        let fm = FileManager.default
        let logDir = homeDirectory.appendingPathComponent("Library/Logs/macprovider", isDirectory: true)
        try fm.createDirectory(at: logDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let launchAgentsDir = homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try fm.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)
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
        let watchdog = "\(domain)/\(InstalledProviderMonitor.watchdogLaunchdLabel)"
        _ = runLaunchctl(["bootout", watchdog])
        _ = runLaunchctl(["bootout", service])
        let (code, stderr) = runLaunchctl(["bootstrap", domain, plistURL.path])
        if code != 0 {
            throw Error.launchctlFailed(code, stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        await onLogLine("[malibu-local] Local engine started. Loading model weights...")
    }

    private static func runLaunchctl(_ arguments: [String]) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(data: errData, encoding: .utf8) ?? "")
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
