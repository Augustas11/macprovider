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
                    InstalledProviderMonitor.engineLaunchdLabel,
                ]
                let launchAgentsDir = homeDirectory.appendingPathComponent(
                    "Library/LaunchAgents",
                    isDirectory: true
                )
                let safeLaunchAgentsDir = InstalledProviderMonitor.isSafePrivateDirectoryChain(
                    launchAgentsDir,
                    under: homeDirectory
                )
                for label in labels {
                    let service = "\(domain)/\(label)"
                    _ = runBoundedLaunchctl(["bootout", service], timeoutSeconds: 15)
                    // Poll briefly for launchd job absence before removing plist.
                    var absent = false
                    for _ in 0..<10 {
                        if runBoundedLaunchctl(["print", service], timeoutSeconds: 5) != 0 {
                            absent = true
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.25)
                    }
                    if absent && safeLaunchAgentsDir {
                        let plistURL = launchAgentsDir.appendingPathComponent("\(label).plist")
                        try? FileManager.default.removeItem(at: plistURL)
                    }
                }
                continuation.resume()
            }
        }
    }

    private static func runBoundedLaunchctl(_ arguments: [String], timeoutSeconds: Int) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let timeout = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .seconds(timeoutSeconds),
                execute: timeout
            )
            process.waitUntilExit()
            timeout.cancel()
            return process.terminationStatus
        } catch {
            return -1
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
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = stderr
                do {
                    process.environment = try ProcessEnvironmentSanitizer.sanitized(
                        from: ProcessInfo.processInfo.environment
                    )
                    try process.run()
                    let timeout = DispatchWorkItem {
                        if process.isRunning { process.terminate() }
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + .seconds(30),
                        execute: timeout
                    )
                    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    timeout.cancel()
                    if process.terminationStatus == 0 {
                        continuation.resume()
                        return
                    }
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
