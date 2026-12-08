import Foundation

/// Stops the launchd-managed CLI install that Malibu onboarding created via install.sh.
enum CLIInstallTeardown {
    struct Result: Equatable {
        var warnings: [String]
        var succeeded: Bool { warnings.isEmpty }
    }

    @MainActor
    static func uninstallBackgroundProvider(
        perform: (@MainActor () async throws -> Void)? = nil
    ) async -> Result {
        do {
            if let perform {
                try await perform()
            } else if let cliURL = try? MalibuAgent.resolveCLIExecutable() {
                try await runBundledUninstall(cliURL: cliURL)
            } else {
                // Thin Malibu.app without an installed CLI binary on disk:
                // still boot out any remaining LaunchAgents so teardown never orphans daemons.
                await bootoutResidualLaunchAgents()
            }
            return Result(warnings: [])
        } catch {
            return Result(warnings: ["CLI uninstall failed: \(error.localizedDescription)"])
        }
    }

    private static func bootoutResidualLaunchAgents(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let uid = getuid()
                let domain = "gui/\(uid)"
                let labels = [
                    InstalledProviderMonitor.watchdogLaunchdLabel,
                    InstalledProviderMonitor.providerLaunchdLabel,
                    "live.malibu.engine",
                ]
                let launchAgentsDir = homeDirectory.appendingPathComponent(
                    "Library/LaunchAgents",
                    isDirectory: true
                )
                for label in labels {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                    process.arguments = ["bootout", "\(domain)/\(label)"]
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    try? process.run()
                    process.waitUntilExit()
                    let plistURL = launchAgentsDir.appendingPathComponent("\(label).plist")
                    try? FileManager.default.removeItem(at: plistURL)
                }
                continuation.resume()
            }
        }
    }

    @MainActor
    private static func runBundledUninstall(cliURL: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let stderr = Pipe()
                process.executableURL = cliURL
                process.arguments = ["uninstall", "--yes"]
                process.environment = try? ProcessEnvironmentSanitizer.sanitized(
                    from: ProcessInfo.processInfo.environment
                )
                process.standardOutput = FileHandle.nullDevice
                process.standardError = stderr
                do {
                    try process.run()
                    process.waitUntilExit()
                    if process.terminationStatus == 0 {
                        continuation.resume()
                        return
                    }
                    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                    let message = String(data: errData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(
                        throwing: NSError(
                            domain: "Malibu.CLIInstallTeardown",
                            code: Int(process.terminationStatus),
                            userInfo: [
                                NSLocalizedDescriptionKey: message?.isEmpty == false
                                    ? message!
                                    : "macprovider-cli uninstall exited \(process.terminationStatus)"
                            ]
                        )
                    )
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
